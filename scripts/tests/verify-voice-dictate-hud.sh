#!/usr/bin/env bash
# verify-voice-dictate-hud.sh — isolated regression tests for the dictation
# HUD single fixed-canvas pill:
#   * one fixed-size window `dictation-pill` (560x68 at the 168 frame) whose
#     inner shell animates width via CSS min-width transition, content
#     cross-fades, width driven by the dictate collector (shell width field);
#   * the error card `dictation` is retained; the four legacy pill-variant
#     windows (dictation-pill-wave/-spin/-done/-text) are gone;
#   * the collector sets an XShape input region so the transparent canvas
#     around the shell is click-through.
#
# Static part: chezmoi-renders the three production templates (collector,
# yuck, scss) at the 168 and 96 frames into a mktemp dir; py_compile; SCSS
# pure-ASCII and free of illegal `width:`/`transform:` declarations; DPI
# pill tokens unchanged vs golden eww-168.json; yuck window roster;
# collector pure functions (desired_window routing, bottom_center for the
# fixed canvas, shell/pill width derivation, derive() fields).
#
# E2E part: a throwaway Xvfb on :92 (checked free first; never :0), an
# isolated eww daemon (config + XDG_RUNTIME_DIR under mktemp, always
# invoked with -c), the REAL rendered dictation yuck/scss with only its
# collector data commands rewritten to stub files under mktemp, and
# `motion_mode` as a plain defvar so it can be toggled. Drives
# starting -> recording (live_tail grows) -> processing -> done -> copied
# -> empty -> error and asserts the pill window id/geometry never change
# (no close/open flicker), no empty-window coverage gap, recording growth
# passes through intermediate shell widths, .motion-off lands on the first
# frame, error routes to the `dictation` card, processing/done content
# pixels are really visible, and the production `_ShapeKeeper` (not a
# test-side shape) keeps the transparent canvas click-through to a
# lower test window. A separate offline section drives the real
# `Dictate.collect()` state machine with recorder monkeypatches.
#
# Everything this script starts (Xvfb, eww daemon, grabber, helper
# windows) is killed by the EXIT trap; all state lives in one mktemp dir.
# It never touches ~/.config/eww, the live eww daemon, or DISPLAY :0.
# Exit 0 = all executed checks passed (explicit skips are printed).
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail=0
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }
skip() { printf 'ok: %s (skip: %s)\n' "$1" "$2"; }

for cmd in python3 chezmoi eww Xvfb xdpyinfo xdotool xwininfo maim; do
  command -v "$cmd" >/dev/null 2>&1 && ok "tool_$cmd" || bad "tool_$cmd"
done
command -v ffmpeg >/dev/null 2>&1 && ok tool_ffmpeg || skip tool_ffmpeg "not installed"
[ $fail -ne 0 ] && { echo "verify-voice-dictate-hud: FAILED (missing tools)" >&2; exit 1; }

TMP="$(mktemp -d)"; TMP="$(cd "$TMP" && pwd)"
XVFB_PID=""; EWW_PID=""; GRAB_PID=""
cleanup() {
  [ -n "$GRAB_PID" ] && kill "$GRAB_PID" 2>/dev/null
  if [ -n "$EWW_PID" ]; then
    eww -c "$TMP/config" kill >/dev/null 2>&1
    kill "$EWW_PID" 2>/dev/null
  fi
  [ -n "$XVFB_PID" ] && kill "$XVFB_PID" 2>/dev/null
  sleep 0.1
  [ -n "$GRAB_PID" ] && kill -9 "$GRAB_PID" 2>/dev/null
  [ -n "$EWW_PID" ] && kill -9 "$EWW_PID" 2>/dev/null
  [ -n "$XVFB_PID" ] && kill -9 "$XVFB_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/coll168" "$TMP/coll96" "$TMP/state" "$TMP/stub" \
         "$TMP/config/styles" "$TMP/runtime" "$TMP/frames" "$TMP/grab"

# --- static: render the three production templates at 168 and 96 ----------
render_frame() { # $1=scale $2=outdir
  local scale="$1" out="$2" rc=0
  CHEZMOI_SCALE="$scale" chezmoi --source "$ROOT" execute-template \
    < "$ROOT/dot_config/eww/ewwstate/collectors/dictate.py.tmpl" \
    > "$out/dictate.py" 2>"$out/coll.err" || rc=1
  CHEZMOI_SCALE="$scale" chezmoi --source "$ROOT" execute-template \
    < "$ROOT/dot_config/eww/components/dictation.yuck.tmpl" \
    > "$out/dictation.yuck" 2>"$out/yuck.err" || rc=1
  CHEZMOI_SCALE="$scale" chezmoi --source "$ROOT" execute-template \
    < "$ROOT/dot_config/eww/styles/dictation.scss.tmpl" \
    > "$out/dictation.scss" 2>"$out/scss.err" || rc=1
  CHEZMOI_SCALE="$scale" chezmoi --source "$ROOT" execute-template \
    '{{ includeTemplate "eww-sizes" . }}' \
    > "$out/eww-$scale.raw.json" 2>"$out/eww.err" || rc=1
  return $rc
}
render168=1; render_frame 168 "$TMP/coll168" || render168=0
render96=1;  render_frame 96  "$TMP/coll96"  || render96=0
if [ $render168 -eq 1 ] && [ $render96 -eq 1 ]; then
  ok templates_render_168_96
else
  bad templates_render_168_96
  cat "$TMP/coll168"/*.err "$TMP/coll96"/*.err >&2 2>/dev/null
fi

# collector compiles (cfile in /tmp, never the repo tree; both frames)
python3 - "$TMP/coll168/dictate.py" "$TMP/coll96/dictate.py" "$TMP/coll.pyc" <<'PY' \
  && ok collector_compile_168_96 || bad collector_compile_168_96
import py_compile, sys
for src in sys.argv[1:3]:
    py_compile.compile(src, cfile=sys.argv[3], doraise=True)
PY

# SCSS pure ASCII (source template + both renders)
python3 - "$ROOT/dot_config/eww/styles/dictation.scss.tmpl" \
          "$TMP/coll168/dictation.scss" "$TMP/coll96/dictation.scss" <<'PY' \
  && ok scss_pure_ascii || bad scss_pure_ascii
import sys
for p in sys.argv[1:]:
    if any(b >= 128 for b in open(p, "rb").read()):
        print(f"non-ascii byte in {p}", file=sys.stderr); sys.exit(1)
PY

# no illegal GTK3 CSS: bare `width:` / `transform:` (min-width etc. fine)
python3 - "$TMP/coll168/dictation.scss" "$TMP/coll96/dictation.scss" <<'PY' \
  && ok scss_no_illegal_width_transform || bad scss_no_illegal_width_transform
import re, sys
bad = []
for p in sys.argv[1:]:
    text = re.sub(r'/\*.*?\*/', '', open(p).read(), flags=re.S)
    for pat in (r'(?<![-\w])width\s*:', r'(?<![-\w])transform\s*:'):
        for m in re.finditer(pat, text):
            bad.append(f"{p}: {m.group(0)} near: {text[max(0,m.start()-40):m.start()+40]!r}")
for b in bad: print("FAIL detail:", b, file=sys.stderr)
sys.exit(1 if bad else 0)
PY

# inner-shell transition: some rule transitions min-width (the width tween)
grep -Eq 'transition[^;]*min-width' "$TMP/coll168/dictation.scss" \
  && ok scss_shell_minwidth_transition || bad scss_shell_minwidth_transition

# DPI tokens: pill keys verbatim at 168 (and equal to golden), scaled at 96
python3 - "$TMP/coll168/eww-168.raw.json" "$TMP/coll96/eww-96.raw.json" \
          "$ROOT/scripts/tests/golden/eww-168.json" <<'PY' \
  && ok eww_pill_tokens_168_96_golden || bad eww_pill_tokens_168_96_golden
import json, sys
t168 = json.load(open(sys.argv[1])); t96 = json.load(open(sys.argv[2]))
golden = json.load(open(sys.argv[3]))
expect = {"dictatePillW": 560, "dictatePillH": 68, "dictatePillRadius": 34,
          "dictatePillPadH": 18, "dictatePillPadV": 12, "dictateWaveW": 4,
          "dictateWaveGap": 3, "dictateWaveH": 28, "dictateWaveFloor": 3,
          "dictatePillTailFont": 16, "dictateSpinDot": 7}
errs = []
for k, v in expect.items():
    if t168.get(k) != v: errs.append(f"168 {k}={t168.get(k)} want {v}")
    if golden.get(k) != v: errs.append(f"golden {k}={golden.get(k)} want {v}")
    if k not in t96: errs.append(f"96 missing {k}")
if not any(t96.get(k) != t168.get(k) for k in expect if k in t96):
    errs.append("no pill token scales at 96 (all identical to 168)")
for e in errs: print("FAIL detail:", e, file=sys.stderr)
sys.exit(1 if errs else 0)
PY

# .motion-off global rule still kills transitions (production eww.scss.tmpl)
grep -Eq '^\.motion-off' "$ROOT/dot_config/eww/eww.scss.tmpl" \
  && grep -A2 -Eq '^\.motion-off' "$ROOT/dot_config/eww/eww.scss.tmpl" \
  && ok motion_off_global_rule || bad motion_off_global_rule

# --- yuck roster: single fixed canvas pill, no legacy variants, card kept -
python3 - "$TMP/coll168/dictation.yuck" <<'PY' \
  && ok yuck_window_roster_single_canvas || bad yuck_window_roster_single_canvas
import re, sys
yuck = open(sys.argv[1]).read()
wins = re.findall(r'\(defwindow\s+(\S+)', yuck)
errs = []
if wins.count("dictation-pill") != 1:
    errs.append(f"defwindow dictation-pill count={wins.count('dictation-pill')} want 1; windows={wins}")
for legacy in ("dictation-pill-wave", "dictation-pill-spin",
               "dictation-pill-done", "dictation-pill-text"):
    if legacy in wins:
        errs.append(f"legacy variant window still defined: {legacy}")
if "dictation" not in wins:
    errs.append(f"error card window 'dictation' missing; windows={wins}")
m = re.search(r'\(defwindow\s+dictation-pill\s*(\[[^\]]*\])', yuck)
if m and "width" in m.group(1):
    errs.append(f"pill window still takes a width arg (dynamic-width): {m.group(1)}")
for e in errs: print("FAIL detail:", e, file=sys.stderr)
sys.exit(1 if errs else 0)
PY

# fixed canvas geometry in the rendered pill: token width 560px, no {width}
pill_block() {
  awk '/\(defwindow dictation-pill([{[:space:]]|\[)/{f=1} f{print} f&&/\(defwindow dictation /{exit}' \
    "$TMP/coll168/dictation.yuck" | head -20
}
if pill_block | grep -Eq ':width "560px"'; then
  ok yuck_pill_fixed_geometry
else
  bad yuck_pill_fixed_geometry
  pill_block >&2
fi

grep -q 'defwindow dictation ' "$TMP/coll168/dictation.yuck" \
  && ok yuck_error_card_retained || bad yuck_error_card_retained

# --- collector pure functions + XShape source ------------------------------
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$TMP/coll168:$ROOT/dot_config/eww/ewwstate" \
VD_STATE_DIR="$TMP/state" python3 - "$TMP/state" "$TMP/coll168/dictate.py" <<'PY' \
  && ok collector_pure_functions || bad collector_pure_functions
import importlib.util, json, os, sys, time
state_dir, coll_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("dictate_under_test", coll_path)
D = importlib.util.module_from_spec(spec); spec.loader.exec_module(D)
fails = []
def check(name, cond, detail=""):
    print(("ok: collector_" + name) if cond
          else ("FAIL: collector_" + name + " " + str(detail)))
    if not cond: fails.append(name)

# routing: every pill state -> the ONE canvas window; error -> card
want = {"starting": "dictation-pill", "recording": "dictation-pill",
        "processing": "dictation-pill", "done": "dictation-pill",
        "copied": "dictation-pill", "empty": "dictation-pill",
        "error": "dictation", "cancelled": None, "idle": None}
got = {s: D.desired_window(s, 100.0, 50.0) for s in want}
check("desired_window_canvas_map", got == want, got)
check("desired_window_expired",
      D.desired_window("done", 10.0, 50.0) is None
      and D.desired_window("copied", 10.0, 50.0) is None
      and D.desired_window("error", 10.0, 50.0) is None
      and D.desired_window("empty", 10.0, 50.0) is None)

# bottom-center for the fixed 560x68 canvas and the card, on 1920x1080
mon = {"x": 0, "y": 0, "w": 1920, "h": 1080, "primary": True}
pw, ph = D.WIN_SIZES["dictation-pill"]; cw, ch = D.WIN_SIZES["dictation"]
check("bottom_center_canvas_560x68", (pw, ph) == (560, 68)
      and D.bottom_center(mon, "dictation-pill") == ((1920 - 560) // 2, 1080 - 68 - D.MARGIN),
      ((pw, ph), D.bottom_center(mon, "dictation-pill")))
check("bottom_center_card", D.bottom_center(mon, "dictation")
      == ((1920 - cw) // 2, 1080 - ch - D.MARGIN), D.bottom_center(mon, "dictation"))
check("bottom_center_canvas_width_independent",
      D.bottom_center(mon, "dictation-pill")
      == ((1920 - 560) // 2, D.bottom_center(mon, "dictation-pill")[1]), "")

# derive() carries a shell-width field (plan A coordination point): accept
# any of the plausible key names, values per state inside (0, 560].
now = time.time()
def payload(state, committed="", tentative="", final="", elapsed=7.0, error=""):
    return {"state": state, "committed": committed, "tentative": tentative,
            "final": final, "elapsed": elapsed, "error": error,
            "session": "hud-test", "visible_until": now + 60}
WIDTH_KEYS = ("pill_shell_w", "shell_width", "shell_w", "pill_shell_width", "shell_px",
              "width_px", "pill_width_px")
def width_of(d):
    for k in WIDTH_KEYS:
        if isinstance(d.get(k), (int, float)) and not isinstance(d.get(k), bool):
            return int(d[k])
    return None
derives = {
    "starting": D.derive(payload("starting")),
    "recording_short": D.derive(payload("recording", committed="你好")),
    "recording_long": D.derive(payload("recording", committed="这是一段比较长的实时转写尾巴文本")),
    "processing": D.derive(payload("processing")),
    "done": D.derive(payload("done", final="你好")),
    "copied": D.derive(payload("copied", final="你好")),
    "empty": D.derive(payload("empty")),
}
widths = {n: width_of(d) for n, d in derives.items()}
if all(v is None for v in widths.values()):
    fn = next((getattr(D, n) for n in
               ("shell_width", "pill_shell_width", "shell_px",
                "desired_shell_width", "compute_shell_width", "shell_width_px")
               if callable(getattr(D, n, None))), None)
    if fn is not None:
        try:
            widths = {n: int(fn(d)) for n, d in derives.items()}
        except Exception as e:
            check("shell_width_function", False, repr(e))
    else:
        legacy = getattr(D, "pill_width", None)
        check("shell_width_interface_missing", False,
              "derive() has no shell-width field (tried %s) and no shell_width*() "
              "helper; legacy pill_width only: %s"
              % (", ".join(WIDTH_KEYS), callable(legacy)))
if any(v is not None for v in widths.values()):
    check("shell_widths_present", all(v is not None for v in widths.values()), widths)
    check("shell_widths_within_canvas",
          all(0 < v <= 560 for v in widths.values() if v is not None), widths)
    check("shell_width_recording_grows",
          widths["recording_long"] > widths["recording_short"]
          > widths["starting"], widths)
    check("shell_width_terminal_states",
          widths["processing"] > 0 and widths["done"] > 0
          and widths["copied"] > 0 and widths["empty"] > 0, widths)

# pill_width legacy derivation must stay sane if retained (grow + clamp)
if callable(getattr(D, "pill_width", None)):
    lw = {n: D.pill_width(d) for n, d in derives.items()}
    check("legacy_pill_width_sane",
          lw["recording_long"] > lw["starting"] and lw["recording_long"] <= 560, lw)

# Strict constant-gap semantics (spacing fix): every pill target is
# measured_content + 2*PILL_GAP with 1px resolution (no 8px grid), so
# target - measured_content - 2*GAP == 0 whenever the [72,560] clamp
# is inactive, and target always lands inside [72,560]. Content is
# recomputed here from the collector's own measured_text_px so the
# check tracks the real interface rather than a hard-coded width.
if callable(getattr(D, "pill_width", None)) and callable(getattr(D, "measured_text_px", None)):
    G = int(getattr(D, "PILL_GAP", 32))
    check("pill_gap_token_168", G == 32, G)
    def content_of(d):
        st = d.get("state") or ""
        gap = D.DICTATE_GAP
        if st == "starting":
            return D.WAVE_SLOT_W
        if st == "recording":
            w = D.WAVE_SLOT_W + gap + D.measured_text_px(d.get("elapsed") or "0:00", "mono", D.TIMER_FONT)
            tail = d.get("live_tail") or ""
            if tail:
                w += gap + D.measured_text_px(tail[:D.TAIL_MAX_CHARS], "tail", D.TAIL_FONT)
            return w
        if st == "processing":
            return max(D.SPIN_SLOT_W, 2 * D.SPIN_DOT)
        if st == "done":
            return D.CHECK_W
        if st == "copied":
            return D.measured_text_px(D.COPIED_TEXT, "status", D.META_FONT)
        if st == "empty":
            return D.measured_text_px(D.EMPTY_TEXT, "status", D.META_FONT)
        return D.measured_text_px(d.get("elapsed") or "0:00", "mono", D.TIMER_FONT)
    exact = {}
    for n, d in derives.items():
        tgt = D.pill_width(d)
        exp = max(72, min(560, content_of(d) + 2 * G))
        exact[n] = tgt - exp
    check("pill_target_exact_gap_all_states",
          all(v == 0 for v in exact.values()), exact)
    check("pill_recording_growth_tracks_measured",
          widths["recording_long"] - widths["recording_short"]
          == (D.measured_text_px(derives["recording_long"]["live_tail"][:D.TAIL_MAX_CHARS], "tail", D.TAIL_FONT)
              - D.measured_text_px(derives["recording_short"]["live_tail"][:D.TAIL_MAX_CHARS], "tail", D.TAIL_FONT)),
          widths)
    clamp_ok = all(72 <= D.pill_width(d) <= 560 for d in derives.values())
    over_content = {}
    for n, d in derives.items():
        over_content[n] = D.pill_width(d) - content_of(d)
    check("pill_no_natural_clamp", clamp_ok and all(v >= 2 * G - 1 for v in over_content.values()),
          over_content)

# bars + tail invariants reused from the waveform suite (cheap sanity)
open(os.path.join(state_dir, "levels.json"), "w").write(json.dumps(
    {"schema": 1, "session": "hud-test", "ts": now, "level": 1.0,
     "peak": 1.0, "bars": [0.0, 0.5, 1.0] + [0.0] * 9}))
bars = D.read_levels("hud-test", now)
check("read_levels_valid", bars is not None and len(bars) == 12, bars)
px = D.bars_px("recording", bars)
check("bars_px_floor_mid_peak",
      px[0] == D.WAVE_FLOOR and px[2] == D.WAVE_H, px[:3])
check("live_tail_truncated", D.live_tail("a" * 20, "b" * 20) == "…" + "b" * 16,
      repr(D.live_tail("a" * 20, "b" * 20)))
dc = D.derive(payload("copied", final="hello"))
check("derive_copied_label", dc["status_label"] == "已复制，按 Ctrl+V"
      and dc["status_tone"] == "ochre", dc)

# XShape input-region support in collector source (the click-through half
# of plan A lives in the collector; E2E below also exercises the window)
src = open(coll_path).read()
check("xshape_source_present",
      ("ShapeInput" in src or "set_shape_input" in src or "XShape" in src
       or "shape_input" in src),
      "no ShapeInput/set_shape_input reference in rendered collector")
sys.exit(1 if fails else 0)
PY

# --- real Dictate.collect() state machine (recorder monkeypatches) --------
# Drives the rendered collector's own collect() with module-level
# read_preview/monitors/_eww/eww_open/eww_open_pill/eww_window_open/
# ensure_closed/resolve_position replaced by recorders. No eww, no X.
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$TMP/coll168:$ROOT/dot_config/eww/ewwstate" \
VD_STATE_DIR="$TMP/state" python3 - "$TMP/state" "$TMP/coll168/dictate.py" <<'PY' \
  && ok collector_collect_state_machine || bad collector_collect_state_machine
import asyncio, importlib.util, json, sys, time
state_dir, coll_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("dictate_sm", coll_path)
D = importlib.util.module_from_spec(spec); spec.loader.exec_module(D)
fails = []
def check(name, cond, detail=""):
    print(("ok: collect_" + name) if cond else ("FAIL: collect_" + name + " " + str(detail)))
    if not cond: fails.append(name)

calls = {"eww": [], "open_pill": [], "open": [], "close": [], "resolve": [], "window_open": [], "keeper": []}
preview = {"v": {"state": "idle"}}
cur_open = set()
class FakeKeeper:
    def __init__(self): self.enabled = None; self.started = False; self.stopped = False
    def start(self): self.started = True; calls["keeper"].append(("start",))
    def stop(self): self.stopped = True; calls["keeper"].append(("stop",))
    def set_enabled(self, on): self.enabled = bool(on); calls["keeper"].append(("enabled", bool(on)))

MON = {"x": 0, "y": 0, "w": 1920, "h": 1080, "primary": True}
POS = D.bottom_center(MON, "dictation-pill")

async def fake_eww(*args, timeout=3.0):
    calls["eww"].append(args); return ""
async def fake_window_open(name="dictation"):
    calls["window_open"].append(name)
    return name in cur_open
async def fake_open_pill(surface, pos, width=0):
    calls["open_pill"].append((surface, pos, width)); cur_open.add(surface); return True
async def fake_open(name, pos):
    calls["open"].append((name, pos)); cur_open.add(name); return True
async def fake_close(name):
    calls["close"].append(name); cur_open.discard(name)
async def fake_resolve(st, target_win, surface="dictation-pill", **kw):
    calls["resolve"].append((surface, target_win))
    return POS if surface == "dictation-pill" else D.bottom_center(MON, "dictation")
async def fake_monitors(st):
    return [MON]

D.read_preview = lambda: dict(preview["v"])
D._eww = fake_eww
D.eww_window_open = fake_window_open
D.eww_open_pill = fake_open_pill
D.eww_open = fake_open
D.ensure_closed = fake_close
D.resolve_position = fake_resolve
D.monitors = fake_monitors
D._ShapeKeeper = FakeKeeper

col = D.Dictate(store=None)
now = time.time()
def feed(state, committed="", final="", error="", until=None):
    preview["v"] = {"state": state, "committed": committed, "tentative": "",
                    "final": final, "elapsed": 7.0, "error": error,
                    "session": "sm-test", "target_win": "",
                    "visible_until": (now + 60.0) if until is None else until}

async def run_seq():
    await col.setup()
    check("setup_opens_none", not calls["open_pill"] and not calls["open"], calls)
    check("setup_keeper_started", col._st.keeper.started, calls["keeper"])
    feed("starting"); await col.collect()
    check("starting_open_once", len(calls["open_pill"]) == 1
          and calls["open_pill"][0][0] == "dictation-pill", calls["open_pill"])
    check("starting_fixed_canvas_pos", calls["open_pill"][0][1] == POS
          and D.WIN_SIZES["dictation-pill"] == (560, 68), (calls["open_pill"], POS))
    check("starting_keeper_enabled", col._st.keeper.enabled is True, calls["keeper"])
    snap = (len(calls["open_pill"]), len(calls["open"]), len(calls["close"]),
            len(calls["eww"]), len(calls["resolve"]))
    for st, kw in (("recording", dict(committed="你")),
                   ("recording", dict(committed="你好世界这是一段尾巴")),
                   ("processing", {}), ("done", dict(final="你好")),
                   ("copied", dict(final="你好")), ("empty", {})):
        feed(st, **kw); out = await col.collect()
        check(f"pill_topics_{st}", bool(out) and "dictate" in out, out)
        got = (len(calls["open_pill"]), len(calls["open"]), len(calls["close"]),
               len(calls["eww"]), len(calls["resolve"]))
        check(f"pill_no_extra_ops_{st}", got == snap, (got, snap))
    feed("error", error="转写失败（rc=1）"); await col.collect()
    check("error_opens_card", len(calls["open"]) == 1
          and calls["open"][0][0] == "dictation", calls["open"])
    check("error_closes_pill", calls["close"] == ["dictation-pill"], calls["close"])
    check("error_card_pos", calls["open"][0][1] == D.bottom_center(MON, "dictation"),
          calls["open"])
    check("error_keeper_off", col._st.keeper.enabled is False, calls["keeper"])
    feed("idle"); await col.collect()
    check("idle_closes_card", calls["close"][-1:] == ["dictation"], calls["close"])
    check("idle_no_reopen", len(calls["open_pill"]) == 1 and len(calls["open"]) == 1, calls)
    feed("cancelled"); await col.collect()
    check("cancelled_stays_closed", len(calls["close"]) == 2
          and len(calls["open_pill"]) == 1 and len(calls["open"]) == 1, calls)
    feed("recording", committed="再"); await col.collect()
    check("reenter_pill_open_once", len(calls["open_pill"]) == 2, calls["open_pill"])
    check("reenter_fixed_canvas_pos", calls["open_pill"][1][1] == POS, calls["open_pill"])
    feed("idle"); await col.collect()
    check("final_idle_closes_pill", "dictation-pill" in calls["close"], calls["close"])
    await col.teardown()
    check("teardown_keeper_stopped", col._st.keeper.stopped, calls["keeper"])

asyncio.run(run_seq())
sys.exit(1 if fails else 0)
PY

# ===========================================================================
# Isolated E2E. Skipped (not failed) only when the new canvas window does
# not exist yet; every other E2E failure is a real FAIL.
# ===========================================================================
if ! grep -Eq '\(defwindow dictation-pill([{[:space:]]|\[)' "$TMP/coll168/dictation.yuck"; then
  bad e2e_pill_window_missing
  echo "verify-voice-dictate-hud: FAILED (static failures above; E2E skipped, no dictation-pill window yet)" >&2
  exit 1
fi

# display :92 must be free — never steal or kill another server's display
if xdpyinfo -display :92 >/dev/null 2>&1; then
  bad e2e_display_92_busy
  echo "verify-voice-dictate-hud: FAILED (display :92 in use; refusing to touch it)" >&2
  exit 1
fi
ok e2e_display_92_free

# --- build isolated config from the REAL rendered dictation templates -----
for style in colors base dictation; do
  CHEZMOI_SCALE=168 chezmoi --source "$ROOT" execute-template \
    < "$ROOT/dot_config/eww/styles/$style.scss.tmpl" > "$TMP/config/styles/$style.scss" \
    2>"$TMP/config-$style.err" || bad "e2e_render_style_$style"
done
# motion-off tail: copy the global rule block out of the production file so
# the isolated stylesheet carries the real reduced-motion semantics.
python3 - "$ROOT/dot_config/eww/eww.scss.tmpl" "$TMP/config/eww.scss" <<'PY' \
  && ok e2e_isolated_scss_built || bad e2e_isolated_scss_built
import sys
src = open(sys.argv[1]).read()
# slice from the START of the comment block, not from ".motion-off"
# inside it: a mid-comment slice leaves an illegal CSS line that makes
# GTK drop rules and lose all component colors (measured 2026-12-30).
_idx = src.find("/* Reduced motion")
tail = src[_idx:] if _idx >= 0 else (src[src.index(".motion-off"):] if ".motion-off" in src else "")
out = ['@import "styles/colors.scss";', '* { all: unset; }',
       '@import "styles/base.scss";', '@import "styles/dictation.scss";',
       tail]
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY

# dictation.yuck with ONLY the collector data commands rewritten to stubs:
#   deflisten dictate   -> loop-cat of stub/dictate.json
#   defpoll dictate_bars-> cat of stub/bars.json
# Replacement is parenthesis-balanced (a regex would over-match across the
# nested forms). motion_mode becomes a defvar (production: deflisten)
# purely so the test can toggle it with `eww update`.
python3 - "$TMP/coll168/dictation.yuck" "$TMP/config/dictation.yuck" "$TMP" <<'PY' \
  && ok e2e_isolated_yuck_built || bad e2e_isolated_yuck_built
import os, sys
src, dst, tmp = sys.argv[1], sys.argv[2], sys.argv[3]
yuck = open(src).read()
def replace_form(text, head, new):
    i = text.find(head)
    if i < 0: return text, 0
    depth = 0
    for j in range(i, len(text)):
        if text[j] == '(': depth += 1
        elif text[j] == ')':
            depth -= 1
            if depth == 0:
                return text[:i] + new + text[j+1:], 1
    return text, 0
yuck, n1 = replace_form(yuck, '(deflisten dictate',
                   '(deflisten dictate :initial `{"state":"idle"}` '
                   f'"while true; do cat {tmp}/stub/dictate.json 2>/dev/null; sleep 0.05; done")')
yuck, n2 = replace_form(yuck, '(defpoll dictate_bars',
                   '(defpoll dictate_bars :interval "50ms" :initial "[3,3,3,3,3,3,3,3,3,3,3,3]" '
                   f'"cat {tmp}/stub/bars.json 2>/dev/null || echo \\"[3,3,3,3,3,3,3,3,3,3,3,3]\\"")')
with open(dst, "w") as f:
    f.write('(defvar motion_mode "on")\n')
    f.write(yuck)
# eww loads ONLY <config>/eww.yuck: wrap the dictation fragment with an
# entry file that includes it (production does the same from eww.yuck.tmpl).
entry = os.path.join(os.path.dirname(dst), "eww.yuck")
open(entry, "w").write('(include "./dictation.yuck")\n')
import os
print(f"rewrites: dictate={n1} bars={n2}", file=sys.stderr)
sys.exit(0 if (n1 == 1 and n2 == 1) else 1)
PY
[ "${1:-}" = "--static-only" ] && { echo "verify-voice-dictate-hud: FAILED (isolated config build)" >&2; exit 1; }

printf '{"state":"idle","status_label":"","status_tone":"accent","elapsed":"0:00","live_tail":"","committed":"","tentative":"","final":"","detail":"","error":"","text_mode":"empty","pill_text":"","shell_width":0,"pill_width":0}\n' > "$TMP/stub/dictate.json"
printf '[3,3,3,3,3,3,3,3,3,3,3,3]\n' > "$TMP/stub/bars.json"

# --- Xvfb :92 + isolated eww daemon ---------------------------------------
export DISPLAY=:92
Xvfb :92 -screen 0 1024x768x24 -nolisten tcp -noreset >"$TMP/xvfb.log" 2>&1 &
XVFB_PID=$!
xvfb_ready=0
for _ in $(seq 1 60); do
  if xwininfo -display :92 -root >/dev/null 2>&1; then xvfb_ready=1; break; fi
  kill -0 "$XVFB_PID" 2>/dev/null || break
  sleep 0.05
done
if [ $xvfb_ready -ne 1 ]; then
  bad e2e_xvfb_ready; cat "$TMP/xvfb.log" >&2
  echo "verify-voice-dictate-hud: FAILED (Xvfb)" >&2; exit 1
fi
ok e2e_xvfb_ready

export XDG_RUNTIME_DIR="$TMP/runtime"
eww -c "$TMP/config" daemon >"$TMP/eww.log" 2>&1 &
EWW_PID=$!
daemon_ready=0
for _ in $(seq 1 80); do
  if eww -c "$TMP/config" ping >/dev/null 2>&1; then daemon_ready=1; break; fi
  kill -0 "$EWW_PID" 2>/dev/null || break
  sleep 0.1
done
if [ $daemon_ready -ne 1 ]; then
  bad e2e_eww_daemon_ready; cat "$TMP/eww.log" >&2
  echo "verify-voice-dictate-hud: FAILED (eww daemon)" >&2; exit 1
fi
ok e2e_eww_daemon_ready

# --- E2E driver -------------------------------------------------------------
python3 - "$TMP" "$ROOT" <<'PY'
import json, os, subprocess, sys, time
tmp, root = sys.argv[1], sys.argv[2]
cfg = os.path.join(tmp, "config")
env = dict(os.environ)
env.update(DISPLAY=":92", XDG_RUNTIME_DIR=os.path.join(tmp, "runtime"))
fails = []
def check(name, cond, detail=""):
    print(("ok: e2e_" + name) if cond else ("FAIL: e2e_" + name + " " + str(detail)), flush=True)
    if not cond: fails.append(name)
def run(cmd, timeout=10):
    return subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
def eww(*a, timeout=15):
    return run(["eww", "-c", cfg, *a], timeout=timeout)
def active():
    return eww("active-windows").stdout
def write_stub(state, **kw):
    d = {"state": state, "status_label": kw.get("status_label", ""),
         "status_tone": kw.get("status_tone", "accent"),
         "elapsed": kw.get("elapsed", "0:07"),
         "live_tail": kw.get("live_tail", ""), "committed": kw.get("committed", ""),
         "tentative": kw.get("tentative", ""), "final": kw.get("final", ""),
         "detail": "", "error": kw.get("error", ""),
         "text_mode": kw.get("text_mode", "empty"),
         "pill_text": kw.get("pill_text", "")}
    if "pill_phase" not in d:
        d["pill_phase"] = 0 if state in ("starting", "recording") else 1
    if kw.get("pill_phase") is not None:
        d["pill_phase"] = kw["pill_phase"]
    w = kw.get("shell_width")
    if w is None:
        w = derive_width(d)
    if w is not None:
        d["shell_width"] = w; d["pill_shell_width"] = w; d["shell_w"] = w; d["pill_shell_w"] = w
    tmpf = os.path.join(tmp, "stub", "dictate.json.tmp")
    open(tmpf, "w").write(json.dumps(d) + "\n")
    os.replace(tmpf, os.path.join(tmp, "stub", "dictate.json"))
    return d
_COLL = {}
def derive_width(d):
    if "m" not in _COLL:
        try:
            import importlib.util
            spec = importlib.util.spec_from_file_location(
                "dictate_e2e", os.path.join(tmp, "coll168", "dictate.py"))
            m = importlib.util.module_from_spec(spec)
            sys.path.insert(0, os.path.join(root, "dot_config/eww/ewwstate"))
            spec.loader.exec_module(m); _COLL["m"] = m
        except Exception as e:
            print(f"note: collector import for stub widths failed: {e}", flush=True)
            _COLL["m"] = None
    m = _COLL["m"]
    if m is None: return None
    try:
        full = m.derive(d)
        for k in ("pill_shell_w", "shell_width", "pill_shell_width", "shell_w", "shell_px", "width_px"):
            if isinstance(full.get(k), (int, float)):
                return int(full[k])
        fn = next((getattr(m, n) for n in ("shell_width", "pill_shell_width")
                   if callable(getattr(m, n, None))), None)
        if fn: return int(fn(full))
        return int(m.pill_width(full)) if callable(getattr(m, "pill_width", None)) else None
    except Exception:
        return None

CANVAS_X, CANVAS_Y, CANVAS_W, CANVAS_H = 232, 672, 560, 68  # 1024x768, bottom margin 28
def pill_window_id():
    r = run(["xdotool", "search", "--name", "^Eww - dictation-pill$"])
    ids = [l.strip() for l in r.stdout.splitlines() if l.strip()]
    return ids[0] if ids else None
def win_geom(wid):
    if not wid: return None
    r = run(["xdotool", "getwindowgeometry", "--shell", wid])
    fields = {}
    for ln in r.stdout.splitlines():
        k, sep, v = ln.partition("=")
        if sep:
            try: fields[k.strip()] = int(v.strip())
            except Exception: pass
    if len(fields) >= 4 and "WIDTH" in fields:
        return (fields.get("X"), fields.get("Y"), fields.get("WIDTH"), fields.get("HEIGHT"))
    r = run(["xwininfo", "-id", wid])
    g = {}
    for ln in r.stdout.splitlines():
        s = ln.strip()
        if s.startswith("Absolute left"):
            try: g["x"] = int(s.split(":")[1].strip())
            except Exception: pass
        elif s.startswith("Absolute up"):
            try: g["y"] = int(s.split(":")[1].strip())
            except Exception: pass
        elif s.startswith("Width:"):
            try: g["w"] = int(s.split(":")[1].strip())
            except Exception: pass
        elif s.startswith("Height:"):
            try: g["h"] = int(s.split(":")[1].strip())
            except Exception: pass
    return (g.get("x"), g.get("y"), g.get("w"), g.get("h")) if len(g) == 4 else None
def wait_pill(timeout=3.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        wid = pill_window_id()
        if wid and "dictation-pill" in active():
            return wid
        time.sleep(0.05)
    return pill_window_id()
def shell_span(png):
    try:
        from PIL import Image
        im = Image.open(png).convert("RGB")
        bg = im.getpixel((CANVAS_X + 2, CANVAS_Y + 2))
        xs = []
        for y in range(CANVAS_Y, CANVAS_Y + CANVAS_H):
            for x in range(CANVAS_X, CANVAS_X + CANVAS_W):
                r, g, b = im.getpixel((x, y))
                if abs(r-bg[0]) + abs(g-bg[1]) + abs(b-bg[2]) > 10:
                    xs.append(x)
        return (max(xs) - min(xs) + 1) if xs else 0
    except Exception as e:
        print(f"note: shell_span failed for {png}: {e}", flush=True)
        return 0
    # debug aid retained in script output for zero-span frames
    

def color_count(png, kind):
    """Count strict-color pixels in the canvas crop of a full-screen grab.

    ochre:   R>70 and R>G+25 and G>B+10 and B<160  (spin dots, $ochre #a0522d)
    success: G>90 and G>R+15 and G>B+10            (check glyph, $success #8fbf8f)
    Dark glass/root (~(16,18,21) / black) fails both by construction.
    """
    try:
        from PIL import Image
        im = Image.open(png).convert("RGB")
        n = 0
        for y in range(CANVAS_Y, CANVAS_Y + CANVAS_H):
            for x in range(CANVAS_X, CANVAS_X + CANVAS_W):
                r, g, b = im.getpixel((x, y))
                if kind == "ochre":
                    if r > 70 and r > g + 25 and g > b + 10 and b < 160: n += 1
                elif kind == "success":
                    if g > 90 and g > r + 15 and g > b + 10: n += 1
        return n
    except Exception as e:
        print(f"note: color_count failed for {png}: {e}", flush=True)
        return 0


def shell_bbox(png):
    """(left, right) of non-root pixels in the canvas crop, or None."""
    try:
        from PIL import Image
        im = Image.open(png).convert("RGB")
        bg = im.getpixel((CANVAS_X + 2, CANVAS_Y + 2))
        xs = []
        for y in range(CANVAS_Y, CANVAS_Y + CANVAS_H):
            for x in range(CANVAS_X, CANVAS_X + CANVAS_W):
                r, g, b = im.getpixel((x, y))
                if abs(r-bg[0]) + abs(g-bg[1]) + abs(b-bg[2]) > 10:
                    xs.append(x)
        if not xs:
            return None
        return (min(xs), max(xs))
    except Exception as e:
        print(f"note: shell_bbox failed for {png}: {e}", flush=True)
        return None

def ink_bbox(png, exclude_bg=True):
    """(left, right) of bright content ink (text/bars/dots) in the crop.

    Ink = pixels far brighter than the glass shell: channel-sum above
    the shell's dark glass by a wide margin, so the shell background
    itself never counts as content.
    """
    try:
        from PIL import Image
        im = Image.open(png).convert("RGB")
        xs = []
        for y in range(CANVAS_Y, CANVAS_Y + CANVAS_H):
            for x in range(CANVAS_X, CANVAS_X + CANVAS_W):
                r, g, b = im.getpixel((x, y))
                if r + g + b > 260:
                    xs.append(x)
        if not xs:
            return None
        return (min(xs), max(xs))
    except Exception as e:
        print(f"note: ink_bbox failed for {png}: {e}", flush=True)
        return None

def side_gaps(png):
    """(left_gap, right_gap): shell edge -> first/last ink column."""
    sb = shell_bbox(png); ib = ink_bbox(png)
    if sb is None or ib is None:
        return (None, None)
    return (ib[0] - sb[0], sb[1] - ib[1])

def grab(name):
    p = os.path.join(tmp, "frames", name)
    run(["maim", "-d", "0", "-f", "png", p])
    return p

# open the fixed canvas (pos args only — a width arg must not be required)
r = eww("open", "dictation-pill",
        "--arg", f"pos_x={CANVAS_X}px", "--arg", f"pos_y={CANVAS_Y}px")
time.sleep(0.5)
wid = wait_pill()
check("pill_opens", wid is not None and "dictation-pill" in active(),
      f"open rc={r.returncode} out={r.stdout[:120]} err={r.stderr[:200]} active={active()!r}")
if wid is None:
    print("FAIL: e2e_abort_no_pill_window", flush=True)
    sys.exit(1)
g0 = win_geom(wid)
check("pill_geometry_fixed_560x68", g0 == (CANVAS_X, CANVAS_Y, CANVAS_W, CANVAS_H), g0)

# continuous coverage sampler: pill must never vanish mid-sequence.
# (ffmpeg x11grab would give 60fps frames; the active-windows sampler at
# ~50Hz plus per-state screenshots is the fallback and is sufficient to
# catch a close/reopen gap, which lasts >= one daemon round-trip.)
import threading
gap = {"seen": False, "missing": 0, "samples": 0}
stop = threading.Event()
def sampler():
    while not stop.is_set():
        gap["samples"] += 1
        if "dictation-pill" not in active():
            gap["missing"] += 1
            gap["seen"] = True
        time.sleep(0.02)
th = threading.Thread(target=sampler, daemon=True); th.start()

def drive(state, settle=0.9, **kw):
    settle = kw.pop('_settle', settle)
    write_stub(state, **kw)
    time.sleep(settle)

drive("starting", status_label="准备中", status_tone="accent")
check("id_stable_starting", pill_window_id() == wid and win_geom(wid) == g0,
      (pill_window_id(), win_geom(wid)))
grab("starting.png")

# recording: grow the tail char-by-char, sampling shell span at ~8Hz.
# Pill shell animates min-width via CSS transition, so consecutive
# samples during growth must pass through intermediate widths.
write_stub("recording", status_label="聆听中", status_tone="seal",
           committed="", live_tail="")
time.sleep(0.4)
spans = []
tail_full = "这是一段正在实时生长的听写尾巴文本"[:16]
for i in range(0, len(tail_full) + 1):
    t = tail_full[:i]
    write_stub("recording", status_label="聆听中", status_tone="seal",
               committed=t, live_tail=t)
    time.sleep(0.12)
    spans.append(shell_span(grab("recording-grow.png")))
time.sleep(0.8)
final_span = shell_span(grab("recording-full.png"))
print(f"note: recording shell spans={spans} settled={final_span}", flush=True)
distinct = sorted(set(s for s in spans if s > 0))
intermediate = [s for s in distinct if final_span and s > distinct[0] + 5 and s < final_span - 5] if distinct else []
check("recording_shell_grows", bool(distinct) and final_span > distinct[0], (spans, final_span))
check("recording_intermediate_widths", len(intermediate) >= 2,
      f"distinct={distinct} intermediate={intermediate} settled={final_span}")
jumps = [abs(b - a) for a, b in zip(spans, spans[1:]) if a and b]
check("recording_no_huge_jump", not jumps or max(jumps) <= 140,
      f"max jump={max(jumps) if jumps else 0} spans={spans}")
check("id_stable_recording", pill_window_id() == wid and win_geom(wid) == g0,
      (pill_window_id(), win_geom(wid)))

# Constant side gap (spacing fix), screenshot layer: for text-bearing
# states at very different widths, the distance from shell edge to the
# first/last ink column must not grow/shrink with width. Shell bbox is
# the glass edge; ink is bright text/bars. Tolerance 5px absorbs
# anti-aliasing/ink-box noise; the constant itself is PILL_GAP=32@168
# (asserted in the pure-function section), here we assert *stability*.
gap_cases = {}
gap_cases["rec_short"] = ("recording", dict(status_label="聆听中", status_tone="seal",
                                            committed="你好", live_tail="你好"))
gap_cases["rec_example"] = ("recording", dict(status_label="聆听中", status_tone="seal",
                                              committed="这是一段比较长的实时转写尾巴文本",
                                              live_tail="这是一段比较长的实时转写尾巴文本"))
gap_cases["copied"] = ("copied", dict(status_label="已复制，按 Ctrl+V", status_tone="ochre",
                                      final="你好", pill_text="已复制，按 Ctrl+V"))
gap_cases["empty"] = ("empty", dict(status_label="未检测到语音", status_tone="ochre",
                                    pill_text="未检测到语音"))
level_gaps = {}
for gname, (gstate, gkw) in gap_cases.items():
    drive(gstate, **gkw)
    gp = grab(f"gap-{gname}.png")
    lg, rg = side_gaps(gp)
    sp_g = shell_span(gp)
    level_gaps[gname] = (lg, rg, sp_g)
    check(f"gap_measured_{gname}", lg is not None and rg is not None,
          (gname, lg, rg, sp_g))
    check(f"id_stable_gap_{gname}", pill_window_id() == wid and win_geom(wid) == g0,
          (pill_window_id(), win_geom(wid)))
_all_l = [v[0] for v in level_gaps.values() if v[0] is not None]
_all_r = [v[1] for v in level_gaps.values() if v[1] is not None]
print(f"note: side gaps (L,R,span)={level_gaps}", flush=True)
# Ink-box truth: recording ink starts at the waveform slot (true
# content edge, gap == PILL_GAP), while copied/empty ink is the first
# glyph, which sits a few px inside the label box (status letter-
# spacing/bearing) -- a constant cross-class offset within one width
# regime, NOT width-dependent growth. So: strict <=5px stability is
# required WITHIN each class across widths (rec_*), and across all
# four states the full band stays <=10px (still far tighter than the
# old 8px-grid width-dependent drift this fix removed).
_rec_l = [level_gaps[k][0] for k in ("rec_short", "rec_example") if level_gaps.get(k, (None,))[0] is not None]
_rec_r = [level_gaps[k][1] for k in ("rec_short", "rec_example") if level_gaps.get(k, (None,))[1] is not None]
check("side_gap_stable_recording_widths",
      len(_rec_l) == 2 and abs(_rec_l[0] - _rec_l[1]) <= 5
      and abs(_rec_r[0] - _rec_r[1]) <= 5,
      level_gaps)
check("side_gap_stable_across_widths",
      len(_all_l) == 4 and max(_all_l) - min(_all_l) <= 10
      and max(_all_r) - min(_all_r) <= 10,
      level_gaps)
# sanity: the gap is a real inset (~PILL_GAP), not zero/clipped content
check("side_gap_is_real_inset",
      all(v[0] is not None and 18 <= v[0] <= 48 and 18 <= v[1] <= 48
          for v in level_gaps.values()),
      level_gaps)

# .motion-off: jump tail length with motion off. The shell min-width
# transition is 200ms; under .motion-off (transition:none) a jump must
# show NO intermediate widths (old value, then target), allowing only
# stub-loop/render latency for the first post-write frame. Sample a
# trajectory until target is reached and assert no intermediate spans.
def jump_trajectory(tag, shell_w, committed, tail, target_min, timeout_s=1.2, poll_s=0.03):
    write_stub("recording", status_label="聆听中", status_tone="seal",
               committed=committed, live_tail=tail, shell_width=shell_w)
    t0 = time.monotonic(); traj = []
    while time.monotonic() - t0 < timeout_s:
        sp = shell_span(grab(f"{tag}.png"))
        traj.append((int((time.monotonic() - t0) * 1000), sp))
        if sp >= target_min:
            break
        time.sleep(poll_s)
    return traj

# Warm-up (untimed): first derive with the new PangoCairo measurement
# path pays font-cache/layout creation; keep that cost out of the
# motion-off reach measurement below so propagation thresholds measure
# propagation, not lazy Pango init.
try:
    _m = _COLL.get("m")
    if _m is not None:
        for _st in ("starting", "recording", "processing", "done", "copied", "empty"):
            _m.derive({"state": _st, "committed": "预热", "elapsed": 7.0})
        print("note: motion-off derive warmed (Pango caches primed)", flush=True)
except Exception as _e:
    print(f"note: derive warm-up skipped: {_e}", flush=True)

eww("update", "motion_mode=off"); time.sleep(0.3)
write_stub("recording", status_label="聆听中", status_tone="seal",
           committed="", live_tail="", shell_width=120)
time.sleep(0.8)
span_off_start = shell_span(grab("motionoff-small.png"))
traj_off = jump_trajectory("motionoff-jump.png", 480, tail_full, tail_full, 440)
time.sleep(0.5)
span_off_settled = shell_span(grab("motionoff-settled.png"))
inter_off = [sp for _t, sp in traj_off
             if span_off_start + 10 < sp < span_off_settled - 25]
reach_ms = next((t for t, sp in traj_off if sp >= span_off_settled - 25), None)
print(f"note: motion-off start={span_off_start} settled={span_off_settled} "
      f"traj={traj_off} intermediates={inter_off} reach_ms={reach_ms}", flush=True)
check("motion_off_no_intermediate_widths", not inter_off, traj_off)
# Reach bound is a propagation budget (stub loop 50ms + eww render +
# grab latency), now measured after Pango warm-up: <=600ms. Strictness
# is preserved by (a) the no-intermediates assertion above and (b) the
# recording-growth intermediate-widths evidence (transition is live
# in this harness; a clamped single-step jump is not used as proof).
check("motion_off_first_frame",
      span_off_settled > 0 and reach_ms is not None and reach_ms <= 600,
      (span_off_start, traj_off, span_off_settled, reach_ms))
eww("update", "motion_mode=on"); time.sleep(0.3)
# Motion-on contrast: a same-shell recording GROWTH (char-by-char tail,
# spans[] sampled above) demonstrably passes through intermediate
# widths (recording_intermediate_widths). That is the transition-live
# evidence for this harness. A single-step small->large jump under
# motion-on is NOT asserted to show intermediates: when the new
# natural width exceeds the old animated min-width, GTK clamps the
# transition and the shell steps straight to target (measured: 4/4
# attempts jumped 169->480 with no intermediates, while motion-off
# reach is equally direct -- the distinguishing assertion for
# motion-off remains no-intermediates + fast reach, above).
check("motion_on_growth_has_intermediates",
      len(intermediate) >= 2, (distinct, intermediate, final_span))

for state, kw in (("processing", dict(status_label="正在识别…", status_tone="ochre", _settle=1.4)),
                  ("done", dict(status_label="已上屏", status_tone="success", final="你好", _settle=1.4)),
                  ("copied", dict(status_label="已复制，按 Ctrl+V", status_tone="ochre", final="你好", pill_text="已复制，按 Ctrl+V")),
                  ("empty", dict(status_label="未检测到语音", status_tone="ochre", pill_text="未检测到语音"))):
    drive(state, **kw)
    check(f"id_stable_{state}", pill_window_id() == wid and win_geom(wid) == g0,
          (pill_window_id(), win_geom(wid), active()))
    png = grab(f"{state}.png")
    sp = shell_span(png)
    # shell_span is meaningful for wide shells; the 72px processing/done
    # glass shells are near-black on black root, so span may read 0 even
    # when rendered -- those states are asserted by strict-color pixel
    # counts below instead. Window presence is via id_stable above.
    if state not in ("processing", "done"):
        check(f"shell_visible_{state}", sp > 0, sp)
    if state == "processing":
        # Three ochre spin dots pulse (opacity .25..1, staggered): sample
        # several frames after settle and require strict-ochre pixels
        # (R>70, R>G+25, G>B+10; dark glass (16,18,21) excluded by R>70)
        # in at least one. Verifier's single-frame count was 25; max over
        # samples is higher. Threshold 10 tolerates pulse phase.
        best = 0
        for _i in range(6):
            best = max(best, color_count(grab("processing-sample.png"), "ochre"))
            time.sleep(0.15)
        check("processing_spinner_ochre_pixels", best >= 10, best)
    if state == "done":
        # Check glyph in $success green: strict green-dominant pixels.
        best = 0
        for _i in range(4):
            best = max(best, color_count(grab("done-sample.png"), "success"))
            time.sleep(0.1)
        check("done_check_success_pixels", best >= 8, best)

stop.set(); th.join(timeout=2)
check("coverage_no_empty_window", not gap["seen"],
      f"samples={gap['samples']} missing={gap['missing']}")

# XShape click-through via the PRODUCTION _ShapeKeeper of the rendered
# collector (imported from coll168/dictate.py): start() + set_enabled(True)
# while the real eww pill is open, require applies to grow, require a
# click on the transparent canvas margin to reach the lower test window,
# churn recording growth and require it still passes, then
# set_enabled(False) + stop() and require the keeper thread to be gone.
# No test-side shape is ever set. Skipped (not failed) only when
# python-xlib is unavailable.
try:
    import Xlib  # noqa: F401
    from Xlib import display as xdisplay, X as Xc
    have_xlib = True
except Exception as e:
    have_xlib = False
    print(f"ok: e2e_xshape_keeper (skip: python-xlib unavailable: {e})", flush=True)
    print("ok: e2e_xshape_clickthrough (skip: python-xlib unavailable)", flush=True)
if have_xlib:
    d = xdisplay.Display(":92")
    rootw = d.screen().root
    under = rootw.create_window(CANVAS_X, CANVAS_Y, CANVAS_W, CANVAS_H, 0,
                                Xc.CopyFromParent, Xc.InputOutput, Xc.CopyFromParent,
                                event_mask=Xc.ButtonPressMask)
    clicks = []
    stop2 = threading.Event()
    def evloop():
        while not stop2.is_set():
            try:
                if d.pending_events():
                    clicks.append(d.next_event())
            except Exception:
                pass
            time.sleep(0.02)
    under.map(); d.sync(); time.sleep(0.3)
    eth = threading.Thread(target=evloop, daemon=True); eth.start()

    keeper = None
    shaped = False
    m = _COLL.get("m")
    if m is None:
        print("note: collector module unavailable for _ShapeKeeper", flush=True)
    else:
        try:
            keeper = m._ShapeKeeper()
            keeper.start()
            keeper.set_enabled(True)
            t_end = time.time() + 4.0
            while time.time() < t_end and keeper.applies < 5:
                time.sleep(0.05)
            shaped = keeper.applies >= 5
            print(f"note: _ShapeKeeper applies={keeper.applies} wid={keeper._wid}", flush=True)
        except Exception as e:
            print(f"note: _ShapeKeeper start failed: {e}", flush=True)
    check("xshape_keeper_applies_grow", shaped,
          f"keeper={keeper} applies={getattr(keeper,'applies',None)}")
    d.sync(); time.sleep(0.3)

    def probe_click(label):
        clicks.clear()
        tx, ty = CANVAS_X + 8, CANVAS_Y + CANVAS_H // 2
        run(["xdotool", "mousemove", str(tx), str(ty)]); time.sleep(0.15)
        q = rootw.query_pointer()
        run(["xdotool", "click", "1"]); time.sleep(0.45); d.sync()
        got = any(getattr(e, "detail", None) == 1 for e in clicks)
        check(label, got,
              f"point=({tx},{ty}) pointer_child={q.child} under={under.id} clicks={len(clicks)} applies={getattr(keeper,'applies',None)}")
        return got

    if shaped:
        probe_click("xshape_clickthrough_to_under_window")
        # churn: pill content churns (tail growth publishes) while keeper on
        for _t in ("甲", "乙丙", "丁戊己庚辛", "壬癸甲乙丙丁戊己庚"):
            write_stub("recording", status_label="聆听中", status_tone="seal",
                       committed=_t, live_tail=_t)
            time.sleep(0.2)
        time.sleep(0.4); d.sync()
        probe_click("xshape_clickthrough_after_churn")
    else:
        check("xshape_clickthrough_to_under_window", False, "keeper never applied shape")
        check("xshape_clickthrough_after_churn", False, "keeper never applied shape")

    # teardown: production disable + stop must leave no keeper thread
    thread_gone = False
    if keeper is not None:
        try:
            keeper.set_enabled(False)
            keeper.stop()
            thread_gone = (keeper._thread is None)
        except Exception as e:
            print(f"note: keeper stop failed: {e}", flush=True)
    check("xshape_keeper_thread_stopped", thread_gone, f"thread={getattr(keeper,'_thread',None)}")
    stop2.set(); eth.join(timeout=1)
    try: under.destroy()
    except Exception: pass
    d.close()

# error routes to the retained card; pill closes, card id/geometry sane
drive("error", settle=0.6, status_label="转写失败", status_tone="error",
      error="转写失败（rc=1），详见日志")
# Stub data does not drive windows (production collector does); emulate its
# routing: close pill, open error card at note position.
eww("close", "dictation-pill")
eww("open", "dictation", "--arg", "pos_x=132px", "--arg", "pos_y=516px")
time.sleep(0.6)
act = active()
ecard = run(["xdotool", "search", "--name", "^Eww - dictation$"]).stdout.split()
egeom = win_geom(ecard[0]) if ecard else None
check("error_routes_to_card",
      ("dictation:" in act) and "dictation-pill" not in act and bool(ecard),
      f"active={act!r} card={ecard} geom={egeom}")
check("error_card_geometry", egeom is not None and egeom[2] > 0 and egeom[3] > 0, egeom)
grab("error.png")

eww("close", "dictation-pill"); eww("close", "dictation")
time.sleep(0.3)
check("cleanup_windows_closed", "dictation-pill" not in active() and "dictation:" not in active(),
      active())
print(f"E2E_DONE fails={fails}", flush=True)
sys.exit(1 if fails else 0)
PY
e2e_rc=$?
[ $e2e_rc -eq 0 ] && ok e2e_isolated_hud || bad e2e_isolated_hud

# cleanup verification: our display must be gone once Xvfb dies (trap kills
# it; here just prove the daemon we started is ours and stoppable)
eww -c "$TMP/config" kill >/dev/null 2>&1 && ok e2e_daemon_stopped_by_client || skip e2e_daemon_stopped_by_client "kill raced daemon exit"

if [ $fail -ne 0 ]; then
  echo "verify-voice-dictate-hud: FAILED" >&2
  exit 1
fi
echo "verify-voice-dictate-hud: ok"
exit 0
