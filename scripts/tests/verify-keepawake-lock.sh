#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# verify-keepawake-lock.sh — offline verification of the keepawake lock hooks.
#
# Covers:
#   * keepawake.py `_lock_enter`/`_lock_exit`: while locked=1 the display
#     apply/restore paths are no-ops (no `xset dpms force on`, no `s reset`,
#     display.json kept); unlocking replays apply (or the saved snapshot);
#     invalid/other-holder pids are refused; stale locked is reconciled by
#     `status` without forcing the display on; `status --json` stays clean.
#   * idle-lock.sh / dpms-auto.sh: while locked=1 their transitions defer
#     (no xset writes, no xidlehook) and a post-unlock USR1 applies normally.
#   * lock.sh template renders with the lock hooks in the EXIT trap order
#     stop_esc_blank -> exit_locked -> dunst.
#
# Everything runs against fake xset/systemctl/... in a mktemp dir under /tmp
# (fake DISPLAY :99 only ever reaches the fakes; the real :0 and real
# services are never touched) and clean-up happens in an EXIT trap.
#
# Exit: 0 = every assertion held, 1 = at least one failed.
# ---------------------------------------------------------------------------
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KA_PY="$REPO/dot_config/eww/scripts/keepawake.py"
DPMS_SVC="$REPO/dot_config/eww/scripts/executable_dpms-auto.sh"
IDLE_SVC="$REPO/dot_config/eww/scripts/executable_idle-lock.sh"
LOCK_TMPL="$REPO/dot_config/i3/scripts/executable_lock.sh.tmpl"

ORIG_PATH="$PATH"
ORIG_HOME="${HOME:-}"
if [ -x /usr/bin/python3 ]; then PYTHON_BIN=/usr/bin/python3; else PYTHON_BIN="${PYTHON:-python3}"; fi

TMP="$(mktemp -d /tmp/keepawake-lock-verify.XXXXXX)" || exit 1

pass=0
fail=0
ok()   { printf 'PASS  %s\n' "$*"; pass=$((pass + 1)); }
no()   { printf 'FAIL  %s\n' "$*"; fail=$((fail + 1)); }
note() { printf 'NOTE  %s\n' "$*"; }

check_eq() { # check_eq <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1 == $2"; else no "$1 expected [$2] got [$3]"; fi
}
check_rc() { # check_rc <label> <expected_rc> <actual_rc>
  check_eq "$1 (rc)" "$2" "$3"
}
check_contains() { # check_contains <label> <file> <needle-fixed-string>
  if grep -Fq -- "$3" "$2" 2>/dev/null; then ok "$1 contains [$3]"; else no "$1 missing [$3] in $2"; fi
}
check_not_contains() { # check_not_contains <label> <file> <needle-fixed-string>
  if grep -Fq -- "$3" "$2" 2>/dev/null; then no "$1 unexpectedly contains [$3] in $2"; else ok "$1 lacks [$3]"; fi
}

TRACKED_PIDS=()
track_pid() { TRACKED_PIDS+=("$1"); }

pid_alive() { kill -0 "$1" 2>/dev/null; }

cleanup() {
  trap - EXIT INT TERM
  local pid state_file holder
  # service leaders were setsid'd: signal their whole groups first
  for pid in "${TRACKED_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  for pid in "${TRACKED_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -TERM "$pid" 2>/dev/null || true
  done
  # keepawake holders recorded in any per-case state file
  while IFS= read -r state_file; do
    [ -n "$state_file" ] || continue
    holder="$(sed -n 's/^holder_pid=//p' "$state_file" 2>/dev/null | head -1)"
    case "$holder" in ''|*[!0-9]*) continue ;; esac
    if [ "$holder" -gt 0 ] 2>/dev/null && pid_alive "$holder"; then
      kill -TERM "$holder" 2>/dev/null || true
    fi
  done <<EOF_STATEFILES
$(find "$TMP" -name state -type f 2>/dev/null)
EOF_STATEFILES
  for pid in "${TRACKED_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- fake commands ----------------------------------------------------------
mkdir -p "$TMP/bin"
cat >"$TMP/bin/xset" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_XSET_LOG:-/dev/null}"
if [ "${1:-}" = "q" ]; then
  cat <<'XEOF'
Screen Saver:
  prefer blanking:  yes    allow exposures:  yes
  timeout:  123    cycle:  124
DPMS (Energy Star):
  Standby: 111   Suspend: 222   Off: 333
  DPMS is Enabled
  Monitor is On
XEOF
fi
exit 0
EOF
cat >"$TMP/bin/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}"
exit 0
EOF
cat >"$TMP/bin/notify-send" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_NOTIFY_LOG:-/dev/null}"
exit 0
EOF
cat >"$TMP/bin/eww" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_EWW_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$TMP/bin/xset" "$TMP/bin/systemctl" "$TMP/bin/notify-send" "$TMP/bin/eww"

export KEEPAWAKE_XSET="$TMP/bin/xset"
export KEEPAWAKE_SYSTEMCTL="$TMP/bin/systemctl"
export KEEPAWAKE_NOTIFY="$TMP/bin/notify-send"
export KEEPAWAKE_EWW="$TMP/bin/eww"
export KEEPAWAKE_NO_INHIBIT=1 KEEPAWAKE_NO_NOTIFY=1 KEEPAWAKE_NO_EWW=1 KEEPAWAKE_WARN_SEC=0

CASE_DIR=""
STATE_FILE=""
DISPLAY_JSON=""

setup_case() { # setup_case <name>
  CASE_DIR="$TMP/$1"
  mkdir -p "$CASE_DIR/kw" "$CASE_DIR/run"
  export KEEPAWAKE_DIR="$CASE_DIR/kw"
  export XDG_RUNTIME_DIR="$CASE_DIR/run"
  export FAKE_XSET_LOG="$CASE_DIR/xset.log"
  export FAKE_SYSTEMCTL_LOG="$CASE_DIR/systemctl.log"
  export FAKE_NOTIFY_LOG="$CASE_DIR/notify.log"
  export FAKE_EWW_LOG="$CASE_DIR/eww.log"
  : >"$FAKE_XSET_LOG"; : >"$FAKE_SYSTEMCTL_LOG"; : >"$FAKE_NOTIFY_LOG"; : >"$FAKE_EWW_LOG"
  STATE_FILE="$CASE_DIR/kw/state"
  DISPLAY_JSON="$CASE_DIR/kw/display.json"
}

kw_get() { # kw_get <key>
  sed -n "s/^$1=//p" "$STATE_FILE" 2>/dev/null | head -1
}

kw() { # kw <args...> ; rc propagated, stdout/stderr captured per case
  "$PYTHON_BIN" "$KA_PY" "$@" >"$CASE_DIR/out.txt" 2>"$CASE_DIR/err.txt"
}

kill_holder() {
  local holder i
  holder="$(kw_get holder_pid)"
  case "$holder" in ''|*[!0-9]*) return 0 ;; esac
  [ "$holder" -gt 0 ] 2>/dev/null || return 0
  pid_alive "$holder" || return 0
  kill -TERM "$holder" 2>/dev/null || true
  for i in $(seq 1 20); do
    pid_alive "$holder" || return 0
    sleep 0.1
  done
}

xset_lines() { wc -l <"$FAKE_XSET_LOG" | tr -d ' '; }
force_on_count() { grep -cFx 'dpms force on' "$FAKE_XSET_LOG" 2>/dev/null || true; }
since_text() { # since_text <mark> -> xset lines after line <mark>
  tail -n "+$(( $1 + 1 ))" "$FAKE_XSET_LOG" 2>/dev/null
}
check_since() { # check_since <label> <mark> <needle> : needle in new lines
  local txt
  txt="$(since_text "$2")"
  if printf '%s\n' "$txt" | grep -Fxq -- "$3"; then ok "$1 contains [$3]"; else no "$1 missing [$3] in new xset lines: [$txt]"; fi
}
check_since_no_force_on() { # check_since_no_force_on <label> <mark>
  local txt
  txt="$(since_text "$2")"
  if printf '%s\n' "$txt" | grep -Fxq -- 'dpms force on'; then
    no "$1: new xset lines contain [dpms force on]: [$txt]"
  elif printf '%s\n' "$txt" | grep -Fxq -- 's reset'; then
    no "$1: new xset lines contain [s reset]: [$txt]"
  else
    ok "$1: no [dpms force on] / [s reset] in new xset lines"
  fi
}

for f in "$KA_PY" "$DPMS_SVC" "$IDLE_SVC" "$LOCK_TMPL"; do
  [ -f "$f" ] || no "source file exists: $f"
done

# ===========================================================================
# Scenario A (1,2,3,4a,7): on -> lock_enter -> locked ops -> lock_exit replay
# ===========================================================================
printf '\n== A: keepawake lock lifecycle (on / locked ops / unlock replay / json) ==\n'
setup_case case-a

kw on --preset full; rc=$?
check_rc "A1 on --preset full" 0 "$rc"
check_eq "A1 locked" 0 "$(kw_get locked)"
check_eq "A1 lock_pid" 0 "$(kw_get lock_pid)"
check_eq "A1 active" 1 "$(kw_get active)"
check_eq "A1 screen" 1 "$(kw_get screen)"
check_contains "A1 xset log" "$FAKE_XSET_LOG" "s off"
check_contains "A1 xset log" "$FAKE_XSET_LOG" "dpms 0 0 0"
check_contains "A1 xset log" "$FAKE_XSET_LOG" "dpms force on"
if [ -f "$DISPLAY_JSON" ]; then ok "A1 display.json exists"; else no "A1 display.json exists"; fi

# (7) status --json must not leak lock fields
json_out="$("$PYTHON_BIN" "$KA_PY" status --json 2>/dev/null)"
if printf '%s' "$json_out" | "$PYTHON_BIN" -c '
import json, sys
d = json.load(sys.stdin)
bad = [k for k in ("locked", "lock_pid") if k in d]
sys.exit(1 if bad else 0)
'; then ok "A7 status --json has no locked/lock_pid"; else no "A7 status --json has no locked/lock_pid (got: $json_out)"; fi

# (2) lock_enter
gen_before="$(kw_get gen)"; active_before="$(kw_get active)"; since_before="$(kw_get since)"
mark="$(xset_lines)"
kw _lock_enter --pid $$; rc=$?
check_rc "A2 _lock_enter --pid \$\$" 0 "$rc"
check_eq "A2 locked" 1 "$(kw_get locked)"
check_eq "A2 lock_pid" "$$" "$(kw_get lock_pid)"
check_eq "A2 gen unchanged" "$gen_before" "$(kw_get gen)"
check_eq "A2 active unchanged" "$active_before" "$(kw_get active)"
check_eq "A2 since unchanged" "$since_before" "$(kw_get since)"
check_eq "A2 xset.log unchanged (line count)" "$mark" "$(xset_lines)"
if [ -f "$DISPLAY_JSON" ]; then ok "A2 display.json still exists"; else no "A2 display.json still exists"; fi

# (3) while locked: for / set / on / off must never force-on or delete snapshot
mark="$(xset_lines)"
kw for 1h; rc=$?
check_rc "A3 locked [for 1h]" 0 "$rc"
check_since_no_force_on "A3 locked [for 1h]" "$mark"
check_eq "A3 locked stays 1 after for" 1 "$(kw_get locked)"
if [ -f "$DISPLAY_JSON" ]; then ok "A3 display.json kept after for"; else no "A3 display.json kept after for"; fi

mark="$(xset_lines)"
kw set screen=0; rc=$?
check_rc "A3 locked [set screen=0]" 0 "$rc"
check_since_no_force_on "A3 locked [set screen=0]" "$mark"
if [ -f "$DISPLAY_JSON" ]; then ok "A3 display.json kept after set screen=0"; else no "A3 display.json kept after set screen=0"; fi

mark="$(xset_lines)"
kw set screen=1; rc=$?
check_rc "A3 locked [set screen=1]" 0 "$rc"
check_since_no_force_on "A3 locked [set screen=1]" "$mark"
if [ -f "$DISPLAY_JSON" ]; then ok "A3 display.json kept after set screen=1"; else no "A3 display.json kept after set screen=1"; fi

mark="$(xset_lines)"
kw on --preset full; rc=$?
check_rc "A3 locked [on --preset full]" 0 "$rc"
check_since_no_force_on "A3 locked [on --preset full]" "$mark"
if [ -f "$DISPLAY_JSON" ]; then ok "A3 display.json kept after on"; else no "A3 display.json kept after on"; fi

mark="$(xset_lines)"
kw off; rc=$?
check_rc "A3 locked [off]" 0 "$rc"
check_since_no_force_on "A3 locked [off]" "$mark"
check_eq "A3 active after locked off" 0 "$(kw_get active)"
check_eq "A3 locked preserved after off" 1 "$(kw_get locked)"
if [ -f "$DISPLAY_JSON" ]; then ok "A3 display.json kept after off"; else no "A3 display.json kept after off"; fi

# back to active=1 screen=1 (still locked) for the unlock-replay check (4a)
mark="$(xset_lines)"
kw on --preset full; rc=$?
check_rc "A3 locked [re-on]" 0 "$rc"
check_since_no_force_on "A3 locked [re-on]" "$mark"
check_eq "A3 active after re-on" 1 "$(kw_get active)"
check_eq "A3 screen after re-on" 1 "$(kw_get screen)"

# (4a) unlock replay
mark="$(xset_lines)"
kw _lock_exit --pid $$; rc=$?
check_rc "A4 _lock_exit --pid \$\$ (active=1 screen=1)" 0 "$rc"
check_eq "A4 locked" 0 "$(kw_get locked)"
check_eq "A4 lock_pid" 0 "$(kw_get lock_pid)"
check_since "A4 unlock replay apply" "$mark" "dpms force on"
check_since "A4 unlock replay apply" "$mark" "s off"
check_since "A4 unlock replay apply" "$mark" "dpms 0 0 0"
kill_holder

# ===========================================================================
# Scenario B (4b): locked off -> _lock_exit restores snapshot and deletes it
# ===========================================================================
printf '\n== B: unlock after locked off restores display.json snapshot ==\n'
setup_case case-b
kw on --preset full; rc=$?
check_rc "B on --preset full" 0 "$rc"
check_contains "B display.json snapshot" "$DISPLAY_JSON" '"s_timeout": 123'
kw _lock_enter --pid $$; rc=$?
check_rc "B _lock_enter" 0 "$rc"
kw off; rc=$?
check_rc "B locked off" 0 "$rc"
check_eq "B active" 0 "$(kw_get active)"
if [ -f "$DISPLAY_JSON" ]; then ok "B display.json kept while locked+off"; else no "B display.json kept while locked+off"; fi
mark="$(xset_lines)"
kw _lock_exit --pid $$; rc=$?
check_rc "B _lock_exit (inactive)" 0 "$rc"
check_eq "B locked" 0 "$(kw_get locked)"
check_eq "B lock_pid" 0 "$(kw_get lock_pid)"
check_since "B restore replays snapshot" "$mark" "s 123 124"
check_since "B restore replays snapshot" "$mark" "s blank"
check_since "B restore replays snapshot" "$mark" "+dpms"
check_since "B restore replays snapshot" "$mark" "dpms 111 222 333"
if [ -f "$DISPLAY_JSON" ]; then no "B display.json deleted after restore"; else ok "B display.json deleted after restore"; fi
kill_holder

# ===========================================================================
# Scenario C (5): invalid pids and foreign-holder refusal
# ===========================================================================
printf '\n== C: invalid pid / foreign lock holder ==\n'
setup_case case-c
kw on --preset full; rc=$?
check_rc "C on --preset full" 0 "$rc"
cp "$STATE_FILE" "$CASE_DIR/state.before"

kw _lock_enter --pid abc; rc=$?
check_rc "C _lock_enter --pid abc" 2 "$rc"
cmp -s "$STATE_FILE" "$CASE_DIR/state.before" && ok "C state unchanged after --pid abc" || no "C state unchanged after --pid abc"

kw _lock_enter --pid 0; rc=$?
check_rc "C _lock_enter --pid 0" 2 "$rc"
cmp -s "$STATE_FILE" "$CASE_DIR/state.before" && ok "C state unchanged after --pid 0" || no "C state unchanged after --pid 0"

kw _lock_enter --pid -1; rc=$?
check_rc "C _lock_enter --pid -1" 2 "$rc"
cmp -s "$STATE_FILE" "$CASE_DIR/state.before" && ok "C state unchanged after --pid -1" || no "C state unchanged after --pid -1"

kw _lock_enter; rc=$?
check_rc "C _lock_enter (missing --pid)" 2 "$rc"
cmp -s "$STATE_FILE" "$CASE_DIR/state.before" && ok "C state unchanged after missing --pid" || no "C state unchanged after missing --pid"

kw _lock_enter --pid; rc=$?
check_rc "C _lock_enter --pid (no value)" 2 "$rc"
cmp -s "$STATE_FILE" "$CASE_DIR/state.before" && ok "C state unchanged after --pid without value" || no "C state unchanged after --pid without value"

kw _lock_exit --pid abc; rc=$?
check_rc "C _lock_exit --pid abc" 2 "$rc"
cmp -s "$STATE_FILE" "$CASE_DIR/state.before" && ok "C state unchanged after _lock_exit --pid abc" || no "C state unchanged after _lock_exit --pid abc"

sleep 30 &
sleep_pid=$!; track_pid "$sleep_pid"
kw _lock_enter --pid "$sleep_pid"; rc=$?
check_rc "C _lock_enter --pid <sleep>" 0 "$rc"
check_eq "C locked" 1 "$(kw_get locked)"
check_eq "C lock_pid" "$sleep_pid" "$(kw_get lock_pid)"

kw _lock_enter --pid "$sleep_pid"; rc=$?
check_rc "C same-pid _lock_enter again" 0 "$rc"

kw _lock_enter --pid $$; rc=$?
check_rc "C foreign _lock_enter refused" 1 "$rc"
check_eq "C locked still 1 (foreign enter)" 1 "$(kw_get locked)"
check_eq "C lock_pid still sleep (foreign enter)" "$sleep_pid" "$(kw_get lock_pid)"

kw _lock_exit --pid $$; rc=$?
check_rc "C foreign _lock_exit refused" 1 "$rc"
check_eq "C locked still 1 (foreign exit)" 1 "$(kw_get locked)"
check_eq "C lock_pid still sleep (foreign exit)" "$sleep_pid" "$(kw_get lock_pid)"

kw _lock_exit --pid "$sleep_pid"; rc=$?
check_rc "C owner _lock_exit" 0 "$rc"
check_eq "C locked after owner exit" 0 "$(kw_get locked)"
kill "$sleep_pid" 2>/dev/null || true
wait "$sleep_pid" 2>/dev/null || true
kill_holder

# ===========================================================================
# Scenario D (6): stale locked reconciled by status, without force-on
# ===========================================================================
printf '\n== D: stale locked cleared by status reconcile ==\n'
setup_case case-d
kw on --preset full; rc=$?
check_rc "D on --preset full" 0 "$rc"
sleep 30 &
sleep_pid=$!; track_pid "$sleep_pid"
kw _lock_enter --pid "$sleep_pid"; rc=$?
check_rc "D _lock_enter --pid <sleep>" 0 "$rc"
check_eq "D locked" 1 "$(kw_get locked)"
force_before="$(force_on_count)"
kill "$sleep_pid" 2>/dev/null || true
wait "$sleep_pid" 2>/dev/null || true
kw status; rc=$?
check_rc "D status (reconcile)" 0 "$rc"
check_eq "D locked cleared" 0 "$(kw_get locked)"
check_eq "D lock_pid cleared" 0 "$(kw_get lock_pid)"
force_after="$(force_on_count)"
check_eq "D no extra [dpms force on] from reconcile" "$force_before" "$force_after"
kill_holder

# ===========================================================================
# Scenario H (8): power services defer while locked, apply after unlock USR1
# ===========================================================================
printf '\n== H: idle-lock / dpms-auto defer while locked ==\n'
SVC_BIN="$TMP/svc-bin"
SVC_RUN="$TMP/svc-run"
SVC_HOME="$TMP/svc-home"
SVC_AC="$TMP/svc-ac/AC0/online"
mkdir -p "$SVC_BIN" "$SVC_RUN/keepawake" "$SVC_HOME" "$TMP/svc-ac/AC0"
printf '1\n' >"$SVC_AC"

cat >"$SVC_BIN/xset" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${SVC_XSET_LOG:-/dev/null}"
if [ "${1:-}" = "q" ]; then
  printf 'DPMS is Enabled\nStandby: 600 Suspend: 600 Off: 600\n'
fi
exit 0
EOF
cat >"$SVC_BIN/xidlehook" <<'EOF'
#!/bin/sh
printf 'xidlehook pid=%s args=%s\n' "$$" "$*" >> "${SVC_XIDLE_LOG:-/dev/null}"
printf '%s\n' "$$" > "${SVC_XIDLE_PIDFILE:-/dev/null}"
exec sleep 60
EOF
cat >"$SVC_BIN/udevadm" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${SVC_UDEVADM_LOG:-/dev/null}"
exec sleep 60
EOF
chmod +x "$SVC_BIN/xset" "$SVC_BIN/xidlehook" "$SVC_BIN/udevadm"

write_svc_state() { # write_svc_state <active> <screen> <locked>
  cat >"$SVC_RUN/keepawake/state" <<EOF
active=$1
gen=1
preset=full
deadline=0
screen=$2
sleep=1
lid=1
holder_pid=0
since=0
reason=test
locked=$3
lock_pid=$$
EOF
}

wait_for_text() { # wait_for_text <needle> <file> <tenths>
  local i
  for i in $(seq 1 "$3"); do
    grep -Fq -- "$1" "$2" 2>/dev/null && return 0
    sleep 0.2
  done
  grep -Fq -- "$1" "$2" 2>/dev/null
}

stop_service() { # stop_service <pid>
  kill -TERM -- "-$1" 2>/dev/null || true
  kill -TERM "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

export DISPLAY=":99"
export XAUTHORITY="$TMP/noauth"
export HOME="$SVC_HOME"
export XDG_RUNTIME_DIR="$SVC_RUN"
export DPMS_AUTO_AC_PATH="$SVC_AC" IDLE_LOCK_AC_PATH="$SVC_AC"
export DPMS_AUTO_POLL_SEC=1 IDLE_LOCK_POLL_SEC=1
export IDLE_LOCK_CMD=/bin/true LOCK_AC_SEC=900 LOCK_BAT_SEC=300 DPMS_AC_SEC=0 DPMS_BAT_SEC=300
export SVC_UDEVADM_LOG="$TMP/svc-udevadm.log"
PATH="$SVC_BIN:$ORIG_PATH"

# --- dpms-auto: active=1 screen=1 locked=1 -> no dpms writes; unlock+USR1 -> dpms 0 0 0
export SVC_XSET_LOG="$TMP/svc-dpms-xset.log"
: >"$SVC_XSET_LOG"
write_svc_state 1 1 1
setsid env PATH="$SVC_BIN:$ORIG_PATH" DISPLAY=":99" XAUTHORITY="$TMP/noauth" HOME="$SVC_HOME" \
  XDG_RUNTIME_DIR="$SVC_RUN" DPMS_AUTO_AC_PATH="$SVC_AC" IDLE_LOCK_AC_PATH="$SVC_AC" \
  DPMS_AUTO_POLL_SEC=1 IDLE_LOCK_POLL_SEC=1 IDLE_LOCK_CMD=/bin/true \
  SVC_XSET_LOG="$SVC_XSET_LOG" SVC_XIDLE_LOG="$TMP/svc-dpms-xidle.log" \
  SVC_XIDLE_PIDFILE="$TMP/svc-dpms-xidle.pid" SVC_UDEVADM_LOG="$SVC_UDEVADM_LOG" \
  bash "$DPMS_SVC" >"$TMP/svc-dpms.log" 2>&1 &
dpms_pid=$!; track_pid "$dpms_pid"
sleep 3
if grep -Eq '^(dpms |\+dpms|-dpms)' "$SVC_XSET_LOG" 2>/dev/null; then
  no "H dpms-auto locked startup: no dpms writes (log: $(cat "$SVC_XSET_LOG"))"
else
  ok "H dpms-auto locked startup: no dpms writes (xset q allowed)"
fi
kill -USR1 "$dpms_pid" 2>/dev/null || true
sleep 2
if grep -Eq '^(dpms |\+dpms|-dpms)' "$SVC_XSET_LOG" 2>/dev/null; then
  no "H dpms-auto locked+USR1: still no dpms writes (log: $(cat "$SVC_XSET_LOG"))"
else
  ok "H dpms-auto locked+USR1: still no dpms writes"
fi
sed -i 's/^locked=1/locked=0/; s/^lock_pid=.*/lock_pid=0/' "$SVC_RUN/keepawake/state"
kill -USR1 "$dpms_pid" 2>/dev/null || true
if wait_for_text 'dpms 0 0 0' "$SVC_XSET_LOG" 25; then
  ok "H dpms-auto unlock+USR1: applies [dpms 0 0 0]"
else
  no "H dpms-auto unlock+USR1: applies [dpms 0 0 0] (xset log: $(cat "$SVC_XSET_LOG" 2>/dev/null); svc log: $(cat "$TMP/svc-dpms.log" 2>/dev/null))"
fi
stop_service "$dpms_pid"

# --- idle-lock: active=0 locked=1 -> no xidlehook; unlock+USR1 -> xidlehook --timer 900
export SVC_XSET_LOG="$TMP/svc-idle-xset.log"
export SVC_XIDLE_LOG="$TMP/svc-idle-xidle.log"
export SVC_XIDLE_PIDFILE="$TMP/svc-idle-xidle.pid"
: >"$SVC_XSET_LOG"; : >"$SVC_XIDLE_LOG"
write_svc_state 0 0 1
setsid env PATH="$SVC_BIN:$ORIG_PATH" DISPLAY=":99" XAUTHORITY="$TMP/noauth" HOME="$SVC_HOME" \
  XDG_RUNTIME_DIR="$SVC_RUN" DPMS_AUTO_AC_PATH="$SVC_AC" IDLE_LOCK_AC_PATH="$SVC_AC" \
  DPMS_AUTO_POLL_SEC=1 IDLE_LOCK_POLL_SEC=1 IDLE_LOCK_CMD=/bin/true \
  LOCK_AC_SEC=900 LOCK_BAT_SEC=300 \
  SVC_XSET_LOG="$SVC_XSET_LOG" SVC_XIDLE_LOG="$SVC_XIDLE_LOG" \
  SVC_XIDLE_PIDFILE="$SVC_XIDLE_PIDFILE" SVC_UDEVADM_LOG="$SVC_UDEVADM_LOG" \
  bash "$IDLE_SVC" >"$TMP/svc-idle.log" 2>&1 &
idle_pid=$!; track_pid "$idle_pid"
sleep 3
if [ -s "$SVC_XIDLE_LOG" ]; then
  no "H idle-lock locked startup: no xidlehook (log: $(cat "$SVC_XIDLE_LOG"))"
else
  ok "H idle-lock locked startup: no xidlehook started"
fi
kill -USR1 "$idle_pid" 2>/dev/null || true
sleep 2
if [ -s "$SVC_XIDLE_LOG" ]; then
  no "H idle-lock locked+USR1: still no xidlehook (log: $(cat "$SVC_XIDLE_LOG"))"
else
  ok "H idle-lock locked+USR1: still no xidlehook"
fi
sed -i 's/^locked=1/locked=0/; s/^lock_pid=.*/lock_pid=0/' "$SVC_RUN/keepawake/state"
kill -USR1 "$idle_pid" 2>/dev/null || true
if wait_for_text '--timer 900' "$SVC_XIDLE_LOG" 25; then
  ok "H idle-lock unlock+USR1: starts xidlehook [--timer 900]"
else
  no "H idle-lock unlock+USR1: starts xidlehook [--timer 900] (xidle log: $(cat "$SVC_XIDLE_LOG" 2>/dev/null); svc log: $(cat "$TMP/svc-idle.log" 2>/dev/null))"
fi
stop_service "$idle_pid"
if [ -f "$SVC_XIDLE_PIDFILE" ]; then
  xidle_pid="$(cat "$SVC_XIDLE_PIDFILE" 2>/dev/null)"
  case "$xidle_pid" in ''|*[!0-9]*) ;; *)
    pid_alive "$xidle_pid" && kill -TERM "$xidle_pid" 2>/dev/null || true ;;
  esac
fi

PATH="$ORIG_PATH"
# Restore the real HOME/XDG for chezmoi: its config data (.colors) lives in
# the user config, which the throwaway SVC_HOME above deliberately lacks.
if [ -n "$ORIG_HOME" ]; then export HOME="$ORIG_HOME"; fi
export XDG_RUNTIME_DIR="$TMP/run"
mkdir -p "$XDG_RUNTIME_DIR"
unset DISPLAY XAUTHORITY

# ===========================================================================
# Scenario I (9): lock.sh template rendering + static hook checks
# ===========================================================================
printf '\n== I: lock.sh template render ==\n'
RENDERED="$TMP/lock-rendered.sh"
if command -v chezmoi >/dev/null 2>&1 && CHEZMOI_SCALE=168 chezmoi --source "$REPO" execute-template <"$LOCK_TMPL" >"$RENDERED" 2>"$TMP/chezmoi.err"; then
  ok "I chezmoi execute-template renders lock.sh.tmpl"
else
  no "I chezmoi execute-template renders lock.sh.tmpl ($(cat "$TMP/chezmoi.err" 2>/dev/null))"
fi
if [ -s "$RENDERED" ]; then
  if bash -n "$RENDERED" 2>/dev/null; then ok "I rendered lock.sh passes bash -n"; else no "I rendered lock.sh passes bash -n"; fi
  check_contains "I rendered lock enter hook" "$RENDERED" '_lock_enter --pid "$$"'
  check_contains "I rendered lock exit hook" "$RENDERED" '_lock_exit --pid "$$"'
  check_contains "I rendered LOCK_BLANK_SEC default" "$RENDERED" 'LOCK_BLANK_SEC="${LOCK_BLANK_SEC:-30}"'
  trap_line="$(grep -F "trap '" "$RENDERED" | grep -F 'EXIT' | head -1)"
  trap_order="$("$PYTHON_BIN" -c '
import sys
line = sys.argv[1]
a, b, c = line.find("stop_esc_blank"), line.find("exit_locked"), line.find("dunstctl")
print("ok" if 0 <= a < b < c else "bad")
' "$trap_line")"
  check_eq "I EXIT trap order stop_esc_blank < exit_locked < dunstctl" ok "$trap_order"
  enter_calls="$(grep -Ec '^[[:space:]]*enter_locked[[:space:]]*$' "$RENDERED" || true)"
  if [ "$enter_calls" -ge 2 ] 2>/dev/null; then ok "I enter_locked called on both lock paths ($enter_calls)"; else no "I enter_locked called on both lock paths (got $enter_calls)"; fi
fi

printf '\nRESULT: PASS=%d FAIL=%d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
