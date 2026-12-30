#!/usr/bin/env bash
# verify-voice-dictate-hotkey.sh — dual-mode (tap-toggle / hold push-to-talk)
# hotkey state machine checks for `voice-dictate-hotkey press|release`, plus
# the `listen` bridge (keyd listen layer events -> press/release) and the
# Caps/Scroll_Lock i3 bindings.
#
# Strategy:
#   A. Pure state machine against a fake `voice-dictate` stub (selected via
#      VOICE_DICTATE_BIN) that logs every subcommand and can create/remove a
#      live recording pid.  VD_HOLD_MS=200 keeps the timing-sensitive cases
#      fast (whole script: a few seconds).
#      Recording-state press is deferred (new contract): press only records
#      down=1/action=stop_pending/mode=none without calling stop, so a
#      Caps+Esc cancel can preempt while Caps is still held; release calls
#      stop once (unless cancel rewrote the state to action=ignored first).
#   B. Static assertions on the i3 template bindings (listen autostart +
#      Scroll_Lock cancel, old combo bindings gone), the listen support in
#      the hotkey script, and on the start/stop/__finish dispatch in
#      voice-dictate.
#   C. Optional isolated Xvfb+i3+xdotool integration (SKIP, not fail, when
#      the tools are missing; never touches the live :0 display):
#      Scroll_Lock key triggers `voice-dictate cancel` via the i3 binding.
#   D. Real `voice-dictate cancel` regression (minimal fake recording, no
#      real ASR/recording): a cancel landing mid-gesture (down=1) must keep
#      hotkey.state as action=ignored so the in-flight press auto-repeats
#      harmlessly; down=0 deletes it; an idle cancel touches nothing.
#      D-d additionally drives the real `cancel` against a genuine
#      stop_pending gesture created via the fake stub, then a real release
#      must not add a stop.
#      Section B additionally covers the static i3/dispatch assertions —
#      this script never starts real ASR/recording (no model, no microphone).
#   E. listen bridge against a fake `keyd` on PATH (KEYD_BIN override):
#      tap (+voice then immediate -voice) starts only, hold (+voice, sleep
#      past VD_HOLD_MS, -voice) starts+stops once each, other-layer/layout
#      lines never trigger; no real keyd/service needed.
#
# Everything runs in a mktemp sandbox with an isolated HOME/VD_STATE_DIR;
# the real ~/.local/state is never touched.  If the hotkey implementation
# is missing the script FAILS (it never silently passes).
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOTKEY="$ROOT/dot_local/bin/executable_voice-dictate-hotkey"
VD="$ROOT/dot_local/bin/executable_voice-dictate"
I3CFG="$ROOT/dot_config/i3/config.tmpl"

pass=0
fail=0
ok()  { printf 'PASS  %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf 'FAIL  %s\n' "$*" >&2; fail=$((fail + 1)); }
skip() { printf 'SKIP  %s\n' "$*"; }

TMP="$(mktemp -d)" || exit 1
mkdir -p "$TMP/home" "$TMP/bin"

REC_PIDS="$TMP/rec-pids"; : > "$REC_PIDS"
STATE=""
LOG=""
BEHAVIOR="ok"
HOLDER_PID=""
LISTEN_PID=""
XVFB_PID=""
I3_PID=""
XTERM_PIDS=""

kill_recorded_sleepers() {
  local p
  while IFS= read -r p; do
    [ -n "$p" ] && kill "$p" 2>/dev/null
  done < "$REC_PIDS"
  : > "$REC_PIDS"
}

cleanup() {
  trap - EXIT INT TERM
  kill_recorded_sleepers
  [ -n "$LISTEN_PID" ] && kill "$LISTEN_PID" 2>/dev/null
  [ -n "$HOLDER_PID" ] && kill "$HOLDER_PID" 2>/dev/null
  [ -n "$XTERM_PIDS" ] && kill $XTERM_PIDS 2>/dev/null
  [ -n "$I3_PID" ] && kill "$I3_PID" 2>/dev/null
  [ -n "$XVFB_PID" ] && kill "$XVFB_PID" 2>/dev/null
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- fake voice-dictate stub -------------------------------------------------
# Behaviour via FAKE_VD_BEHAVIOR:
#   ok       start spawns a sleeper and writes recording.pid (+recording_pid)
#   fail-rc  start exits 3 without a pid
#   nopid    start exits 0 but leaves no live pid behind
cat > "$TMP/bin/voice-dictate" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_VD_LOG:-/dev/null}"
case "${1:-}" in
start)
  [ "${FAKE_VD_BEHAVIOR:-ok}" = "fail-rc" ] && exit 3
  if [ "${FAKE_VD_BEHAVIOR:-ok}" = "ok" ]; then
    # Close every inherited lock fd (3..9) in this stub's own copy so the
    # sleeper can never keep hotkey.lock (held by the caller) busy.
    exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-
    sleep 60 </dev/null >/dev/null 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$VD_STATE_DIR/recording.pid"
    printf '%s\n' "$pid" > "$VD_STATE_DIR/recording_pid"
    printf '%s\n' "$pid" >> "${FAKE_VD_REC_PIDS:-/dev/null}"
  fi
  exit 0
  ;;
stop)
  for f in recording.pid recording_pid; do
    p="$(cat "$VD_STATE_DIR/$f" 2>/dev/null || true)"
    case "$p" in ''|*[!0-9]*) ;; *) kill "$p" 2>/dev/null ;; esac
    rm -f "$VD_STATE_DIR/$f"
  done
  exit 0
  ;;
cancel)
  for f in recording.pid recording_pid hotkey.state; do rm -f "$VD_STATE_DIR/$f"; done
  exit 0
  ;;
*)
  exit 0
  ;;
esac
EOF
chmod +x "$TMP/bin/voice-dictate"
STUB="$TMP/bin/voice-dictate"

# --- helpers -----------------------------------------------------------------
CASE_N=0
reset_case() {
  kill_recorded_sleepers
  [ -n "$LISTEN_PID" ] && kill "$LISTEN_PID" 2>/dev/null
  LISTEN_PID=""
  [ -n "$HOLDER_PID" ] && kill "$HOLDER_PID" 2>/dev/null
  HOLDER_PID=""
  CASE_N=$((CASE_N + 1))
  STATE="$TMP/case$CASE_N/state"
  LOG="$TMP/case$CASE_N/calls.log"
  mkdir -p "$STATE"
  : > "$LOG"
  BEHAVIOR="ok"
}

calls() { # calls <subcommand> -> count of exact log lines
  if [ -f "$LOG" ]; then grep -c "^$1\$" "$LOG" || true; else echo 0; fi
}

expect_calls() { # expect_calls <label> <expected-start> <expected-stop>
  local s st
  s="$(calls start)"; st="$(calls stop)"
  if [ "$s" = "$2" ] && [ "$st" = "$3" ]; then
    ok "$1 (start=$s stop=$st)"
  else
    bad "$1 expected start=$2 stop=$3, got start=$s stop=$st"
  fi
}

state_has_down1() {
  [ -f "$STATE/hotkey.state" ] && \
    grep -Eq '(^|[^A-Za-z_])down([^0-9]{0,3})1([^0-9]|$)' "$STATE/hotkey.state"
}

expect_no_down1() {
  if state_has_down1; then bad "$1: hotkey.state still has down=1"; else ok "$1: no down=1 residue"; fi
}

state_field_is() { # state_field_is <key> <value>
  [ -f "$STATE/hotkey.state" ] && grep -Eq "(^|[^A-Za-z_])$1([^0-9]{0,3})$2([^0-9]|$)" "$STATE/hotkey.state"
}

# expect_state_field <label> <key> <value>
expect_state_field() {
  if state_field_is "$2" "$3"; then
    ok "$1: $2=$3"
  else
    bad "$1: expected $2=$3 (hotkey.state: $(tr '\n' ' ' < "$STATE/hotkey.state" 2>/dev/null || echo missing))"
  fi
}

run_hotkey() { # run_hotkey press|release ; rc in $HK_RC (124 = blocked by timeout)
  local tpopt=""
  command -v timeout >/dev/null 2>&1 && tpopt="timeout 5"
  # shellcheck disable=SC2086
  $tpopt env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP/home" \
    VD_STATE_DIR="$STATE" VD_HOLD_MS=200 VOICE_DICTATE_BIN="$STUB" \
    FAKE_VD_LOG="$LOG" FAKE_VD_REC_PIDS="$REC_PIDS" FAKE_VD_BEHAVIOR="$BEHAVIOR" \
    bash "$HOTKEY" "$1" >/dev/null 2>&1
  HK_RC=$?
}

press()   { run_hotkey press; }
release() { run_hotkey release; }

expect_rc_ok() { # expect_rc_ok <label>
  if [ "${HK_RC:-1}" -eq 0 ]; then ok "$1 (rc=0)"; else bad "$1 expected rc=0 got rc=${HK_RC:-?}"; fi
}

# --- B. static assertions ------------------------------------------------------
if [ -f "$HOTKEY" ]; then
  ok "hotkey script exists"
  bash -n "$HOTKEY" && ok "hotkey bash -n" || bad "hotkey bash -n"
  grep -Fq 'EPOCHREALTIME' "$HOTKEY" && ok "hotkey uses EPOCHREALTIME" || bad "hotkey uses EPOCHREALTIME"
  grep -Fq 'VOICE_DICTATE_BIN' "$HOTKEY" && ok "hotkey honours VOICE_DICTATE_BIN" || bad "hotkey honours VOICE_DICTATE_BIN"
  grep -Fq 'hotkey.state' "$HOTKEY" && ok "hotkey state file (hotkey.state)" || bad "hotkey state file (hotkey.state)"
  grep -Fq 'hotkey.lock' "$HOTKEY" && ok "hotkey lock file (hotkey.lock)" || bad "hotkey lock file (hotkey.lock)"
  grep -Fq 'VD_HOLD_MS' "$HOTKEY" && ok "hotkey VD_HOLD_MS knob" || bad "hotkey VD_HOLD_MS knob"
  grep -Fq 'hotkey.listen.lock' "$HOTKEY" && ok "hotkey listen lock file (hotkey.listen.lock)" || bad "hotkey listen lock file (hotkey.listen.lock)"
  grep -Eq 'listen\)' "$HOTKEY" && ok "hotkey supports listen subcommand" || bad "hotkey supports listen subcommand"
  grep -Fq 'KEYD_BIN' "$HOTKEY" && ok "hotkey listen honours KEYD_BIN" || bad "hotkey listen honours KEYD_BIN"
else
  bad "hotkey script exists (missing: dot_local/bin/executable_voice-dictate-hotkey — awaiting implementation)"
fi

if [ -f "$I3CFG" ]; then
  grep -Eq 'voice-dictate-hotkey[[:space:]]+listen' "$I3CFG" \
    && ok "i3 listen bridge autostart (voice-dictate-hotkey listen)" \
    || bad "i3 listen bridge autostart (voice-dictate-hotkey listen)"
  grep -Eq 'bindsym[[:space:]]+Scroll_Lock[[:space:]].*voice-dictate[[:space:]]+cancel' "$I3CFG" \
    && ok "i3 cancel binding (Scroll_Lock -> voice-dictate cancel)" \
    || bad "i3 cancel binding (Scroll_Lock -> voice-dictate cancel)"
  if grep -Eq 'bindsym.*\$mod\+Shift\+u.*voice-dictate-hotkey' "$I3CFG"; then
    bad "i3 old \$mod+Shift+u press binding removed"
  else
    ok "i3 old \$mod+Shift+u press binding removed"
  fi
  if grep -Eq 'bindsym.*\$mod\+Shift\+Escape.*voice-dictate[[:space:]]+cancel' "$I3CFG"; then
    bad "i3 old \$mod+Shift+Escape cancel binding removed"
  else
    ok "i3 old \$mod+Shift+Escape cancel binding removed"
  fi
  if grep -Eq 'bindsym[[:space:]]+\$mod\+Shift\+u[[:space:]]+exec[^#]*voice-dictate[[:space:]]*$' "$I3CFG"; then
    bad "i3 old single-line toggle binding removed"
  else
    ok "i3 old single-line toggle binding removed"
  fi
else
  bad "i3 config template exists"
fi

if [ -f "$VD" ]; then
  bash -n "$VD" && ok "voice-dictate bash -n" || bad "voice-dictate bash -n"
  grep -Eq "['\"]?start['\"]?\)" "$VD" && ok "voice-dictate dispatches start" || bad "voice-dictate dispatches start"
  grep -Eq "['\"]?stop['\"]?\)" "$VD" && ok "voice-dictate dispatches stop" || bad "voice-dictate dispatches stop"
  grep -Eq "['\"]?__finish['\"]?\)" "$VD" && ok "voice-dictate dispatches __finish" || bad "voice-dictate dispatches __finish"
  grep -Fq 'hotkey.state' "$VD" && ok "voice-dictate (cancel) clears hotkey.state" || bad "voice-dictate (cancel) clears hotkey.state"
  grep -Eq 'flock' "$VD" && ok "voice-dictate uses flock for processing lock" || bad "voice-dictate uses flock for processing lock"
  if awk '!/^[[:space:]]*#/ && /xclip/ && !/9>&-/' "$VD" | grep -q .; then
    bad "all voice-dictate xclip calls close lock fd 9 (9>&-)"
  else
    ok "all voice-dictate xclip calls close lock fd 9 (9>&-)"
  fi
else
  bad "voice-dictate script exists"
fi

# --- A. pure hotkey state machine (stub) --------------------------------------
if [ ! -f "$HOTKEY" ]; then
  bad "A: hotkey state machine tests cannot run (implementation missing)"
else

  # A1: tap (< HOLD_MS) while idle -> start once, release keeps recording;
  #     then press while recording -> deferred stop_pending (no stop yet),
  #     its release stops exactly once (new contract: press must not stop
  #     immediately, leaving a Caps+Esc cancel preemption window).
  reset_case
  press;   expect_rc_ok "A1 tap press"; expect_calls "A1 tap press starts once" 1 0
  sleep 0.05
  release; expect_rc_ok "A1 tap release"; expect_calls "A1 tap release keeps recording (no stop)" 1 0
  if [ -f "$STATE/recording.pid" ] && kill -0 "$(cat "$STATE/recording.pid")" 2>/dev/null; then
    ok "A1 recording still alive after tap"
  else
    bad "A1 recording still alive after tap"
  fi
  expect_no_down1 "A1 after tap release"
  press;   expect_rc_ok "A1 press-while-recording"
  expect_calls "A1 press while recording defers stop (no stop yet)" 1 0
  expect_state_field "A1 press while recording" down 1
  expect_state_field "A1 press while recording" action stop_pending
  expect_state_field "A1 press while recording" mode none
  if [ -f "$STATE/recording.pid" ] && kill -0 "$(cat "$STATE/recording.pid")" 2>/dev/null; then
    ok "A1 recording still alive after deferred press"
  else
    bad "A1 recording still alive after deferred press"
  fi
  release; expect_rc_ok "A1 release after stop_pending"; expect_calls "A1 release after stop_pending stops exactly once" 1 1
  expect_no_down1 "A1 final"
  release; expect_rc_ok "A1 repeated release after stop"; expect_calls "A1 repeated release after stop is a no-op" 1 1

  # A2: hold (>= HOLD_MS) while idle -> press starts, release stops exactly once.
  reset_case
  press;    expect_calls "A2 hold press starts" 1 0
  sleep 0.30
  release;  expect_rc_ok "A2 hold release"; expect_calls "A2 hold release stops exactly once" 1 1
  expect_no_down1 "A2 after hold release"
  release;  expect_calls "A2 repeated release is idempotent" 1 1

  # A3: auto-repeat presses (<3s apart) must not re-call start/stop, and a
  #     repeated press must not restart the hold clock.
  reset_case
  press; press; press
  expect_calls "A3 auto-repeat presses call start once" 1 0
  sleep 0.30
  release
  expect_calls "A3 auto-repeat then long-hold release stops once" 1 1
  reset_case
  press; press; sleep 0.05; release
  expect_calls "A3 auto-repeat then quick release is a tap (no stop)" 1 0
  expect_no_down1 "A3 quick tap after repeats"

  # A4: while processing (flock on $STATE_DIR/lock held): press/release are
  #     ignored and must not block, call start/stop, or get stuck down=1.
  reset_case
  if command -v flock >/dev/null 2>&1; then
    flock "$STATE/lock" sleep 8 &
    HOLDER_PID=$!
    tries=0
    while [ $tries -lt 50 ] && flock -n "$STATE/lock" true 2>/dev/null; do
      sleep 0.1; tries=$((tries + 1))
    done
    press
    if [ "$HK_RC" -eq 124 ]; then bad "A4 press while processing did not block"; else ok "A4 press while processing did not block"; fi
    expect_calls "A4 press while processing calls nothing" 0 0
    if [ -f "$STATE/hotkey.state" ] && grep -Eq '(^|[^A-Za-z_])action([^0-9]{0,3})ignored' "$STATE/hotkey.state"; then
      ok "A4 press while processing records action=ignored"
    else
      bad "A4 press while processing records action=ignored (hotkey.state: $(cat "$STATE/hotkey.state" 2>/dev/null || echo missing))"
    fi
    release
    if [ "$HK_RC" -eq 124 ]; then bad "A4 release while processing did not block"; else ok "A4 release while processing did not block"; fi
    expect_calls "A4 release while processing calls nothing" 0 0
    expect_no_down1 "A4 after release while processing"
    kill "$HOLDER_PID" 2>/dev/null; HOLDER_PID=""
  else
    skip "A4 flock not available"
  fi

  # A5: start failure — release must never call stop (even after a long hold).
  reset_case; BEHAVIOR=fail-rc
  press;    expect_calls "A5a failing press attempted start once" 1 0
  sleep 0.30
  release;  expect_rc_ok "A5a release after failed start"; expect_calls "A5a release after failed start does not stop" 1 0
  expect_no_down1 "A5a final"
  reset_case; BEHAVIOR=nopid
  press;    expect_calls "A5b nopid press attempted start once" 1 0
  sleep 0.30
  release;  expect_calls "A5b release with no live recording pid does not stop" 1 0
  expect_no_down1 "A5b final"

  # A6: orphan / repeated releases, and release with no state file at all.
  reset_case
  rm -f "$STATE/hotkey.state"
  release; expect_rc_ok "A6 orphan release (no state file)"; expect_calls "A6 orphan release has no side effects" 0 0
  release; expect_calls "A6 repeated orphan release still no side effects" 0 0
  if [ ! -e "$STATE/recording.pid" ]; then ok "A6 orphan release created no recording"; else bad "A6 orphan release created no recording"; fi

  # A7: toggle recording, then press -> auto-repeat press -> release.
  #     The repeats must keep action=stop_pending (only last_event_ms
  #     refreshes), never call stop early; release stops exactly once.
  reset_case
  press;   expect_calls "A7 setup toggle tap press starts" 1 0
  sleep 0.05
  release; expect_calls "A7 setup toggle tap release keeps recording" 1 0
  press;   expect_rc_ok "A7 press while toggle-recording"
  expect_calls "A7 press while toggle-recording defers stop" 1 0
  expect_state_field "A7 press while toggle-recording" action stop_pending
  expect_state_field "A7 press while toggle-recording" down 1
  press; press
  expect_rc_ok "A7 auto-repeat presses"
  expect_calls "A7 auto-repeat presses keep stop deferred" 1 0
  expect_state_field "A7 auto-repeat presses" action stop_pending
  expect_state_field "A7 auto-repeat presses" mode none
  expect_state_field "A7 auto-repeat presses" down 1
  release; expect_rc_ok "A7 release after auto-repeats"; expect_calls "A7 release after auto-repeats stops exactly once" 1 1
  expect_no_down1 "A7 final"

  # --- D. real voice-dictate cancel regression (no ASR/recording) ------------
  # Minimal fake recording: hotkey.state seeded by hand + live dummy sleep pid
  # in recording.pid + minimal preview.json.  A cancel landing mid-gesture
  # (down=1) must rewrite the state as action=ignored and keep down=1, so the
  # in-flight press auto-repeats harmlessly (<3s, no start/stop) and its
  # release clears down without stopping; down=0 deletes hotkey.state; an
  # idle cancel (no recording pid) touches nothing.
  cat > "$TMP/bin/notify-send" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x "$TMP/bin/notify-send"

  DUMMY_PID=""
  spawn_dummy() { # orphan the sleeper (double-fork) so cancel's wait sees it die and init reaps it
    local pf="$STATE/.dummy.pid"
    rm -f "$pf"
    ( sleep 30 </dev/null >/dev/null 2>&1 & echo $! >"$pf" ) 2>/dev/null
    DUMMY_PID="$(cat "$pf" 2>/dev/null || true)"
    [ -n "$DUMMY_PID" ] && printf '%s\n' "$DUMMY_PID" >> "$REC_PIDS"
  }
  seed_preview() {
    printf '{"schema":1,"state":"recording","committed":"","tentative":"","final":"","elapsed":0.5,"error":"","detail":"","target_win":"","target_cls":"","session":"test-session","visible_until":0,"updated_at":0}\n' > "$STATE/preview.json"
  }
  run_real_cancel() { # rc in CANCEL_RC (124 = blocked by timeout wrapper)
    local tpopt=""
    command -v timeout >/dev/null 2>&1 && tpopt="timeout 5"
    # shellcheck disable=SC2086
    $tpopt env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP/home" \
      VD_STATE_DIR="$STATE" VD_NO_PASTE=1 \
      VD_SESSION_HELPER="$TMP/nope/session.py" \
      bash "$VD" cancel >/dev/null 2>&1
    CANCEL_RC=$?
  }
  expect_cancel_rc_ok() { # expect_cancel_rc_ok <label>
    if [ "${CANCEL_RC:-1}" -eq 0 ]; then ok "$1 (rc=0)"; else bad "$1 expected rc=0 got rc=${CANCEL_RC:-?}"; fi
  }

  # D-a: cancel while the gesture is held (down=1, start_pending) -> the state
  # survives as ignored; the still-held press then auto-repeats harmlessly and
  # its release clears down without calling stop.
  reset_case; spawn_dummy; seed_preview
  if [ -n "$DUMMY_PID" ] && kill -0 "$DUMMY_PID" 2>/dev/null; then
    ok "D-a dummy recording pid alive before cancel"
  else
    bad "D-a dummy recording pid alive before cancel"
  fi
  NOW_SEED="$(date +%s%3N)"
  printf 'down=1\npress_ms=%s\nlast_event_ms=%s\naction=start_pending\nmode=pending\n' "$NOW_SEED" "$NOW_SEED" > "$STATE/hotkey.state"
  printf '%s\n' "$DUMMY_PID" > "$STATE/recording.pid"
  run_real_cancel; expect_cancel_rc_ok "D-a real cancel while down=1"
  tries=0
  while [ $tries -lt 10 ] && kill -0 "$DUMMY_PID" 2>/dev/null; do sleep 0.1; tries=$((tries + 1)); done
  if kill -0 "$DUMMY_PID" 2>/dev/null; then bad "D-a cancel terminated dummy recording"; else ok "D-a cancel terminated dummy recording"; fi
  if [ -f "$STATE/hotkey.state" ]; then ok "D-a hotkey.state still exists after cancel"; else bad "D-a hotkey.state still exists after cancel"; fi
  state_field_is down 1 && ok "D-a hotkey.state still down=1 after cancel" \
    || bad "D-a hotkey.state still down=1 after cancel (content: $(cat "$STATE/hotkey.state" 2>/dev/null || echo missing))"
  state_field_is action ignored && ok "D-a hotkey.state action=ignored after cancel" \
    || bad "D-a hotkey.state action=ignored after cancel (content: $(cat "$STATE/hotkey.state" 2>/dev/null || echo missing))"
  press;   expect_rc_ok "D-a press after cancel (auto-repeat)"; expect_calls "D-a press after cancel calls no start/stop" 0 0
  release; expect_rc_ok "D-a release after cancel"; expect_calls "D-a release after cancel calls no stop" 0 0
  expect_no_down1 "D-a final"

  # D-b: cancel with down=0 -> hotkey.state is removed.
  reset_case; spawn_dummy; seed_preview
  printf 'down=0\npress_ms=0\nlast_event_ms=%s\naction=none\nmode=none\n' "$(date +%s%3N)" > "$STATE/hotkey.state"
  printf '%s\n' "$DUMMY_PID" > "$STATE/recording.pid"
  run_real_cancel; expect_cancel_rc_ok "D-b real cancel while down=0"
  if [ ! -e "$STATE/hotkey.state" ]; then ok "D-b hotkey.state removed when down=0"; else bad "D-b hotkey.state removed when down=0"; fi

  # D-c: idle cancel (no recording pid) must not create or modify hotkey.state.
  reset_case
  run_real_cancel; expect_cancel_rc_ok "D-c idle cancel (no state file)"
  if [ ! -e "$STATE/hotkey.state" ]; then ok "D-c idle cancel creates no hotkey.state"; else bad "D-c idle cancel creates no hotkey.state"; fi
  reset_case
  printf 'down=1\npress_ms=111\nlast_event_ms=222\naction=start_pending\nmode=pending\n' > "$STATE/hotkey.state"
  before_state="$(cat "$STATE/hotkey.state")"
  run_real_cancel; expect_cancel_rc_ok "D-c idle cancel (existing state file)"
  after_state="$(cat "$STATE/hotkey.state" 2>/dev/null || echo MISSING)"
  if [ "$before_state" = "$after_state" ]; then ok "D-c idle cancel leaves hotkey.state untouched"; else bad "D-c idle cancel leaves hotkey.state untouched (got: $after_state)"; fi

  # D-d: integration of the deferred stop with a real cancel.  Drive the
  # real hotkey press while toggle-recording (stop_pending, down=1) using
  # the fake stub's live sleeper as recording.pid+session.pid, then run the
  # real `voice-dictate cancel`: it must rewrite the state to
  # down=1/action=ignored/mode=none, and the following real release must
  # not add a stop.  Skipped (not failed) if python3 is unavailable, since
  # the real cancel's preview rewrite shells out to it.
  if command -v python3 >/dev/null 2>&1; then
    reset_case; seed_preview
    press;   expect_calls "D-d setup toggle tap press starts" 1 0
    sleep 0.05
    release; expect_calls "D-d setup toggle tap release keeps recording" 1 0
    if [ -f "$STATE/recording.pid" ] && kill -0 "$(cat "$STATE/recording.pid")" 2>/dev/null; then
      ok "D-d setup recording alive before deferred press"
      cp "$STATE/recording.pid" "$STATE/session.pid"
      press;   expect_rc_ok "D-d press while toggle-recording"
      expect_calls "D-d press while toggle-recording defers stop (no stop yet)" 1 0
      expect_state_field "D-d press while toggle-recording" action stop_pending
      expect_state_field "D-d press while toggle-recording" down 1
      stop_before="$(calls stop)"
      run_real_cancel; expect_cancel_rc_ok "D-d real cancel during stop_pending"
      expect_state_field "D-d after real cancel" down 1
      expect_state_field "D-d after real cancel" action ignored
      expect_state_field "D-d after real cancel" mode none
      release; expect_rc_ok "D-d release after cancel"
      if [ "$(calls stop)" = "$stop_before" ]; then
        ok "D-d release after cancel adds no stop (stop=$stop_before)"
      else
        bad "D-d release after cancel adds no stop (stop_before=$stop_before got stop=$(calls stop))"
      fi
      expect_calls "D-d final fake calls (start only)" 1 0
      expect_no_down1 "D-d final"
    else
      bad "D-d setup recording alive before deferred press"
    fi
  else
    skip "D-d python3 not available (real cancel needs it)"
  fi

  # --- E. listen bridge (fake keyd, KEYD_BIN override; no real keyd) --------
  # Fake keyd emits the v2.6 `keyd listen` shape (layout line, then +voice/-voice
  # layer transitions) with delays controlled by FAKE_KEYD_SCRIPT.  The bridge
  # runs in the background with an isolated HOME/VD_STATE_DIR and is killed on
  # case cleanup.  First: a tap (+voice, immediate -voice) must call start only
  # (toggle keeps recording); other-layer/layout lines must never trigger.
  cat > "$TMP/bin/keyd" <<'EOF'
#!/bin/sh
# fake `keyd listen`: emit FAKE_KEYD_SCRIPT lines verbatim, sleeping
# FAKE_KEYD_DELAY between lines, then idle (bridge keeps the pipe open).
printf '%s\n' '/main'
printf '%s\n' '+other'
printf '%s\n' '-other'
for line in $FAKE_KEYD_SCRIPT; do
  printf '%s\n' "$line"
  sleep "${FAKE_KEYD_DELAY:-0.05}"
done
sleep 30
EOF
  chmod +x "$TMP/bin/keyd"

  run_listen() { # run_listen <script-words> <delay> ; LISTEN_PID set, STATE/LOG current
    local tpopt="" script="$1" delay="$2"
    command -v timeout >/dev/null 2>&1 && tpopt="timeout 10"
    # shellcheck disable=SC2086
    $tpopt env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP/home" \
      VD_STATE_DIR="$STATE" VD_HOLD_MS=200 VOICE_DICTATE_BIN="$STUB" \
      KEYD_BIN="$TMP/bin/keyd" FAKE_KEYD_SCRIPT="$script" FAKE_KEYD_DELAY="$delay" \
      FAKE_VD_LOG="$LOG" FAKE_VD_REC_PIDS="$REC_PIDS" FAKE_VD_BEHAVIOR=ok \
      bash "$HOTKEY" listen >/dev/null 2>&1 &
    LISTEN_PID=$!
  }

  wait_calls() { # wait_calls <label> <expected-start> <expected-stop> [tries]
    local tries="${4:-50}" n=0 s st
    while [ $n -lt "$tries" ]; do
      s="$(calls start)"; st="$(calls stop)"
      [ "$s" = "$2" ] && [ "$st" = "$3" ] && break
      sleep 0.1; n=$((n + 1))
    done
    expect_calls "$1" "$2" "$3"
  }

  # E1: tap — +voice then -voice well under VD_HOLD_MS=200.  start exactly once,
  # no stop (toggle keeps recording); leading /other lines must not trigger.
  reset_case
  run_listen '+voice -voice' 0.05
  wait_calls "E1 listen tap starts only (toggle keeps recording)" 1 0
  sleep 0.3
  expect_calls "E1 listen tap: layout/other-layer lines never trigger" 1 0
  if [ -f "$STATE/recording.pid" ] && kill -0 "$(cat "$STATE/recording.pid")" 2>/dev/null; then
    ok "E1 listen tap: recording still alive"
  else
    bad "E1 listen tap: recording still alive"
  fi
  kill "$LISTEN_PID" 2>/dev/null; LISTEN_PID=""

  # E2: hold — +voice, sleep past VD_HOLD_MS, then -voice.  Duplicate +voice
  # lines must not re-trigger press; start and stop exactly once each.
  reset_case
  run_listen '+voice +voice -voice' 0.35
  wait_calls "E2 listen hold starts then stops (push-to-talk)" 1 1
  expect_no_down1 "E2 after hold release"
  kill "$LISTEN_PID" 2>/dev/null; LISTEN_PID=""

  # E3: single instance — a second listen exits 0 at once while the first holds
  # hotkey.listen.lock (no duplicate bridge).
  reset_case
  run_listen '+voice -voice' 0.05
  wait_calls "E3 first listen instance runs" 1 0
  local_tpopt=""
  command -v timeout >/dev/null 2>&1 && local_tpopt="timeout 5"
  # shellcheck disable=SC2086
  $local_tpopt env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP/home" \
    VD_STATE_DIR="$STATE" VD_HOLD_MS=200 VOICE_DICTATE_BIN="$STUB" \
    KEYD_BIN="$TMP/bin/keyd" FAKE_KEYD_SCRIPT='+voice -voice' FAKE_KEYD_DELAY=0.05 \
    FAKE_VD_LOG="$LOG" FAKE_VD_REC_PIDS="$REC_PIDS" FAKE_VD_BEHAVIOR=ok \
    bash "$HOTKEY" listen >/dev/null 2>&1
  if [ "$?" -eq 0 ]; then ok "E3 second listen instance exits 0 (single-instance lock)"; else bad "E3 second listen instance exits 0 (single-instance lock)"; fi
  kill "$LISTEN_PID" 2>/dev/null; LISTEN_PID=""

  # --- C. optional isolated Xvfb + i3 + xdotool integration -------------------
  if command -v Xvfb >/dev/null 2>&1 && command -v i3 >/dev/null 2>&1 && \
     command -v xdotool >/dev/null 2>&1 && command -v xterm >/dev/null 2>&1; then
    xinteg() { # xinteg :: runs the X scenario; failures are real FAILs once up
      local disp="" n
      for n in 97 98 99; do
        if [ ! -e "/tmp/.X11-unix/X$n" ] && ! xdpyinfo -display ":$n" >/dev/null 2>&1; then
          disp=":$n"; break
        fi
      done
      [ -n "$disp" ] || { skip "C no free X display number in 97..99"; return; }

      local xdg="$TMP/xdg-runtime"; mkdir -p "$xdg"; chmod 700 "$xdg"
      local xstate="$TMP/xcase/state" xlog="$TMP/xcase/calls.log"
      mkdir -p "$xstate"; : > "$xlog"
      mkdir -p "$TMP/xbin"
      ln -sf "$HOTKEY" "$TMP/xbin/voice-dictate-hotkey"
      ln -sf "$STUB" "$TMP/xbin/voice-dictate"

      cat > "$TMP/xcase/i3config" <<'EOF'
set $mod Mod4
font pango:monospace 8
floating_modifier Mod1
bindsym Scroll_Lock exec --no-startup-id voice-dictate cancel
EOF

      Xvfb "$disp" -screen 0 1280x800x24 >"$TMP/xcase/xvfb.log" 2>&1 &
      XVFB_PID=$!
      tries=0
      while [ $tries -lt 50 ] && ! xdpyinfo -display "$disp" >/dev/null 2>&1; do
        sleep 0.1; tries=$((tries + 1))
      done
      if ! xdpyinfo -display "$disp" >/dev/null 2>&1; then
        skip "C Xvfb did not come up on $disp"; kill "$XVFB_PID" 2>/dev/null; XVFB_PID=""; return
      fi

      # Isolated XDG_RUNTIME_DIR; I3SOCK/DISPLAY of the live session cleared
      # so this i3 instance can never talk to (or be talked to by) the real one.
      env -u I3SOCK DISPLAY="$disp" XDG_RUNTIME_DIR="$xdg" HOME="$TMP/home" \
        VD_STATE_DIR="$xstate" VD_HOLD_MS=200 VOICE_DICTATE_BIN="$STUB" \
        FAKE_VD_LOG="$xlog" FAKE_VD_REC_PIDS="$REC_PIDS" FAKE_VD_BEHAVIOR=ok \
        PATH="$TMP/xbin:$TMP/bin:/usr/bin:/bin" \
        i3 -c "$TMP/xcase/i3config" >"$TMP/xcase/i3.log" 2>&1 &
      I3_PID=$!
      # i3-msg may ignore XDG_RUNTIME_DIR and probe the live socket, so
      # address the isolated instance explicitly via -s / I3SOCK.
      i3sock=""
      tries=0
      while [ $tries -lt 50 ]; do
        for s in "$xdg"/i3/ipc-socket.*; do
          [ -S "$s" ] && i3sock="$s" && break
        done
        [ -n "$i3sock" ] && env DISPLAY="$disp" I3SOCK="$i3sock" i3-msg -t get_version >/dev/null 2>&1 && break
        kill -0 "$I3_PID" 2>/dev/null || break
        sleep 0.1; tries=$((tries + 1))
      done
      if [ -z "$i3sock" ] || ! env DISPLAY="$disp" I3SOCK="$i3sock" i3-msg -t get_version >/dev/null 2>&1; then
        skip "C i3 did not come up (i3.log: $(tr '\n' ' ' < "$TMP/xcase/i3.log" 2>/dev/null | cut -c1-200))"; return
      fi

      xdo() { env DISPLAY="$disp" XDG_RUNTIME_DIR="$xdg" xdotool "$@"; }
      DISPLAY="$disp" xterm >/dev/null 2>&1 &
      XTERM_PIDS="$!"
      sleep 0.5
      xdo search --class xterm windowactivate >/dev/null 2>&1 || true

      STATE="$xstate"; LOG="$xlog"
      # Scroll_Lock (keyd voice layer maps Caps+Esc to Scroll_Lock) must reach
      # `voice-dictate cancel` through the isolated i3 binding.
      xdo key Scroll_Lock
      tries=0
      while [ $tries -lt 30 ] && ! grep -Fxq cancel "$xlog" 2>/dev/null; do
        sleep 0.1; tries=$((tries + 1))
      done
      if grep -Fxq cancel "$xlog" 2>/dev/null; then
        ok "C Scroll_Lock key triggers voice-dictate cancel via i3 binding"
      else
        bad "C Scroll_Lock key triggers voice-dictate cancel via i3 binding (log: $(cat "$xlog" 2>/dev/null | tr '\n' ' '))"
      fi

      env DISPLAY="$disp" I3SOCK="$i3sock" i3-msg exit >/dev/null 2>&1 || true
    }
    xinteg
  else
    skip "C Xvfb/i3/xdotool/xterm not all available"
  fi
fi

printf 'voice-dictate-hotkey: %d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  echo "verify-voice-dictate-hotkey: FAILED" >&2
  exit 1
fi
echo "verify-voice-dictate-hotkey: all ok"
