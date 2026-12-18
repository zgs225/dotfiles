#!/bin/bash
# motion-watch.sh - event-driven watcher for the desktop motion mode.
#
# State file: ${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/mode
# Content: "on" or "off" (written atomically by motion-mode). A missing file
# or invalid content defaults to "on".
#
# Prints the current value once, then prints again only when the effective
# value changes. Stays in the foreground for eww (deflisten).

state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
state_dir="$state_home/desktop-motion"
state_file="$state_dir/mode"
last_mode=""

ensure_dir() {
    [ -d "$state_dir" ] || mkdir -p "$state_dir" 2>/dev/null || true
}

read_mode() {
    local v=""
    if [ -r "$state_file" ]; then
        IFS= read -r v < "$state_file" 2>/dev/null || true
        v="${v%$'\r'}"
    fi
    case "$v" in
        off) printf 'off\n' ;;
        *)   printf 'on\n' ;;
    esac
}

emit_mode() {
    local mode
    mode="$(read_mode)"
    if [ "$mode" != "$last_mode" ]; then
        last_mode="$mode"
        printf '%s\n' "$mode"
    fi
}

fallback_sleep_pid=""

stop_child() { # $1 = pid; never block indefinitely, always reap
    local pid=$1 i=0
    [ -n "$pid" ] || return 0
    kill -TERM "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 10 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
}

cleanup() {
    trap - EXIT
    trap '' INT TERM HUP PIPE
    local pid rfd wfd
    pid="${INOTIFY_WATCH_PID:-}"
    stop_child "$pid"
    INOTIFY_WATCH_PID=""
    if [ -n "$pid" ]; then
        rfd="${INOTIFY_WATCH[0]:-}"
        wfd="${INOTIFY_WATCH[1]:-}"
        [ -n "$rfd" ] && eval "exec ${rfd}<&-" 2>/dev/null
        [ -n "$wfd" ] && eval "exec ${wfd}>&-" 2>/dev/null
        unset INOTIFY_WATCH
    fi
    if [ -n "$fallback_sleep_pid" ]; then
        stop_child "$fallback_sleep_pid"
        fallback_sleep_pid=""
    fi
    return 0
}

on_signal() {
    cleanup
    exit "$1"
}

trap cleanup EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 141' PIPE

if ! command -v inotifywait >/dev/null 2>&1; then
    # No inotifywait available: emit the initial value and stay alive
    # without burning CPU. Track the sleep so cleanup can stop it.
    ensure_dir
    emit_mode
    while :; do
        sleep 3600 &
        fallback_sleep_pid=$!
        wait "$fallback_sleep_pid" 2>/dev/null || true
        fallback_sleep_pid=""
    done
fi

while :; do
    ensure_dir
    emit_mode
    if [ ! -d "$state_dir" ]; then
        sleep 0.2
        continue
    fi
    # Watch the directory so an atomic rename into place (write temp + mv)
    # arrives as MOVED_TO for "mode". Re-entering the loop rebuilds the
    # watch if the directory was removed or inotifywait failed.
    coproc INOTIFY_WATCH {
        exec inotifywait -m -q \
            -e close_write,moved_to,create,delete,attrib,delete_self,move_self \
            --format '%f' -- "$state_dir" 2>/dev/null
    }
    while IFS= read -r name <&"${INOTIFY_WATCH[0]}"; do
        case "$name" in
            mode) emit_mode ;;
            '') break ;;
        esac
    done
    stop_child "${INOTIFY_WATCH_PID:-}"
    INOTIFY_WATCH_PID=""
    rfd="${INOTIFY_WATCH[0]:-}"
    wfd="${INOTIFY_WATCH[1]:-}"
    [ -n "$rfd" ] && eval "exec ${rfd}<&-" 2>/dev/null
    [ -n "$wfd" ] && eval "exec ${wfd}>&-" 2>/dev/null
    unset INOTIFY_WATCH
    sleep 0.2
done
