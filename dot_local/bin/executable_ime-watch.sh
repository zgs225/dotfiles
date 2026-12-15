#!/usr/bin/env bash
# ime-watch — 发现 fcitx5 / Rime(万象) 假死并自愈。
#
# 背景（2026-12-11）：fcitx5 长驻两天后出现「输入法看着是激活的，按键却不进
# 引擎」——fcitx5-remote 报 IM=rime / state=2，敲 nihao 既无预编辑也无候选窗，
# 字母原样漏给应用；重启 fcitx5 立即恢复，且日志被 `-d` 丢进 /dev/null，无法
# 回溯。已知同类病因至少两种，都表现为"静默假死、毫无提示"：
#   1) Rime 方案加载/部署失败，界面不报错（rime-ice#1439）；
#   2) 万象的 lua 处理器报错后处理器链中断，中文态下字母直接上屏
#      （deepin 论坛，super_tips.lua）。
#
# 判据：fcitx5-rime 把引擎状态暴露在 DBus 接口 org.fcitx.Fcitx.Rime1 上
# （/rime 对象：GetCurrentSchema / IsAsciiMode / ListAllSchemas），所以不必猜
# "能不能打字"，直接探测引擎是否还在答话、方案是否还加载着：
#   - 三个调用全无响应  → 引擎卡死 / rime 插件没加载 → 重启 fcitx5
#   - 方案列表或当前方案为空 → 部署失败 → 触碰 custom.yaml + 重载，仍空则重启
#   - 一切正常但锁屏且已跑满 6 h → 静默重启一次（这类漂移只在长驻进程出现，
#     锁屏是天然的零打扰重置时机）
#
# 设计约束（同 bt-wedge-watch）：
#   - 只在状态"跃变"时通知并记日志，不每分钟刷屏；
#   - 自愈失败后退避 10 min，避免把真正坏的部署每分钟重启一遍；
#   - 连续两轮（≈60 s）异常才动手，滤掉探测瞬态。
#
# 用法:
#   ~/.local/bin/ime-watch.sh                 # 正常巡检（ime-watch.timer 调用）
#   IME_WATCH_DRY_RUN=1 ~/.local/bin/ime-watch.sh   # 只报告不动作
#
# 状态与历史: ~/.local/state/ime-watch/{state,events.log}
set -uo pipefail

STATE_DIR="${IME_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ime-watch}"
STATE_FILE="$STATE_DIR/state"
EVENTS_LOG="$STATE_DIR/events.log"
HEAL_MARK="$STATE_DIR/last-heal"
FAIL_FILE="$STATE_DIR/consecutive-failures"
RIME_DIR="${RIME_DIR:-$HOME/.local/share/fcitx5/rime}"
MAX_AGE_RESTART="${IME_MAX_AGE_RESTART:-21600}"   # 锁屏后可重启的最小运行时长(s)
HEAL_BACKOFF="${IME_HEAL_BACKOFF:-600}"          # 自愈失败后的退避(s)
DRY_RUN="${IME_WATCH_DRY_RUN:-0}"

mkdir -p "$STATE_DIR"

ts() { date -Is; }
note() { printf '%s %s\n' "$(ts)" "$*" >>"$EVENTS_LOG"; }
say() { printf '%s %s\n' "$(ts)" "$*"; }
notify() { notify-send -a ime-watch "$@" >/dev/null 2>&1 || true; }

# --- rime 引擎探测（任何一项拿不到就用空串表示，不要用 `set -e` 中断） --------
ds() { timeout 3 dbus-send --session --print-reply --dest=org.fcitx.Fcitx5 "$@" 2>/dev/null; }
rime_schema() { ds /rime org.fcitx.Fcitx.Rime1.GetCurrentSchema | sed -n 's/.*string "\([^"]*\)".*/\1/p' | head -1; }
rime_ascii() { ds /rime org.fcitx.Fcitx.Rime1.IsAsciiMode | sed -n 's/.*boolean \(true\|false\).*/\1/p' | head -1; }
rime_schemas() { ds /rime org.fcitx.Fcitx.Rime1.ListAllSchemas | sed -n 's/.*string "\([^"]*\)"$/\1/p' | paste -sd, -; }

# 输出 "state|why"（probe 在 $() 里跑，是子 shell，不能靠全局变量回传）
#
# 判据的坑（2026-12-11 实测撞到的）：`GetCurrentSchema` 在 Rime **没有被任何
# 输入上下文选中**时返回空串（此刻引擎好得很），所以不能把"当前方案为空"一律
# 当故障 —— 否则每次光标停在 keyboard-us 上都会误判成部署失败并重启，白churn。
# 只有"方案列表为空"（真正的部署失败）或"Rime 正被选中却没有当前方案"才算坏。
probe() {
    local schema ascii schemas im
    if ! pgrep -x fcitx5 >/dev/null 2>&1; then
        printf 'down|fcitx5 进程不存在'
        return
    fi
    schema=$(rime_schema); ascii=$(rime_ascii); schemas=$(rime_schemas)
    if [ -z "$schema" ] && [ -z "$ascii" ] && [ -z "$schemas" ]; then
        printf 'hung|DBus /rime 三个调用全部无响应（引擎卡死，或 rime 插件未加载）'
        return
    fi
    if [ -z "$schemas" ]; then
        printf 'no-schema|方案列表为空（Rime 部署失败 / 方案未加载）'
        return
    fi
    im=$(fcitx5-remote -n 2>/dev/null)
    if [ "$im" = rime ] && [ -z "$schema" ]; then
        printf 'no-schema|Rime 是当前输入法，但当前方案为空（引擎半死）'
        return
    fi
    printf 'ok|'
}

is_locked() {
    local sid hint
    sid="${XDG_SESSION_ID:-$(loginctl list-sessions --no-legend 2>/dev/null |
        awk -v u="$(id -un)" '$3 == u { print $1 }' | tail -1)}"
    [ -n "$sid" ] || return 1
    hint=$(loginctl show-session "$sid" -p LockedHint 2>/dev/null | cut -d= -f2)
    [ "$hint" = yes ]
}

# 重启后把状态复原成"rime + 中文态"：fcitx5 启动时是 ActiveByDefault=False
# 的英文直通状态，自愈后如果还留在英文态，用户会以为没修好。
restore_rime() {
    fcitx5-remote -o >/dev/null 2>&1 || true
    fcitx5-remote -s rime >/dev/null 2>&1 || true
}

heal() {  # $1 = 原因
    local now
    now=$(date +%s)
    if [ -f "$HEAL_MARK" ] &&
        [ $((now - $(cat "$HEAL_MARK" 2>/dev/null || echo 0))) -lt "$HEAL_BACKOFF" ]; then
        say "退避中（上次自愈不到 ${HEAL_BACKOFF}s），本轮不动: $1"
        return 0
    fi
    printf '%s\n' "$now" >"$HEAL_MARK"
    if [ "$DRY_RUN" != 0 ]; then
        say "DRY-RUN 本应 systemctl --user restart fcitx5（$1）"
        return 0
    fi
    note "heal: $1 → systemctl --user restart fcitx5"
    say "自愈: $1 → 重启 fcitx5"
    systemctl --user restart fcitx5
    sleep 2
    restore_rime
}

prev=$(cat "$STATE_FILE" 2>/dev/null || echo unknown)
snap=$(probe); state=${snap%%|*}; why=${snap#*|}

# 连续两轮异常才动手：GetCurrentSchema 在输入上下文刚销毁那一瞬会返回空串
# （2026-12-11 实测：一次误判直接重启了 fcitx5）。多等 60 s 换掉这类假阳性。
fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)
if [ "$state" = ok ]; then
    fails=0
else
    fails=$((fails + 1))
fi
printf '%s\n' "$fails" >"$FAIL_FILE"

if [ "$state" != ok ] && [ "$fails" -eq 2 ]; then
    # 连续两轮确认才打扰用户：单轮瞬态不报
    notify -u critical "输入法异常" "$why"
fi

if [ "$state" != ok ] && [ "$fails" -lt 2 ]; then
    say "第 ${fails} 次探测异常（再异常一次才动手）: $why"
elif [ "$state" = down ] || [ "$state" = hung ]; then
    heal "$why"
elif [ "$state" = no-schema ]; then
    if [ "$DRY_RUN" != 0 ]; then
        say "DRY-RUN 本应触发 Rime 重新部署（$why）"
    else
        note "deploy: $why → 触碰 wanxiang.custom.yaml + fcitx5-remote -r"
        say "触发 Rime 重新部署: $why"
        # Rime 靠配置文件 mtime 判断需要重部署；custom.yaml 是本机唯一的可写入口
        touch "$RIME_DIR/wanxiang.custom.yaml" 2>/dev/null || true
        fcitx5-remote -r >/dev/null 2>&1 || true
        sleep 3
        snap=$(probe)
        if [ "${snap%%|*}" = no-schema ]; then
            heal "重新部署无效，方案仍为空"
        fi
    fi
fi

# --- 复查 ------------------------------------------------------------------
snap=$(probe); state=${snap%%|*}; why=${snap#*|}
case "$state" in
ok) ;;
no-schema | hung | down) [ "$state" = "$prev" ] || state=broken ;;  # 记为自愈失败
esac

# --- 锁屏窗口里的静默重置：只针对"长驻漂移"这一类 ---------------------------
if [ "$state" = ok ] && [ "$DRY_RUN" = 0 ]; then
    age=$(ps -o etimes= -C fcitx5 2>/dev/null | tr -d ' ' | head -1)
    age=${age:-0}
    if [ "$age" -ge "$MAX_AGE_RESTART" ] && is_locked; then
        note "proactive: 锁屏 + fcitx5 已运行 ${age}s ≥ ${MAX_AGE_RESTART}s → 静默重启"
        say "锁屏且 fcitx5 已运行 ${age}s，顺手重启一次"
        systemctl --user restart fcitx5
        sleep 2
        restore_rime
    fi
fi

printf '%s\n' "$state" >"$STATE_FILE"

# --- 只在跃变时打扰 --------------------------------------------------------
if [ "$state" != "$prev" ]; then
    note "state: $prev → $state"
    say "状态跃变: $prev → $state"
    # 异常方向的通知在上面"连续两轮确认"处发出，这里只报恢复，避免重复打扰
    if [ "$state" = ok ] && [ "$prev" != unknown ]; then
        notify "输入法已恢复" "fcitx5 / Rime 引擎正常，可输入中文"
    elif [ "$state" != ok ] && [ "$fails" -ge 2 ]; then
        notify -u critical "输入法自愈失败" "${why:-原因未知}。手动: ~/.local/bin/ime-fix --hard"
    fi
fi

[ "$state" = ok ] && exit 0 || exit 1
