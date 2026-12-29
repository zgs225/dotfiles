#!/usr/bin/env bash
# verify-voice-dictate.sh — static + isolated checks for ASR three-layer mgmt.
# Never touches real ~/.local/share/voice-dictate, never downloads/builds.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail=0
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }

bash -n "$ROOT/dot_local/bin/executable_voice-dictate-install.sh" && ok install_syntax || bad install_syntax
bash -n "$ROOT/dot_local/bin/executable_voice-dictate" && ok vd_syntax || bad vd_syntax
grep -q 'Manual only; never run from .chezmoiscripts' "$ROOT/dot_local/bin/executable_voice-dictate-install.sh" && ok install_header || bad install_header
grep -q 'fcdf11ce393741db1bf7a84c9d3b6d74c6684866' "$ROOT/dot_local/bin/executable_voice-dictate-install.sh" && ok pin_commit || bad pin_commit
grep -q 'b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f' "$ROOT/dot_local/bin/executable_voice-dictate-install.sh" && ok pin_q5_sha || bad pin_q5_sha
grep -q 'Nano Q5_K_M' "$ROOT/dot_config/i3/config.tmpl" && ok i3_comment || bad i3_comment
if grep -q 'Nano Q8_0' "$ROOT/dot_config/i3/config.tmpl"; then bad i3_comment_stale; else ok i3_no_stale; fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/base/transcribe.cpp/build/bin" "$TMP/base/models" "$TMP/state" "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/base/transcribe.cpp/build/bin/transcribe-cli"; chmod +x "$TMP/base/transcribe.cpp/build/bin/transcribe-cli"
printf 'model' > "$TMP/base/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf"
printf 'wav' > "$TMP/in.wav"
cat > "$TMP/bin/notify-send" <<'EOF'
#!/bin/sh
printf 'notify\n' >> "$NOTIFY_COUNT"
EOF
chmod +x "$TMP/bin/notify-send"; : > "$TMP/notify.count"

# warn script: rendered via chezmoi template
chezmoi execute-template < "$ROOT/.chezmoiscripts/linux/run_after_warn-voice-dictate-missing.sh.tmpl" > "$TMP/warn.sh" 2>/dev/null \
  && bash -n "$TMP/warn.sh" && ok warn_syntax || bad warn_syntax
out="$(VD_BASE="$TMP/nope" sh "$TMP/warn.sh" 2>&1)"; rc=$?
{ [ $rc -eq 0 ] && printf '%s' "$out" | grep -q 'voice-dictate-install.sh'; } && ok warn_missing || bad warn_missing
out="$(VD_BASE="$TMP/base" sh "$TMP/warn.sh" 2>&1)"; rc=$?
{ [ $rc -eq 0 ] && [ -z "$out" ]; } && ok warn_silent_when_present || bad warn_silent_when_present

VD="$ROOT/dot_local/bin/executable_voice-dictate"
run_vd() { # $1=ttl
  env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP/home" VD_BIN="$TMP/nope/transcribe-cli" \
    VD_MODEL="$TMP/nope/model.gguf" VD_STATE_DIR="$TMP/state" VD_MISSING_WARN_TTL="$1" \
    NOTIFY_COUNT="$TMP/notify.count" bash "$VD" dry "$TMP/in.wav" 2>&1
}
mkdir -p "$TMP/home"
out="$(run_vd 604800)"; rc=$?
{ [ $rc -ne 0 ] && printf '%s' "$out" | grep -q '缺二进制' && printf '%s' "$out" | grep -q 'voice-dictate-install.sh' && [ -f "$TMP/state/asr-missing.marker" ] && [ -f "$TMP/state/preview.json" ]; } \
  && ok precheck_missing_marker_preview || bad precheck_missing_marker_preview
grep -q '"state": "error"' "$TMP/state/preview.json" && ok preview_error_state || bad preview_error_state
c1="$(wc -l < "$TMP/notify.count")"
run_vd 604800 >/dev/null 2>&1; c2="$(wc -l < "$TMP/notify.count")"
[ "$c1" = 1 ] && [ "$c2" = 1 ] && ok ttl_throttles_second || bad ttl_throttles_second
run_vd 0 >/dev/null 2>&1; c3="$(wc -l < "$TMP/notify.count")"
[ "$c3" = 2 ] && ok ttl_zero_every_time || bad ttl_zero_every_time
# no ffmpeg/helper started: no recording.pid
[ ! -f "$TMP/state/recording.pid" ] && ok no_recording_started || bad recording_started

# install --check read-only on fake base (no files created)
before="$(find "$TMP/base" -type f -printf '%p %T@\n' 2>/dev/null | sort)"
out="$(VD_BASE="$TMP/base" bash "$ROOT/dot_local/bin/executable_voice-dictate-install.sh" --check 2>&1)"; rc=$?
after="$(find "$TMP/base" -type f -printf '%p %T@\n' 2>/dev/null | sort)"
{ [ $rc -eq 0 ] && printf '%s' "$out" | grep -q 'BASE' && [ "$before" = "$after" ]; } && ok check_readonly_fake || bad check_readonly_fake

if [ $fail -ne 0 ]; then echo "verify-voice-dictate: FAILED" >&2; exit 1; fi
echo "verify-voice-dictate: all ok"
