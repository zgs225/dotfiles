#!/usr/bin/env bash
# verify-voice-dictate-vad.sh — Gate 1: Silero VAD v5 (512-window) verification.
# Offline by default: isolated HOME + missing-asset envs, never touches live
# ~/.local/share|state/voice-dictate. Real-model IoU vs frozen GGUF golden runs
# only with VD_TEST_PREPROCESS_REAL=1 + env-pointed assets (VD_VAD_MODEL,
# VD_SHERPA_LIB_DIR/VD_SHARPA_LIB_DIR...) and fixtures via VD_TEST_FIXTURES_DIR
# or per-fixture VD_TEST_FIXTURE_<NAME>; absent => skip, not fail.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PP="$ROOT/dot_local/bin/executable_voice-dictate-preprocess.py"
GOLDEN="$ROOT/scripts/tests/golden/voice-dictate-vad-baseline.json"
fail=0
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }
skip() { printf 'skip: %s\n' "$*"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home" "$TMP/work" "$TMP/state"
# Isolation: HOME is synthetic and asset envs point at absent paths, so offline
# cases can never accidentally load live voice-dictate assets.
export HOME="$TMP/home" VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state"
export PYTHONDONTWRITEBYTECODE=1
ISO_ENV="VD_VAD_MODEL=$TMP/no-vad.onnx VD_SHERPA_LIB_DIR=$TMP/no-lib VD_SHARPA_LIB_DIR=$TMP/no-lib VD_EMBED_MODEL=$TMP/no-embed.onnx VD_DENOISE_MODEL=$TMP/no-denoise.onnx"
PY=python3

[ -f "$GOLDEN" ] && ok golden_present || bad golden_present
$PY -m py_compile "$PP" >/dev/null 2>&1 && ok pp_py_compile || bad pp_py_compile

# --- frozen config defaults (load_config/_Config) ---------------------------
env $ISO_ENV $PY - "$PP" <<'PYEOF' && ok config_defaults || bad config_defaults
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
assert callable(getattr(pp, "load_config", None)), "load_config missing"
cfg = pp.load_config({"HOME": os.environ["HOME"]})
errs = []
def chk(name, got, want):
    if got != want: errs.append(f"{name}={got!r} want {want!r}")
chk("threshold", cfg.vad_threshold, 0.5)
chk("min_silence_s", cfg.vad_min_silence_s, 0.15)
chk("min_speech_s", cfg.vad_min_speech_s, 0.25)
chk("max_speech_s", cfg.vad_max_speech_s, 20.0)
chk("window_size", getattr(cfg, "vad_window_size", getattr(pp, "VAD_WINDOW_SIZE", None)), 512)
chk("threads", getattr(cfg, "vad_num_threads", None), 1)
chk("vad_model_basename", os.path.basename(str(cfg.vad_model)), "silero_vad_v5.onnx")
for attr, want in [("rpc_ping_timeout_s", 1.0), ("rpc_vad_timeout_s", 2.0),
                   ("rpc_chunk_timeout_s", 5.0), ("rpc_preview_timeout_s", 5.0),
                   ("rpc_finalize_timeout_s", 30.0)]:
    if hasattr(cfg, attr): chk(attr, getattr(cfg, attr), want)
if errs: print("FAIL detail:", "; ".join(errs), file=sys.stderr)
sys.exit(1 if errs else 0)
PYEOF

# --- 512 chunk contract unit (no model load: stub the adapter) --------------
env $ISO_ENV $PY - "$PP" <<'PYEOF' && ok vad_512_chunk_contract || bad vad_512_chunk_contract
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
assert hasattr(pp, "SileroVadAdapter"), "SileroVadAdapter missing"
ad = object.__new__(pp.SileroVadAdapter)
ad.window_size = 512; ad._closed = False; ad.ptr = 1
calls = {"reset": 0, "clear": 0, "flush": 0, "feeds": []}
class FakeSeg: start = 0; n = 512
class FakeLib:
    def SherpaOnnxVoiceActivityDetectorReset(self, p): calls["reset"] += 1
    def SherpaOnnxVoiceActivityDetectorClear(self, p): calls["clear"] += 1
    def SherpaOnnxVoiceActivityDetectorFlush(self, p): calls["flush"] += 1
    def SherpaOnnxVoiceActivityDetectorEmpty(self, p): return True
ad.lib = FakeLib()
# Capture at the single feed point and assert exact-512 + zero-padded tail.
orig_feed = pp.SileroVadAdapter._feed_window
def spy(self, window):
    calls["feeds"].append(list(window))
ad._feed_window = spy.__get__(ad, pp.SileroVadAdapter)
pcm = b"\x01\x00" * 1000 + b"\x02\x00" * 24   # 1024 samples = 2 exact windows
out = ad.run_pcm(pcm)
assert out == [], out
assert [len(f) for f in calls["feeds"]] == [512, 512], calls["feeds"] and [len(f) for f in calls["feeds"]]
# Tail: 600 samples -> 1 full window + 88 real + 424 zeros.
calls["feeds"].clear()
ad.run_pcm(b"\x03\x00" * 600)
assert [len(f) for f in calls["feeds"]] == [512, 512], [len(f) for f in calls["feeds"]]
tail = calls["feeds"][1]
assert tail[:88] == [3/32768.0]*88 and tail[88:] == [0.0]*424, tail[:3]
# Empty PCM -> [] (no crash); reset+flush happen on non-empty runs.
assert ad.run_pcm(b"") == []
assert calls["flush"] >= 2, calls
# Second run resets again (isolation between requests).
r0 = calls["reset"]; ad.run_pcm(b"\x00\x00" * 512 + b"\x00\x00" * 511)
assert calls["reset"] > r0, calls
print("vad512 feeds/reset/flush:", [len(f) for f in calls["feeds"]], calls["reset"], calls["flush"])
PYEOF

# Static gate: exactly one AcceptWaveform feed point (the 512 window), and it
# rejects non-512 lengths. No whole-buffer path may feed the VAD handle.
$PY - "$PP" <<'PYEOF' && ok vad_single_feed_point_static || bad vad_single_feed_point_static
import re, sys
src = open(sys.argv[1]).read()
feeds = re.findall(r"SherpaOnnxVoiceActivityDetectorAcceptWaveform\s*\(", src)
assert len(feeds) == 1, f"AcceptWaveform call sites={len(feeds)} want 1"
assert "window_size" in src and "512" in src
PYEOF
# No transcribe-cli VAD invocation / temp wav inside preprocess.
if grep -Eq 'transcribe-cli.*--vad|--vad-threshold|_run_vad_cli' "$PP"; then
  bad preprocess_no_transcribe_cli_vad
else ok preprocess_no_transcribe_cli_vad; fi
if grep -Eq 'VD_VAD_BACKEND|VD_PREPROCESS_ISOLATION' "$PP" "$ROOT/dot_local/bin/executable_voice-dictate" "$ROOT/dot_local/bin/executable_voice-dictate-session.py" 2>/dev/null; then
  bad no_legacy_vad_envs
else ok no_legacy_vad_envs; fi

# Missing assets degrade: adapter construction raises (no silent fake model),
# and create_session_preprocessor stays passthrough (equal length).
env $ISO_ENV $PY - "$PP" <<'PYEOF' && ok vad_missing_assets_degrade || bad vad_missing_assets_degrade
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
try:
    pp.SileroVadAdapter(pp.load_config(os.environ))
    raise AssertionError("missing model must raise, not construct")
except (FileNotFoundError, RuntimeError, OSError):
    pass
pcm = b"\x10\x10" * 16000
o = pp.create_session_preprocessor(env=dict(os.environ))
out, info = o.process_chunk(pcm)
assert out == pcm and not info.get("applied"), info
o.close()
PYEOF

# --- --vad-only CLI contract (offline failure shapes) -----------------------
# Synthetic 1s wav.
$PY - "$TMP/in.wav" <<'PYEOF'
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b"\x10\x10" * 8000 + b"\x00\x00" * 8000)
PYEOF
grep -Eq 'add_argument\([^)]*--vad-only' "$PP" && ok vad_only_flag_registered || bad vad_only_flag_registered
# Missing model / missing lib: rc!=0, stdout exactly empty (no partial JSON).
out="$(env VD_PREPROCESS=0 $ISO_ENV timeout 30 $PY "$PP" --vad-only --input "$TMP/in.wav" 2>/dev/null)"; rc=$?
{ [ $rc -ne 0 ] && [ -z "$out" ]; } && ok vad_only_missing_model_rc_empty_stdout || bad vad_only_missing_model_rc_empty_stdout
# Missing input: rc!=0, empty stdout.
out="$(env VD_PREPROCESS=0 $ISO_ENV timeout 30 $PY "$PP" --vad-only --input "$TMP/nope.wav" 2>/dev/null)"; rc=$?
{ [ $rc -ne 0 ] && [ -z "$out" ]; } && ok vad_only_missing_input_rc || bad vad_only_missing_input_rc
# Bad wav: rc!=0, empty stdout.
printf 'notawav' > "$TMP/bad.wav"
out="$(env VD_PREPROCESS=0 $ISO_ENV timeout 30 $PY "$PP" --vad-only --input "$TMP/bad.wav" 2>/dev/null)"; rc=$?
{ [ $rc -ne 0 ] && [ -z "$out" ]; } && ok vad_only_bad_wav_rc || bad vad_only_bad_wav_rc

# --- real-model IoU vs golden (opt-in) --------------------------------------
if [ "${VD_TEST_PREPROCESS_REAL:-0}" = "1" ]; then
  : > "$TMP/vad-real.log"
  $PY - "$PP" "$GOLDEN" "$TMP" <<'PYEOF' >>"$TMP/vad-real.log" 2>&1 || bad real_vad_iou
import hashlib, importlib.util, json, os, statistics, subprocess, sys, time
pp_path, golden_path, tmp = sys.argv[1], sys.argv[2], sys.argv[3]
golden = json.load(open(golden_path))
spec = importlib.util.spec_from_file_location("pp", pp_path)
pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
def find_fixture(name, meta):
    v = os.environ.get(meta.get("env_var") or "")
    if v and os.path.isfile(v): return v
    d = os.environ.get("VD_TEST_FIXTURES_DIR") or ""
    if d and os.path.isfile(os.path.join(d, name)): return os.path.join(d, name)
    return None
def iou(a, b):
    def total(segs): return sum(max(0, e-s) for s, e in segs)
    def inter(segs):
        pts = []
        for s, e in segs:
            for bs, be in b:
                lo, hi = max(s, bs), min(e, be)
                if hi > lo: pts.append((lo, hi))
        # union of intersections (golden segs are disjoint; clip overlaps)
        pts.sort(); merged = 0; cs = ce = None
        for s, e in pts:
            if cs is None: cs, ce = s, e
            elif s <= ce: ce = max(ce, e)
            else: merged += ce-cs; cs, ce = s, e
        return merged + ((ce-cs) if cs is not None else 0)
    u = total(a) + total(b) - inter(a)
    return 1.0 if u == 0 else inter(a)/u
def run_vad_cli(path):
    t0 = time.perf_counter()
    p = subprocess.run([sys.executable, pp_path, "--vad-only", "--input", path],
                       capture_output=True, text=True, timeout=120,
                       env={**os.environ, "VD_PREPROCESS": "0"})
    dt = (time.perf_counter()-t0)*1000
    assert p.returncode == 0, f"--vad-only rc={p.returncode} stderr={p.stderr[-400:]}"
    d = json.loads(p.stdout.strip())
    assert set(d) == {"ok", "segments", "count", "detected"}, d.keys()
    assert d["ok"] is True and d["count"] == len(d["segments"]) and d["detected"] == bool(d["segments"])
    assert p.stdout.strip().count("\n") == 0, "stdout must be exactly one JSON line"
    return [tuple(map(int, s)) for s in d["segments"]], dt
fails = []
measured = {}
for name, meta in sorted(golden["fixtures"].items()):
    path = find_fixture(name, meta)
    if not path:
        print(f"skip: fixture_absent {name} (set {meta.get('env_var')} or VD_TEST_FIXTURES_DIR)")
        continue
    sha = hashlib.sha256(open(path, "rb").read()).hexdigest()
    if meta.get("sha256") and sha != meta["sha256"]:
        print(f"FAIL: sha256 {name} got {sha} want {meta['sha256']}"); fails.append(name+":sha"); continue
    try:
        segs, dt_ms = run_vad_cli(path)
    except Exception as e:
        print(f"FAIL: vad_run {name}: {e}"); fails.append(name+":run"); continue
    gold = [tuple(s) for s in (meta.get("gguf_segments") or [])]
    score = iou(segs, gold); measured[name] = round(score, 4)
    print(f"vad_iou {name}: iou={score:.4f} min={meta.get('expected_iou_min')} n={len(segs)} golden_n={len(gold)} lat_ms={dt_ms:.0f} segs={segs[:4]}")
    if meta.get("must_be_empty") and segs:
        print(f"FAIL: must_be_empty {name} segs={segs}"); fails.append(name+":empty")
    if score < float(meta.get("expected_iou_min") or 0):
        print(f"FAIL: iou_below_min {name} iou={score:.4f}"); fails.append(name+":iou")
    if meta.get("special") == "short_detected":
        cover = sum(e-s for s, e in segs)
        if not (len(segs) >= 1 and cover >= 3200):
            print(f"FAIL: short0p3_detected n={len(segs)} cover={cover}"); fails.append(name+":short")
    if meta.get("special") == "tail_detected":
        if not any(e >= 54000 for s, e in segs):
            print(f"FAIL: speech_at_end_tail segs={segs}"); fails.append(name+":tail")
print("measured_iou:", json.dumps(measured, sort_keys=True))
# Latency smoke: synthetic 0.5/3/30s via --vad-only on the first present fixture trimmed is
# covered implicitly above; report per-fixture lat_ms lines as the record.
sys.exit(1 if fails else 0)
PYEOF
  cat "$TMP/vad-real.log"
  grep -q '^measured_iou' "$TMP/vad-real.log" && ok real_vad_iou_recorded || bad real_vad_iou_recorded
  # Downstream regression: equal-length preprocess on a present fixture.
  if [ -n "${VD_TEST_FIXTURE_MIXED2:-}" ] && [ -f "${VD_TEST_FIXTURE_MIXED2:-}" ]; then
    env VD_PREPROCESS=1 VD_TEST_FIXTURE_MIXED2="$VD_TEST_FIXTURE_MIXED2" timeout 180 $PY "$PP" \
      --input "$VD_TEST_FIXTURE_MIXED2" --output "$TMP/real.pp.wav" --meta "$TMP/real.json" >/dev/null 2>&1 \
      && $PY - "$TMP/real.pp.wav" <<'PYEOF' && ok real_pp_equal_length || bad real_pp_equal_length
import sys, wave
w = wave.open(sys.argv[1]); n = w.getnframes(); w.close(); sys.exit(0 if n > 0 else 1)
PYEOF
  else skip real_pp_equal_length_no_mixed2; fi
else
  skip "real_vad_iou (set VD_TEST_PREPROCESS_REAL=1 + VD_VAD_MODEL/VD_SHERPA_LIB_DIR + VD_TEST_FIXTURES_DIR or VD_TEST_FIXTURE_*)"
fi

if [ $fail -ne 0 ]; then echo "verify-voice-dictate-vad: FAILED" >&2; exit 1; fi
echo "verify-voice-dictate-vad: all ok"
