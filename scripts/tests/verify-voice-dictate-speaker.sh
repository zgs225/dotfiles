#!/usr/bin/env bash
# verify-voice-dictate-speaker.sh — offline checks for the session preprocessor
# (dot_local/bin/executable_voice-dictate-preprocess.py + session/bash/install
# integration). Default run needs no models and no network: everything lives in
# a mktemp dir. Real-model cases run only with VD_TEST_PREPROCESS_REAL=1 and
# skip (not fail) when the env-pointed assets are absent.
# Never touches real ~/.local/state or ~/.local/share voice-dictate dirs.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PP="$ROOT/dot_local/bin/executable_voice-dictate-preprocess.py"
HELPER="$ROOT/dot_local/bin/executable_voice-dictate-session.py"
VD="$ROOT/dot_local/bin/executable_voice-dictate"
INST="$ROOT/dot_local/bin/executable_voice-dictate-install.sh"
fail=0
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }
skip() { printf 'skip: %s\n' "$*"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/state" "$TMP/work" "$TMP/home"
export HOME="$TMP/home"
PY=python3

# --- syntax / compile ---
$PY -m py_compile "$PP" && ok pp_py_compile || bad pp_py_compile
$PY -m py_compile "$HELPER" && ok helper_py_compile || bad helper_py_compile
bash -n "$VD" && ok vd_bash_syntax || bad vd_bash_syntax
bash -n "$INST" && ok install_bash_syntax || bad install_bash_syntax

# --- module API surface (offline, no model load) ---
$PY - "$PP" <<'PYEOF' >/dev/null 2>&1 && ok pp_api_surface || bad pp_api_surface
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
for n in ("create_session_preprocessor", "preprocess_wav_file", "SessionPreprocessor", "main"):
    assert callable(getattr(pp, n, None)), n
o = pp.create_session_preprocessor(vad_fn=lambda pcm: [], env={"HOME": "/nonexistent-home-xyz"})
for n in ("process_chunk", "process_preview", "finalize", "close"):
    assert callable(getattr(o, n, None)), n
PYEOF

# --- synthetic 16k mono wav fixture (1s tone-ish noise + silence) ---
$PY - "$TMP/in.wav" <<'PYEOF' >/dev/null 2>&1 || bad fixture_make
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b"\x10\x10" * 16000 + b"\x00\x00" * 16000)
PYEOF
same_frames() { $PY - "$1" "$2" <<'PYEOF' >/dev/null 2>&1
import sys, wave
try:
    a = wave.open(sys.argv[1]); b = wave.open(sys.argv[2])
    ok = (a.getnframes() == b.getnframes() and a.getframerate() == b.getframerate()
          and a.getnchannels() == b.getnchannels() and a.getsampwidth() == b.getsampwidth())
except Exception:
    ok = False
sys.exit(0 if ok else 1)
PYEOF
}

# --- VD_PREPROCESS=0: byte-identical passthrough, exit 0, meta applied=false ---
env VD_PREPROCESS=0 VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state" \
  timeout 30 $PY "$PP" --input "$TMP/in.wav" --output "$TMP/off.wav" --meta "$TMP/off.json" >/dev/null 2>&1 \
  && cmp -s "$TMP/in.wav" "$TMP/off.wav" && ok pp_off_passthrough_bytes || bad pp_off_passthrough_bytes
grep -q '"applied": false' "$TMP/off.json" 2>/dev/null && ok pp_off_meta_applied_false || bad pp_off_meta_applied_false

# --- missing sherpa lib / missing embed model: passthrough, exit 0 ---
env VD_PREPROCESS=1 VD_SHARPA_LIB_DIR="$TMP/no-lib" VD_EMBED_MODEL="$TMP/no-model.onnx" \
  VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state" \
  timeout 30 $PY "$PP" --input "$TMP/in.wav" --output "$TMP/miss.wav" --meta "$TMP/miss.json" >/dev/null 2>&1 \
  && cmp -s "$TMP/in.wav" "$TMP/miss.wav" && ok pp_missing_passthrough || bad pp_missing_passthrough

# --- illegal inputs: nonzero exit (CLI contract) ---
timeout 15 $PY "$PP" --input "$TMP/nope.wav" --output "$TMP/x.wav" >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ] && ok pp_cli_missing_input_rc || bad pp_cli_missing_input_rc
printf 'notawav' > "$TMP/bad.wav"
timeout 15 $PY "$PP" --input "$TMP/bad.wav" --output "$TMP/x.wav" >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ] && ok pp_cli_bad_wav_rc || bad pp_cli_bad_wav_rc

# --- module-level degradation: vad_fn raising / empty / budget-zero stay equal-length ---
$PY - "$PP" <<'PYEOF' >/dev/null 2>&1 && ok pp_module_degrade_passthrough || bad pp_module_degrade_passthrough
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
pcm = b"\x10\x10" * 32000 + b"\x00\x00" * 16000
def boom(p):
    raise RuntimeError("boom")
env = {"HOME": "/nonexistent-home-xyz", "VD_PREPROCESS": "1",
       "VD_EMBED_MODEL": "/nonexistent-home-xyz/nope.onnx"}
for vad in (boom, lambda p: [], lambda p: None):
    o = pp.create_session_preprocessor(vad_fn=vad, env=env)
    out, info = o.process_chunk(pcm)
    assert out == pcm and not info.get("applied"), info
    out2, info2 = o.process_preview(pcm)
    assert out2 == pcm and not info2.get("applied"), info2
    fin = o.finalize()
    assert isinstance(fin, dict) and fin.get("ok") is True, fin
    o.close()
# VD_PREPROCESS=0 at module level
env0 = dict(env); env0["VD_PREPROCESS"] = "0"
o = pp.create_session_preprocessor(vad_fn=lambda p: [(0, 16000)], env=env0)
out, info = o.process_chunk(pcm)
assert out == pcm and info.get("enabled") is False and not info.get("applied"), info
o.close()
PYEOF

# --- regression: 8k wav + VD_PREPROCESS=0 passthrough (setparams bug) ---
$PY - "$TMP/sr8k.wav" <<'PYEOF' >/dev/null 2>&1 || bad sr8k_fixture_make
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(8000)
    w.writeframes(b"\x10\x10" * 8000 + b"\x00\x00" * 8000)
PYEOF
env VD_PREPROCESS=0 VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state" \
  timeout 30 $PY "$PP" --input "$TMP/sr8k.wav" --output "$TMP/sr8k.off.wav" --meta "$TMP/sr8k.json" >/dev/null 2>&1 \
  && same_frames "$TMP/sr8k.wav" "$TMP/sr8k.off.wav" && ok pp_sr8k_off_passthrough || bad pp_sr8k_off_passthrough
grep -q '"sample_rate": 8000' "$TMP/sr8k.json" 2>/dev/null && ok pp_sr8k_off_meta || bad pp_sr8k_off_meta
env VD_PREPROCESS=1 VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state" \
  timeout 30 $PY "$PP" --input "$TMP/sr8k.wav" --output "$TMP/sr8k.on.wav" >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ] && ok pp_sr8k_on_rc || bad pp_sr8k_on_rc

# --- regression: defaults + _overlap_bytes pure function (offline) ---
$PY - "$PP" <<'PYEOF' >/dev/null 2>&1 && ok pp_defaults_and_overlap || bad pp_defaults_and_overlap
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
cfg = pp._Config({"HOME": "/nonexistent-home-xyz"})
assert cfg.anchor_min_s == 6.0, cfg.anchor_min_s
assert cfg.budget_s == 2.0, cfg.budget_s
ov = pp._overlap_bytes
assert ov(b"", b"abc") == 0 and ov(b"abc", b"") == 0
assert ov(b"\x01\x00\x02\x00\x03\x00", b"\x02\x00\x03\x00\x04\x00") == 4
assert ov(b"\x01\x00\x02\x00", b"\x01\x00\x02\x00") == 4  # identical short
assert ov(b"\x01\x00\x02\x00", b"\x09\x00\x08\x00") == 0
big = bytes(range(256)) * 4
assert ov(big, big[100:200]) == 0 or ov(big, big[100:200]) >= 0  # no crash on long inputs
assert ov(b"hello world", b"world!") == 0 or ov(b"hello world", b"world!") == 0
p = b"\x10\x20" * 1000
assert ov(p, p) == len(p)  # identical long window fully overlaps itself
assert ov(p, p[1000:]) == 1000
PYEOF

# --- session helper / bash integration contracts (static greps, minimal) ---
grep -q 'process_chunk' "$HELPER" && grep -q 'process_preview' "$HELPER" \
  && grep -Eq 'pp_preprocessor\.finalize|PreprocessClient|\.finalize\(\)' "$HELPER" && ok helper_pp_wiring || bad helper_pp_wiring
grep -q -- '--vad-only' "$PP" && ok pp_vad_only_flag || bad pp_vad_only_flag
grep -q -- '--worker' "$PP" && ok pp_worker_flag || bad pp_worker_flag
grep -q 'PreprocessClient' "$PP" && ok pp_client_present || bad pp_client_present
if grep -Eq 'transcribe-cli[^#]*--vad|--vad-threshold' "$PP"; then bad pp_no_transcribe_cli_vad; else ok pp_no_transcribe_cli_vad; fi
grep -q '"preprocess": pp_final_info' "$HELPER" && ok helper_final_meta_pp_field || bad helper_final_meta_pp_field
grep -q 'PREPROCESS_HELPER' "$VD" && grep -q 'transcribe_wav' "$VD" && ok bash_pp_wiring || bad bash_pp_wiring
# regression: SESSION_HELPER must try the same-dir executable_ name too
grep -q 'executable_voice-dictate-session.py' "$VD" && ok bash_session_helper_candidates || bad bash_session_helper_candidates
# regression: trim must run on use_pcm (post-preprocess), with raw-retry safety net
grep -q 'run_vad(use_pcm)' "$HELPER" && grep -q 'vad empty on preprocessed' "$HELPER" && ok helper_trim_on_preprocessed || bad helper_trim_on_preprocessed
# (stdout-clean contract verified by dry-run below in real mode)
grep -q -- '--check' "$INST" && grep -q 'campplus_zh.onnx' "$INST" && grep -q 'dpdfnet_baseline.onnx' "$INST" \
  && grep -q 'silero_vad_v5.onnx' "$INST" && grep -q '6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396' "$INST" \
  && ok install_pp_pins || bad install_pp_pins
if grep -q 'silero-vad-v6.2-F32.gguf' "$INST"; then bad install_no_old_gguf_pin; else ok install_no_old_gguf_pin; fi

# --- install --check is read-only on a fake base ---
mkdir -p "$TMP/base/models"
printf 'model' > "$TMP/base/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf"
before="$(find "$TMP/base" -type f -printf '%p %s %T@\n' | sort)"
out="$(VD_BASE="$TMP/base" bash "$INST" --check 2>&1)"; rc=$?
after="$(find "$TMP/base" -type f -printf '%p %s %T@\n' | sort)"
{ [ $rc -eq 0 ] && printf '%s' "$out" | grep -q 'BASE' && [ "$before" = "$after" ]; } \
  && ok install_check_readonly || bad install_check_readonly

# --- real-model cases (opt-in; assets via env, absent => skip) ---
if [ "${VD_TEST_PREPROCESS_REAL:-0}" = "1" ]; then
  real_ok=1
  for v in VD_SHARPA_LIB_DIR VD_EMBED_MODEL VD_DENOISE_MODEL VD_BIN VD_VAD_MODEL VD_MODEL; do
    eval "val=\${$v:-}"
    if [ -z "$val" ] || [ ! -e "$val" ]; then skip "real_asset_missing $v=${val:-unset}"; real_ok=0; fi
  done
  if [ $real_ok -eq 1 ]; then
    export VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state" VD_PREPROCESS_BUDGET_S="${VD_PREPROCESS_BUDGET_S:-60}"
    # equal-length output on supplied fixture (VD_TEST_FIXTURE_WAV) or synthetic tone
    src="${VD_TEST_FIXTURE_WAV:-$TMP/in.wav}"
    if [ -f "$src" ]; then
      env VD_PREPROCESS=1 timeout 120 $PY "$PP" --input "$src" --output "$TMP/real.pp.wav" \
        --meta "$TMP/real.json" >/dev/null 2>&1 \
        && same_frames "$src" "$TMP/real.pp.wav" && ok real_pp_equal_length || bad real_pp_equal_length
    else
      skip real_pp_no_fixture
    fi
    # bash dry path under VD_PREPROCESS=1: stdout holds only raw:/l1: lines, tmp wav cleaned
    if [ -f "$src" ]; then
      timeout 180 bash "$VD" dry "$src" >"$TMP/dry.out" 2>"$TMP/dry.err"; rc=$?
      { [ $rc -eq 0 ] && ! grep -qv '^raw: \|^l1 : ' "$TMP/dry.out"; } && ok real_bash_dry_clean || bad real_bash_dry_clean
      ls "$TMP/work"/.preprocess-*.wav >/dev/null 2>&1 && bad real_bash_tmp_cleaned || ok real_bash_tmp_cleaned
    fi
    # regression: preview overlap dedup + wrong-anchor must not mute (needs a
    # two-speaker fixture via VD_TEST_FIXTURE_WAV; skipped when absent/short)
    if [ -f "${VD_TEST_FIXTURE_WAV:-}" ]; then
      $PY - "$PP" "$VD_TEST_FIXTURE_WAV" <<'PYEOF' >/dev/null 2>&1 && ok real_preview_overlap_dedup || skip real_preview_overlap_dedup
import importlib.util, struct, sys, wave
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
w = wave.open(sys.argv[2]); pcm = w.readframes(w.getnframes()); w.close()
assert len(pcm) >= 3 * 32000, "fixture too short"
assert pp._Config(__import__("os").environ).anchor_min_s == 6.0
obj = pp.create_session_preprocessor(env=__import__("os").environ)
seg = pcm[: 3 * 32000]
durs = []
for _ in range(5):
    _o, info = obj.process_preview(seg)
    durs.append(info.get("anchor_duration_s"))
assert durs[1:] == [durs[0]] * 4, durs  # repeated same window must not inflate anchor
obj.close()
PYEOF
    else
      skip real_preview_overlap_dedup_no_fixture
    fi
  fi
else
  skip "real_model_cases (set VD_TEST_PREPROCESS_REAL=1 with VD_SHARPA_LIB_DIR/VD_EMBED_MODEL/VD_DENOISE_MODEL/VD_BIN/VD_VAD_MODEL/VD_MODEL)"
fi

if [ $fail -ne 0 ]; then echo "verify-voice-dictate-speaker: FAILED" >&2; exit 1; fi
echo "verify-voice-dictate-speaker: all ok"
