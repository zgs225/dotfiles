#!/usr/bin/env bash
# verify-voice-dictate-waveform.sh — plan C pill waveform regression tests.
# Offline & isolated: synthetic WAV via python stdlib wave + ffmpeg -re through
# the session helper's VD_INPUT_FILE hook, and pure-function checks of the
# rendered dictate collector. Only /tmp mktemp state is used (VD_STATE_DIR /
# VD_WORK_DIR / VD_INPUT_FILE point there); never touches live
# ~/.local/state/voice-dictate, ~/.config/eww, the live eww daemon, a real
# microphone, a real model, or the network.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail=0
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }

for cmd in python3 ffmpeg chezmoi; do
  command -v "$cmd" >/dev/null 2>&1 && ok "tool_$cmd" || bad "tool_$cmd"
done
[ $fail -ne 0 ] && { echo "verify-voice-dictate-waveform: FAILED (missing tools)" >&2; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/state" "$TMP/work" "$TMP/coll" "$TMP/state-coll"

# --- static: templates render at the 168 frame; SCSS stays pure ASCII ------
export CHEZMOI_SCALE=168
render_ok=1
chezmoi --source "$ROOT" execute-template < "$ROOT/dot_config/eww/ewwstate/collectors/dictate.py.tmpl" \
  > "$TMP/coll/dictate.py" 2>"$TMP/coll.err" || render_ok=0
chezmoi --source "$ROOT" execute-template < "$ROOT/dot_config/eww/components/dictation.yuck.tmpl" \
  > "$TMP/dictation.yuck" 2>"$TMP/yuck.err" || render_ok=0
chezmoi --source "$ROOT" execute-template < "$ROOT/dot_config/eww/styles/dictation.scss.tmpl" \
  > "$TMP/dictation.scss" 2>"$TMP/scss.err" || render_ok=0
chezmoi --source "$ROOT" execute-template '{{ includeTemplate "eww-sizes" . }}' \
  > "$TMP/eww-168.raw.json" 2>"$TMP/eww.err" || render_ok=0
[ $render_ok -eq 1 ] && ok templates_render_168 || { bad templates_render_168; cat "$TMP/coll.err" "$TMP/yuck.err" "$TMP/scss.err" "$TMP/eww.err" >&2; }

# collector compiles (to a /tmp cfile, never into the repo tree)
python3 - "$TMP/coll/dictate.py" "$TMP/dictate.pyc" <<'PY' && ok collector_compile || bad collector_compile
import py_compile, sys
py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)
PY

# SCSS hard rule: pure ASCII in the source template and after rendering.
python3 - "$ROOT/dot_config/eww/styles/dictation.scss.tmpl" "$TMP/dictation.scss" <<'PY' \
  && ok scss_pure_ascii || bad scss_pure_ascii
import sys
for p in sys.argv[1:]:
    data = open(p, "rb").read()
    if any(b >= 128 for b in data):
        print(f"non-ascii byte in {p}", file=sys.stderr); sys.exit(1)
PY

# pill window + bars topic are present in the rendered yuck
{ grep -q 'defwindow dictation-pill' "$TMP/dictation.yuck" \
  && grep -q 'dictate_bars' "$TMP/dictation.yuck" \
  && grep -q 'dictation-pill' "$TMP/coll/dictate.py"; } \
  && ok pill_window_and_bars_topic || bad pill_window_and_bars_topic

# --- DPI tokens: new pill keys at 168 verbatim, scaled elsewhere -----------
CHEZMOI_SCALE=96 chezmoi --source "$ROOT" execute-template '{{ includeTemplate "eww-sizes" . }}' \
  > "$TMP/eww-96.raw.json" 2>/dev/null || bad eww_sizes_96_render
python3 - "$TMP/eww-168.raw.json" "$TMP/eww-96.raw.json" "$ROOT/scripts/tests/golden/eww-168.json" <<'PY' \
  && ok eww_pill_tokens_168_and_scaling || bad eww_pill_tokens_168_and_scaling
import json, sys
t168 = json.load(open(sys.argv[1])); t96 = json.load(open(sys.argv[2]))
expect = {"dictatePillW": 560, "dictatePillH": 68, "dictatePillRadius": 34,
          "dictatePillPadH": 18, "dictatePillPadV": 12, "dictateWaveW": 4,
          "dictateWaveGap": 3, "dictateWaveH": 28, "dictateWaveFloor": 3,
          "dictatePillTailFont": 16, "dictateSpinDot": 7}
errs = []
for k, v in expect.items():
    if t168.get(k) != v: errs.append(f"168 {k}={t168.get(k)} want {v}")
    if k not in t96: errs.append(f"96 missing {k}")
scaled = [k for k in expect if t96.get(k) != t168.get(k)]
if not scaled: errs.append("no pill token scales at 96 (all identical to 168)")
golden = json.load(open(sys.argv[3]))
for k in expect:
    if k not in golden: errs.append(f"golden eww-168 missing {k}")
for e in errs: print("FAIL detail:", e, file=sys.stderr)
sys.exit(1 if errs else 0)
PY

# --- collector pure functions (offline import, no eww calls) ---------------
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$TMP/coll:$ROOT/dot_config/eww/ewwstate" \
VD_STATE_DIR="$TMP/state-coll" python3 - "$TMP/state-coll" <<'PY' \
  && ok collector_pure_functions || bad collector_pure_functions
import json, os, sys, time
sys.path.insert(0, os.environ.get("PYCOLL", ""))
import dictate as D  # rendered collector; PYTHONPATH puts the live tree second
state_dir = sys.argv[1]
fails = []
def check(name, cond, detail=""):
    print(("ok: collector_" + name) if cond else ("FAIL: collector_" + name + " " + str(detail)))
    if not cond: fails.append(name)

# valid levels -> normalized bars; px mapping is floor..waveH linear
now = time.time()
payload = {"schema": 1, "session": "s1", "ts": now, "level": 1.0, "peak": 1.0,
           "bars": [0.0, 0.5, 1.0] + [0.0] * 9}
open(os.path.join(state_dir, "levels.json"), "w").write(json.dumps(payload))
bars = D.read_levels("s1", now)
check("read_levels_valid", bars is not None and len(bars) == 12, bars)
px = D.bars_px("recording", bars)
span = D.WAVE_H - D.WAVE_FLOOR
check("bars_px_floor_mid_peak",
      px[0] == D.WAVE_FLOOR and px[1] == D.WAVE_FLOOR + round(span * 0.5)
      and px[2] == D.WAVE_H, px[:3])
check("bars_px_starting_consumes", D.bars_px("starting", bars)[2] == D.WAVE_H)
floor = [D.WAVE_FLOOR] * 12
check("bars_px_processing_floor", D.bars_px("processing", bars) == floor)
check("bars_px_terminal_floor", D.bars_px("done", bars) == floor)
check("bars_px_none_floor", D.bars_px("recording", None) == floor)

# degradation: stale / future / wrong session / corrupt / missing / bad shape
def write(obj):
    p = os.path.join(state_dir, "levels.json")
    open(p, "w").write(obj if isinstance(obj, str) else json.dumps(obj))
base = dict(payload)
for name, obj in [
    ("stale", dict(base, ts=now - 2.0)),
    ("future", dict(base, ts=now + 2.0)),
    ("wrong_session", dict(base, session="other")),
    ("bad_schema", dict(base, schema=2)),
    ("empty_bars", dict(base, bars=[])),
    ("overlong_bars", dict(base, bars=[0.0] * 65)),
]:
    write(obj); check(f"degrade_{name}", D.read_levels("s1", now) is None)
write("{not json"); check("degrade_corrupt", D.read_levels("s1", now) is None)
os.unlink(os.path.join(state_dir, "levels.json"))
check("degrade_missing", D.read_levels("s1", now) is None)
write(dict(base, bars=[0.25] * 5))
short = D.read_levels("s1", now)
check("short_bars_left_padded", short == [0.0] * 7 + [0.25] * 5, short)
write(dict(base, bars=[0.1] * 3 + [0.5] * 12))
longb = D.read_levels("s1", now)
check("long_bars_keep_newest12", longb == [0.5] * 12, longb)
write(dict(base, bars=["x"] + [0.5] * 11))
mixed = D.read_levels("s1", now)
check("non_numeric_entry_zero", mixed is not None and mixed[0] == 0.0 and mixed[1] == 0.5, mixed)
# spectral helper may emit VD_LEVEL_BARS=16: collector keeps newest 12
write(dict(base, bars=[0.1 * i for i in range(16)]))
b16 = D.read_levels("s1", now)
check("bars16_to_12_newest", b16 is not None and len(b16) == 12 and b16[0] == 0.4 and b16[-1] == 1.0, b16)

# live_tail: whitespace collapse + truncation to last 16 chars (+ellipsis)
check("live_tail_short", D.live_tail("hello ", "world") == "hello world")
check("live_tail_collapse", D.live_tail("a  b\tc", "") == "a b c")
lt = D.live_tail("a" * 20, "b" * 20)
check("live_tail_truncated", lt == "\u2026" + "b" * 16 and len(lt) == 17, repr(lt))
d = D.derive({"state": "recording", "committed": "x" * 30, "tentative": "y", "elapsed": 65})
check("derive_live_tail", d["live_tail"] == "\u2026" + "x" * 15 + "y" and d["elapsed"] == "1:05", d)
check("derive_no_hint_field", "hint" not in d, sorted(d.keys()))
dc = D.derive({"state": "copied", "final": "hello"})
check("derive_copied_label", dc["status_label"] == "已复制，按 Ctrl+V" and dc["status_tone"] == "ochre", dc)
check("derive_done_label", D.derive({"state": "done", "final": "hi"})["status_label"] == "已上屏")
err_install = D.derive({"state": "error", "error": "ASR 未安装：缺二进制，见 ~/.local/bin/voice-dictate-install.sh"})
check("derive_error_install_label", err_install["status_label"] == "语音识别未安装" and err_install["status_tone"] == "error", err_install)
err_generic = D.derive({"state": "error", "error": "转写失败（rc=1），详见日志"})
check("derive_error_generic_label", err_generic["status_label"] == "转写失败" and err_generic["status_tone"] == "error", err_generic)
err_long = D.derive({"state": "error", "error": "E" * 200})
check("derive_error_head_kept", err_long["error"].startswith("E" * 10) and err_long["error"].endswith("…") and len(err_long["error"].replace("\n", "")) <= 79, err_long["error"][:40])
# helper visible_for terminal durations are asserted in the helper section
# below (helper path is known there); collector-side expiry already covered
# by desired_window_expired above.

# dual-window state machine + bottom-center geometry for both windows
want = {"starting": "dictation-pill", "recording": "dictation-pill",
        "processing": "dictation-pill", "done": "dictation-pill", "copied": "dictation-pill",
        "error": "dictation", "empty": "dictation-pill", "cancelled": None, "idle": None}
got = {s: D.desired_window(s, 100.0, 50.0) for s in want}
check("desired_window_map", got == want, got)
check("desired_window_expired", D.desired_window("done", 10.0, 50.0) is None
      and D.desired_window("copied", 10.0, 50.0) is None
      and D.desired_window("error", 10.0, 50.0) is None)
mon = {"x": 0, "y": 0, "w": 1920, "h": 1080, "primary": True}
pw, ph = D.WIN_SIZES["dictation-pill"]; cw, ch = D.WIN_SIZES["dictation"]
check("bottom_center_pill", D.bottom_center(mon, "dictation-pill")
      == ((1920 - pw) // 2, 1080 - ph - D.MARGIN), D.bottom_center(mon, "dictation-pill"))
check("bottom_center_card", D.bottom_center(mon, "dictation")
      == ((1920 - cw) // 2, 1080 - ch - D.MARGIN), D.bottom_center(mon, "dictation"))
sys.exit(1 if fails else 0)
PY

# --- helper levels thread: synthetic tone through VD_INPUT_FILE ------------
python3 - "$ROOT" "$TMP" <<'PY' && ok helper_levels_thread || bad helper_levels_thread
import json, math, os, random, signal, struct, subprocess, sys, time, wave
root, tmp = sys.argv[1], sys.argv[2]
fails = []
def check(name, cond, detail=""):
    print(("ok: helper_" + name) if cond else ("FAIL: helper_" + name + " " + str(detail)))
    if not cond: fails.append(name)

sr = 16000
def write_wav(path, frames):
    with wave.open(path, "wb") as wf:
        wf.setnchannels(1); wf.setsampwidth(2); wf.setframerate(sr)
        wf.writeframes(b"".join(struct.pack("<h", v) for v in frames))
def tone_frames(secs, amp=0.5, freq=440):
    return [int(amp * 32767 * math.sin(2 * math.pi * freq * i / sr)) for i in range(int(sr * secs))]
def noise_frames(secs, dbfs=-34.0):
    # uniform white noise at target RMS dBFS (seeded: deterministic fixture)
    rms = 10 ** (dbfs / 20.0); amp = int(rms * math.sqrt(3) * 32767)
    rng = random.Random(42)
    return [rng.randint(-amp, amp) for _ in range(int(sr * secs))]

wav_path = os.path.join(tmp, "tone.wav")
write_wav(wav_path, tone_frames(10))
helper = os.path.join(root, "dot_local/bin/executable_voice-dictate-session.py")

def run_case(tag, levels_flag, settle_s, want_file):
    state = os.path.join(tmp, f"state-{tag}"); work = os.path.join(tmp, f"work-{tag}")
    os.makedirs(state); os.makedirs(work)
    env = dict(os.environ)
    env.update(VD_STATE_DIR=state, VD_WORK_DIR=work, VD_INPUT_FILE=wav_path,
               VD_BIN=os.path.join(tmp, "nope-bin"), VD_CHUNKED_FINAL="0", VD_LLM="0",
               VD_LEVELS=levels_flag, VD_LEVEL_GATE="0", PYTHONDONTWRITEBYTECODE="1")
    proc = subprocess.Popen(
        ["python3", helper, "--session", f"waveform-{tag}", "--wav", os.path.join(tmp, f"out-{tag}.wav")],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    levels = os.path.join(state, "levels.json")
    seen, deadline = [], time.time() + 6.0
    t_start = time.time()
    try:
        while time.time() < deadline:
            if os.path.exists(levels):
                try: seen.append(json.load(open(levels)))
                except (OSError, ValueError): pass
                if want_file and len({s.get("ts") for s in seen}) >= 5 \
                        and seen and max(seen[-1].get("bars") or [0]) > 0.3:
                    break
            if not want_file and time.time() - t_start >= settle_s:
                break
            if proc.poll() is not None:
                break
            time.sleep(0.05)
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
        try: proc.wait(timeout=6)
        except subprocess.TimeoutExpired:
            proc.kill(); proc.wait(timeout=3)
    return state, seen

# NOTE: with the gate now on by default, a pure tone played from t=0 is
# partly swallowed by startup calibration (floor learned from the tone
# itself) and, with VAD unavailable, may stay shut. Disable the gate here
# so this legacy case keeps testing the bare-level thread contract.
state1, seen = run_case("on", "1", 0.0, True)
lp = os.path.join(state1, "levels.json")
check("levels_file_appears", os.path.exists(lp) and bool(seen))
if seen:
    last = seen[-1]
    check("schema_and_session", last.get("schema") == 1 and last.get("session") == "waveform-on", last)
    bars = last.get("bars") or []
    check("bars_len12_in_range", len(bars) == 12 and all(0.0 <= float(b) <= 1.0 for b in bars), bars)
    check("tone_peak_high", max(bars) > 0.3, bars)
    check("level_peak_in_range", 0.0 <= float(last.get("level", -1)) <= 1.0
          and 0.0 <= float(last.get("peak", -1)) <= 1.0, last)
    ts_seq = [s.get("ts") for s in seen if isinstance(s.get("ts"), (int, float))]
    check("ts_updates_multiple_frames", len(set(ts_seq)) >= 5
          and ts_seq == sorted(ts_seq), ts_seq[:3])

state0, seen0 = run_case("off", "0", 1.2, False)
check("levels_disabled_no_file", not os.path.exists(os.path.join(state0, "levels.json")),
      [s.get("session") for s in seen0])
check("speech_field_bool", bool(seen) and all(isinstance(s.get("speech"), bool) for s in seen),
      seen[:1])
# helper visible_for terminal durations (plan 2 sync: done1/copied4/error5/empty1.5)
import importlib.util as _ilu
_spec = _ilu.spec_from_file_location("_vd_helper_mod", helper)
_mod = _ilu.module_from_spec(_spec); _spec.loader.exec_module(_mod)
_now = 1000.0
try:
    _ok = (_mod.visible_for("done", _now) == _now + 1.0 and _mod.visible_for("copied", _now) == _now + 4.0
           and _mod.visible_for("error", _now) == _now + 5.0 and _mod.visible_for("empty", _now) == _now + 1.5
           and _mod.visible_for("recording", _now) == 0.0)
except Exception as _e:
    _ok = False; print("FAIL detail visible_for:", _e)
check("helper_visible_for_durations", _ok)

# --- mixed gate regressions (energy gate unless noted) ---------------------
# Poll helper until `done(seen)` or deadline; SIGTERM in finally. Never a
# fixed sleep as synchronisation: calib/startup races are absorbed by
# polling on the observed level stream.
def run_gate(tag, wav, extra_env, done, timeout_s=12.0):
    state = os.path.join(tmp, f"state-{tag}"); work = os.path.join(tmp, f"work-{tag}")
    os.makedirs(state); os.makedirs(work)
    env = dict(os.environ)
    for k in list(env):
        if k.startswith("VD_LEVEL_") or k in ("VD_VAD_MODEL",): del env[k]
    env.update(VD_STATE_DIR=state, VD_WORK_DIR=work, VD_INPUT_FILE=wav,
               VD_CHUNKED_FINAL="0", VD_LLM="0", VD_LEVELS="1",
               PYTHONDONTWRITEBYTECODE="1")
    env.update(extra_env)
    proc = subprocess.Popen(
        ["python3", helper, "--session", f"waveform-{tag}", "--wav", os.path.join(tmp, f"out-{tag}.wav")],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    levels = os.path.join(state, "levels.json")
    seen, deadline = [], time.time() + timeout_s
    try:
        while time.time() < deadline:
            if os.path.exists(levels):
                try: seen.append(json.load(open(levels)))
                except (OSError, ValueError): pass
                if seen and done(seen): break
            if proc.poll() is not None: break
            time.sleep(0.05)
    finally:
        if proc.poll() is None: proc.send_signal(signal.SIGTERM)
        try: proc.wait(timeout=6)
        except subprocess.TimeoutExpired:
            proc.kill(); proc.wait(timeout=3)
    return seen
def post_frames(seen, after_s):
    if not seen: return []
    t0 = seen[0]["ts"]
    return [s for s in seen if s.get("ts", 0) - t0 >= after_s]

noise_wav = os.path.join(tmp, "noise.wav")
write_wav(noise_wav, noise_frames(10))
# a) steady -34dBFS noise, gate on, VAD unavailable (VD_BIN missing) -> pure
# energy gate. Default calib (200ms, valid-frames only) must already keep
# steady noise silent; assert on the settled window (>=1.8s).
seen_a = run_gate("ga-noise", noise_wav,
    {"VD_BIN": os.path.join(tmp, "nope-bin")},
    lambda s: len(post_frames(s, 1.8)) >= 25, timeout_s=8.0)
post_a = post_frames(seen_a, 1.8)
check("gate_noise_stays_silent", bool(post_a) and all(
    max(s.get("bars") or [0]) == 0.0 and s.get("level") == 0.0 and s.get("speech") is False
    for s in post_a), post_a[:2])
check("gate_speech_field_bool_a", bool(seen_a) and all(isinstance(s.get("speech"), bool) for s in seen_a))
# a2) bad calib value 0 is clamped to >=100ms: steady noise still silent
seen_a2 = run_gate("ga2-calib0", noise_wav,
    {"VD_BIN": os.path.join(tmp, "nope-bin"), "VD_LEVEL_CALIB_MS": "0"},
    lambda s: len(post_frames(s, 1.8)) >= 25, timeout_s=8.0)
post_a2 = post_frames(seen_a2, 1.8)
check("gate_calib0_clamped_silent", bool(post_a2) and all(
    max(s.get("bars") or [0]) == 0.0 and s.get("speech") is False for s in post_a2), post_a2[:2])

# b) noise -> loud tone -> noise, pure energy gate (VD_LEVEL_VAD=0)
nt_wav = os.path.join(tmp, "noise_tone.wav")
write_wav(nt_wav, noise_frames(3) + tone_frames(4) + noise_frames(3))
seen_b = run_gate("gb-noisetone", nt_wav,
    {"VD_BIN": os.path.join(tmp, "nope-bin"), "VD_LEVEL_VAD": "0"},
    lambda s: any(s.get("speech") for s in s) and len(post_frames(s, 6.5)) >= 15,
    timeout_s=10.0)
t0b = seen_b[0]["ts"] if seen_b else 0
# assert on the settled noise window after calib (>=1.5s) but clear of the
# tone onset (file 3.0s; -re/startup shift can pull it ~0.4s early)
noise_seg = [s for s in seen_b if 1.5 <= s.get("ts", 0) - t0b < 2.3]
tone_seg = [s for s in seen_b if 3.5 <= s.get("ts", 0) - t0b < 6.5]
check("gate_noisetone_noise_silent", bool(noise_seg) and all(
    max(s.get("bars") or [0]) == 0.0 for s in noise_seg), noise_seg[:2])
check("gate_noisetone_tone_loud", bool(tone_seg) and max(max(s.get("bars") or [0]) for s in tone_seg) > 0.3
      and any(s.get("speech") for s in tone_seg))
check("gate_speech_field_bool_b", bool(seen_b) and all(isinstance(s.get("speech"), bool) for s in seen_b))

# c) gate off -> legacy bare level: same steady noise drives bars > 0
seen_c = run_gate("gc-noiseoff", noise_wav,
    {"VD_BIN": os.path.join(tmp, "nope-bin"), "VD_LEVEL_GATE": "0"},
    lambda s: len(s) >= 40 and max(max(x.get("bars") or [0]) for x in s) > 0.3,
    timeout_s=8.0)
check("gate_off_noise_loud", bool(seen_c) and max(max(s.get("bars") or [0]) for s in seen_c) > 0.3,
      seen_c[:1])
check("gate_speech_field_bool_c", bool(seen_c) and all(isinstance(s.get("speech"), bool) for s in seen_c))

# d) optional live Silero VAD: only when the real bin+model exist read-only.
# Pure 440Hz tone is (correctly) not speech to Silero, so with VAD on the
# gate must stay shut even though energy is loud; assert that invariant
# rather than requiring tone-as-speech. Missing model -> skip, not fail.
real_bin = os.environ.get("VD_BIN", "")
real_vad = os.environ.get("VD_VAD_MODEL", "")
_use_real_vad = os.environ.get("VD_TEST_PREPROCESS_REAL") == "1" and real_bin and os.path.isfile(real_bin) and os.access(real_bin, os.X_OK) and real_vad and os.path.isfile(real_vad) and real_vad.endswith(".onnx")
if _use_real_vad:
    seen_d = run_gate("gd-tonevad", wav_path,
        {"VD_BIN": real_bin, "VD_VAD_MODEL": real_vad},
        lambda s: len(post_frames(s, 2.5)) >= 20, timeout_s=7.0)
    post_d = post_frames(seen_d, 2.5)
    check("gate_vad_tone_not_speech", bool(post_d) and all(
        s.get("speech") is False and max(s.get("bars") or [0]) == 0.0 for s in post_d), post_d[:2])
    # e) fake VAD model -> rc!=0 failures trip the breaker, then pure-energy
    # fallback must still drive the tone segment (no crash, no force-close).
    fake_vad = os.path.join(tmp, "fake-silero.gguf")
    open(fake_vad, "wb").write(b"not a model")
    seen_e = run_gate("ge-fakevad", nt_wav,
        {"VD_BIN": real_bin, "VD_VAD_MODEL": fake_vad},
        lambda s: any(s.get("speech") and max(s.get("bars") or [0]) > 0.3 for s in s)
                  and len(post_frames(s, 5.0)) >= 15, timeout_s=11.0)
    tone_e = [s for s in seen_e if s.get("speech") and max(s.get("bars") or [0]) > 0.3]
    check("gate_fakevad_breaker_fallback_loud", bool(tone_e), tone_e[:1])
    check("gate_speech_field_bool_e", bool(seen_e) and all(isinstance(s.get("speech"), bool) for s in seen_e))
else:
    print("ok: gate_vad_skip (real VAD v5 requires VD_TEST_PREPROCESS_REAL=1 + VD_BIN + VD_VAD_MODEL *.onnx)")
    print("ok: gate_fakevad_skip (real transcribe-cli not present)")

# --- spectral bars mode (default): FFT log bands, low->high --------------
# 512pt Hann + radix-2 FFT band-mean power: equal-amplitude pure tones peak
# in their own band (cal normalised). Assert loosely (not tight saturation
# thresholds) to stay stable across FFT scaling details. Energy gate only.
def tone_at(freq, secs=2, amp=0.5):
    return [int(amp * 32767 * math.sin(2 * math.pi * freq * i / sr)) for i in range(int(sr * secs))]
def mix_at(freqs, secs=2, amp=0.25):
    return [int(max(-0.9, min(0.9, amp * sum(math.sin(2 * math.pi * f * i / sr) for f in freqs))) * 32767)
            for i in range(int(sr * secs))]
def avg_speech_bars(seen):
    sp = [s for s in seen if s.get("speech") and s.get("bars")]
    if not sp: return []
    sp = sp[5:] or sp  # skip onset ramp / floor settling
    return [sum(s["bars"][i] for s in sp) / len(sp) for i in range(len(sp[0]["bars"]))]
def spec_case(tag, wav, extra):
    return run_gate(tag, wav,
        {"VD_BIN": os.path.join(tmp, "nope-bin"), "VD_LEVEL_VAD": "0", **extra},
        lambda s: len([x for x in s if x.get("speech")]) >= 20, timeout_s=8.0)
low_wav = os.path.join(tmp, "spec200.wav")
write_wav(low_wav, noise_frames(1.2) + tone_at(200) + noise_frames(1))
mid_wav = os.path.join(tmp, "spec440.wav")
write_wav(mid_wav, noise_frames(1.2) + tone_at(440) + noise_frames(1))
hi_wav = os.path.join(tmp, "spec1500.wav")
write_wav(hi_wav, noise_frames(1.2) + tone_at(1500) + noise_frames(1))
mix_wav = os.path.join(tmp, "specmix.wav")
write_wav(mix_wav, noise_frames(1.2) + mix_at([200, 1500]) + noise_frames(1))
seen_low = spec_case("gs-spec200", low_wav, {})
avg_low = avg_speech_bars(seen_low)
check("spectral_200_peak_low_band", bool(avg_low) and avg_low.index(max(avg_low)) <= 3
      and max(avg_low) > 0.5, [round(x, 2) for x in avg_low])
check("spectral_200_not_flat", bool(avg_low) and (max(avg_low) - min(avg_low)) > 0.4
      and sum(1 for x in avg_low if x > 0.2) >= 2, [round(x, 2) for x in avg_low])
seen_mid = spec_case("gs-spec440", mid_wav, {})
avg_mid = avg_speech_bars(seen_mid)
check("spectral_440_peak_differs_from_200", bool(avg_mid) and bool(avg_low)
      and avg_mid.index(max(avg_mid)) >= 4 and avg_mid[4] > 0.5
      and avg_mid.index(max(avg_mid)) != avg_low.index(max(avg_low)),
      ([round(x, 2) for x in avg_low], [round(x, 2) for x in avg_mid]))
seen_hi = spec_case("gs-spec1500", hi_wav, {})
avg_hi = avg_speech_bars(seen_hi)
check("spectral_1500_peak_high_band", bool(avg_hi) and max(avg_hi) > 0.3
      and 6 <= avg_hi.index(max(avg_hi)) <= 9, [round(x, 2) for x in avg_hi])
check("spectral_1500_not_flat", bool(avg_hi) and (max(avg_hi) - min(avg_hi)) > 0.3,
      [round(x, 2) for x in avg_hi])
seen_mix = spec_case("gs-specmix", mix_wav, {})
avg_mix = avg_speech_bars(seen_mix)
check("spectral_mix_both_bands_lit", bool(avg_mix)
      and max(avg_mix[0:4]) > 0.3 and max(avg_mix[6:10]) > 0.3, [round(x, 2) for x in avg_mix])
seen_badbw = spec_case("gs-badbw", low_wav,
    {"VD_LEVEL_BAND_MINHZ": "8000", "VD_LEVEL_BAND_MAXHZ": "10"})
avg_badbw = avg_speech_bars(seen_badbw)
check("spectral_badbw_fallback_default", bool(avg_badbw) and max(avg_badbw) > 0.3
      and avg_badbw.index(max(avg_badbw)) <= 3, [round(x, 2) for x in avg_badbw])
check("spectral_speech_bool_and_nonspeech_zero",
      all(isinstance(s.get("speech"), bool) for s in seen_low + seen_mid + seen_hi + seen_mix + seen_badbw)
      and all(max(s.get("bars") or [0]) == 0.0 for s in seen_low + seen_mid + seen_hi + seen_mix + seen_badbw if not s.get("speech")))
# history mode on the same steady 200Hz tone: near-uniform saturated ring,
# and its shape must not equal the spectral shape for the same input
seen_hist = spec_case("gs-hist200", low_wav, {"VD_LEVEL_BARS_MODE": "history"})
avg_hist = avg_speech_bars(seen_hist)
check("history_mode_works_uniform", bool(avg_hist) and len(avg_hist) == 12
      and sum(1 for x in avg_hist if x > 0.5) >= 8 and (max(avg_hist) - min(avg_hist)) < 0.5,
      [round(x, 2) for x in avg_hist])
check("history_differs_from_spectral", bool(avg_hist) and bool(avg_low)
      and abs((max(avg_hist) - min(avg_hist)) - (max(avg_low) - min(avg_low))) > 0.25,
      ([round(x, 2) for x in avg_hist], [round(x, 2) for x in avg_low]))
# bad spectral params must not crash and must still emit bars
seen_bad = run_gate("gs-badvals", low_wav,
    {"VD_BIN": os.path.join(tmp, "nope-bin"), "VD_LEVEL_VAD": "0",
     "VD_LEVEL_BARS_MODE": "xyz", "VD_LEVEL_BAND_MINHZ": "9000",
     "VD_LEVEL_BAND_SPAN_DB": "0", "VD_LEVEL_BAND_REL": "abc",
     "VD_LEVEL_BAND_FLOOR_LO": "-10", "VD_LEVEL_BAND_FLOOR_HI": "-90"},
    lambda s: len([x for x in s if x.get("speech")]) >= 25, timeout_s=9.0)
check("spectral_bad_params_no_crash_bars", bool(seen_bad)
      and all(len(s.get("bars") or []) == 12 and all(isinstance(s.get("speech"), bool) for _ in [0])
              for s in seen_bad if s.get("speech")), seen_bad[:1])
# VD_LEVEL_BARS=16 -> helper emits 16 bands (collector truncates, tested above)
seen_16 = run_gate("gs-bars16", low_wav,
    {"VD_BIN": os.path.join(tmp, "nope-bin"), "VD_LEVEL_VAD": "0", "VD_LEVEL_BARS": "16"},
    lambda s: len([x for x in s if x.get("speech")]) >= 25, timeout_s=9.0)
check("spectral_bars16_len16", bool(seen_16)
      and all(len(s.get("bars") or []) == 16 for s in seen_16 if s.get("speech")), seen_16[:1])
sys.exit(1 if fails else 0)
PY

if [ $fail -ne 0 ]; then echo "verify-voice-dictate-waveform: FAILED" >&2; exit 1; fi
echo "verify-voice-dictate-waveform: all ok"
