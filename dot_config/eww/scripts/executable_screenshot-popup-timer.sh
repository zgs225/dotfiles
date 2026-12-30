#!/bin/bash
# screenshot-popup-timer.sh -- auto-close guard for screenshot-popup.
#
# Usage: screenshot-popup-timer.sh [seconds]   (default 10)
# The caller is responsible for backgrounding this script and writing its
# pid to /tmp/eww-screenshot-timer.pid (the legacy pattern in
# screenshot.sh / screenrecord.sh). This script also writes its own pid
# there when the file is free, as a fallback.
#
# Every 0.2s the countdown checks whether the pointer hovers inside the
# screenshot-popup window; while it does, the countdown pauses (so the
# user can read the OCR block or reach for a button without the popup
# vanishing). When the countdown expires it closes the popup and clears
# the pid file. Missing xdotool / window degrades to "not hovering".
# Killable with SIGTERM/SIGINT (no trap needed: the pid file is only
# removed when it still contains our own pid).

set -euo pipefail

seconds="${1:-10}"
case "$seconds" in
    ''|*[!0-9]*) seconds=10 ;;
esac

PID_FILE="/tmp/eww-screenshot-timer.pid"
WINDOW_CLASS="eww-screenshot-popup"
INTERVAL="0.2"

# Fallback: claim the pid file if nobody owns it yet.
if [ ! -f "$PID_FILE" ] || ! kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
    echo "$$" > "$PID_FILE" 2>/dev/null || true
fi

cleanup_pid() {
    if [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ]; then
        rm -f "$PID_FILE"
    fi
}

# True when the pointer sits inside the screenshot-popup window.
# Any failure (no xdotool, no window, no DISPLAY) means "not hovering".
pointer_hovering() {
    command -v xdotool >/dev/null 2>&1 || return 1
    local wins win x y
    wins="$(xdotool search --class "$WINDOW_CLASS" 2>/dev/null)" || return 1
    [ -n "$wins" ] || return 1
    # Pointer position (X=.. Y=..).
    local mouse
    mouse="$(xdotool getmouselocation --shell 2>/dev/null)" || return 1
    x="$(printf '%s\n' "$mouse" | sed -n 's/^X=//p')"
    y="$(printf '%s\n' "$mouse" | sed -n 's/^Y=//p')"
    [ -n "$x" ] && [ -n "$y" ] || return 1
    for win in $wins; do
        local geo wx wy ww wh
        geo="$(xdotool getwindowgeometry --shell "$win" 2>/dev/null)" || continue
        wx="$(printf '%s\n' "$geo" | sed -n 's/^X=//p')"
        wy="$(printf '%s\n' "$geo" | sed -n 's/^Y=//p')"
        ww="$(printf '%s\n' "$geo" | sed -n 's/^WIDTH=//p')"
        wh="$(printf '%s\n' "$geo" | sed -n 's/^HEIGHT=//p')"
        [ -n "$wx" ] && [ -n "$wy" ] && [ -n "$ww" ] && [ -n "$wh" ] || continue
        if [ "$x" -ge "$wx" ] && [ "$x" -lt $((wx + ww)) ] \
           && [ "$y" -ge "$wy" ] && [ "$y" -lt $((wy + wh)) ]; then
            return 0
        fi
    done
    return 1
}

# Count in tenths so the 0.2s poll stays exact without floats.
tenths=$((seconds * 10))
while [ "$tenths" -gt 0 ]; do
    if pointer_hovering; then
        sleep "$INTERVAL"
        continue
    fi
    sleep "$INTERVAL"
    tenths=$((tenths - 2))
done

eww close screenshot-popup 2>/dev/null || true
cleanup_pid
