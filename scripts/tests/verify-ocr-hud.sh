#!/bin/bash
# verify-ocr-hud.sh — isolated Xvfb visual/functional tests for ocr-hud.c.
#
# Compiles the repo's dot_config/i3/scripts/ocr-hud.c into a temp dir with
# -Wall -Wextra, starts a private Xvfb (display :90-:99), and exercises:
#   - CLI: --help rc0, bad args rc1 + usage
#   - depth-32 ARGB window, geometry = selection + PAD clamped to root,
#     override_redirect, empty input shape (click-through)
#   - frozen crop 1:1 pixels inside selection
#   - active animation (motion on), terminal SUCCESS/EMPTY/FAILED/CANCELLED
#     visual difference + hold/fade exit timing
#   - --motion off: identical active frames, immediate terminal icon, no fade
#   - small selection (<40px), top-left/bottom-right edge clamping
#   - parent-death exit and SIGTERM immediate exit
#
# Braces: all processes (HUD/Xvfb/picom) are cleaned up by trap. Artifacts are
# written under ${OCR_HUD_ARTIFACT_DIR:-/tmp/ocr-hud-artifacts} and printed.
# Optional full screenshot.sh integration is covered by helper-level tests in
# verify-ocr-shell.sh; this script focuses on the HUD binary under Xvfb.
# Exit 0 = all executed checks passed.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC="$REPO_ROOT/dot_config/i3/scripts/ocr-hud.c"
ART="${OCR_HUD_ARTIFACT_DIR:-/tmp/ocr-hud-artifacts}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ocr-hud-test.XXXXXX")"
BIN="$WORK/ocr-hud"
PROBE="$WORK/xprobe"
BMP="$WORK/desktop.bmp"
mkdir -p "$ART" "$WORK" || { echo "FAIL cannot create work/artifact dirs"; exit 1; }

fail=0
note() { echo "  $*"; }
check() { if eval "$2"; then note "ok   $1"; else note "FAIL $1"; fail=1; fi; }
ARTIFACTS=()
record_artifact() { ARTIFACTS+=("$1"); }

XVFB_PID=""
PICOM_PID=""
HUD_PIDS=()
cleanup_all() {
    local p
    for p in "${HUD_PIDS[@]:-}"; do
        [[ -n "$p" ]] || continue
        kill -TERM "$p" 2>/dev/null || true
    done
    sleep 0.05
    for p in "${HUD_PIDS[@]:-}"; do
        [[ -n "$p" ]] || continue
        kill -KILL "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    if [[ -n "$PICOM_PID" ]]; then
        kill -TERM "$PICOM_PID" 2>/dev/null || true
        sleep 0.05
        kill -KILL "$PICOM_PID" 2>/dev/null || true
        wait "$PICOM_PID" 2>/dev/null || true
    fi
    if [[ -n "$XVFB_PID" ]]; then
        kill -TERM "$XVFB_PID" 2>/dev/null || true
        sleep 0.05
        kill -KILL "$XVFB_PID" 2>/dev/null || true
        wait "$XVFB_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup_all EXIT INT TERM

now_ms() { printf '%s' "$(( $(date +%s%N) / 1000000 ))"; }

# Wait for a direct child to exit (bounded, without blocking on wait).
# Sets WAIT_RC to its exit code; returns 0 on exit, 124 on timeout.
wait_exit() {  # $1=pid $2=timeout_ms
    local pid="$1" limit="$2" i=0 max=$(( $2 / 50 )) st
    while (( i < max )); do
        [[ -e "/proc/$pid" ]] || break
        st="$(sed -n 's/^.*) \([A-Z]\) .*/\1/p' "/proc/$pid/stat" 2>/dev/null || true)"
        [[ "$st" == "Z" ]] && break
        sleep 0.05
        i=$((i + 1))
    done
    if [[ -e "/proc/$pid" ]]; then
        st="$(sed -n 's/^.*) \([A-Z]\) .*/\1/p' "/proc/$pid/stat" 2>/dev/null || true)"
        [[ "$st" == "Z" ]] || { WAIT_RC=124; return 124; }
    fi
    wait "$pid" 2>/dev/null
    WAIT_RC=$?
    return 0
}

capture_root() {  # $1=out.png ; returns 0 on success
    local out="$1"
    if import -display "$DISPLAY" -window root "$out" 2>>"$WORK/import.log"; then
        record_artifact "$out"
        return 0
    fi
    return 1
}

img_diff_nonzero() {  # $1 a.png $2 b.png ; true when pixel difference > 0
    local out
    out="$(magick compare -metric AE "$1" "$2" null: 2>&1 || true)"
    out="${out%% *}"
    awk -v v="$out" 'BEGIN { exit !(v + 0 > 0) }'
}

img_hex() {  # $1 png $2 x $3 y -> hex pixel
    magick "$1" -format "%[hex:p{$2,$3}]" info: 2>/dev/null
}

# Find the depth-32 HUD window and set WIN_* globals.
probe_hud_window() {
    local line kv
    WIN_ID=""; WIN_DEPTH=""; WIN_X=""; WIN_Y=""; WIN_W=""; WIN_H=""
    WIN_OV=""; WIN_INPUT=""; WIN_BORDER=""
    line="$(DISPLAY="$DISPLAY" "$PROBE" windows 2>/dev/null | head -1)"
    [[ -n "$line" ]] || return 1
    for kv in $line; do
        case "$kv" in
            id=*) WIN_ID="${kv#id=}" ;;
            depth=*) WIN_DEPTH="${kv#depth=}" ;;
            x=*) WIN_X="${kv#x=}" ;;
            y=*) WIN_Y="${kv#y=}" ;;
            w=*) WIN_W="${kv#w=}" ;;
            h=*) WIN_H="${kv#h=}" ;;
            override=*) WIN_OV="${kv#override=}" ;;
            input_rects=*) WIN_INPUT="${kv#input_rects=}" ;;
            border=*) WIN_BORDER="${kv#border=}" ;;
        esac
    done
    [[ -n "$WIN_ID" ]]
}

# Launch the HUD with a fresh ready FIFO; sets HUD_PID and waits for "ready".
launch_hud() {  # $1=fifo path; remaining args passed to ocr-hud
    local fifo="$1" ready=""
    shift
    rm -f "$fifo" 2>/dev/null || true
    if ! mkfifo "$fifo" 2>/dev/null; then
        return 1
    fi
    DISPLAY="$DISPLAY" setsid "$BIN" "$@" --ready-fifo "$fifo" \
        9>&- </dev/null >>"$WORK/hud.log" 2>&1 &
    HUD_PID=$!
    HUD_PIDS+=("$HUD_PID")
    if ! read -r -t 2 ready <> "$fifo" 2>/dev/null; then
        return 1
    fi
    [[ "$ready" == "ready" ]] || return 1
    return 0
}

compile_failed=0
echo "== compile / CLI =="
if [[ ! -f "$SRC" ]]; then
    echo "FAIL ocr-hud.c not found: $SRC" >&2
    exit 1
fi
# shellcheck disable=SC2046
if gcc -O2 -Wall -Wextra -o "$BIN" "$SRC" \
        $(pkg-config --cflags --libs cairo-xlib x11 xext xrender) -lm \
        2>"$WORK/build.log"; then
    compile_failed=0
else
    compile_failed=1
fi
if (( compile_failed )); then
    echo "FAIL ocr-hud.c compilation failed:" >&2
    sed 's/^/  /' "$WORK/build.log" >&2
    exit 1
fi
check "ocr-hud.c compiles with -Wall -Wextra, warning-free" "[[ ! -s '$WORK/build.log' ]]"

help_out="$("$BIN" --help 2>"$WORK/help.err")"; help_rc=$?
check "--help exits 0 and prints usage" "[[ $help_rc -eq 0 ]] && grep -q '^usage: ocr-hud' <<< \"\$help_out\""
"$BIN" >/dev/null 2>"$WORK/noargs.err"; noargs_rc=$?
check "no args exits 1 with usage on stderr" "[[ $noargs_rc -eq 1 && -s '$WORK/noargs.err' ]]"
"$BIN" --x 0 --y 0 --w 0 --h 10 --crop-bmp "$BMP" --ready-fifo "$WORK/no.fifo" \
    --parent-pid $$ >/dev/null 2>"$WORK/badargs.err"; badargs_rc=$?
check "bad args (w=0) exits 1 with usage on stderr" "[[ $badargs_rc -eq 1 && -s '$WORK/badargs.err' ]]"

echo "== synthetic desktop BMP =="
if magick -size 1280x800 xc:'#1d2b3a' \
        -fill '#c0392b' -draw 'rectangle 320,220 520,320' \
        -fill '#27ae60' -draw 'rectangle 320,320 480,420' \
        -fill '#2980b9' -draw 'rectangle 480,320 660,420' \
        -fill '#f1c40f' -draw 'rectangle 660,220 700,430' \
        BMP3:"$BMP" 2>"$WORK/bmp.err"; then
    note "ok   synthetic 1280x800 24bpp BMP created"
else
    echo "FAIL cannot create synthetic BMP:" >&2
    cat "$WORK/bmp.err" >&2
    exit 1
fi

echo "== Xvfb setup =="
DISPLAY_NUM=""
for n in {90..99}; do
    if [[ ! -e "/tmp/.X${n}-lock" && ! -e "/tmp/.X11-unix/X${n}" ]]; then
        DISPLAY_NUM=":$n"; break
    fi
done
if [[ -z "$DISPLAY_NUM" ]]; then
    echo "FAIL no free Xvfb display in :90-:99" >&2
    exit 1
fi
export DISPLAY="$DISPLAY_NUM"
Xvfb "$DISPLAY" -screen 0 1280x800x24 -nolisten tcp +extension COMPOSITE \
    >"$WORK/xvfb.log" 2>&1 &
XVFB_PID=$!
xvfb_ready=0
for _i in {1..50}; do
    if xwininfo -display "$DISPLAY" -root >/dev/null 2>&1; then xvfb_ready=1; break; fi
    kill -0 "$XVFB_PID" 2>/dev/null || break
    sleep 0.05
done
if (( ! xvfb_ready )); then
    echo "FAIL Xvfb did not become ready on $DISPLAY:" >&2
    cat "$WORK/xvfb.log" >&2
    exit 1
fi
note "ok   Xvfb started on $DISPLAY"

# Compile tiny X probe for visual/geometry/input-shape queries.
cat > "$WORK/xprobe.c" <<'CEOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/shape.h>

static int depth32_count(Display *d) {
    int n = 0;
    XVisualInfo tmpl;
    tmpl.screen = DefaultScreen(d);
    tmpl.depth = 32;
    XVisualInfo *vi = XGetVisualInfo(d, VisualScreenMask | VisualDepthMask, &tmpl, &n);
    if (vi) XFree(vi);
    return n;
}
static void print_window(Display *d, Window w, Window root) {
    XWindowAttributes a;
    if (!XGetWindowAttributes(d, w, &a)) return;
    if (a.map_state != IsViewable) return;
    if (a.depth != 32) return;
    int x = 0, y = 0;
    Window child;
    XTranslateCoordinates(d, w, root, 0, 0, &x, &y, &child);
    int count = 0, ordering = 0;
    XRectangle *rects = XShapeGetRectangles(d, w, ShapeInput, &count, &ordering);
    if (rects) XFree(rects);
    printf("id=0x%lx depth=%d x=%d y=%d w=%d h=%d override=%d input_rects=%d border=%d\n",
           (unsigned long)w, a.depth, x, y, a.width, a.height,
           a.override_redirect ? 1 : 0, count, a.border_width);
    fflush(stdout);
}
static void walk(Display *d, Window w, Window root, int depth) {
    Window root_ret, parent_ret, *children = NULL;
    unsigned int n = 0;
    if (depth > 3) return;
    if (!XQueryTree(d, w, &root_ret, &parent_ret, &children, &n)) return;
    for (unsigned int i = 0; i < n; i++) {
        print_window(d, children[i], root);
        walk(d, children[i], root, depth + 1);
    }
    if (children) XFree(children);
}
int main(int argc, char **argv) {
    Display *d = XOpenDisplay(NULL);
    if (!d) { fprintf(stderr, "xprobe: cannot open display\n"); return 2; }
    int screen = DefaultScreen(d);
    Window root = RootWindow(d, screen);
    if (argc < 2) { fprintf(stderr, "usage: xprobe visuals|windows\n"); return 2; }
    if (strcmp(argv[1], "visuals") == 0) {
        int n = depth32_count(d);
        printf("root_depth=%d has32=%d\n", DefaultDepth(d, screen), n > 0 ? 1 : 0);
        XCloseDisplay(d);
        return n > 0 ? 0 : 1;
    } else if (strcmp(argv[1], "windows") == 0) {
        walk(d, root, root, 0);
        XCloseDisplay(d);
        return 0;
    }
    XCloseDisplay(d);
    return 2;
}
CEOF
if ! gcc -O2 -o "$PROBE" "$WORK/xprobe.c" -lX11 -lXext 2>"$WORK/probe-build.log"; then
    echo "FAIL cannot build xprobe helper:" >&2
    cat "$WORK/probe-build.log" >&2
    exit 1
fi
visuals="$(DISPLAY="$DISPLAY" "$PROBE" visuals 2>/dev/null)"
if [[ "$visuals" != *"has32=1"* ]]; then
    echo "SKIP visual HUD checks: no depth-32 ARGB visual on Xvfb ($visuals)"
    echo "RESULT: skipped (no ARGB visual)"
    exit 0
fi
note "ok   depth-32 ARGB visual available ($visuals)"

# Optional compositor for nicer artifacts; not required for assertions.
if command -v picom >/dev/null 2>&1; then
    DISPLAY="$DISPLAY" picom --backend xrender --config /dev/null --no-vsync \
        >"$WORK/picom.log" 2>&1 &
    PICOM_PID=$!
    sleep 0.25
    if ! kill -0 "$PICOM_PID" 2>/dev/null; then
        PICOM_PID=""
        note "note picom unavailable for ARGB compositing; root captures still valid"
    fi
fi

SEL_X=300; SEL_Y=200; SEL_W=400; SEL_H=250
PAD=48
# Expected HUD window geometry: selection expanded by PAD, clamped to 1280x800.
EXP_X=$(( SEL_X - PAD )); EXP_Y=$(( SEL_Y - PAD ))
EXP_W=$(( SEL_W + 2 * PAD )); EXP_H=$(( SEL_H + 2 * PAD ))
FIFO="$WORK/ready.main"
echo "== main selection: geometry/click-through/frozen crop + SUCCESS =="
if launch_hud "$FIFO" --x "$SEL_X" --y "$SEL_Y" --w "$SEL_W" --h "$SEL_H" \
        --crop-bmp "$BMP" --parent-pid $$ --hold-ms 400 --error-hold-ms 400; then
    note "ok   ready handshake"
    sleep 0.15
    active_png="$ART/active.png"
    if capture_root "$active_png"; then note "ok   active frame captured"; else note "FAIL active capture"; fail=1; fi
    if probe_hud_window; then
        check "window geometry = selection+PAD clamped (got ${WIN_X},${WIN_Y} ${WIN_W}x${WIN_H})" \
            "[[ '$WIN_X' == '$EXP_X' && '$WIN_Y' == '$EXP_Y' && '$WIN_W' == '$EXP_W' && '$WIN_H' == '$EXP_H' ]]"
        check "window is depth-32, override-redirect, borderless" \
            "[[ '$WIN_DEPTH' == '32' && '$WIN_OV' == '1' && '$WIN_BORDER' == '0' ]]"
        check "input shape empty (click-through, input_rects=$WIN_INPUT)" \
            "[[ '$WIN_INPUT' == '0' ]]"
    else
        note "FAIL could not find depth-32 HUD window"; fail=1
    fi
    bmp_hex="$(img_hex "$BMP" 350 250)"
    act_hex="$(img_hex "$active_png" 350 250)"
    check "frozen crop 1:1 inside selection (bmp=$bmp_hex active=$act_hex)" \
        "[[ -n '$bmp_hex' && '$bmp_hex' == '$act_hex' ]]"
    sleep 0.12
    active2_png="$ART/active2.png"
    capture_root "$active2_png" >/dev/null 2>&1 || true
    if [[ -f "$active2_png" ]]; then
        if img_diff_nonzero "$active_png" "$active2_png"; then
            note "ok   motion on: active frames animate (spinner/scan differ)"
        else
            note "FAIL motion on: active frames are identical"; fail=1
        fi
    else
        note "FAIL active2 capture"; fail=1
    fi
    t0="$(now_ms)"
    kill -USR1 "$HUD_PID" 2>/dev/null || true
    sleep 0.20
    succ_png="$ART/success.png"
    capture_root "$succ_png" >/dev/null 2>&1 || true
    if wait_exit "$HUD_PID" 2000; then rc="$WAIT_RC"; else rc=124; fi
    t1="$(now_ms)"; dt=$(( t1 - t0 ))
    check "SUCCESS exits 0 after hold+fade (rc=$rc, ${dt}ms)" \
        "[[ '$rc' == '0' && '$dt' -ge 250 && '$dt' -le 1500 ]]"
    if [[ -f "$succ_png" ]] && img_diff_nonzero "$active_png" "$succ_png"; then
        note "ok   SUCCESS terminal badge/border differs from active"
    else
        note "FAIL SUCCESS terminal frame not distinct"; fail=1
    fi
else
    note "FAIL main HUD did not signal ready"; fail=1
fi

# ---- terminal states (empty/failed/cancelled) -------------------------------
run_terminal_state() {  # $1=label $2=signal-name $3=artifact basename
    local label="$1" sig="$2" artbase="$3"
    local fifo="$WORK/ready.$label" active="$ART/$label-active.png" term="$ART/$artbase.png"
    echo "== terminal $label =="
    if ! launch_hud "$fifo" --x "$SEL_X" --y "$SEL_Y" --w "$SEL_W" --h "$SEL_H" \
            --crop-bmp "$BMP" --parent-pid $$ --hold-ms 400 --error-hold-ms 400; then
        note "FAIL $label HUD did not signal ready"; fail=1; return
    fi
    note "ok   ready handshake"
    sleep 0.10
    capture_root "$active" >/dev/null 2>&1 || true
    local t0 t1 rc=124 dt
    t0="$(now_ms)"
    kill -"$sig" "$HUD_PID" 2>/dev/null || true
    sleep 0.20
    capture_root "$term" >/dev/null 2>&1 || true
    if wait_exit "$HUD_PID" 2000; then rc="$WAIT_RC"; else rc=124; fi
    t1="$(now_ms)"; dt=$(( t1 - t0 ))
    check "$label exits 0 after hold+fade (rc=$rc, ${dt}ms)" \
        "[[ '$rc' == '0' && '$dt' -ge 250 && '$dt' -le 1500 ]]"
    if [[ -f "$active" && -f "$term" ]] && img_diff_nonzero "$active" "$term"; then
        note "ok   $label terminal frame differs from active"
    else
        note "FAIL $label terminal frame not distinct"; fail=1
    fi
}

run_terminal_state empty USR2 empty
run_terminal_state failed HUP failed
run_terminal_state cancelled QUIT cancelled

echo "== motion off (static active, immediate terminal) =="
FIFO="$WORK/ready.motionoff"
if launch_hud "$FIFO" --x "$SEL_X" --y "$SEL_Y" --w "$SEL_W" --h "$SEL_H" \
        --crop-bmp "$BMP" --parent-pid $$ --hold-ms 400 --error-hold-ms 400 \
        --motion off; then
    note "ok   ready handshake"
    sleep 0.10
    mo1="$ART/motion-off-active1.png"; mo2="$ART/motion-off-active2.png"
    capture_root "$mo1" >/dev/null 2>&1 || true
    sleep 0.20
    capture_root "$mo2" >/dev/null 2>&1 || true
    if [[ -f "$mo1" && -f "$mo2" ]]; then
        if img_diff_nonzero "$mo1" "$mo2"; then
            note "FAIL motion off: two active frames differ"; fail=1
        else
            note "ok   motion off: two active frames are pixel-identical"
        fi
    else
        note "FAIL motion off active captures"; fail=1
    fi
    t0="$(now_ms)"
    kill -USR1 "$HUD_PID" 2>/dev/null || true
    sleep 0.06
    mo_term="$ART/motion-off-success.png"
    capture_root "$mo_term" >/dev/null 2>&1 || true
    if wait_exit "$HUD_PID" 1500; then rc="$WAIT_RC"; else rc=124; fi
    t1="$(now_ms)"; dt=$(( t1 - t0 ))
    check "motion off success exits 0 after hold (no fade) (rc=$rc, ${dt}ms)" \
        "[[ '$rc' == '0' && '$dt' -ge 200 && '$dt' -le 1200 ]]"
    if [[ -f "$mo1" && -f "$mo_term" ]] && img_diff_nonzero "$mo1" "$mo_term"; then
        note "ok   motion off terminal icon shown immediately (differs from active)"
    else
        note "FAIL motion off terminal frame not distinct"; fail=1
    fi
else
    note "FAIL motion off HUD did not signal ready"; fail=1
fi

echo "== small selection and edge clamping =="
run_small_edge() {  # $1=label $2=x $3=y $4=w $5=h $6=expected-x $7=expected-y $8=expected-w $9=expected-h
    local label="$1" x="$2" y="$3" w="$4" h="$5" ex="$6" ey="$7" ew="$8" eh="$9"
    local fifo="$WORK/ready.$label"
    if ! launch_hud "$fifo" --x "$x" --y "$y" --w "$w" --h "$h" \
            --crop-bmp "$BMP" --parent-pid $$ --hold-ms 250 --error-hold-ms 250; then
        note "FAIL $label HUD did not signal ready"; fail=1; return
    fi
    if probe_hud_window; then
        check "$label geometry clamped (got ${WIN_X},${WIN_Y} ${WIN_W}x${WIN_H})" \
            "[[ '$WIN_X' == '$ex' && '$WIN_Y' == '$ey' && '$WIN_W' == '$ew' && '$WIN_H' == '$eh' ]]"
        check "$label window depth32/override/click-through" \
            "[[ '$WIN_DEPTH' == '32' && '$WIN_OV' == '1' && '$WIN_INPUT' == '0' ]]"
    else
        note "FAIL $label no depth-32 window"; fail=1
    fi
    sleep 0.08
    capture_root "$ART/$label.png" >/dev/null 2>&1 || true
    kill -USR1 "$HUD_PID" 2>/dev/null || true
    if wait_exit "$HUD_PID" 2000; then rc="$WAIT_RC"; else rc=124; fi
    check "$label exits 0 (rc=$rc)" "[[ '$rc' == '0' ]]"
}
# tiny selection: 24x18 (<40*scale) at 500,400 -> PAD 48 all around
run_small_edge small 500 400 24 18 $(( 500 - PAD )) $(( 400 - PAD )) $(( 24 + 2 * PAD )) $(( 18 + 2 * PAD ))
# near top-left root edge: x=0,y=0 w=160 h=120 -> clamped pad right/bottom
run_small_edge edge-topleft 0 0 160 120 0 0 $(( 160 + PAD )) $(( 120 + PAD ))
# near bottom-right root edge: x=1120,y=650 w=160 h=150 (right=1280,bottom=800)
run_small_edge edge-bottomright 1120 650 160 150 $(( 1120 - PAD )) $(( 650 - PAD )) $(( 160 + PAD )) $(( 150 + PAD ))

echo "== parent death (before terminal) =="
sleep 30 &
parent_pid=$!
FIFO="$WORK/ready.parent"
if launch_hud "$FIFO" --x 400 --y 300 --w 200 --h 150 \
        --crop-bmp "$BMP" --parent-pid "$parent_pid" --hold-ms 5000 --error-hold-ms 5000; then
    note "ok   ready handshake"
    t0="$(now_ms)"
    kill -KILL "$parent_pid" 2>/dev/null || true
    wait "$parent_pid" 2>/dev/null || true
    if wait_exit "$HUD_PID" 2000; then rc="$WAIT_RC"; else rc=124; fi
    t1="$(now_ms)"; dt=$(( t1 - t0 ))
    check "parent-death exits 0 promptly (rc=$rc, ${dt}ms)" \
        "[[ '$rc' == '0' && '$dt' -le 2000 ]]"
else
    kill -KILL "$parent_pid" 2>/dev/null || true
    wait "$parent_pid" 2>/dev/null || true
    note "FAIL parent-death HUD did not signal ready"; fail=1
fi

echo "== SIGTERM immediate exit =="
FIFO="$WORK/ready.term"
if launch_hud "$FIFO" --x 400 --y 300 --w 200 --h 150 \
        --crop-bmp "$BMP" --parent-pid $$ --hold-ms 5000 --error-hold-ms 5000; then
    note "ok   ready handshake"
    t0="$(now_ms)"
    kill -TERM "$HUD_PID" 2>/dev/null || true
    if wait_exit "$HUD_PID" 1500; then rc="$WAIT_RC"; else rc=124; fi
    t1="$(now_ms)"; dt=$(( t1 - t0 ))
    check "SIGTERM exits immediately with rc=0 (rc=$rc, ${dt}ms)" \
        "[[ '$rc' == '0' && '$dt' -le 800 ]]"
else
    note "FAIL SIGTERM HUD did not signal ready"; fail=1
fi

echo
echo "Artifacts:"
for f in "${ARTIFACTS[@]:-}"; do
    [[ -n "$f" && -f "$f" ]] && echo "  $f"
done
echo
if (( fail )); then
    echo "FAILED"
    exit 1
fi
echo "OK: all ocr-hud checks passed"
exit 0
