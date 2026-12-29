#!/bin/bash
# dpms-auto.sh — Per-power-source DPMS timeouts (screen-off delay).
#   AC      → DPMS_AC_SEC  (default 0 = never; idle-lock.sh handles locking)
#   battery → DPMS_BAT_SEC (default 300s = 5 min)
#
# Keepawake policy (reads $XDG_RUNTIME_DIR/keepawake/state, written by the
# keepawake engine; this script never writes it):
#   active=1 screen=1 -> xset +dpms; xset dpms 0 0 0 (display stays on)
#   otherwise         -> the per-power-source values above
# `xset s` is never touched here: the keepawake engine owns the X screensaver
# state and restores the saved values itself.
# SIGUSR1 (sent by the engine after a state change) forces an immediate
# re-evaluation, bypassing the debounce.
#
# Debounce design (aligned with brightness-auto): events within DEBOUNCE_SEC
# are ignored but never lost — a periodic re-check re-compares sysfs against
# current_state, so charger flapping can no longer desync DPMS timeouts.
#
# Run as systemd user service: dpms-auto.service
set -u

AC_PATH="${DPMS_AUTO_AC_PATH:-/sys/class/power_supply/AC0/online}"
DPMS_AC_SEC="${DPMS_AC_SEC:-0}"
DPMS_BAT_SEC="${DPMS_BAT_SEC:-300}"
DEBOUNCE_SEC=3
RECHECK_SEC="${DPMS_AUTO_RECHECK_SEC:-30}"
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

current_state=""
KW_MODE="auto"         # last computed policy mode: keepawake|auto
applied_sig=""         # "<mode>:<state>" of the last applied configuration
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
    echo "dpms-auto: X display $DISPLAY not ready after 60s" >&2
    return 1
}

# Compute the keepawake policy into KW_MODE (keepawake|auto).
keepawake_policy() {
    local a s
    a=$(kw_get active)
    s=$(kw_get screen)
    if [ "$a" = "1" ] && [ "$s" = "1" ]; then
        KW_MODE="keepawake"
    else
        KW_MODE="auto"
    fi
    return 0
}

apply_for_state() {  # $1 = ac|bat ; uses KW_MODE as computed by keepawake_policy
    local t
    if [ "$1" = "ac" ]; then t="$DPMS_AC_SEC"; else t="$DPMS_BAT_SEC"; fi
    if [ "$KW_MODE" = "keepawake" ]; then
        xset +dpms 2>/dev/null || true
        xset dpms 0 0 0 2>/dev/null || true
        current_state="$1"
        echo "dpms-auto: state=$1 keepawake=on dpms=0 0 0" >&2
        return 0
    fi
    xset +dpms 2>/dev/null || true
    xset dpms "$t" "$t" "$t" 2>/dev/null || true
    current_state="$1"
    echo "dpms-auto: state=$1 timeout=${t}s" >&2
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
        # Locked: defer. Never touch xset while the lock screen is up, and
        # leave applied_sig stale so the unlock poke re-applies.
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

# Keepawake engine signalled a state change (SIGUSR1): re-apply now and reset
# the flag. Deliberately bypasses the debounce - the engine already decided.
kw_reapply() {
    KW_FORCE=0
    handle_transition
    return 0
}

# ── main ────────────────────────────────────────────────────────────

trap 'KW_FORCE=1' USR1

wait_for_x || exit 1

if on_ac; then current_state="ac"; else current_state="bat"; fi
keepawake_policy
if [ "$(kw_get locked)" = "1" ]; then
    # Started while locked: skip the first apply; applied_sig stays empty
    # so the unlock poke applies the real policy via handle_transition.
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

# Two modes (same as brightness-auto.sh):
#   1. Event-driven (default): udevadm monitor + read -t timeout re-check
#      every $RECHECK_SEC — zero CPU when idle, self-heals after any
#      swallowed/flapped event.
#   2. Polling fallback: when DPMS_AUTO_POLL_SEC is set (testing / no udev).
POLL_SEC="${DPMS_AUTO_POLL_SEC:-}"

# The udev wait is sliced: bash restarts `read -t` when a trapped signal
# interrupts it (the handler runs, the read resumes, only the original
# deadline ends it), so a single long read would delay a SIGUSR1 re-apply by
# up to RECHECK_SEC. Slicing bounds that to SLICE_SEC. `waited` needs integer
# seconds, so a fractional RECHECK_SEC is rounded up to 1.
SLICE_SEC=1
WAIT_SEC="${RECHECK_SEC%%.*}"
[ -n "$WAIT_SEC" ] && [ "$WAIT_SEC" -ge 1 ] 2>/dev/null || WAIT_SEC=1

if [ -n "$POLL_SEC" ]; then
    while sleep "$POLL_SEC"; do
        [ "$KW_FORCE" = "1" ] && kw_reapply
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
            check_state
            continue
        fi
        if (( rc != 0 )) && [ -z "$line" ]; then
            # A trapped signal can make `read` return 1 with nothing read; a
            # real udevadm EOF returns 1 immediately every single time.
            # Retry briefly so a USR1 race never tears the loop down (that
            # would cost a systemd restart credit and churn the DPMS state).
            eof_hits=$((eof_hits + 1))
            (( eof_hits >= 3 )) && break   # EOF/error — let systemd restart us
            sleep 0.2
            continue
        fi
        eof_hits=0
        case "$line" in *"$AC_TAG"*) ;; *) continue ;; esac
        check_state
        (( rc != 0 )) && break   # EOF after processing the final line
    done < <(udevadm monitor --subsystem-match=power_supply --udev 2>/dev/null)
fi

# Loop exited — let systemd restart us
exit 1
