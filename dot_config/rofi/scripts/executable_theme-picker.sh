#!/usr/bin/env bash
# rofi 主题 modi（script mode）— 列表来自 `theme list`。
#
# 行协议：每行 "文本\0info\x1f<payload>\n"（无图标，info 直接跟文本；
# rofi 2.1.2 里 info 必须排在 icon 之前，见 keepawake modi 踩坑）。
# ROFI_RETV：0 = 生成行；1|10 = 选中（payload 在 ROFI_INFO）。
# payload: "<palette>/<variant>"（仅 [A-Za-z0-9_-] 字符，拆开传给 theme switch）。
# 状态缺失/引擎不可用时退化为单行提示，绝不挂起。

THEME_BIN="${THEME_BIN:-$HOME/.local/bin/theme}"
STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/theme/active.json"

_current() { # echoes "palette variant", defaults song dark, never fails
    local pal="song" var="dark" raw p v
    if [ -f "$STATE_FILE" ]; then
        raw=$(cat "$STATE_FILE" 2>/dev/null || true)
        p=$(printf '%s' "$raw" | sed -n 's/.*"palette"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        v=$(printf '%s' "$raw" | sed -n 's/.*"variant"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        case "$p" in [A-Za-z0-9_-]*) pal="$p" ;; esac
        case "$v" in [A-Za-z0-9_-]*) var="$v" ;; esac
    fi
    printf '%s %s' "$pal" "$var"
}

_emit_rows() {
    local cur_p cur_v
    read -r cur_p cur_v <<EOF
$(_current)
EOF

    printf '\0prompt\x1f主题\n'
    printf '\0message\x1f当前：%s/%s\n' "$cur_p" "$cur_v"
    printf '\0no-custom\x1ftrue\n'

    if [ ! -x "$THEME_BIN" ]; then
        printf '引擎未就绪（%s）\0info\x1fnone\n' "$THEME_BIN"
        return 0
    fi

    local rows line p v lbl mark payload
    rows=$("$THEME_BIN" list 2>/dev/null || true)
    if [ -z "$rows" ]; then
        printf '主题列表不可用（theme list 失败）\0info\x1fnone\n'
        return 0
    fi

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        # theme list 格式："* song/dark  标签" 或 "  song/light  标签"
        mark=$(printf '%s' "$line" | cut -c1)
        rest=$(printf '%s' "$line" | sed 's/^.[[:space:]]*//')
        payload=$(printf '%s' "$rest" | awk '{print $1}')
        lbl=$(printf '%s' "$rest" | cut -d' ' -f2- -s | sed 's/^[[:space:]]*//')
        p="${payload%%/*}"
        v="${payload#*/}"
        case "$payload" in
            */*) ;;
            *) continue ;;
        esac
        case "$payload" in
            *[!A-Za-z0-9/_-]*) continue ;;
        esac
        if [ "$mark" = "*" ]; then
            printf '✓ %s%s\0info\x1f%s\n' "$payload" "${lbl:+  ·  }$lbl" "$payload"
        elif [ "$p" = "$cur_p" ] && [ "$v" = "$cur_v" ]; then
            printf '● %s%s\0info\x1f%s\n' "$payload" "${lbl:+  ·  }$lbl" "$payload"
        else
            printf '  %s%s\0info\x1f%s\n' "$payload" "${lbl:+  ·  }$lbl" "$payload"
        fi
    done <<EOF
$rows
EOF
}

_act() {
    local info="$1" pal var
    case "$info" in
        none|"") return 0 ;;
        */*) pal="${info%%/*}"; var="${info#*/}" ;;
        *) return 0 ;;
    esac
    case "$pal/$var" in
        *[!A-Za-z0-9/_-]*) return 0 ;;
    esac
    [ -x "$THEME_BIN" ] || return 0
    # detached：switch 里的 chezmoi apply + 重载矩阵可能要几秒，绝不阻塞 rofi
    setsid -f "$THEME_BIN" switch "$pal" "$var" >/dev/null 2>&1
}

case "${ROFI_RETV:-0}" in
    0)      _emit_rows ;;
    1|10)   _act "${ROFI_INFO:-}" ;;
esac
