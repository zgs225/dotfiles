#!/bin/bash

# keepawake — 常亮模块（keepawake 引擎，contract §8）
# 前缀：k。菜单 = 状态行（非可选）+ 开启/关闭/限时 + 完整 rofi 菜单。
# 状态与 rofi keepawake.sh、eww collector 同源：`keepawake status --json`。
# 合盖（lid）按用户决定暂不实现，状态行固定提示「合盖仍会挂起」。

register_module keepawake "k" plain "" "常亮"

_keepawake_json() {
    timeout 2 "$HOME/.config/eww/scripts/keepawake" status --json 2>/dev/null || true
}

# JSON 值全是简单字符串；无 jq 时退回 sed 解析同一行。
_keepawake_field() {  # $1 = key, $2 = 单行 JSON
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg k "$1" '.[$k] // ""' <<<"$2" 2>/dev/null
    else
        printf '%s' "$2" | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"
    fi
}

_keepawake_preset_label() {
    case "$1" in
        full)      printf '常亮' ;;
        noscreen)  printf '演示模式' ;;
        lockonly)  printf '只防锁屏' ;;
        *)         printf '常亮' ;;
    esac
}

keepawake_init() {
    printf '\0prompt\x1f常亮\n'
    printf '\0no-custom\x1ftrue\n'

    local state active preset detail remaining line
    state=$(_keepawake_json)
    case "$state" in
        "{"*) ;;
        *) state="" ;;
    esac

    if [ -z "$state" ]; then
        msg_row "引擎未就绪 · 合盖仍会挂起" dialog-error
        return 0
    fi

    active=$(_keepawake_field active "$state")
    preset=$(_keepawake_field preset "$state")
    detail=$(_keepawake_field detail "$state")
    remaining=$(_keepawake_field remaining "$state")

    if [ "$active" = "1" ]; then
        [ -n "$detail" ] || detail="不锁屏"
        [ -n "$remaining" ] || remaining="∞"
        line="当前：$(_keepawake_preset_label "$preset")（$detail） · 剩余 $remaining · 合盖仍会挂起"
    else
        line="未开启 · 合盖仍会挂起"
    fi
    msg_row "$line" dialog-information

    row "开启常亮" preferences-system "on"
    if [ "$active" = "1" ]; then
        row "关闭常亮" system-shutdown "off"
    fi
    row "30 分钟" alarm-symbolic "for:30m"
    row "1 小时" alarm-symbolic "for:1h"
    row "2 小时" alarm-symbolic "for:2h"
    row "打开完整菜单" rofi "menu"
}

# 引擎调用一律 detach（引擎自己负责通知与 eww 推送），rofi 立刻关闭。
_keepawake_run() {
    local engine="$HOME/.config/eww/scripts/keepawake"
    if [ ! -x "$engine" ]; then
        setsid -f notify-send -a keepawake -u low "常亮" "引擎未就绪：$engine" >/dev/null 2>&1
        return 0
    fi
    setsid -f "$engine" "$@" >/dev/null 2>&1
}

# 完整菜单：等当前 rofi 退出后再 exec 独立的 keepawake modi
# （与 common.sh 的 chain() 同一 wait-for-rofi 套路）。
_keepawake_menu() {
    local modi="$HOME/.config/rofi/scripts/keepawake.sh"
    local theme="$HOME/.config/rofi/keepawake.rasi"
    setsid -f bash -c '
        while pgrep -x rofi >/dev/null 2>&1; do sleep 0.05; done
        exec rofi -modi "常亮:$1" -show "常亮" -theme "$2"
    ' _ "$modi" "$theme" >/dev/null 2>&1
}

keepawake_select() {
    local info="${ROFI_INFO:-}"
    # 兜底：common.sh 的 row() 把 icon 排在 info 之前（与 rofi keepawake.sh 相反），
    # 若 rofi 丢掉 info，就按选中文本反推 payload。
    if [ -z "$info" ]; then
        case "${ROFI_SELECT:-}" in
            开启常亮)     info="on" ;;
            关闭常亮)     info="off" ;;
            "30 分钟")    info="for:30m" ;;
            "1 小时")     info="for:1h" ;;
            "2 小时")     info="for:2h" ;;
            打开完整菜单) info="menu" ;;
        esac
    fi
    case "$info" in
        on|off)  _keepawake_run "$info" ;;
        for:*)   _keepawake_run for "${info#for:}" ;;
        menu)    _keepawake_menu ;;
    esac
}
