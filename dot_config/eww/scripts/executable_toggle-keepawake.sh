#!/bin/bash
# Bar widget click: left = toggle 常亮, right = rofi menu.
#
# eww SIGKILLs onclick children after 200ms; `keepawake toggle` writes state,
# respawns the systemd-inhibit holder and fires a notification, which exceeds
# that window, so detach immediately (same pattern as toggle-dnd.sh /
# toggle-wifi.sh). The menu branch is the exception: rofi must stay in the
# foreground, it owns the keyboard grab and has to be closable with Escape.
set -u

if [ $# -eq 0 ]; then
    set -- toggle
fi

case "$1" in
    menu)
        exec rofi -modi "常亮:$HOME/.config/rofi/scripts/keepawake.sh" \
            -show 常亮 -theme "$HOME/.config/rofi/keepawake.rasi"
        ;;
    *)
        if [ -z "${EWW_TOGGLE_KEEPAWAKE_DETACHED:-}" ]; then
            EWW_TOGGLE_KEEPAWAKE_DETACHED=1 setsid nohup "$0" "$@" >/dev/null 2>&1 &
            exit 0
        fi
        # Any other argument (`toggle`, or nothing) goes straight to the engine.
        exec "$HOME/.config/eww/scripts/keepawake" "$@"
        ;;
esac
