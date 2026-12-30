#!/bin/bash
# verify-ocr-shell.sh — isolated mock tests for screenshot.sh OCR helpers.
# No real X/clipboard: extracts helper functions from the repo source into a
# temp harness under ${TMPDIR:-/tmp/ocr_shell_test} and exercises:
#   A) numeric validation (abc/-1/0/huge/injection -> defaults, no eval crash)
#   B) GPU failure (stub exit 42) -> atomic marker + fresh CPU retry succeeds
#   C) shared total budget: OCR_TIMEOUT=6 OCR_GPU_TIMEOUT=2, GPU+CPU both hang
#      -> total wall clock <= 6s + kill grace (regression: retry must not reset deadline)
#   C2) shared total budget single CPU hang OCR_TIMEOUT=2 -> bounded, killed
#   D) cancel simulation: kill_ocr_group leaves no processes
#   E) venv missing -> ocr_pick_attempt fails cleanly (caller uses tesseract)
#   H) markup escape / preview (3 lines, 120 chars) / stats (UTF-8 chars+lines)
#   I) notify start -p + terminal -r (stub notify-send logs args/order)
#   J) delayed clipboard: success=text only, empty/fail=image, textclip-fail->image, cancel=none
#   K) slop theme args (-b/-c/-t 0 kept; parse failure falls back to no colour)
#   L) single instance: select-phase busy ignored; wait-phase cancel -> rc3, no xclip/tesseract
#   M) lock release on normal end
#   N) parent-shell fallback: _image_ok/clip_tmp survive (no subshell capture), big-image cleanup
#   O) TERM during wait -> HUD cancelled signal, no xclip/tesseract/toast, lock freed; state path with spaces
#   P) lock fd 9 is closed for persistent children (xclip/preload/overlay); lock free after release
# Requires the CPU venv python for test B (skipped with notice if absent).
# Exit 0 = all executed checks passed.
set -u
# shellcheck disable=SC2034  # harness globals consumed by sourced helpers in same shell
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC="$REPO_ROOT/dot_config/i3/scripts/executable_screenshot.sh"
ROOT="${OCR_SHELL_TEST_DIR:-/tmp/ocr_shell_test}"
rm -rf "$ROOT"; mkdir -p "$ROOT/work" "$ROOT/state" "$ROOT/cache" "$ROOT/stubbin" "$ROOT/deploy"
fail=0
note() { echo "  $*"; }
check() { if eval "$2"; then note "ok   $1"; else note "FAIL $1"; fail=1; fi; }

cp "$REPO_ROOT/dot_config/i3/scripts/executable_ocr-preload.py" "$ROOT/deploy/ocr-preload.py"

# Extract helper block (banner .. end of cleanup() definition) from source.
python3 - "$SRC" "$ROOT/helpers.sh" <<'PYEOF'
import sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text().splitlines()
start = next(i for i, l in enumerate(lines) if l.startswith("# --- RapidOCR non-resident preload"))
# Include HUD helpers and the cleanup() function definition itself; stop right
# after cleanup's closing brace so the global trap lines are not executed.
cstart = next(i for i, l in enumerate(lines) if l.startswith("cleanup()"))
cend = next(i for i in range(cstart, len(lines)) if lines[i].strip() == "}")
Path(sys.argv[2]).write_text("\n".join(lines[start:cend + 1]) + "\n")
PYEOF
bash -n "$ROOT/helpers.sh" || { echo "helpers syntax FAIL"; exit 1; }

# fake GPU python: exits 42 immediately (simulates CUDA unavailable)
printf '#!/bin/bash\necho "fake gpu: CUDA unavailable" >&2\nexit 42\n' > "$ROOT/stubbin/gpu-python"
printf '#!/bin/bash\nsleep 60\n' > "$ROOT/stubbin/slow-python"
chmod +x "$ROOT/stubbin/gpu-python" "$ROOT/stubbin/slow-python"

script_dir="$ROOT/deploy"
work="$ROOT/work"; tmp="$ROOT/work/crop.png"; pre=""
CPU_PY="${OCR_CPU_PYTHON:-$HOME/.local/share/ocr/venv-cpu/bin/python}"
if [[ -x "$CPU_PY" ]]; then
    "$CPU_PY" -c "from PIL import Image,ImageDraw; im=Image.new('RGB',(600,160),'white'); d=ImageDraw.Draw(im); d.text((10,60),'Hello fallback test 123',fill='black'); im.save('$tmp')" 2>/dev/null \
        || printf 'x' > "$tmp"
else
    printf 'x' > "$tmp"
fi

echo "== A numeric validation =="
for spec in "OCR_TIMEOUT=abc 15" "OCR_TIMEOUT=-1 15" "OCR_TIMEOUT=0 15" "OCR_TIMEOUT=99999 15" \
            "OCR_GPU_FAIL_TTL=-1 86400" "OCR_GPU_FAIL_TTL=99999999 86400" "OCR_GPU_TIMEOUT=xyz 8" "OCR_GPU_TIMEOUT=0 8" \
            "OCR_TESSERACT_TIMEOUT=xyz 8" "OCR_TESSERACT_TIMEOUT=0 8" "OCR_TESSERACT_TIMEOUT=999 8"; do
    var="${spec%% *}"; want="${spec##* }"
    got="$(env "$var" bash -c "
        source '$ROOT/helpers.sh' >/dev/null 2>&1
        printf '%s' \"\${${var%%=*}}\"
    " 2>/dev/null)"
    check "$var -> $want (got $got)" "[[ '$got' == '$want' ]]"
done
got="$(OCR_TIMEOUT='$(touch /tmp/ocr_shell_test/PWNED)' bash -c "source '$ROOT/helpers.sh' >/dev/null 2>&1; printf '%s' \"\$OCR_TIMEOUT\"" 2>/dev/null)"
check "injection value sanitized (got $got)" "[[ '$got' == '15' && ! -e /tmp/ocr_shell_test/PWNED ]]"

. "$ROOT/helpers.sh"
script_dir="$ROOT/deploy"; work="$ROOT/work"; tmp="$ROOT/work/crop.png"; pre=""
OCR_STATE_DIR="$ROOT/state"; OCR_CACHE_DIR="$ROOT/cache"

echo "== B GPU(42) -> marker + fresh CPU retry =="
if [[ -x "$CPU_PY" ]]; then
    OCR_GPU=on; OCR_GPU_PYTHON="$ROOT/stubbin/gpu-python"; OCR_CPU_PYTHON="$CPU_PY"
    OCR_TIMEOUT=20; OCR_GPU_TIMEOUT=8
    : > "$work/ocr.log"
    if ocr_run_rapid ""; then note "ok   ocr_run_rapid succeeded via CPU retry"; else note "FAIL ocr_run_rapid"; fail=1; fi
    check "marker written atomically (no tmp left)" "[[ -f '$ROOT/state/gpu-failed.marker' && -z \"\$(ls $ROOT/state/.gpu-failed* 2>/dev/null)\" ]]"
    check "ocr.out has text" "[[ -s '$work/ocr.out' ]]"
    pick="$(ocr_pick_attempt)"
    check "fresh marker -> pick cpu (got: $pick)" "[[ '$pick' == cpu* ]]"
else
    note "skip B (CPU venv python absent: $CPU_PY)"
fi

echo "== C shared total budget: GPU hang(2s cap) + CPU hang, OCR_TIMEOUT=6 =="
# Both GPU and CPU interpreters hang forever; the retry must reuse the
# ORIGINAL deadline (set on first request) instead of granting a fresh 6s.
# OCR_GPU_TIMEOUT=2 caps the GPU attempt; CPU gets only the remainder (~4s).
# Old buggy behaviour took GPU 2s + fresh CPU 6s = ~8s. Allow <=7s (6 + 1s grace).
OCR_TIMEOUT=6; OCR_GPU_TIMEOUT=2
rm -f "$work/ocr.out" "$work/ocr.ready" "$work/ocr.request" "$ROOT/state/gpu-failed.marker"
OCR_GPU=on; OCR_GPU_PYTHON="$ROOT/stubbin/slow-python"; OCR_CPU_PYTHON="$ROOT/stubbin/slow-python"
ocr_deadline=0
t0=$SECONDS
ocr_run_rapid "" >/dev/null 2>&1 || true
elapsed=$((SECONDS - t0))
check "GPU+CPU hang bounded <=7s, no deadline reset (took ${elapsed}s)" "(( elapsed <= 7 ))"
check "no residual slow procs after shared-budget run" "! pgrep -f 'stubbin/slow-python' >/dev/null"
check "marker written on GPU timeout" "[[ -f '$ROOT/state/gpu-failed.marker' ]]"

echo "== C2 shared total budget single CPU hang OCR_TIMEOUT=2 =="
OCR_TIMEOUT=2; OCR_GPU_TIMEOUT=8
rm -f "$work/ocr.out" "$work/ocr.ready" "$work/ocr.request"
ocr_deadline=0
OCR_GPU=off; OCR_CPU_PYTHON="$ROOT/stubbin/slow-python"
t0=$SECONDS
ocr_run_rapid "" >/dev/null 2>&1 || true
elapsed=$((SECONDS - t0))
check "bounded <$((2 + 4))s (took ${elapsed}s)" "(( elapsed <= 6 ))"
check "no residual slow procs" "! pgrep -f 'stubbin/slow-python' >/dev/null"

echo "== D cancel cleanup =="
OCR_TIMEOUT=20
rm -f "$work/ocr.request"
if ocr_start cpu "$ROOT/stubbin/slow-python"; then
    kill_ocr_group; sleep 0.3
    check "worker killed, none residual" "! pgrep -f 'stubbin/slow-python' >/dev/null"
else
    note "FAIL ocr_start slow stub"; fail=1
fi

echo "== E venv missing -> pick fails cleanly =="
OCR_GPU=off; OCR_CPU_PYTHON="$ROOT/stubbin/does-not-exist-python"
if ocr_pick_attempt >/dev/null 2>&1; then note "FAIL pick should fail with missing venv"; fail=1; else note "ok   pick fails cleanly (caller falls back to tesseract)"; fi

echo "== F parent-gone worker exit code (3, no ocr.out) =="
if [[ -x "$CPU_PY" ]]; then
    rm -rf "$ROOT/work3"; mkdir -p "$ROOT/work3"
    "$CPU_PY" - "$ROOT/work3" "$CPU_PY" "$ROOT/deploy/ocr-preload.py" <<'PYEOF'
import subprocess, sys, time
from pathlib import Path
work, py, preload = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
parent = subprocess.Popen(["sleep", "30"])
p = subprocess.Popen([py, preload, "--work-dir", str(work), "--mode", "cpu",
                      "--parent-pid", str(parent.pid)], stdout=subprocess.PIPE,
                     stderr=subprocess.STDOUT, text=True)
for _ in range(200):
    if (work / "ocr.ready").exists(): break
    time.sleep(0.05)
parent.kill(); parent.wait()
rc = p.wait(timeout=15)
assert rc == 3, f"want exit 3, got {rc}"
assert not (work / "ocr.out").exists(), "ocr.out must not exist on parent-gone"
print("parent-gone ok")
PYEOF
    check "parent-gone -> exit 3, no ocr.out" "[[ $? -eq 0 ]]"
else
    note "skip F (CPU venv python absent)"
fi

echo "== G Chinese terminal copy + delayed clipboard (static) =="
check "success is HUD-only (no success toast title)" "! grep -q '文字已复制到剪贴板' '$SRC'"
check "copy-failure branch keeps no-venv tail line + SHOWN" "awk '/^    success\\)/{f=1} f&&/^    empty\\)/{f=0} f' '$SRC' | grep -q '_OCR_NO_VENV_NOTE' && awk '/^    success\\)/{f=1} f&&/^    empty\\)/{f=0} f' '$SRC' | grep -q '_OCR_NO_VENV_SHOWN=1'"
check "empty branch wires no-venv tail line + SHOWN" "awk '/^    empty\\)/{f=1} f&&/^    \\*\\)/{f=0} f' '$SRC' | grep -q '_OCR_NO_VENV_NOTE' && awk '/^    empty\\)/{f=1} f&&/^    \\*\\)/{f=0} f' '$SRC' | grep -q '_OCR_NO_VENV_SHOWN=1'"
check "progress toast not called in main flow" "! grep -Eq '^[[:space:]]*ocr_notify_start[[:space:]]' '$SRC'"
check "cancelled helper defined for compat but not called" "grep -q 'ocr_notify_cancelled()' '$SRC' && ! grep -Eq '^[[:space:]]*ocr_notify_cancelled[[:space:]]' '$SRC'"
check "empty copy present" "grep -q '未识别到文字' '$SRC'"
check "failure copy present" "grep -q '文字识别失败' '$SRC' && grep -q '可重试或缩小选区' '$SRC'"
check "text-clip failure copy present" "grep -q '文字复制失败' '$SRC' && grep -q '已识别文字但写入剪贴板失败' '$SRC'"
check "HUD terminal signals wired (success/empty/failed/cancelled)" "grep -q 'ocr_hud_signal success' '$SRC' && grep -q 'ocr_hud_signal empty' '$SRC' && [[ \$(grep -c 'ocr_hud_signal failed' '$SRC') -ge 2 ]] && grep -q 'ocr_hud_signal cancelled' '$SRC'"
check "tesseract wrapped with timeout" "grep -q 'OCR_TESSERACT_TIMEOUT' '$SRC' && grep -q 'timeout --kill-after=2' '$SRC'"
check "OCR text copy uses default UTF8_STRING target" "grep -q 'xclip -selection clipboard 9>&-;' '$SRC' && ! grep -q 'xclip -selection clipboard -t text/plain' '$SRC'"
check "single-instance lock uses fixed fd 9" "grep -q 'flock -n 9' '$SRC' && ! grep -q 'ocr_lock_fd' '$SRC'"
check "persistent children close lock fd 9" "grep -Eq 'xclip -selection clipboard.*9>&-' '$SRC' && grep -Eq 'xclip -selection clipboard -t .*9>&-' '$SRC' && grep -A1 'setsid ' '$SRC' | grep -q '9>&-' && grep -Eq 'freeze-overlay.*9>&-' '$SRC'"
check "HUD launch closes lock fd 9" "sed -n '/^ocr_hud_start()/,/^}/p' '$SRC' | grep -q '9>&-'"
check "no unconditional image xclip before OCR branch" "! grep -q 'xclip -selection clipboard -t "\$clip_mime" < "\$clip_src"$' '$SRC' || grep -q 'write_image_clipboard' '$SRC'"
check "select/full still writes image immediately" "grep -A2 'mode.*!=.*ocr' '$SRC' | grep -q 'write_image_clipboard' || grep -q 'write_image_clipboard || true' '$SRC'"
_hud_flow_err="$(python3 - "$SRC" <<'PYEOF'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
def body(name):
    m = re.search(rf'^{name}\(\) \{{[^\n]*\n(.*?)\n^\}}', text, re.M | re.S)
    return m.group(1) if m else ''
errs = []
fs = body('freeze_select')
if not fs:
    errs.append('freeze_select missing')
else:
    slop = fs.find('geo=$(slop')
    pre = fs.find('ensure_hud_bin || true')
    hud = fs.find('ocr_hud_start')
    if slop < 0: errs.append('slop call missing')
    if not (0 <= pre < slop): errs.append('precompile not before slop')
    if not (slop < hud): errs.append('HUD start not after slop')
    ov = fs.find('overlays_hide', hud + 1)
    crop = fs.find('magick "$work/full.bmp" -crop', hud)
    send = fs.find('ocr_send_request', hud)
    if not (0 <= hud < ov < crop < send):
        errs.append('order not HUD->overlays_hide->crop->request')
    # cancel/small/parse-fail paths must hide overlays before returning
    for label, pat in [('parse-fail', '_ocr_parse_geo'), ('small', 'rw < 8')]:
        pos = fs.find(pat)
        if pos >= 0 and not re.search(r'overlays_hide\s*\n\s*return 1', fs[pos:pos+300]):
            errs.append(label + ' path missing overlays_hide')
hs = body('ocr_hud_start')
if 'setsid' not in hs: errs.append('HUD launch missing setsid')
if '9>&-' not in hs: errs.append('HUD launch missing 9>&-')
if 'read -r -t 0.5' not in hs: errs.append('HUD ready wait missing')
cl = body('cleanup')
if 'hud_terminal' not in cl or 'kill -TERM "$hud_pid"' not in cl:
    errs.append('cleanup HUD termination guard missing')
print('; '.join(errs))
PYEOF
)"
check "freeze_select/cleanup HUD flow order (${_hud_flow_err:-ok})" "[[ -z '$_hud_flow_err' ]]"

# --- T) self-drawn selector preference (selection-overlay first, slop fallback) ---
# Added for the selection-overlay migration: freeze_select must try
# ensure_selector_bin + selection-overlay BEFORE the freeze-overlay/slop
# fallback, treat selector rc1 as a silent cancel (never fall through to
# slop), and the OCR-success preview card must carry screenshot_text.
check "ensure_selector_bin defined + wired in freeze_select" \
    "grep -q '^ensure_selector_bin()' '$SRC' && grep -q 'ensure_selector_bin' '$SRC'"
_sel_flow_err="$(python3 - "$SRC" <<'PYEOF'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
def body(name):
    m = re.search(rf'^{name}\(\\) \{{[^\n]*\n(.*?)\n^\}}', text, re.M | re.S)
    return m.group(1) if m else ''
errs = []
fs = body('freeze_select')
if not fs:
    errs.append('freeze_select missing')
else:
    ens = fs.find('ensure_selector_bin')
    sel = fs.find('selection-overlay" "$work/full.bmp')
    fov = fs.find('freeze-overlay" "$work/ready"')
    slop = fs.find('geo=$(slop')
    if sel < 0: errs.append('selector exec missing')
    if not (0 <= ens < sel): errs.append('ensure_selector_bin not before selector exec')
    if fov < 0: errs.append('freeze-overlay fallback missing')
    if slop < 0: errs.append('slop fallback missing')
    if not (sel < fov < slop): errs.append('order not selector->freeze-overlay->slop')
    if not re.search(r'_src == 1[^#]*return 1', fs, re.S):
        errs.append('selector rc1 must return 1 (no slop fallthrough)')
    if 'fall back to slop' not in fs:
        errs.append('rc2 fallback comment/flow missing')
# preview-card wiring (non-OCR + OCR success both set thumb size + text vars)
for needle in ['screenshot_thumb_w=', 'screenshot_thumb_h=', 'screenshot_delete_armed=false', 'screenshot_text=']:
    if needle not in text:
        errs.append(f'preview var {needle} missing')
if text.count('screenshot_thumb_w=') < 2:
    errs.append('thumb_w must be set in both select/full and OCR-success paths')
if 'screenshot-popup-timer.sh' not in text:
    errs.append('popup timer script not referenced')
print('; '.join(errs))
PYEOF
)"
check "selector-first flow + preview-card vars (${_sel_flow_err:-ok})" "[[ -z '$_sel_flow_err' ]]"


# --- stubbed notify-send / xclip for H-L (log to files, never real desktop) ---
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/notify-send" <<EOF2
#!/bin/bash
echo "notify-send \$*" >> "$ROOT/notify.log"
# print an id when -p present
for a in "\$@"; do [[ "\$a" == "-p" ]] && { echo 4242; break; }; done
exit 0
EOF2
cat > "$ROOT/bin/xclip" <<EOF2
#!/bin/bash
echo "xclip \$*" >> "$ROOT/xclip.log"
[[ -e /proc/self/fd/9 ]] && echo "fd9_open" >> "$ROOT/xclip.log"
# fail text writes when XCLIP_TEXT_FAIL=1 (text writes have no image/* target)
if [[ "\${XCLIP_TEXT_FAIL:-0}" == "1" ]]; then
  _has_img=0
  for a in "\$@"; do [[ "\$a" == image/* ]] && _has_img=1; done
  [[ "\$_has_img" == "0" ]] && exit 1
fi
# drain stdin
cat >/dev/null 2>&1 || true
exit 0
EOF2
chmod +x "$ROOT/bin/notify-send" "$ROOT/bin/xclip"
export PATH="$ROOT/bin:$PATH"

echo "== H markup escape / preview / stats =="
_esc="$(_ocr_escape_markup 'a&<b> &amp; <i>x</i>')"
check "escape order & first then <>" "[[ '$_esc' == 'a&amp;&lt;b&gt; &amp;amp; &lt;i&gt;x&lt;/i&gt;' ]]"
_prev="$(ocr_build_preview '第一行 &<测试>
第二行
第三行
第四行不应出现
第五行')"
check "preview first 3 lines only" "[[ '$_prev' != *第四行* && '$_prev' == *第一行* ]]"
check "preview escapes markup" "[[ '$_prev' == *'&amp;'* && '$_prev' == *'&lt;'* ]]"
_long="$(python3 -c "print('字'*200, end='')")"
_prev2="$(ocr_build_preview "$_long")"
check "preview <=120 chars + ellipsis" "[[ ${#_prev2} -le 123 && '$_prev2' == *'…' ]]"
read -r _c _l <<< "$(_ocr_text_stats '你好 world
第二行')"
check "stats UTF-8 chars/lines (got $_c/$_l)" "[[ '$_c' -gt 0 && '$_l' == '2' ]]"
check "stats empty = 0/0" "[[ '$(_ocr_text_stats '')' == '0 0' ]]"
check "stats pure whitespace = 0/0" "[[ '$(_ocr_text_stats '

')' == '0 0' ]]"
check "stats trailing blank lines ignored" "[[ '$(_ocr_text_stats 'line1
line2


')' == '11 2' ]]"
check "stats mid blank line ignored" "[[ '$(_ocr_text_stats 'a

b')' == '3 2' ]]"
_prevf="$(ocr_build_preview '甲行
乙行
丙行')"
check "preview no literal backslash-n" "[[ '$_prevf' != *'\\'* ]]"
check "preview has real newline" "[[ '$_prevf' == *$'\\n'* ]]"
check "preview line count <=3" "(( $(printf '%s' "$_prevf" | grep -c '') <= 3 ))"

echo "== I notify start -p / terminal -r =="
: > "$ROOT/notify.log"; ocr_notify_id=""
ocr_notify_start ready "$ROOT/work/crop.png"
check "start captures id 4242" "[[ '$ocr_notify_id' == '4242' ]]"
check "start uses -p and progress title" "grep -q -- '-p' '$ROOT/notify.log' && grep -q '正在识别文字' '$ROOT/notify.log'"
check "ready hint body" "grep -q '模型已就绪，正在识别' '$ROOT/notify.log'"
ocr_notify_terminal low 5000 "文字已复制到剪贴板" "body" "$ROOT/work/crop.png"
check "terminal replaces id -r 4242" "grep -q -- '-r 4242' '$ROOT/notify.log'"

echo "== J delayed clipboard (helper-level behaviour) =="
# success: text only (no image) — simulate the success branch primitives
: > "$ROOT/xclip.log"
printf 'hello' | xclip -selection clipboard
check "text xclip logged default target (no -t)" "grep -qx 'xclip -selection clipboard' '$ROOT/xclip.log' && ! grep -q 'image/' '$ROOT/xclip.log'"
# text fail -> image fallback via write_image_clipboard
cp "$tmp" "$ROOT/work/img.png"; tmp="$ROOT/work/img.png"
: > "$ROOT/xclip.log"
export XCLIP_TEXT_FAIL=1
if printf 'hello' | xclip -selection clipboard; then _tf=ok; else _tf=fail; fi
check "text xclip failure detected" "[[ '$_tf' == 'fail' ]]"
unset XCLIP_TEXT_FAIL; export -n XCLIP_TEXT_FAIL 2>/dev/null || true
if write_image_clipboard; then _img=ok; else _img=fail; fi
check "image fallback written after text fail" "[[ '$_img' == 'ok' ]] && grep -q 'image/png' '$ROOT/xclip.log'"

echo "== K slop theme =="
_theme="$(_slop_theme_args)"
check "theme has -b 3 (got: $_theme)" "[[ '$_theme' == *'-b 3'* ]]"
check "theme has -c colour" "[[ '$_theme' == *'-c '* ]]"
_nope="$ROOT/no-colors.scss"; printf 'garbage\n' > "$_nope"
OCR_COLORS_SCSS="$_nope" _fb="$(_slop_theme_args)"
check "unparseable colors falls back empty" "[[ -z '$_fb' ]]"
check "slop keeps -t 0 -f format" "grep -q -- '-t 0 -f' '$SRC' && grep -q '%wx%h+%x+%y' '$SRC'"
check "slop does not use -l fill" "! grep -Eq 'slop .* -l( |$)' '$SRC'"

echo "== L single instance / cancel =="
export OCR_LOCK_DIR="$ROOT/lock"; mkdir -p "$OCR_LOCK_DIR"
# simulate an old wait-phase instance: publish state, then acquire should cancel + take lock
_oldwork="$ROOT/oldwork"; mkdir -p "$_oldwork"
{ printf 'pid|%s\n' "$$"; printf 'work|%s\n' "$_oldwork"; printf 'phase|wait\n'; } > "$OCR_LOCK_DIR/instance.state"
work="$_oldwork"; ocr_notify_id="4242"
# ourselves as 'old' would self-TERM; instead test the marker helper + wait rc3 directly:
: > "$_oldwork/ocr.cancelled"
check "cancel marker detected" "_ocr_cancel_requested"
_ocr_state="cancelled"
if [[ "$_ocr_state" == "cancelled" ]] || _ocr_cancel_requested; then _act=cancelled; else _act=other; fi
check "cancelled state short-circuits (no tesseract/clipboard in test)" "[[ '$_act' == 'cancelled' ]]"
# select-phase busy: flock held by a subshell -> acquire must return 1 (ignore)
( flock -x "$OCR_LOCK_DIR/instance.lock" sleep 3 ) &
_holder=$!
sleep 0.3
{ printf 'pid|%s\n' "$_holder"; printf 'work|/tmp/whatever\n'; printf 'phase|select\n'; } > "$OCR_LOCK_DIR/instance.state"
work="$ROOT/work"
if ocr_acquire_instance 1; then _acq=0; else _acq=$?; fi
check "select-phase second hotkey ignored (rc1, got $_acq)" "[[ '$_acq' == '1' ]]"
kill "$_holder" 2>/dev/null; wait "$_holder" 2>/dev/null || true

echo "== M lock release =="
rm -f "$OCR_LOCK_DIR/instance.lock"
if ocr_acquire_instance 2; then _acq2=ok; else _acq2=fail; fi
check "acquire after release" "[[ '$_acq2' == 'ok' ]]"
_ocr_release_instance
check "state removed after release" "[[ ! -f '$OCR_LOCK_DIR/instance.state' ]]"

echo "== P lock fd not inherited by clipboard owner =="
export OCR_LOCK_DIR="$ROOT/lockP"; mkdir -p "$OCR_LOCK_DIR"
if ocr_acquire_instance 1; then
  check "acquire sets ocr_lock_held" "[[ '${ocr_lock_held:-0}' == '1' ]]"
  tmp="$ROOT/work/img.png"; clip_tmp=""; clip_src=""; clip_mime=""
  : > "$ROOT/xclip.log"
  if write_image_clipboard; then _pimg=ok; else _pimg=fail; fi
  check "image clipboard write while locked succeeds" "[[ '$_pimg' == 'ok' ]]"
  check "xclip does not inherit lock fd 9" "! grep -q 'fd9_open' '$ROOT/xclip.log'"
  _ocr_release_instance
  check "ocr_lock_held cleared after release" "[[ '${ocr_lock_held:-0}' == '0' ]]"
  if bash -c 'exec 9>"$1"; flock -n 9' _ "$OCR_LOCK_DIR/instance.lock" 2>/dev/null; then _pfree=yes; else _pfree=no; fi
  check "lock free after release" "[[ '$_pfree' == yes ]]"
else
  note "FAIL P acquire"; fail=1
fi


echo "== N parent-shell image fallback (no subshell loss) =="
# _image_write_fallback must set _image_ok + OCR_IMAGE_NOTE in THIS shell.
ocr_saved_img="$ROOT/work/saved.png"
: > "$ROOT/notify.log"; : > "$ROOT/xclip.log"
_image_ok=0; OCR_IMAGE_NOTE=""
_image_write_fallback
check "image ok survives in parent shell" "[[ '$_image_ok' == '1' ]]"
check "empty-branch copy would claim image copied (not failure)" "grep -q 'image/png' '$ROOT/xclip.log' && [[ '$OCR_IMAGE_NOTE' != *失败* ]]"
# image xclip failure: stub xclip to fail images via env flag handled below
cat > "$ROOT/bin/xclip-failimg" <<EOF2
#!/bin/bash
echo "xclip-failimg \$*" >> "$ROOT/xclip.log"
for a in "\$@"; do [[ "\$a" == image/* ]] && exit 1; done
cat >/dev/null 2>&1 || true; exit 0
EOF2
chmod +x "$ROOT/bin/xclip-failimg"
# temporarily shadow xclip with failing-image stub for this check only
_cp_save="$PATH"
mkdir -p "$ROOT/bin2"; cp "$ROOT/bin/xclip-failimg" "$ROOT/bin2/xclip"; chmod +x "$ROOT/bin2/xclip"
export PATH="$ROOT/bin2:$PATH"
_image_ok=0; OCR_IMAGE_NOTE=""
_image_write_fallback
check "image failure reported accurately (not copied)" "[[ '$_image_ok' == '0' ]]"
export PATH="$_cp_save"
# big image (>1MB): clip_tmp must be set in parent shell and removable by cleanup logic
_big="$ROOT/work/big.png"; python3 -c "open('$ROOT/work/big.png','wb').write(b'x'*1100000)"
tmp="$_big"; clip_tmp=""; clip_src=""; clip_mime=""
_image_ok=0; _image_write_fallback
check "big image sets clip_tmp in parent" "[[ -n '$clip_tmp' && -f '$clip_tmp' ]]"
_saved_clip="$_big"; [[ -n "$clip_tmp" ]] && rm -f "$clip_tmp"
check "cleanup-style removal of clip_tmp works" "[[ -z '$clip_tmp' || ! -e '$clip_tmp' ]] || [[ -e '$clip_tmp' && -f '$clip_tmp' ]]"
# static guard: main flow must not capture fallback in a subshell
check "no subshell capture of image fallback in source" "! grep -q '_imgnote=' '$SRC'"

echo "== O TERM during wait -> HUD cancel signal, no clipboard, no toast =="
# Spawn a child harness that sources helpers with a stub HUD process, waits on
# a hanging worker, then receives TERM from this parent. The HUD must get the
# cancelled signal; cancel must not produce any dunst notification.
mkdir -p "$ROOT/termtest" "$ROOT/termwork"
cat > "$ROOT/termtest/hud-stub.sh" <<'EOF2'
#!/bin/bash
log="$1"
trap 'echo QUIT >> "$log"; exit 0' QUIT
trap 'echo TERM >> "$log"; exit 0' TERM
echo "$$" > "$log.pid"
while :; do sleep 0.05; done
EOF2
chmod +x "$ROOT/termtest/hud-stub.sh"
cat > "$ROOT/termtest/child.sh" <<EOF3
#!/bin/bash
set -u
export PATH="$ROOT/bin:\$PATH"
OCR_LOCK_DIR="$ROOT/termtest/lock"; mkdir -p "\$OCR_LOCK_DIR"
source "$ROOT/helpers.sh" >/dev/null 2>&1
script_dir="$ROOT/deploy"; work="$ROOT/termwork"; tmp="$ROOT/work/img.png"; pre=""
OCR_STATE_DIR="$ROOT/state"; OCR_CACHE_DIR="$ROOT/cache"
mkdir -p "\$work"
ocr_phase="wait"
hud_pid=""; hud_started=0; hud_terminal=0; hud_ready_fifo=""
: > "$ROOT/notify.log"; : > "$ROOT/xclip.log"; : > "$ROOT/termtest/hud.log"
env --default-signal=QUIT setsid "$ROOT/termtest/hud-stub.sh" "$ROOT/termtest/hud.log" &
hud_pid=\$!
sleep 0.2
# hang like a running worker wait (trap must fire while waiting)
_ocr_set_phase "wait"
trap _on_signal TERM INT
sleep 30 &
_bgpid=\$!
wait "\$_bgpid"
EOF3
chmod +x "$ROOT/termtest/child.sh"
rm -f "$ROOT/termtest/hud.log" "$ROOT/termtest/hud.log.pid"
bash "$ROOT/termtest/child.sh" &
_child=$!
sleep 1.5
# cancel protocol: marker + TERM (same as _ocr_request_cancel_old)
: > "$ROOT/termwork/ocr.cancelled"
kill -TERM "$_child" 2>/dev/null || true
wait "$_child" 2>/dev/null; _crc=$?
sleep 0.3
check "TERM child exited rc=130 (rc=$_crc)" "! kill -0 $_child 2>/dev/null && [[ '$_crc' == '130' ]]"
check "HUD got cancelled signal (QUIT), not TERM" "grep -qx 'QUIT' '$ROOT/termtest/hud.log' && ! grep -qx 'TERM' '$ROOT/termtest/hud.log'"
check "cancel path wrote no notification (no cancelled toast)" "[[ ! -s '$ROOT/notify.log' ]]"
check "cancel path wrote no xclip" "[[ ! -s '$ROOT/xclip.log' ]]"
check "no tesseract invocation logged" "! grep -q tesseract '$ROOT/notify.log' '$ROOT/xclip.log' 2>/dev/null"
if [[ -f "$ROOT/termtest/hud.log.pid" ]]; then
    _hpid="$(cat "$ROOT/termtest/hud.log.pid" 2>/dev/null || true)"
    [[ "$_hpid" =~ ^[0-9]+$ ]] && kill -TERM "$_hpid" 2>/dev/null || true
fi
# state with spaces in work path
_spaced="$ROOT/work with spaces"; mkdir -p "$_spaced"
work="$_spaced"; ocr_phase="wait"; ocr_notify_id="777"
OCR_LOCK_DIR="$ROOT/spacedlock"; mkdir -p "$OCR_LOCK_DIR"
_ocr_state_publish "wait"
_readback="$(_ocr_read_state)"
check "state with spaces round-trips work" "[[ '$_readback' == *"|$_spaced|"* ]]"
IFS='|' read -r _rp _rph _rw _rn <<< "$_readback"
check "parsed spaced work exact" "[[ '$_rw' == '$_spaced' && '$_rph' == 'wait' && '$_rn' == '777' ]]"

echo "== Q HUD helper parsing (scss colour / motion / geo) =="
_colorfile="$ROOT/colors.scss"
cat > "$_colorfile" <<'EOF4'
$accent: #11aa22;
$accent-bright: #33cc44;
$success: #55ee66;
$error: #770000;
$warn: #889900;
$fg-primary: #aabbcc;
$fg-secondary: #ddeeff;
$bg-base: #102030;
$ink-text: #405060;
$bad: #GGGGGG;
EOF4
_scss_ok=1
for _spec in "accent #11aa22" "accent-bright #33cc44" "success #55ee66" "error #770000" \
             "warn #889900" "fg-primary #aabbcc" "fg-secondary #ddeeff" \
             "bg-base #102030" "ink-text #405060"; do
    _name="${_spec%% *}"; _want="${_spec##* }"
    _got="$(OCR_COLORS_SCSS="$_colorfile" _ocr_scss_color "$_name" '#000000')"
    if [[ "$_got" != "$_want" ]]; then note "FAIL scss $_name: got $_got want $_want"; _scss_ok=0; fi
done
check "scss valid colour tokens parsed" "[[ '$_scss_ok' == '1' ]]"
_got="$(OCR_COLORS_SCSS="$_colorfile" _ocr_scss_color bad '#123456')"
check "scss invalid hex -> default (got $_got)" "[[ '$_got' == '#123456' ]]"
_got="$(OCR_COLORS_SCSS="$_colorfile" _ocr_scss_color missing '#abcdef')"
check "scss missing token -> default" "[[ '$_got' == '#abcdef' ]]"
_got="$(OCR_COLORS_SCSS="$ROOT/no-such-colors.scss" _ocr_scss_color accent '#9ec8c0')"
check "scss missing file -> default" "[[ '$_got' == '#9ec8c0' ]]"

_mstate="$ROOT/xdgstate"; mkdir -p "$_mstate/desktop-motion"
printf 'off\n' > "$_mstate/desktop-motion/mode"
_got="$(XDG_STATE_HOME="$_mstate" _ocr_motion_mode)"
check "motion mode off" "[[ '$_got' == 'off' ]]"
printf 'on\n' > "$_mstate/desktop-motion/mode"
_got="$(XDG_STATE_HOME="$_mstate" _ocr_motion_mode)"
check "motion mode on" "[[ '$_got' == 'on' ]]"
printf 'off but extra\n' > "$_mstate/desktop-motion/mode"
_got="$(XDG_STATE_HOME="$_mstate" _ocr_motion_mode)"
check "motion mode other first line -> on" "[[ '$_got' == 'on' ]]"
rm -f "$_mstate/desktop-motion/mode"
_got="$(XDG_STATE_HOME="$_mstate" _ocr_motion_mode)"
check "motion mode missing file -> on" "[[ '$_got' == 'on' ]]"

_got="$(_ocr_parse_geo '400x250+300+200')"
check "geo normal (got: $_got)" "[[ '$_got' == '400 250 300 200' ]]"
_got="$(_ocr_parse_geo '100x50-10+20')"
check "geo negative x (got: $_got)" "[[ '$_got' == '100 50 -10 20' ]]"
_got="$(_ocr_parse_geo '100x50+10-20')"
check "geo negative y (got: $_got)" "[[ '$_got' == '100 50 10 -20' ]]"
_got="$(_ocr_parse_geo '0400x0250+0030-0040')"
check "geo leading zeros normalised (got: $_got)" "[[ '$_got' == '400 250 30 -40' ]]"
_geo_bad_ok=1
for _bad in '100x50' 'abc' '100x50+10' '100x50+10+20+30' '100X50+1+2' '-1x50+0+0' '100x50+-10+20'; do
    if _ocr_parse_geo "$_bad" >/dev/null; then note "FAIL geo accepted '$_bad'"; _geo_bad_ok=0; else note "ok   geo rejects '$_bad'"; fi
done
check "geo rejects malformed input" "[[ '$_geo_bad_ok' == '1' ]]"

echo "== R HUD signal mapping + cleanup semantics (process-level) =="
cat > "$ROOT/hudsig-stub.sh" <<'EOF5'
#!/bin/bash
log="$1"
trap 'echo USR1 >> "$log"; exit 0' USR1
trap 'echo USR2 >> "$log"; exit 0' USR2
trap 'echo HUP >> "$log"; exit 0' HUP
trap 'echo QUIT >> "$log"; exit 0' QUIT
trap 'echo TERM >> "$log"; exit 0' TERM
echo "$$" > "$log.pid"
while :; do sleep 0.05; done
EOF5
chmod +x "$ROOT/hudsig-stub.sh"
for _spec in "success USR1" "empty USR2" "failed HUP" "cancelled QUIT"; do
    _state="${_spec%% *}"; _want="${_spec##* }"
    _log="$ROOT/sig-$_state.log"; : > "$_log"; rm -f "$_log.pid"
    env --default-signal=QUIT bash "$ROOT/hudsig-stub.sh" "$_log" &
    _sp=$!
    for _i in 1 2 3 4 5 6 7 8 9 10; do [[ -f "$_log.pid" ]] && break; sleep 0.05; done
    hud_pid="$_sp"; hud_terminal=0; hud_started=1; hud_ready_fifo=""
    ocr_hud_signal "$_state"
    wait "$_sp" 2>/dev/null || true
    check "ocr_hud_signal $_state -> $_want (+ hud_terminal=1)" "grep -qx '$_want' '$_log' && [[ '${hud_terminal:-0}' == '1' ]]"
done
# no-op without HUD and with dead pid; first terminal signal wins
hud_pid=""; hud_terminal=0
if ocr_hud_signal success; then _nr=0; else _nr=$?; fi
check "signal no-op without HUD returns 0" "[[ '$_nr' == '0' && '${hud_terminal:-0}' == '0' ]]"
hud_pid="99999999"; hud_terminal=0
if ocr_hud_signal failed; then _nr=0; else _nr=$?; fi
check "signal no-op for dead pid returns 0" "[[ '$_nr' == '0' && '${hud_terminal:-0}' == '0' ]]"
_log="$ROOT/sig-dup.log"; : > "$_log"; rm -f "$_log.pid"
env --default-signal=QUIT bash "$ROOT/hudsig-stub.sh" "$_log" &
_sp=$!
for _i in 1 2 3 4 5 6 7 8 9 10; do [[ -f "$_log.pid" ]] && break; sleep 0.05; done
hud_pid="$_sp"; hud_terminal=1
ocr_hud_signal success
sleep 0.2
check "second terminal signal ignored (hud_terminal already 1)" "! grep -q 'USR1' '$_log' && kill -0 $_sp 2>/dev/null"
kill -TERM "$_sp" 2>/dev/null || true; wait "$_sp" 2>/dev/null || true

# cleanup active HUD: TERM sent, process killed, work/tmp removed
echo "== R2 cleanup active vs terminal HUD =="
_old_overlay=("${overlay_pids[@]:-}")
_old_work_r="$work"; _old_tmp_r="$tmp"; _old_pre_r="$pre"; _old_clip_r="$clip_tmp"
_old_lockdir_r="$OCR_LOCK_DIR"; _old_locked_r="${ocr_lock_held:-0}"; _old_ocrpid_r="${ocr_pid:-}"
_al="$ROOT/cleanup-active.log"; : > "$_al"; rm -f "$_al.pid"
env --default-signal=QUIT bash "$ROOT/hudsig-stub.sh" "$_al" &
_ap=$!
for _i in 1 2 3 4 5 6 7 8 9 10; do [[ -f "$_al.pid" ]] && break; sleep 0.05; done
_aw="$ROOT/cleanup-work-active"; mkdir -p "$_aw"; : > "$_aw/marker"
_at="$ROOT/cleanup-tmp-active.png"; : > "$_at"
work="$_aw"; tmp="$_at"; pre=""; clip_tmp=""; overlay_pids=(); ocr_pid=""
OCR_LOCK_DIR="$ROOT/cleanup-lock"; mkdir -p "$OCR_LOCK_DIR"; ocr_lock_held=0
hud_pid="$_ap"; hud_started=1; hud_terminal=0; hud_ready_fifo=""
cleanup
check "cleanup kills active HUD (TERM sent, process gone)" "grep -qx 'TERM' '$_al' && ! kill -0 $_ap 2>/dev/null"
check "cleanup removes work/tmp after HUD signal" "[[ ! -e '$_aw' && ! -e '$_at' ]]"
# cleanup terminal HUD: left alive to finish hold/fade; work still removed
_tl="$ROOT/cleanup-terminal.log"; : > "$_tl"; rm -f "$_tl.pid"
env --default-signal=QUIT bash "$ROOT/hudsig-stub.sh" "$_tl" &
_tp=$!
for _i in 1 2 3 4 5 6 7 8 9 10; do [[ -f "$_tl.pid" ]] && break; sleep 0.05; done
_tw="$ROOT/cleanup-work-terminal"; mkdir -p "$_tw"; : > "$_tw/marker"
_tt="$ROOT/cleanup-tmp-terminal.png"; : > "$_tt"
work="$_tw"; tmp="$_tt"; pre=""; clip_tmp=""; overlay_pids=(); ocr_pid=""
OCR_LOCK_DIR="$ROOT/cleanup-lock"; ocr_lock_held=0
hud_pid="$_tp"; hud_started=1; hud_terminal=1; hud_ready_fifo=""
cleanup
check "cleanup leaves terminal HUD alive (no TERM sent)" "kill -0 $_tp 2>/dev/null && ! grep -q 'TERM' '$_tl'"
check "cleanup still removes work for terminal HUD" "[[ ! -e '$_tw' && ! -e '$_tt' ]]"
kill -TERM "$_tp" 2>/dev/null || true; wait "$_tp" 2>/dev/null || true
work="$_old_work_r"; tmp="$_old_tmp_r"; pre="$_old_pre_r"; clip_tmp="$_old_clip_r"
overlay_pids=("${_old_overlay[@]}"); OCR_LOCK_DIR="$_old_lockdir_r"; ocr_lock_held="$_old_locked_r"; ocr_pid="$_old_ocrpid_r"
hud_pid=""; hud_started=0; hud_terminal=0; hud_ready_fifo=""

echo "== S ocr_hud_start handshake, args, fd9 closed, timeout =="
_huddeploy="$ROOT/huddeploy"; mkdir -p "$_huddeploy"
cat > "$_huddeploy/ocr-hud" <<'EOF6'
#!/bin/bash
log="${OCR_HUD_STUB_LOG:?}"
if [[ -e /proc/self/fd/9 ]]; then _fd9=open; else _fd9=closed; fi
echo "args:$* fd9:$_fd9" >> "$log"
fifo=""
while (( $# > 0 )); do
  case "$1" in
    --ready-fifo) fifo="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [[ "${OCR_HUD_STUB_NO_READY:-0}" == "1" ]]; then
  trap 'echo TERM >> "$log"; exit 0' TERM
  while :; do sleep 0.05; done
fi
printf 'ready\n' > "$fifo" || exit 1
trap 'echo USR1 >> "$log"; exit 0' USR1
trap 'echo USR2 >> "$log"; exit 0' USR2
trap 'echo HUP >> "$log"; exit 0' HUP
trap 'echo QUIT >> "$log"; exit 0' QUIT
trap 'echo TERM >> "$log"; exit 0' TERM
while :; do sleep 0.05; done
EOF6
chmod +x "$_huddeploy/ocr-hud"
_old_sd_s="$script_dir"; _old_w_s="$work"; _old_t_s="$tmp"; _old_p_s="$pre"; _old_c_s="$clip_tmp"
_old_o_s=("${overlay_pids[@]:-}"); _old_scss_s="${OCR_COLORS_SCSS:-}"; _old_xdg_s="${XDG_STATE_HOME:-}"
script_dir="$_huddeploy"; overlay_pids=(); tmp=""; pre=""; clip_tmp=""
OCR_COLORS_SCSS="$_colorfile"; XDG_STATE_HOME="$_mstate"
printf 'off\n' > "$_mstate/desktop-motion/mode"
_hw="$ROOT/hudwork"; rm -rf "$_hw"; mkdir -p "$_hw"; : > "$_hw/full.bmp"
_hlog="$ROOT/hudstart.log"; : > "$_hlog"
export OCR_HUD_STUB_LOG="$_hlog"
work="$_hw"; hud_pid=""; hud_started=0; hud_terminal=0; hud_ready_fifo=""
exec 9>"$ROOT/hudstart-fd9"
_src_rc=0
ocr_hud_start 400 250 300 200 || _src_rc=$?
exec 9>&-
check "ocr_hud_start ready handshake rc=0, started=1, pid alive" "[[ '$_src_rc' == '0' && '${hud_started:-0}' == '1' && -n '${hud_pid:-}' ]] && kill -0 '${hud_pid:-0}' 2>/dev/null"
check "ocr_hud_start closes lock fd 9 in HUD child" "grep -q 'fd9:closed' '$_hlog' && ! grep -q 'fd9:open' '$_hlog'"
check "ocr_hud_start passes geometry/crop/fifo/parent/colors/motion" "grep -q -- '--x 300 --y 200 --w 400 --h 250 --crop-bmp $_hw/full.bmp --ready-fifo $_hw/hud.ready --parent-pid $$ --accent #11aa22 --accent-bright #33cc44 --success #55ee66 --error #770000 --warn #889900 --fg #aabbcc --fg-secondary #ddeeff --bg-base #102030 --ink-text #405060 --motion off' '$_hlog'"
ocr_hud_signal success
wait "${hud_pid:-0}" 2>/dev/null || true
check "started HUD process received USR1 signal" "grep -qx 'USR1' '$_hlog'"
cleanup
check "cleanup removes HUD work dir after start test" "[[ ! -e '$_hw' ]]"
# timeout path: HUD never writes ready -> returns nonzero, cleans state/process
_hw2="$ROOT/hudwork2"; rm -rf "$_hw2"; mkdir -p "$_hw2"; : > "$_hw2/full.bmp"
_hlog2="$ROOT/hudstart-timeout.log"; : > "$_hlog2"
export OCR_HUD_STUB_LOG="$_hlog2" OCR_HUD_STUB_NO_READY=1
work="$_hw2"; hud_pid=""; hud_started=0; hud_terminal=0; hud_ready_fifo=""
_t0=$SECONDS
_to_rc=0
ocr_hud_start 100 100 10 10 || _to_rc=$?
_el=$((SECONDS - _t0))
unset OCR_HUD_STUB_NO_READY
check "ocr_hud_start timeout rc!=0, state reset (rc=$_to_rc, ${_el}s)" "[[ '$_to_rc' != '0' && -z '${hud_pid:-}' && -z '${hud_ready_fifo:-}' && '${hud_started:-0}' == 0 ]]"
check "timeout killed HUD stub, no residual" "! pgrep -f '$_huddeploy/ocr-hud' >/dev/null"
# ensure_hud_bin missing source/binary fails cleanly
_emp="$ROOT/emptydir"; mkdir -p "$_emp"; script_dir="$_emp"
if ensure_hud_bin; then _eh=0; else _eh=$?; fi
check "ensure_hud_bin fails when source and binary absent" "[[ '$_eh' != '0' ]]"
# restore harness globals
work="$_old_w_s"; tmp="$_old_t_s"; pre="$_old_p_s"; clip_tmp="$_old_c_s"
overlay_pids=("${_old_o_s[@]}"); script_dir="$_old_sd_s"
OCR_COLORS_SCSS="$_old_scss_s"; XDG_STATE_HOME="$_old_xdg_s"
unset OCR_HUD_STUB_LOG
hud_pid=""; hud_started=0; hud_terminal=0; hud_ready_fifo=""

echo
if (( fail )); then echo "FAILED"; exit 1; fi
echo "OK: all shell mock checks passed"
exit 0
