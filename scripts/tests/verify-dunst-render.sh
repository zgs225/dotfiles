#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# verify-dunst-render.sh — assert dunst template renders DPI-invariant literal
# config values plus the expected explicit scale, and that dunst-start.sh
# bakes the 168dpi expectation and parses as valid bash.
#
# Usage: scripts/tests/verify-dunst-render.sh
# Exit: 0 = PASS, 1 = failure.
# ---------------------------------------------------------------------------
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHEZMOI_BIN="${CHEZMOI:-chezmoi}"
TMP="$(mktemp -d /tmp/verify-dunst-render.XXXXXX)" || { echo "FAIL: mktemp failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$CHEZMOI_BIN" >/dev/null 2>&1 || fail "chezmoi not found: $CHEZMOI_BIN"
command -v python3 >/dev/null 2>&1 || fail "python3 not found"

DPIS="96 120 144 168 192 216"

for dpi in $DPIS; do
    out="$TMP/dunstrc-$dpi"
    if ! CHEZMOI_SCALE="$dpi" "$CHEZMOI_BIN" --source "$REPO" execute-template \
        < "$REPO/dot_config/dunst/dunstrc.tmpl" > "$out"; then
        fail "dunst template render failed at dpi=$dpi"
    fi

    if ! python3 - "$out" "$dpi" <<'PY'
import sys

path, dpi = sys.argv[1], int(sys.argv[2])
expected_scale = dpi / 96.0

expected = {
    "width": "263",
    "height": "(0, 274)",
    "padding": "11",
    "horizontal_padding": "16",
    "text_icon_padding": "7",
    "max_icon_size": "19",
    "icon_corner_radius": "6",
    "corner_radius": "8",
    "gap_size": "5",
    "progress_bar_height": "5",
    "progress_bar_min_width": "69",
    "progress_bar_max_width": "171",
    "offset": "(9, 40)",
    "font": "LXGW WenKai 11",
    "notification_limit": "5",
}

values = {}
section = None
with open(path, encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
            continue
        if section != "global" or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key, val = key.strip(), val.strip()
        if key not in values:
            values[key] = val

errors = []
if "scale" not in values:
    errors.append("missing scale")
else:
    try:
        got = float(values["scale"])
    except ValueError:
        errors.append(f"scale is not numeric: {values['scale']!r}")
    else:
        if abs(got - expected_scale) > 1e-9:
            errors.append(
                f"scale={values['scale']!r} != expected {expected_scale:g} for dpi={dpi}"
            )

for key, want in expected.items():
    if key not in values:
        errors.append(f"missing {key}")
    elif values[key] != want:
        errors.append(f"{key}={values[key]!r} != expected {want!r}")

if errors:
    for e in errors:
        print(f"  dpi={dpi}: {e}", file=sys.stderr)
    sys.exit(1)
PY
    then
        fail "dunstrc assertions failed at dpi=$dpi"
    fi
done

start_out="$TMP/dunst-start-168.sh"
if ! CHEZMOI_SCALE=168 "$CHEZMOI_BIN" --source "$REPO" execute-template \
    < "$REPO/dot_config/i3/scripts/executable_dunst-start.sh.tmpl" > "$start_out"; then
    fail "dunst-start template render failed at dpi=168"
fi

grep -Eq '(^|[^A-Za-z0-9_])EXPECTED_DPI=168($|[^0-9])' "$start_out" \
    || fail "dunst-start template does not contain EXPECTED_DPI=168"

if ! bash -n "$start_out"; then
    fail "rendered dunst-start.sh failed bash -n"
fi

first_line="$(head -n 1 "$start_out")"
case "$first_line" in
    '#!/bin/bash'|'#!/usr/bin/env bash') ;;
    *) fail "rendered dunst-start.sh has bad shebang: $first_line" ;;
esac

echo "PASS: dunstrc DPI matrix ($DPIS) + dunst-start 168dpi render OK"
