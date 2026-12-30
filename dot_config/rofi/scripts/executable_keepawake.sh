#!/usr/bin/env bash
# rofi 常亮 modi（script mode）
#
# 行协议：每行 "文本\0info\x1f<payload>\0icon\x1f<icon>\n"。
# 注意 info 必须排在 icon 之前 —— 和 executable_clipboard.sh 里踩过的坑相同：
# 该版本的 rofi 一旦先读到 \0icon，后面的 \0info 就会丢，ROFI_INFO 变空、
# 选中任何一行都没有动作。所以这里不用 launcher.d/common.sh 的 row()（它是
# icon 在前），每行都手写 printf。
#
# ROFI_RETV：0 = 生成行；1/10 = 选中（payload 在 ROFI_INFO）。
# payload（与 contract §6 完全一致）：
#   preset:full preset:noscreen preset:lockonly
#   for:30m for:1h for:2h for:4h extend:15m off
#
# 状态来源：`keepawake status --json`（contract §2）。jq 不可用时退化成
# grep/sed 解析同一行 JSON —— 菜单必须能开，只是少了 ✓ 判断以外的一切便利。
# 合盖由 root 服务 lid-watchdog 强制挂起（`--check-inhibitors=no`，不查常亮锁），
# 所以状态行固定提示「合盖仍会挂起」——这句从 2026-12-10 起才是事实。

ENGINE="$HOME/.config/eww/scripts/keepawake"

# JSON 里所有值都是简单字符串，无 jq 时的单行取值足够用。
_plain_get() {  # $1 = key, $2 = 单行 JSON
    printf '%s' "$2" | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"
}

_load_state() {
    local raw
    raw=$("$ENGINE" status --json 2>/dev/null || true)
    case "$raw" in
        "{"*) ;;
        *) raw="" ;;
    esac
    _RAW="$raw"

    if [ -n "$raw" ] && command -v jq >/dev/null 2>&1; then
        _ACTIVE=$(jq -r '.active // "0"' <<<"$raw" 2>/dev/null)
        _PRESET=$(jq -r '.preset // ""' <<<"$raw" 2>/dev/null)
        _DETAIL=$(jq -r '.detail // ""' <<<"$raw" 2>/dev/null)
        _REMAIN=$(jq -r '.remaining // ""' <<<"$raw" 2>/dev/null)
    elif [ -n "$raw" ]; then
        _ACTIVE=$(_plain_get active "$raw")
        _PRESET=$(_plain_get preset "$raw")
        _DETAIL=$(_plain_get detail "$raw")
        _REMAIN=$(_plain_get remaining "$raw")
    fi
}

_emit_rows() {
    _RAW="" _ACTIVE="0" _PRESET="" _DETAIL="" _REMAIN=""
    _load_state

    local msg
    if [ "$_ACTIVE" = "1" ]; then
        [ -n "$_DETAIL" ] || _DETAIL="不锁屏"
        [ -n "$_REMAIN" ] || _REMAIN="∞"
        msg="当前：$_DETAIL · 剩余 $_REMAIN · 合盖仍会挂起"
    elif [ -z "$_RAW" ]; then
        msg="状态未知（引擎未就绪） · 合盖仍会挂起"
    else
        msg="未开启 · 合盖仍会挂起"
    fi

    printf '\0prompt\x1f常亮\n'
    printf '\0message\x1f%s\n' "$msg"
    printf '\0no-custom\x1ftrue\n'

    # 1. 预设：全常亮（✓ 只出现在当前生效的预设上）
    if [ "$_ACTIVE" = "1" ] && [ "$_PRESET" = "full" ]; then
        printf '✓ 常亮（不锁屏 · 不熄屏 · 不睡眠）\0info\x1fpreset:full\0icon\x1fpreferences-system\n'
    else
        printf '  常亮（不锁屏 · 不熄屏 · 不睡眠）\0info\x1fpreset:full\0icon\x1fpreferences-system\n'
    fi
    # 2-5. 限时
    printf '  常亮 30 分钟\0info\x1ffor:30m\0icon\x1falarm-symbolic\n'
    printf '  常亮 1 小时\0info\x1ffor:1h\0icon\x1falarm-symbolic\n'
    printf '  常亮 2 小时\0info\x1ffor:2h\0icon\x1falarm-symbolic\n'
    printf '  常亮 4 小时\0info\x1ffor:4h\0icon\x1falarm-symbolic\n'
    # 6. 演示模式
    if [ "$_ACTIVE" = "1" ] && [ "$_PRESET" = "noscreen" ]; then
        printf '✓ 演示模式（允许熄屏，不锁屏不睡眠）\0info\x1fpreset:noscreen\0icon\x1fvideo-display\n'
    else
        printf '  演示模式（允许熄屏，不锁屏不睡眠）\0info\x1fpreset:noscreen\0icon\x1fvideo-display\n'
    fi
    # 7. 只防锁屏
    if [ "$_ACTIVE" = "1" ] && [ "$_PRESET" = "lockonly" ]; then
        printf '✓ 只防锁屏（允许熄屏与睡眠）\0info\x1fpreset:lockonly\0icon\x1fsystem-lock-screen\n'
    else
        printf '  只防锁屏（允许熄屏与睡眠）\0info\x1fpreset:lockonly\0icon\x1fsystem-lock-screen\n'
    fi
    # 8. +15 分钟：仅在已开启且有时限时有意义
    if [ "$_ACTIVE" = "1" ] && [ -n "$_REMAIN" ] && [ "$_REMAIN" != "∞" ]; then
        printf '  +15 分钟\0info\x1fextend:15m\0icon\x1falarm-symbolic\n'
    fi
    # 9. 关闭常亮：仅在已开启时出现
    if [ "$_ACTIVE" = "1" ]; then
        printf '  关闭常亮\0info\x1foff\0icon\x1fsystem-shutdown\n'
    fi
}

_act() {
    local info="$1" args
    case "$info" in
        preset:*)  args=(on --preset "${info#preset:}") ;;
        for:*)     args=(for "${info#for:}") ;;
        extend:*)  args=(extend "${info#extend:}") ;;
        off)       args=(off) ;;
        *)         return 0 ;;
    esac
    if [ ! -x "$ENGINE" ]; then
        setsid -f notify-send -a keepawake -i alarm-clock -u low "常亮" "引擎未就绪：$ENGINE" >/dev/null 2>&1
        return 0
    fi
    # 绝不阻塞：引擎自己负责通知与状态推送
    setsid -f "$ENGINE" "${args[@]}" >/dev/null 2>&1
}

case "${ROFI_RETV:-0}" in
    0)      _emit_rows ;;
    1|10)   _act "${ROFI_INFO:-}" ;;
esac
