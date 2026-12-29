#!/bin/bash
# idle-lock.sh — Auto-lock on idle via xidlehook, per power source.
#   AC      → lock after LOCK_AC_SEC  (default 900s = 15 min)
#   battery → lock after LOCK_BAT_SEC (default 300s = 5 min)
# 30s after the lock fires, force the display off — matters on AC where
# dpms-auto.sh sets DPMS timeouts to 0 (screen would otherwise stay lit).
#
# Lock command: IDLE_LOCK_CMD overrides the default
# $HOME/.config/i3/scripts/lock.sh. It is a test hook: IDLE_LOCK_CMD=/bin/true
# exercises the whole script without ever locking the session.
#
# Keepawake policy (reads $XDG_RUNTIME_DIR/keepawake/state, written by the
# keepawake engine; this script never writes it):
#   active=1 screen=1 -> stop xidlehook, nothing may blank or lock
#   active=1 screen=0 -> keep the 30s "xset dpms force off" timer but run
#                        "true" instead of LOCK_CMD: blanking allowed, locking
#                        never
#   otherwise         -> the per-power-source timeout behaviour above
# SIGUSR1 (sent by the engine after a state change) forces an immediate
# re-evaluation, bypassing the debounce.
#
# Debounce design (aligned with brightness-auto): events within DEBOUNCE_SEC
# are ignored but never lost — a periodic re-check re-compares sysfs against
# current_state, so charger flapping can no longer desync the lock timeout.
# Also respawns a dead xidlehook (early X-auth race) on every re-check.
#
# Run as systemd user service: idle-lock.service
set -u

AC_PATH="${IDLE_LOCK_AC_PATH:-/sys/class/power_supply/AC0/online}"
LOCK_AC_SEC="${LOCK_AC_SEC:-900}"
LOCK_BAT_SEC="${LOCK_BAT_SEC:-300}"
DEBOUNCE_SEC=3
RECHECK_SEC="${IDLE_LOCK_RECHECK_SEC:-30}"
LOCK_CMD="${IDLE_LOCK_CMD:-$HOME/.config/i3/scripts/lock.sh}"
# udev filter tag, derived from AC_PATH (e.g. /sys/.../AC0/online → AC0)
AC_TAG="$(basename "$(dirname "$AC_PATH")")"

DISPLAY="${DISPLAY:-:0}"
XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}"
export DISPLAY XAUTHORITY

# Keepawake state file (contract section 5). Missing file == engine off.
KW_STATE="${XDG_RUNTIME_DIR:-/run/user/$UID}/keepawake/state"

# kw_get KEY -- print the value of KEY from $KW_STATE (empty when absent).
# bash builtins only, no forks: safe to call from the idle loop.
kw_get() {  # $1 = key; prints value or ""
    local k=$1 v=""
    [ -r "$KW_STATE" ] || return 0
    while IFS='=' read -r key val; do
        [ "$key" = "$k" ] && { v=$val; break; }
    done < "$KW_STATE"
    printf '%s' "$v"
}

XIDLE_PID=""
current_state=""
current_mode=""        # none|blank|normal - keepawake mode in effect
XIDLE_LOCKCMD=""       # lock command handed to the running xidlehook
KW_MODE="normal"       # last computed policy mode
applied_sig=""         # "<mode>:<state>" of the running configuration
KW_FORCE=0             # set by the USR1 trap

on_ac() {
    [ "$(cat "$AC_PATH" 2>/dev/null || echo 0)" = "1" ]
}

wait_for_x() {
    local i
    for i in $(seq 1 60); do
        xset q >/dev/null 2>&1 && return 0
        sleep 1
    done
    echo "idle-lock: X display $DISPLAY not ready after 60s" >&2
    return 1
}

start_xidlehook() {  # $1 = timeout seconds, $2 = lock command
    xidlehook \
        --timer "$1" "$2" "" \
        --timer 30 "xset dpms force off" "" \
        --not-when-fullscreen --not-when-audio --detect-sleep &
    XIDLE_PID=$!
}

stop_xidlehook() {
    if [ -n "$XIDLE_PID" ]; then
        kill "$XIDLE_PID" 2>/dev/null || true
        wait "$XIDLE_PID" 2>/dev/null || true
    fi
    XIDLE_PID=""
}

# Compute the keepawake policy into KW_MODE (none|blank|normal).
keepawake_policy() {
    local a s
    a=$(kw_get active)
    s=$(kw_get screen)
    if [ "$a" != "1" ]; then
        KW_MODE="normal"
    elif [ "$s" = "1" ]; then
        KW_MODE="none"
    else
        KW_MODE="blank"
    fi
    return 0
}

apply_for_state() {  # $1 = ac|bat ; uses KW_MODE as computed by keepawake_policy
    local t cmd
    if [ "$1" = "ac" ]; then t="$LOCK_AC_SEC"; else t="$LOCK_BAT_SEC"; fi
    if [ "$KW_MODE" = "none" ]; then
        stop_xidlehook
        XIDLE_LOCKCMD=""
        current_state="$1"
        current_mode="none"
        echo "idle-lock: state=$1 keepawake=on (xidlehook stopped)" >&2
        return 0
    fi
    if [ "$KW_MODE" = "blank" ]; then cmd="true"; else cmd="$LOCK_CMD"; fi
    stop_xidlehook
    start_xidlehook "$t" "$cmd"
    current_state="$1"
    current_mode="$KW_MODE"
    XIDLE_LOCKCMD="$cmd"
    if [ "$KW_MODE" = "blank" ]; then
        echo "idle-lock: state=$1 keepawake=blank timeout=${t}s (never locks)" >&2
    else
        echo "idle-lock: state=$1 timeout=${t}s" >&2
    fi
}

# Respawn if child died without changing power state (X-auth race, crash).
ensure_xidlehook() {
    if [ "$current_mode" = "none" ] || [ "$current_mode" = "locked" ]; then
        return 0
    fi
    if [ "$(kw_get locked)" = "1" ]; then
        return 0
    fi
    if [ -n "$XIDLE_PID" ] && kill -0 "$XIDLE_PID" 2>/dev/null; then
        return 0
    fi
    local t
    if [ "$current_state" = "ac" ]; then t="$LOCK_AC_SEC"; else t="$LOCK_BAT_SEC"; fi
    echo "idle-lock: respawning xidlehook (state=$current_state timeout=${t}s)" >&2
    start_xidlehook "$t" "$XIDLE_LOCKCMD"
}

# Returns 0 if a real transition (power source and/or keepawake policy) was
# applied, 1 if the configuration is unchanged.
handle_transition() {
    local new_state sig
    if on_ac; then new_state="ac"; else new_state="bat"; fi
    keepawake_policy
    sig="$KW_MODE:$new_state"
    [ "$sig" = "$applied_sig" ] && return 1
    if [ "$(kw_get locked)" = "1" ]; then
        # Locked: defer. Keep the pre-lock xidlehook running as-is, do not
        # touch xidlehook/xset, and leave applied_sig stale so the unlock
        # poke (USR1 from _lock_exit) re-applies. Mark mode=locked only so
        # ensure_xidlehook never respawns a new xidlehook while locked.
        current_mode="locked"
        return 1
    fi
    apply_for_state "$new_state"
    applied_sig="$sig"
    return 0
}

# Debounced state check. Safe on every event and every re-check: re-reads
# sysfs, so a swallowed flap self-heals on the next call.
check_state() {
    local now
    now=$(date +%s)
    (( now - last_transition < DEBOUNCE_SEC )) && return 0
    if handle_transition; then
        last_transition=$now
    fi
    return 0
}

# Keepawake engine signalled a state change (SIGUSR1): re-evaluate now and
# reset the flag. Deliberately bypasses the debounce below - the engine
# already decided, and a swallowed policy change would stay wrong for
# RECHECK_SEC.
kw_reapply() {
    KW_FORCE=0
    handle_transition
    ensure_xidlehook
    return 0
}

# ── main ────────────────────────────────────────────────────────────

trap 'KW_FORCE=1' USR1

wait_for_x || exit 1

if on_ac; then current_state="ac"; else current_state="bat"; fi
keepawake_policy
if [ "$(kw_get locked)" = "1" ]; then
    # Started while locked: no xidlehook at all, applied_sig stays empty so
    # the unlock poke applies the real policy via handle_transition.
    current_mode="locked"
    XIDLE_LOCKCMD=""
    applied_sig=""
else
    apply_for_state "$current_state"
    applied_sig="$KW_MODE:$current_state"
fi

# Start at 0 so the very first real event is never swallowed by debounce.
last_transition=0
# Consecutive immediate `read` failures; a real udevadm EOF repeats every time,
# a signal-induced one does not. See the EOF branch below.
eof_hits=0

# Two modes (same as brightness-auto.sh / dpms-auto.sh):
#   1. Event-driven (default): udevadm monitor + read -t timeout re-check
#      every $RECHECK_SEC — zero CPU when idle, self-heals after any
#      swallowed/flapped event; also respawns a dead xidlehook.
#   2. Polling fallback: when IDLE_LOCK_POLL_SEC is set (testing / no udev).
POLL_SEC="${IDLE_LOCK_POLL_SEC:-}"

# The udev wait is sliced: bash restarts `read -t` when a trapped signal
# interrupts it (the handler runs, the read resumes, only the original
# deadline ends it), so a single long read would delay a SIGUSR1 policy change
# by up to RECHECK_SEC. Slicing bounds that to SLICE_SEC. `waited` needs
# integer seconds, so a fractional RECHECK_SEC is rounded up to 1.
SLICE_SEC=1
WAIT_SEC="${RECHECK_SEC%%.*}"
[ -n "$WAIT_SEC" ] && [ "$WAIT_SEC" -ge 1 ] 2>/dev/null || WAIT_SEC=1

if [ -n "$POLL_SEC" ]; then
    while sleep "$POLL_SEC"; do
        [ "$KW_FORCE" = "1" ] && kw_reapply
        ensure_xidlehook
        check_state
    done
else
    while true; do
        line=""
        rc=0
        waited=0
        while (( waited < WAIT_SEC )); do
            read -r -t "$SLICE_SEC" line
            rc=$?
            [ "$KW_FORCE" = "1" ] && break
            (( rc > 128 )) || break     # a line (rc=0) or EOF/error
            waited=$(( waited + SLICE_SEC ))
        done
        if [ "$KW_FORCE" = "1" ]; then
            # Signal path. A pending USR1 aborts the sliced wait early, so the
            # keepawake change is applied now, debounce bypassed, instead of
            # waiting for the full RECHECK_SEC.
            kw_reapply
            continue
        fi
        if (( rc > 128 )); then
            # Timeout — periodic self-heal re-check
            ensure_xidlehook
            check_state
            continue
        fi
        if (( rc != 0 )) && [ -z "$line" ]; then
            # A trapped signal can make `read` return 1 with nothing read; a
            # real udevadm EOF returns 1 immediately every single time.
            # Retry briefly so a USR1 race never tears the loop down (that
            # would cost a systemd restart credit and churn xidlehook).
            eof_hits=$((eof_hits + 1))
            (( eof_hits >= 3 )) && break   # EOF/error — let systemd restart us
            sleep 0.2
            continue
        fi
        eof_hits=0
        case "$line" in *"$AC_TAG"*) ;; *) continue ;; esac
        ensure_xidlehook
        check_state
        (( rc != 0 )) && break   # EOF after processing the final line
    done < <(udevadm monitor --subsystem-match=power_supply --udev 2>/dev/null)
fi

# Loop exited — let systemd restart us
stop_xidlehook
exit 1
