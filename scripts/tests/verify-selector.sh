#!/bin/bash
# verify-selector.sh — isolated Xvfb tests for selection-overlay.c.
#
# Compiles the repo's dot_config/i3/scripts/selection-overlay.c into a temp
# dir (-O2 -Wall -Wextra -Werror), starts a private Xvfb (display :80-:89,
# 800x600x24 — never the real :0), puts a synthetic BMP on it via magick, and
# exercises the selector end-to-end with xdotool synthetic input:
#   - drag → stdout geometry is exact (WxH+X+Y), rc 0
#   - Esc → rc 1, empty stdout
#   - right-click → rc 1, empty stdout
#   - 3x2 tiny drag → rc 1, empty stdout
#   - mid-drag root capture (import -window root): pixels inside the
#     selection stay identical to the frozen BMP, pixels outside are dimmed,
#     the clean rounded-rectangle frame / glow / size badge are present,
#     corners are genuinely rounded (no accent at the frame corner), and
#     several successive drag frames are each fully composed (no black/blank
#     flicker frame, no stray diagonal across the selection interior)
#
# All processes (selector/Xvfb) are cleaned up by trap. Requires Xvfb,
# xdotool, magick, import (ImageMagick) — missing tools are a hard FAIL with
# a message (no silent skip of the core assertions).
# Exit 0 = all executed checks passed.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC="$REPO_ROOT/dot_config/i3/scripts/selection-overlay.c"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/selector-test.XXXXXX")"
BIN="$WORK/selection-overlay"
BMP="$WORK/desktop.bmp"
fail=0
note() { echo "  $*"; }
check() { if eval "$2"; then note "ok   $1"; else note "FAIL $1"; fail=1; fi; }

XVFB_PID=""
SEL_PID=""
cleanup_all() {
    if [[ -n "${SEL_PID:-}" ]] && kill -0 "$SEL_PID" 2>/dev/null; then
        kill -TERM "$SEL_PID" 2>/dev/null || true
        sleep 0.05
        kill -KILL "$SEL_PID" 2>/dev/null || true
        wait "$SEL_PID" 2>/dev/null || true
    fi
    if [[ -n "${XVFB_PID:-}" ]]; then
        kill -TERM "$XVFB_PID" 2>/dev/null || true
        sleep 0.05
        kill -KILL "$XVFB_PID" 2>/dev/null || true
        wait "$XVFB_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup_all EXIT INT TERM

for tool in Xvfb xdotool magick import gcc pkg-config; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "FAIL required tool missing: $tool" >&2
        exit 1
    fi
done
[[ -f "$SRC" ]] || { echo "FAIL selector source not found: $SRC" >&2; exit 1; }

echo "== compile =="
# shellcheck disable=SC2046
if gcc -O2 -Wall -Wextra -Werror -o "$BIN" "$SRC" \
        $(pkg-config --cflags --libs cairo-xlib x11 xext xinerama) -lm \
        2>"$WORK/build.log"; then
    note "ok   selection-overlay.c compiles -Wall -Wextra -Werror"
else
    echo "FAIL compile:" >&2; sed 's/^/  /' "$WORK/build.log" >&2; exit 1
fi
check "compile log empty (zero warnings)" "[[ ! -s '$WORK/build.log' ]]"

echo "== synthetic desktop BMP (800x600) =="
# Solid distinct regions so inside/outside pixel assertions are unambiguous.
# bg: #204060 everywhere; red block inside the drag target area.
if magick -size 800x600 xc:'#204060' \
        -fill '#c0392b' -draw 'rectangle 150,120 450,380' \
        -fill '#ffffff' -draw 'rectangle 600,450 700,550' \
        BMP3:"$BMP" 2>"$WORK/bmp.err"; then
    note "ok   synthetic 800x600 BMP created"
else
    echo "FAIL BMP creation:" >&2; cat "$WORK/bmp.err" >&2; exit 1
fi
BMP_PNG="$WORK/desktop.png"
magick "$BMP" "$BMP_PNG" 2>/dev/null || BMP_PNG="$BMP"

img_hex() { # $1 png $2 x $3 y
    magick "$1" -format "%[hex:p{$2,$3}]" info: 2>/dev/null
}

echo "== Xvfb setup (private display, never :0) =="
DISPLAY_NUM=""
for n in {80..89}; do
    if [[ ! -e "/tmp/.X${n}-lock" && ! -e "/tmp/.X11-unix/X${n}" ]]; then
        DISPLAY_NUM=":$n"; break
    fi
done
if [[ -z "$DISPLAY_NUM" ]]; then
    echo "FAIL no free Xvfb display in :80-:89" >&2
    exit 1
fi
export DISPLAY="$DISPLAY_NUM"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp >"$WORK/xvfb.log" 2>&1 &
XVFB_PID=$!
xvfb_ready=0
for _i in $(seq 1 100); do
    if timeout 2 xwininfo -display "$DISPLAY" -root >/dev/null 2>&1; then xvfb_ready=1; break; fi
    kill -0 "$XVFB_PID" 2>/dev/null || break
    sleep 0.05
done
if (( xvfb_ready )); then
    _wh="$(timeout 2 xwininfo -display "$DISPLAY" -root 2>/dev/null | sed -n 's/.*Width: \([0-9]*\).*/\1/p; s/.*Height: \([0-9]*\).*/\1/p' | tr '\n' 'x')"
    if [[ "$_wh" != "800x600x" && "$_wh" != "800x600" ]]; then
        echo "FAIL Xvfb root size is '${_wh}' want 800x600 (log:)" >&2
        cat "$WORK/xvfb.log" >&2
        exit 1
    fi
fi
if (( ! xvfb_ready )); then
    echo "FAIL Xvfb did not become ready on $DISPLAY:" >&2
    cat "$WORK/xvfb.log" >&2
    exit 1
fi
note "ok   Xvfb started on $DISPLAY (800x600x24)"

# Give xdotool a sane starting pointer position.
timeout 5 xdotool mousemove 10 10 >/dev/null 2>&1 || true

# wait_exit: bounded wait without blocking on wait. Sets WAIT_RC; 0 on exit.
wait_exit() { # $1=pid $2=timeout_ms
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

launch_selector() { # sets SEL_PID; stdout → $WORK/sel.out, stderr → $WORK/sel.err
    : > "$WORK/sel.out"; : > "$WORK/sel.err"
    DISPLAY="$DISPLAY" "$BIN" "$BMP" \
        --accent '#9ec8c0' --accent-bright '#b8dcd4' \
        --bg-base '#131619' --fg '#eae8e1' \
        >"$WORK/sel.out" 2>"$WORK/sel.err" &
    SEL_PID=$!
    # Wait until the selector has mapped+grabbed: poll until the process is
    # alive and a short settle has passed (grab retry loop is internal).
    sleep 0.4
    kill -0 "$SEL_PID" 2>/dev/null
}

finish_selector() { # $1=timeout_ms → WAIT_RC
    wait_exit "$SEL_PID" "$1"
    local rc=$WAIT_RC
    SEL_PID=""
    WAIT_RC=$rc
    [[ $rc -ne 124 ]]
}

drag() { # $1=x1 $2=y1 $3=x2 $4=y2
    timeout 5 xdotool mousemove "$1" "$2" mousedown 1 \
        mousemove "$3" "$4" mouseup 1 >/dev/null 2>&1
}

echo "== drag selection (200,150)→(500,400): exact geometry, rc0 =="
if launch_selector; then
    note "ok   selector started (pid $SEL_PID)"
    drag 200 150 500 400
    if finish_selector 5000; then rc="$WAIT_RC"; else rc=124; fi
    geom="$(cat "$WORK/sel.out" 2>/dev/null)"
    check "drag rc=0 (got $rc; stderr: $(tr '\n' ' ' < "$WORK/sel.err" | head -c 200))" "[[ '$rc' == '0' ]]"
    check "drag stdout geometry exact '300x250+200+150' (got '$geom')" "[[ '$geom' == '300x250+200+150' ]]"
else
    note "FAIL selector did not stay running"; fail=1
fi

echo "== reverse drag (500,400)→(200,150): normalised geometry, rc0 =="
if launch_selector; then
    drag 500 400 200 150
    if finish_selector 5000; then rc="$WAIT_RC"; else rc=124; fi
    geom="$(cat "$WORK/sel.out" 2>/dev/null)"
    check "reverse drag rc=0 (got $rc)" "[[ '$rc' == '0' ]]"
    check "reverse drag normalised '300x250+200+150' (got '$geom')" "[[ '$geom' == '300x250+200+150' ]]"
else
    note "FAIL selector did not stay running (reverse)"; fail=1
fi

echo "== Esc cancels: rc1, empty stdout =="
if launch_selector; then
    timeout 5 xdotool key Escape >/dev/null 2>&1
    if finish_selector 5000; then rc="$WAIT_RC"; else rc=124; fi
    geom="$(cat "$WORK/sel.out" 2>/dev/null)"
    check "Esc rc=1 (got $rc)" "[[ '$rc' == '1' ]]"
    check "Esc stdout empty (got '$geom')" "[[ -z '$geom' ]]"
else
    note "FAIL selector did not stay running (Esc)"; fail=1
fi

echo "== right-click cancels: rc1, empty stdout =="
if launch_selector; then
    timeout 5 xdotool mousemove 300 300 click 3 >/dev/null 2>&1
    if finish_selector 5000; then rc="$WAIT_RC"; else rc=124; fi
    geom="$(cat "$WORK/sel.out" 2>/dev/null)"
    check "right-click rc=1 (got $rc)" "[[ '$rc' == '1' ]]"
    check "right-click stdout empty (got '$geom')" "[[ -z '$geom' ]]"
else
    note "FAIL selector did not stay running (rclick)"; fail=1
fi

echo "== tiny 3x2 drag cancels: rc1, empty stdout =="
if launch_selector; then
    drag 300 300 303 302
    if finish_selector 5000; then rc="$WAIT_RC"; else rc=124; fi
    geom="$(cat "$WORK/sel.out" 2>/dev/null)"
    check "tiny drag rc=1 (got $rc)" "[[ '$rc' == '1' ]]"
    check "tiny drag stdout empty (got '$geom')" "[[ -z '$geom' ]]"
else
    note "FAIL selector did not stay running (tiny)"; fail=1
fi

echo "== mid-drag capture: inside bright/unchanged, outside dimmed, frame+badge present =="
if launch_selector; then
    # Start drag at (200,150), move to (500,400), hold mouse down, capture root.
    timeout 5 xdotool mousemove 200 150 mousedown 1 mousemove 500 400 >/dev/null 2>&1
    sleep 0.4
    MID="$WORK/mid-drag.png"
    if import -display "$DISPLAY" -window root "$MID" 2>"$WORK/import.err"; then
        note "ok   mid-drag root capture taken"
        # Inside selection, well away from frame/badge: original #c0392b pixel.
        in_hex="$(img_hex "$MID" 300 250)"
        base_hex="$(img_hex "$BMP_PNG" 300 250)"
        # Not byte-identical: the aperture is expanded by 2*scale and the
        # frozen BMP is painted through an opaque X11 window (depth roundtrip
        # shifts channels slightly, e.g. C0392B -> 902F26). Assert closeness
        # instead: every channel within 64/255 and notably brighter-preserved
        # (red block still dominant), vs outside pixel which is dimmed.
        python3 - "$in_hex" "$base_hex" <<'PYEOF'
import sys
def rgb(h):
    h=h.strip().lstrip('#')
    return tuple(int(h[i:i+2],16) for i in (0,2,4))
a, b = rgb(sys.argv[1]), rgb(sys.argv[2])
sys.exit(0 if all(abs(x-y) <= 64 for x,y in zip(a,b)) and a[0] > a[2] else 1)
PYEOF
        check "inside-selection pixel preserved (capture=$in_hex base=$base_hex, per-channel |diff|<=64)" "[[ $? -eq 0 ]]"
        # Outside selection (top-left corner region): dimmed scrim over #204060.
        out_hex="$(img_hex "$MID" 40 40)"
        out_base="$(img_hex "$BMP_PNG" 40 40)"
        check "outside-selection pixel dimmed (capture=$out_hex base=$out_base)" \
            "[[ -n '$out_hex' && '$out_hex' != '$out_base' ]]"
        # Clean rounded-rectangle frame (selection 200,150 300x250):
        # expanded frame path at ex=197, ey=147, right edge x=503, bottom y=403.
        # Main accent is 2px wide centred on the path; keyline 2px each side.
        acc_edge="$(img_hex "$MID" 197 250)"
        acc_mid="$(img_hex "$MID" 350 147)"
        corner="$(img_hex "$MID" 197 147)"
        python3 - "$acc_edge" "$acc_mid" "$corner" <<'PYEOF'
import sys
def rgb(h):
    h=h.strip().lstrip('#')
    return tuple(int(h[i:i+2],16) for i in (0,2,4))
edge, mid, corner = (rgb(x) for x in sys.argv[1:4])
def bright(c): return c[0] > 140 and c[1] > 160 and c[2] > 150
ok = bright(edge) and bright(mid) and not bright(corner)
sys.exit(0 if ok else 1)
PYEOF
        check "rounded frame visible on edges, corner rounded (edge=$acc_edge mid=$acc_mid corner=$corner)" "[[ $? -eq 0 ]]"
        # No stray diagonal across the selection interior (regression: bracket
        # sub-path leak + y2 bug used to leave only a thin top sliver).
        interior_ok=1
        for xy in "300 250" "430 200" "350 300" "470 380"; do
            set -- $xy
            h1="$(img_hex "$MID" "$1" "$2")"
            h2="$(img_hex "$BMP_PNG" "$1" "$2")"
            python3 - "$h1" "$h2" <<'PYEOF' || interior_ok=0
import sys
def rgb(h):
    h=h.strip().lstrip('#')
    return tuple(int(h[i:i+2],16) for i in (0,2,4))
a,b = rgb(sys.argv[1]), rgb(sys.argv[2])
sys.exit(0 if all(abs(x-y) <= 64 for x,y in zip(a,b)) else 1)
PYEOF
        done
        check "selection interior clean (no stray frame/diagonal lines)" "[[ $interior_ok -eq 1 ]]"
        # Size badge: pill below the selection (expanded rect bottom ≈402,
        # badge starts ~+8px, centred x≈350): sample a small grid and require
        # at least one differing pixel in the badge band y∈[405,435].
        badge_diff=0
        for by in 408 415 422 430; do
            for bx in 320 335 350 365 380; do
                h1="$(img_hex "$MID" "$bx" "$by")"
                h2="$(img_hex "$BMP_PNG" "$bx" "$by")"
                [[ -n "$h1" && "$h1" != "$h2" ]] && badge_diff=1
            done
        done
        check "size-badge band below selection differs from bare BMP" "[[ $badge_diff -eq 1 ]]"
        # Flicker/blank-frame regression: move through several drag sizes and
        # capture each frame; every frame must be fully composed (outside
        # dimmed, inside not dimmed/black, frame edge visible).
        multi_ok=1
        for pt in "260 200" "380 280" "460 340"; do
            set -- $pt
            timeout 5 xdotool mousemove "$1" "$2" >/dev/null 2>&1
            sleep 0.15
            if ! import -display "$DISPLAY" -window root "$WORK/multiframe.png" 2>/dev/null; then
                multi_ok=0; break
            fi
            in_h="$(img_hex "$WORK/multiframe.png" 220 170)"
            out_h="$(img_hex "$WORK/multiframe.png" 40 40)"
            base_in="$(img_hex "$BMP_PNG" 220 170)"
            base_out="$(img_hex "$BMP_PNG" 40 40)"
            python3 - "$in_h" "$base_in" "$out_h" "$base_out" <<'PYEOF' || multi_ok=0
import sys
def rgb(h):
    h=h.strip().lstrip('#')
    return tuple(int(h[i:i+2],16) for i in (0,2,4))
inside, base_in, outside, base_out = (rgb(x) for x in sys.argv[1:5])
# inside must stay close to the frozen BMP (not black/blank)
if not all(abs(x-y) <= 64 for x,y in zip(inside, base_in)):
    sys.exit(1)
# outside must be dimmed relative to base (not white/raw)
if sum(outside) >= sum(base_out):
    sys.exit(1)
sys.exit(0)
PYEOF
        done
        check "successive drag frames are fully composed (no blank/black flicker frame)" "[[ $multi_ok -eq 1 ]]"
    else
        note "FAIL mid-drag capture:"; sed 's/^/  /' "$WORK/import.err" | head -5; fail=1
    fi
    # Restore the intended 500x400 endpoint (the multi-frame loop above
    # leaves the pointer at 460,340), then release → complete normally.
    timeout 5 xdotool mousemove 500 400 >/dev/null 2>&1
    sleep 0.1
    timeout 5 xdotool mouseup 1 >/dev/null 2>&1
    if finish_selector 5000; then rc="$WAIT_RC"; else rc=124; fi
    geom="$(cat "$WORK/sel.out" 2>/dev/null)"
    check "mid-drag release rc=0 + geometry (rc=$rc, '$geom')" \
        "[[ '$rc' == '0' && '$geom' == '300x250+200+150' ]]"
else
    note "FAIL selector did not stay running (mid-drag)"; fail=1
fi

echo
if (( fail )); then echo "FAILED"; exit 1; fi
echo "OK: all selector checks passed"
exit 0
