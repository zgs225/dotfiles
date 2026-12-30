#!/bin/bash
# verify-design-tokens.sh — static assertions for the design-token / stroke
# system migration (colors.scss.tmpl, base.scss.tmpl mixins, eww styles,
# selection-draw.h consumers, screenshot popup card).
#
# Covers:
#   - colors.scss new stroke/glass/hairline token values
#   - base.scss mixins use $stroke-rim (2px structure edge)
#   - eww styles: no legacy weak-alpha hairlines (0.06/0.07) and no literal
#     `border: 1px` structure edges; 0.10 remains only as a *fill* alpha
#     (background-color accent/error tint), which is intentional
#   - all eww SCSS (sources + rendered) pure ASCII
#   - ocr-hud.c: includes selection-draw.h, no cairo_show_text (icon-only
#     badge), clean rounded frame (no arc brackets / no inset hairline)
#   - selection-overlay.c: compiles clean with -Wall -Wextra -Werror and uses
#     sd_round_rect_path / sd_draw_round_frame / sd_fill_dim_aperture
#   - screenshot.sh: ensure_selector_bin, selector preferred, slop fallback kept
#   - screenshot popup: no meta line (filename/dims), has screenshot_text
#     block, icon+text buttons, arm-delete; rec-controls uses new tokens
#
# Static only (plus one gcc compile into a temp dir). No X, no :0.
# Exit 0 = all checks passed.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/design-tokens-test.XXXXXX")"
fail=0
trap 'rm -rf "$WORK"' EXIT
note() { echo "  $*"; }
check() { if eval "$2"; then note "ok   $1"; else note "FAIL $1"; fail=1; fi; }

COLORS="$REPO_ROOT/dot_config/eww/styles/colors.scss.tmpl"
BASE="$REPO_ROOT/dot_config/eww/styles/base.scss.tmpl"
STYLES_DIR="$REPO_ROOT/dot_config/eww/styles"
SELECTOR_C="$REPO_ROOT/dot_config/i3/scripts/selection-overlay.c"
HUD_C="$REPO_ROOT/dot_config/i3/scripts/ocr-hud.c"
DRAW_H="$REPO_ROOT/dot_config/i3/scripts/selection-draw.h"
SHOT_SH="$REPO_ROOT/dot_config/i3/scripts/executable_screenshot.sh"
POPUP_YUCK="$REPO_ROOT/dot_config/eww/components/screenshot-popup.yuck.tmpl"
POPUP_SCSS="$REPO_ROOT/dot_config/eww/styles/screenshot-popup.scss.tmpl"
REC_SCSS="$REPO_ROOT/dot_config/eww/styles/rec-controls.scss.tmpl"

for f in "$COLORS" "$BASE" "$SELECTOR_C" "$HUD_C" "$DRAW_H" "$SHOT_SH" "$POPUP_YUCK" "$POPUP_SCSS" "$REC_SCSS"; do
    [[ -f "$f" ]] || { echo "FAIL missing: $f" >&2; exit 1; }
done

echo "== colors.scss tokens =="
tok() { # $1=token $2=expected-value-substr
    grep -Eq "^[$]$1:[[:space:]]*$2[[:space:]]*;" "$COLORS"
}
check '$stroke-hairline: 1px'            "tok stroke-hairline '1px'"
check '$stroke-rim: 2px'                 "tok stroke-rim '2px'"
check '$stroke-bold: 3px'                "tok stroke-bold '3px'"
check '$stroke-keyline: 4px'             "tok stroke-keyline '4px'"
check '$glass-scrim-weak: 0.28'          "tok glass-scrim-weak '0\.28'"
check '$glass-scrim: 0.55 (kept)'        "tok glass-scrim '0\.55'"
check '$hairline-subtle alpha 0.12'      "grep -Eq '^\\\$hairline-subtle:[[:space:]]*rgba\(\\\$fg-primary,[[:space:]]*0\.12\)' '$COLORS'"
check '$hairline-default alpha 0.18'     "grep -Eq '^\\\$hairline-default:[[:space:]]*rgba\(\\\$fg-primary,[[:space:]]*0\.18\)' '$COLORS'"
check '$hairline-card alpha 0.14'        "grep -Eq '^\\\$hairline-card:[[:space:]]*rgba\(\\\$fg-primary,[[:space:]]*0\.14\)' '$COLORS'"
check '$hairline-focus accent 0.65'      "grep -Eq '^\\\$hairline-focus:[[:space:]]*rgba\(\\\$accent,[[:space:]]*0\.65\)' '$COLORS'"

echo "== base.scss mixins use \$stroke-rim =="
for mixin in glass-shell glass-bar glass-card glass-accent; do
    block="$(sed -n "/@mixin $mixin/,/^}/p" "$BASE")"
    check "@mixin $mixin uses \$stroke-rim, no literal 1px border" \
        "[[ -n '$block' ]] && grep -q '\\\$stroke-rim solid' <<< '$block' && ! grep -Eq 'border:[[:space:]]*1px' <<< '$block'"
done
check 'base uses \$stroke-hairline for separator/switch (not literal 1px border)' \
    "grep -q 'min-height: \\\$stroke-hairline' '$BASE' && grep -q 'border: \\\$stroke-hairline solid' '$BASE'"
check 'base separator uses \$hairline-subtle (no 0.06 weak alpha)' \
    "! grep -Eq 'rgba\\([^)]*,[[:space:]]*0\.0[67][^0-9]' '$BASE'"

echo "== eww styles: no weak hairline alpha / literal 1px structure borders =="
# Legacy weak hairline alphas were 0.06 / 0.07 (and hairline borders written as
# rgba(...,0.10)); a 0.10 *fill* (background-color ... rgba($accent,0.10)) is a
# deliberate tint, not a hairline, and is allowed. Assert the weak values are
# gone entirely, and that no `border...1px` literal remains. inset box-shadow
# 1px highlights / min-height:1px slot spacers are geometry, not structure
# borders, and stay allowed (documented in the check name).
weak_hits="$(grep -rnE 'rgba\([^)]*,[[:space:]]*0\.0[67]([^0-9]|$)' "$STYLES_DIR" --include='*.tmpl' 2>/dev/null || true)"
check "no 0.06/0.07 weak-alpha rgba anywhere in eww styles (hits: ${weak_hits:-none})" "[[ -z '$weak_hits' ]]"
border1px="$(grep -rnE 'border[^;{]*:[[:space:]]*1px' "$STYLES_DIR" --include='*.tmpl' 2>/dev/null | grep -vE 'border-(width|top|bottom|left|right)[^:]*:[[:space:]]*1px.*\$stroke' || true)"
check "no literal 'border: 1px' structure edge in eww styles (hits: ${border1px:-none})" "[[ -z '$border1px' ]]"
# Structure borders must go through tokens: every `border:`/`border-color`
# declaration should reference $stroke-*, $hairline-*, or a semantic colour
# variable (no raw hex border colours either).
raw_border="$(grep -rnE '(border|border-color)[^;{]*#[0-9a-fA-F]{3,8}' "$STYLES_DIR" --include='*.tmpl' 2>/dev/null || true)"
check "no raw-hex border colours in eww styles (hits: ${raw_border:-none})" "[[ -z '$raw_border' ]]"

echo "== SCSS pure ASCII (sources) =="
nonascii=0
for f in "$REPO_ROOT/dot_config/eww/eww.scss.tmpl" "$STYLES_DIR"/*.tmpl; do
    if LC_ALL=C grep -qP '[^\x00-\x7f]' "$f" 2>/dev/null; then
        note "FAIL non-ASCII in $f"
        nonascii=1
    fi
done
check "all eww SCSS sources pure ASCII" "[[ $nonascii -eq 0 ]]"
# Rendered output must also stay ASCII (grass @charset rule; see eww.scss.tmpl header).
render_ok=1
for f in "$REPO_ROOT/dot_config/eww/eww.scss.tmpl" "$STYLES_DIR"/*.tmpl; do
    out="$WORK/$(basename "$f").rendered"
    if ! chezmoi --source "$REPO_ROOT" execute-template < "$f" > "$out" 2>"$WORK/render.err"; then
        note "FAIL chezmoi render: $f"; sed 's/^/  /' "$WORK/render.err" | head -3
        render_ok=0
        continue
    fi
    if LC_ALL=C grep -qP '[^\x00-\x7f]' "$out" 2>/dev/null; then
        note "FAIL non-ASCII in rendered $f"
        render_ok=0
    fi
done
check "all rendered eww SCSS pure ASCII + renderable" "[[ $render_ok -eq 1 ]]"

echo "== selection-draw.h =="
for fn in sd_round_rect_path sd_draw_round_frame sd_draw_arc_brackets sd_fill_dim_aperture; do
    check "$fn defined in selection-draw.h" "grep -q '$fn(' '$DRAW_H'"
done
for tok2 in SD_STROKE_HAIRLINE SD_STROKE_RIM SD_STROKE_BOLD SD_STROKE_KEYLINE SD_RADIUS_MD SD_ARC_BRACKET_RADIUS; do
    check "$tok2 defined" "grep -qE '#define $tok2 ' '$DRAW_H'"
done

echo "== ocr-hud.c uses shared helper, icon-only badge =="
check 'ocr-hud.c includes selection-draw.h' "grep -q '#include \"selection-draw.h\"' '$HUD_C'"
check 'ocr-hud.c calls sd_draw_round_frame' "grep -q 'sd_draw_round_frame(' '$HUD_C'"
check 'ocr-hud.c clean rounded frame (no arc brackets, no inset hairline)' \
    "! grep -q 'sd_draw_arc_brackets(' '$HUD_C' && ! grep -q 'hair_x' '$HUD_C' && grep -q 'SD_STROKE_RIM' '$HUD_C' && grep -q 'SD_RADIUS_SM' '$HUD_C'"
check 'ocr-hud.c badge is icon-only (no cairo_show_text)' "! grep -q 'cairo_show_text' '$HUD_C'"

echo "== selection-overlay.c =="
for fn in sd_round_rect_path sd_draw_round_frame sd_fill_dim_aperture; do
    check "selection-overlay.c calls $fn" "grep -q '$fn(' '$SELECTOR_C'"
done
check 'selection-overlay.c keeps clean rounded-rect styling (no arc brackets)' \
    "! grep -q 'sd_draw_arc_brackets(' '$SELECTOR_C'"
check 'selection-overlay.c uses server-side double buffering (base/back pixmaps + XCopyArea)' \
    "grep -q 'XCreatePixmap' '$SELECTOR_C' && grep -q 'XCopyArea' '$SELECTOR_C'"
check 'selection-overlay.c fixes downward-drag y2 regression (cur_y branch present)' \
    "grep -q 'anchor_y < ov->cur_y ? ov->cur_y : ov->anchor_y' '$SELECTOR_C' && ! grep -q 'anchor_y < ov->cur_y ? ov->anchor_y : ov->anchor_y' '$SELECTOR_C'"
check 'selection-overlay.c includes selection-draw.h' "grep -q '#include \"selection-draw.h\"' '$SELECTOR_C'"
check 'selection-overlay exit-code contract documented (rc0/1/2)' \
    "grep -q 'exit codes: 0 selected, 1 cancelled' '$SELECTOR_C' && grep -q '2 bad args' '$SELECTOR_C'"
# Compile exactly with the production-ish flags; zero warnings required.
# shellcheck disable=SC2046
if gcc -O2 -Wall -Wextra -Werror -o "$WORK/selection-overlay" "$SELECTOR_C" \
        $(pkg-config --cflags --libs cairo-xlib x11 xext xinerama) -lm \
        2>"$WORK/selector-build.log"; then
    note "ok   selection-overlay.c compiles with -O2 -Wall -Wextra -Werror"
else
    note "FAIL selection-overlay.c -Wall -Wextra -Werror compile:"; sed 's/^/  /' "$WORK/selector-build.log" | head -20; fail=1
fi
check "selection-overlay.c compile log empty (zero warnings)" "[[ ! -s '$WORK/selector-build.log' ]]"
check 'selection-overlay --help exits 0' "'$WORK/selection-overlay' --help >/dev/null 2>&1"
"$WORK/selection-overlay" --help >/dev/null 2>&1; _hrc=$?
check "--help rc == 0 (got $_hrc)" "[[ $_hrc -eq 0 ]]"
"$WORK/selection-overlay" >/dev/null 2>&1; _brc=$?
check "missing BMP arg rc == 2 (got $_brc)" "[[ $_brc -eq 2 ]]"
"$WORK/selection-overlay" "$WORK/no-such.bmp" >/dev/null 2>&1; _brc2=$?
check "unreadable BMP (no DISPLAY needed to fail early? rc 2) (got $_brc2)" "[[ $_brc2 -eq 2 ]]"

echo "== screenshot.sh selector-first with slop fallback =="
check 'ensure_selector_bin() defined' "grep -q '^ensure_selector_bin()' '$SHOT_SH'"
_e_line="$(grep -n 'ensure_selector_bin' "$SHOT_SH" | tail -1 | cut -d: -f1)"
_s_line="$(grep -n 'selection-overlay.*full.bmp' "$SHOT_SH" | head -1 | cut -d: -f1)"
if [[ -n "$_e_line" && -n "$_s_line" && $_e_line -lt $_s_line ]]; then note "ok   ensure_selector_bin (line $_e_line) before selector exec (line $_s_line)"; else note "FAIL ensure_selector_bin-before-exec (ens=$_e_line sel=$_s_line)"; fail=1; fi
check 'freeze_select: slop fallback + freeze-overlay fallback present' \
    "awk '/^freeze_select\(\)/,/^}/' '$SHOT_SH' | grep -q 'slop' && awk '/^freeze_select\(\)/,/^}/' '$SHOT_SH' | grep -q 'freeze-overlay'"
check 'freeze_select: selector rc1 returns 1 without slop fallthrough' \
    "grep -A3 '_src == 1' '$SHOT_SH' | grep -q 'return 1'"
check 'selector rc2 falls back (comment + flow kept)' "grep -q 'rc 2 (startup/X error) or empty geometry: fall back to slop' '$SHOT_SH'"
check 'slop theme args kept (-b 3 / -t 0 -f)' "grep -q -- '-b 3' '$SHOT_SH' && grep -q '%wx%h+%x+%y' '$SHOT_SH'"
check 'screenshot.sh launches screenshot-popup-timer.sh 10' "grep -q 'screenshot-popup-timer.sh 10' '$SHOT_SH' || grep -q '_timer_script.*screenshot-popup-timer' '$SHOT_SH'"
check 'non-OCR + OCR-success set screenshot_thumb_w/h, screenshot_text, screenshot_delete_armed=false' \
    "[[ \$(grep -c 'screenshot_thumb_w=' '$SHOT_SH') -ge 2 && \$(grep -c 'screenshot_delete_armed=false' '$SHOT_SH') -ge 2 ]] && grep -q 'screenshot_text=' '$SHOT_SH'"

echo "== screenshot popup card: no meta, text block, icon buttons, arm-delete =="
check 'yuck has no meta/filename/dims line' \
    "! grep -qiE 'screenshot-meta|screenshot_meta' '$POPUP_YUCK'"
check 'yuck binds screenshot_thumb_w/h (natural-ratio thumb)' \
    "grep -q 'screenshot_thumb_w' '$POPUP_YUCK' && grep -q 'screenshot_thumb_h' '$POPUP_YUCK'"
check 'yuck has screenshot_text block (visible-gated)' \
    "grep -q 'screenshot-text-block' '$POPUP_YUCK' && grep -qF 'screenshot_text !=' '$POPUP_YUCK'"
check 'yuck buttons are icon+text (btn-icon + btn-label pairs)' \
    "[[ \$(grep -c 'screenshot-btn-icon' '$POPUP_YUCK') -ge 4 && \$(grep -c 'screenshot-btn-label' '$POPUP_YUCK') -ge 4 ]]"
check 'yuck delete is two-step (arm-delete / armed class / 确认删除)' \
    "grep -q 'arm-delete' '$POPUP_YUCK' && grep -q 'screenshot_delete_armed' '$POPUP_YUCK' && grep -q ' armed' '$POPUP_YUCK'"
check 'scss: delete armed state uses \$stroke-bold' \
    "grep -q '\\\$stroke-bold' '$POPUP_SCSS' && grep -q 'screenshot-delete.armed' '$POPUP_SCSS'"
check 'scss: buttons use \$stroke-rim, card uses glass-shell' \
    "grep -q 'border: \\\$stroke-rim solid' '$POPUP_SCSS' && grep -q 'glass-shell' '$POPUP_SCSS'"
check 'scss: screenshot-text-block uses \$stroke-hairline' \
    "sed -n '/screenshot-text-block/,/^}/p' '$POPUP_SCSS' | grep -q '\\\$stroke-hairline'"
check 'rec-controls uses new tokens (\$stroke-rim button, \$stroke-hairline strip, glass-shell)' \
    "grep -q 'border: \\\$stroke-rim solid' '$REC_SCSS' && grep -q 'border: \\\$stroke-hairline solid' '$REC_SCSS' && grep -q 'glass-shell' '$REC_SCSS'"

echo
if (( fail )); then echo "FAILED"; exit 1; fi
echo "OK: all design-token checks passed"
exit 0
