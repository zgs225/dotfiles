#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# render-scale-matrix.sh — HiDPI phase 0, gate G1 (see
# docs/superpowers/plans/2026-12-08-hidpi-scale-implementation.md §3).
#
# Renders the two scale partials at every rung of the 25% ladder and freezes the
# result as golden JSON:
#
#   .chezmoitemplates/scale      -> scripts/tests/golden/scale-<dpi>.json
#   .chezmoitemplates/eww-sizes  -> scripts/tests/golden/eww-<dpi>.json
#
# The goldens are *generated and then asserted* — never hand-edited. They are
# regenerated on every run, so a diff in git means the ladder changed and the
# change has to be reviewed (that is the point: the contract is frozen).
#
# Usage:  scripts/tests/render-scale-matrix.sh [--check]
#   (no args)   regenerate goldens + assert
#   --check     assert the committed goldens without rewriting them (CI)
#
# Exit: 0 = every assertion passed, 1 = at least one failed.
# ---------------------------------------------------------------------------
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GOLDEN="$REPO/scripts/tests/golden"
CHEZMOI_BIN="${CHEZMOI:-chezmoi}"
TIERS=(96 120 144 168 192 216)

CHECK_ONLY=0
case "${1:-}" in
  --check) CHECK_ONLY=1 ;;
  "") ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

command -v "$CHEZMOI_BIN" >/dev/null || { echo "FAIL: chezmoi not found" >&2; exit 1; }
command -v python3 >/dev/null || { echo "FAIL: python3 not found" >&2; exit 1; }

TMP="$(mktemp -d /tmp/scale-matrix.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

render() { # render <partial> <dpi> <out>
  CHEZMOI_SCALE="$2" "$CHEZMOI_BIN" --source "$REPO" \
    execute-template "{{ includeTemplate \"$1\" . }}" >"$3.raw" 2>"$3.err"
  local rc=$?
  if [ $rc -ne 0 ]; then
    echo "FAIL: render $1 at dpi=$2 exited $rc" >&2
    sed 's/^/       /' "$3.err" >&2
    return 1
  fi
  if ! python3 -m json.tool <"$3.raw" >"$3"; then
    echo "FAIL: render $1 at dpi=$2 is not valid JSON:" >&2
    head -c 400 "$3.raw" >&2; echo >&2
    return 1
  fi
  return 0
}

[ "$CHECK_ONLY" -eq 1 ] || mkdir -p "$GOLDEN"

render_fail=0
for dpi in "${TIERS[@]}"; do
  for partial in scale eww-sizes; do
    name="${partial/eww-sizes/eww}"
    out="$TMP/$name-$dpi.json"
    render "$partial" "$dpi" "$out" || { render_fail=1; continue; }
    if [ "$CHECK_ONLY" -eq 1 ]; then
      if [ ! -f "$GOLDEN/$name-$dpi.json" ]; then
        echo "FAIL golden/$name-$dpi.json missing (run without --check to regenerate)"
        render_fail=1
      elif ! diff -u "$GOLDEN/$name-$dpi.json" "$out" >"$TMP/d" 2>&1; then
        echo "FAIL golden/$name-$dpi.json differs from the rendered contract"
        head -40 "$TMP/d" | sed 's/^/       /'
        render_fail=1
      fi
    else
      cp "$out" "$GOLDEN/$name-$dpi.json"
    fi
  done
done
if [ "$render_fail" -ne 0 ]; then
  echo
  echo "== render-scale-matrix: FAIL (rendering / golden comparison)"
  exit 1
fi

# ---------------------------------------------------------------------------
# Assertions over the rendered matrix (python: readable monotonic checks).
# ---------------------------------------------------------------------------
python3 - "$GOLDEN" "${TIERS[@]}" <<'PY'
import json, sys, os

golden = sys.argv[1]
tiers = [int(t) for t in sys.argv[2:]]
exp_bar  = [32, 37, 44, 51, 59, 66]
exp_font = [13, 16, 19, 22, 25, 29]
exp_pf   = [15, 17, 20, 23, 27, 30]
exp_icon = [15, 19, 23, 27, 31, 35]

fails = []
def check(ok, label, detail=""):
    print(("PASS  " if ok else "FAIL  ") + label + (("  [" + detail + "]") if detail else ""))
    if not ok:
        fails.append(label)

def load(kind, dpi):
    with open(os.path.join(golden, f"{kind}-{dpi}.json")) as fh:
        return json.load(fh)

scales = {d: load("scale", d) for d in tiers}
ewws   = {d: load("eww", d) for d in tiers}

# --- scale partial -------------------------------------------------------
dpis = [scales[d]["dpi"] for d in tiers]
check(dpis == tiers, "scale: dpi follows the requested ladder", " ".join(map(str, dpis)))
check(all(b > a for a, b in zip(dpis, dpis[1:])), "scale: dpi strictly monotonic")

keys = sorted(scales[tiers[0]].keys())
check(keys == ["asset", "cursor", "dpi", "env", "rel", "scale"],
      "scale: key set is exactly {dpi,scale,rel,asset,cursor,env}", ",".join(keys))
envkeys = sorted(scales[tiers[0]]["env"].keys())
EXPECT_ENV = ["ELECTRON_DSF", "FIREFOX_PX", "GDK_DPI_SCALE", "GDK_SCALE",
              "QT_ENABLE_HIGHDPI_SCALING", "QT_SCALE_FACTOR",
              "QT_SCALE_FACTOR_ROUNDING_POLICY", "XCURSOR_SIZE"]
check(envkeys == EXPECT_ENV, "scale: env key set frozen (later phases consume it)",
      ",".join(envkeys))
check(all(sorted(scales[d]["env"].keys()) == EXPECT_ENV for d in tiers),
      "scale: env key set identical on every tier")

clean_scale = all(abs(scales[d]["scale"] - d / 96.0) < 1e-12 for d in tiers)
check(clean_scale, "scale: scale == dpi/96 on every tier",
      " ".join(f'{scales[d]["scale"]:.2f}' for d in tiers))
check(all(b["scale"] > a["scale"] for a, b in zip([scales[d] for d in tiers], [scales[d] for d in tiers][1:])),
      "scale: scale strictly monotonic")

check(scales[168]["rel"] == 1.0,
      "scale: rel at dpi=168 is exactly 1.0 (168 reference frame)",
      repr(scales[168]["rel"]))
check(abs(scales[168]["rel"] - 1.0) < 1e-6, "scale: rel at 168 within 1e-6")
check(scales[168]["cursor"] == 42, "scale: cursor at dpi=168 is 42",
      str(scales[168]["cursor"]))
cursor_ok = all(scales[d]["cursor"] == int(24 * d / 96) for d in tiers)
check(cursor_ok, "scale: cursor == floor(24*dpi/96) (displayctl parity)",
      " ".join(str(scales[d]["cursor"]) for d in tiers))
asset_ok = all(scales[d]["asset"] == int(scales[d]["scale"] + 0.5) for d in tiers)
check(asset_ok, "scale: asset == int(scale+0.5)", " ".join(str(scales[d]["asset"]) for d in tiers))
envstr_ok = all(isinstance(v, str) for d in tiers for v in scales[d]["env"].values())
check(envstr_ok, "scale: every env value is a string (shell export)")
check(scales[168]["env"]["GDK_SCALE"] == "2"
      and scales[168]["env"]["GDK_DPI_SCALE"] == "0.5000"
      and scales[168]["env"]["QT_SCALE_FACTOR"] == "1.75"
      and scales[168]["env"]["XCURSOR_SIZE"] == "42",
      "scale: env at 168 matches the documented example",
      "GDK_SCALE=2 GDK_DPI_SCALE=0.5000 QT=1.75 XCURSOR=42")
check(scales[96]["env"]["GDK_SCALE"] == "1" and scales[96]["env"]["GDK_DPI_SCALE"] == "1.0000",
      "scale: 96 tier env is neutral (no GDK double scaling)", "1 / 1.0000")

# --- eww-sizes delegate --------------------------------------------------
bh = [ewws[d]["barHeight"] for d in tiers]
check(all(b >= a for a, b in zip(bh, bh[1:])), "eww: barHeight monotonic", " ".join(map(str, bh)))
check(all(28 <= v <= 80 for v in bh), "eww: barHeight within [28,80]", " ".join(map(str, bh)))
check(bh == exp_bar, "eww: barHeight matches design doc §5.2", " ".join(map(str, bh)))
check([ewws[d]["fontSize"] for d in tiers] == exp_font,
      "eww: fontSize matches §5.2", " ".join(str(ewws[d]["fontSize"]) for d in tiers))
check([ewws[d]["popupFontSize"] for d in tiers] == exp_pf,
      "eww: popupFontSize matches §5.2", " ".join(str(ewws[d]["popupFontSize"]) for d in tiers))
check([ewws[d]["iconSize"] for d in tiers] == exp_icon,
      "eww: iconSize matches §5.2", " ".join(str(ewws[d]["iconSize"]) for d in tiers))
base = sorted(ewws[tiers[0]].keys())
check(len(base) == 43, "eww: 96 tier still has the 43 hand-tuned keys", str(len(base)))
check(all(sorted(ewws[d].keys()) == base for d in tiers),
      "eww: key set identical on every tier")
check(all(isinstance(v, int) for d in tiers for v in ewws[d].values()),
      "eww: every size is an integer (no float leaks into yuck/scss)")
check(all(ewws[d]["barHeight"] > ewws[d]["fontSize"] for d in tiers),
      "eww: barHeight > fontSize on every tier (sanity)")

print()
if fails:
    print(f"== render-scale-matrix: FAIL ({len(fails)} assertion(s))")
    sys.exit(1)
print("== render-scale-matrix: PASS (all assertions, 6 tiers x 2 partials)")
PY
