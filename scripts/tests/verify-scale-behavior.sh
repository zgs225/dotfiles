#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# verify-scale-behavior.sh — G2c: behavioral equivalence for SEMANTIC rewrites.
#
# `verify-scale-render.sh` asserts byte identity (G2b), which is the right gate
# for files whose only change is `literal -> round(literal * rel)`.  It cannot
# hold for files where we DELETE a runtime derivation (`xrdb` read, duplicated
# tier table, awk scale math) and replace it with a baked/central value: the
# text necessarily changes at every tier, including 168.
#
# This script gates those by BEHAVIOUR instead:
#   phase 1  screenrecord popup font size  (old duplicated tier table vs the
#            baked eww popupFontSize) and lock ring geometry (old `dpi/96`
#            arithmetic vs the baked SCALE_RING / S).
#   phase 3  wrapper end-to-end (stub app): GDK_SCALE / GDK_DPI_SCALE /
#            --force-device-scale-factor actually received, plus the 21
#            pre-existing /tmp/rofi-dpi.rasi variables vs the HEAD hook.
#
# Expected values are computed from the OLD code shipped in git HEAD, never
# hardcoded from the new code -- otherwise the gate would only test itself.
#
# Usage: scripts/tests/verify-scale-behavior.sh --phase N
# Exit:  0 = every assertion held, 1 = at least one failed, 2 = bad usage.
# ---------------------------------------------------------------------------
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHEZMOI_BIN="${CHEZMOI:-chezmoi}"
# Same anchoring rule as verify-scale-render.sh: the behavioural oracle must be
# the OLD code, i.e. the pre-scale baseline commit -- NOT HEAD, which now holds
# the rewritten files and would make every oracle compare itself.
BASE="${SCALE_VERIFY_BASE:-025d8a2}"
PHASE=""

usage() {
  cat <<'EOF'
usage: verify-scale-behavior.sh --phase N
  --phase 1   screenrecord popup font (old tier table vs baked eww value)
              + lock ring geometry at 168
  --phase 3   wrappers (thunar/bowel/remmina/dingtalk) end-to-end + rofi vars
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --phase)   PHASE="${2-}"; shift; [ $# -gt 0 ] && shift ;;
    --phase=*) PHASE="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "verify-scale-behavior: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done
[ -n "$PHASE" ] || { echo "verify-scale-behavior: --phase N is required" >&2; usage; exit 2; }
command -v "$CHEZMOI_BIN" >/dev/null || { echo "FAIL: chezmoi not found" >&2; exit 1; }

TMP="$(mktemp -d /tmp/scale-behavior.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
note() { printf 'NOTE  %s\n' "$*"; }
ok()   { printf 'PASS  %s\n' "$*"; pass=$((pass + 1)); }
no()   { printf 'FAIL  %s\n' "$*"; fail=$((fail + 1)); }

check_eq() { # check_eq <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1 == $2"; else no "$1 expected [$2] got [$3]"; fi
}
check_near() { # check_near <label> <expected> <actual> <tol>
  awk -v e="$2" -v a="$3" -v t="$4" 'BEGIN { d = e - a; if (d < 0) d = -d; exit !(d <= t) }' \
    && ok "$1 ≈ $2 (±$4, got $3)" || no "$1 expected $2±$4 got $3"
}

fake_xrdb() { # fake_xrdb <dpi> -> prints a PATH that shadows xrdb
  local d="$1" dir="$TMP/bin-$1"
  mkdir -p "$dir"
  printf '#!/bin/sh\nprintf "Xft.dpi:\\t%s\\n"\n' "$d" >"$dir/xrdb"
  chmod +x "$dir/xrdb"
  printf '%s\n' "$dir"
}

render() { # render <file> <dpi> [key-to-extract]
  CHEZMOI_SCALE="$2" "$CHEZMOI_BIN" --source "$REPO" execute-template <"$REPO/$1"
}

# ===========================================================================
# phase 1
# ===========================================================================
phase1() {
  local srec_new="dot_config/i3/scripts/executable_screenrecord.sh.tmpl"
  local lock="dot_config/i3/scripts/executable_lock.sh.tmpl"

  # --- (a) screenrecord popup font: old function vs baked eww popupFontSize
  git -C "$REPO" show "$BASE":dot_config/i3/scripts/executable_screenrecord.sh >"$TMP/old-srec.sh" 2>/dev/null \
    || { no "cannot read HEAD screenrecord"; return; }
  sed -n '/^dpi_font_size()/,/^}/p' "$TMP/old-srec.sh" >"$TMP/oracle.sh"
  [ -s "$TMP/oracle.sh" ] || { no "old dpi_font_size() not found in HEAD"; return; }

  local d old new expect_new
  for d in 96 120 144 168 192 216; do
    old="$(PATH="$(fake_xrdb "$d"):$PATH" sh -c ". '$TMP/oracle.sh'; dpi_font_size")"
    new="$(render "$srec_new" "$d" | sed -n 's/^POPUP_FONT_SIZE=//p')"
    case "$d" in
      96|144|168)
        check_eq "screenrecord popupFontSize @$d (old duplicated table vs baked eww)" "$old" "$new"
        ;;
      *) # the old table had no 1.25 tier and lagged above 1.75 -> the fix
        expect_new="$(CHEZMOI_SCALE="$d" "$CHEZMOI_BIN" --source "$REPO" execute-template \
          '{{ (includeTemplate "eww-sizes" . | fromJson).popupFontSize }}')"
        check_eq "screenrecord popupFontSize @$d (intentional fix: was $old)" "$expect_new" "$new"
        note "  @$d old duplicate table said $old, eww table says $new (documented delta)"
        ;;
    esac
  done

  # --- (b) lock ring geometry: old `dpi/96` arithmetic vs baked SCALE_RING/S
  render "$lock" 168 >"$TMP/lock168.sh"
  local S RING RINGW old_radius old_width radius width
  S="$(sed -n 's/^S=//p' "$TMP/lock168.sh" | head -1)"
  RING="$(sed -n 's/^SCALE_RING=//p' "$TMP/lock168.sh" | head -1)"
  RINGW="$(sed -n 's/^SCALE_RING_W=//p' "$TMP/lock168.sh" | head -1)"
  [ -n "$S" ] && [ -n "$RING" ] && [ -n "$RINGW" ] \
    || { no "lock: could not read S/SCALE_RING/SCALE_RING_W"; return; }

  # old formula, from HEAD: s = dpi/96; radius = 80/s; ringw = 4/s
  old_radius="$(awk -v dpi=168 'BEGIN { printf "%.2f", 80 / (dpi / 96) }')"
  old_width="$(awk -v dpi=168 'BEGIN { printf "%.2f", 4 / (dpi / 96) }')"
  radius="$(awk -v s="$S" -v r="$RING" 'BEGIN { printf "%.2f", r / s }')"
  width="$(awk -v s="$S" -v r="$RINGW" 'BEGIN { printf "%.2f", r / s }')"
  check_eq "lock ring radius @168 (old dpi/96 arithmetic vs baked)" "$old_radius" "$radius"
  check_eq "lock ring width  @168 (old dpi/96 arithmetic vs baked)" "$old_width" "$width"

  # above 1.75 the old formula SHRANK the ring (80/2.0=40px); the new one keeps
  # the physical size constant (that is the point).  Gate the constancy, not
  # equality, so a future regression to "shrink at 2x" is caught.
  for d in 96 192; do
    render "$lock" "$d" >"$TMP/lock$d.sh"
    local s2 r2 phys
    s2="$(sed -n 's/^S=//p' "$TMP/lock$d.sh" | head -1)"
    r2="$(sed -n 's/^SCALE_RING=//p' "$TMP/lock$d.sh" | head -1)"
    phys="$(awk -v s="$s2" -v r="$r2" 'BEGIN { printf "%.2f", r / s }')"
    check_near "lock ring physical size @$d (constant across tiers)" 45.714 "$phys" 0.8
  done
}

# ===========================================================================
# phase 3
# ===========================================================================
stub_app() { # stub_app -> prints the env/args the wrapper actually handed over
  cat >"$TMP/stub-app" <<'EOF'
#!/bin/sh
printf 'STUB GDK_SCALE=%s GDK_DPI_SCALE=%s ARGS=%s\n' \
  "${GDK_SCALE-unset}" "${GDK_DPI_SCALE-unset}" "$*"
EOF
  chmod +x "$TMP/stub-app"
}

wrapper_home() { # wrapper_home <dpi> -> renders scale.env into a throwaway HOME
  local d="$1" home="$TMP/home-$1"
  mkdir -p "$home/.config"
  CHEZMOI_SCALE="$d" "$CHEZMOI_BIN" --source "$REPO" execute-template \
    <"$REPO/dot_config/private_scale.env.tmpl" >"$home/.config/scale.env"
  printf '%s\n' "$home"
}

run_wrapper() { # run_wrapper <wrapper-path> <dpi>  -> what the stub app received
  local w="$1" d="$2" home out dst
  home="$(wrapper_home "$d")"
  # Stage the real layout (~/.local/bin/<wrapper> + ~/.local/lib/scale-gtk.sh)
  # so the wrappers' $0-relative helper lookup is what gets exercised.
  mkdir -p "$home/.local/bin" "$home/.local/lib"
  cp "$REPO/dot_local/lib/scale-gtk.sh" "$home/.local/lib/scale-gtk.sh"
  dst="$home/.local/bin/$(basename "$w")"
  sed -E -e "s#/usr/bin/[A-Za-z0-9._-]+#$TMP/stub-app#g" \
         -e "s#\./com\.alibabainc\.dingtalk#$TMP/stub-app#g" \
         -e "s#^cd /opt/dingtalk/release \|\| exit 1#true#" "$w" >"$dst"
  chmod +x "$dst"
  out="$(HOME="$home" XDG_STATE_HOME="$home/.local/state" sh "$dst" 2>"$TMP/w.err")"
  if [ -z "$out" ]; then
    no "$(basename "$w") @$d: no stub output ($(head -1 "$TMP/w.err"))"
    return
  fi
  printf '%s\n' "$out"
}

phase3() {
  stub_app
  local out

  # --- thunar: old derivation int((168+48)/96)=2 and TEXT_SCALE/s=0.5000
  out="$(run_wrapper "$REPO/dot_local/bin/executable_thunar" 168)"
  check_eq "thunar @168 GDK_SCALE (old int((d+48)/96))" "STUB GDK_SCALE=2 GDK_DPI_SCALE=0.5000 ARGS=" "$out"
  out="$(run_wrapper "$REPO/dot_local/bin/executable_thunar" 96)"
  check_eq "thunar @96 stays unscaled (bare exec, no GDK vars)" "STUB GDK_SCALE=unset GDK_DPI_SCALE=unset ARGS=" "$out"

  # --- bowel: chrome factor only, GDK_DPI_SCALE deliberately unset
  out="$(run_wrapper "$REPO/dot_local/bin/executable_bowel" 168)"
  check_eq "bowel @168 GDK_SCALE (chrome only)" "STUB GDK_SCALE=2 GDK_DPI_SCALE=unset ARGS=" "$out"

  # --- remmina: same contract as thunar (untracked file, so behaviour-only gate)
  if [ -f "$REPO/dot_local/bin/executable_remmina" ]; then
    out="$(run_wrapper "$REPO/dot_local/bin/executable_remmina" 168)"
    check_eq "remmina @168 GDK_SCALE/GDK_DPI_SCALE" "STUB GDK_SCALE=2 GDK_DPI_SCALE=0.5000 ARGS=" "$out"
  fi

  # --- dingtalk: the old unmanaged wrapper had no 168 arm -> 1.0. Must be 1.75.
  if [ -f "$REPO/dot_local/bin/executable_dingtalk" ]; then
    out="$(run_wrapper "$REPO/dot_local/bin/executable_dingtalk" 168)"
    check_eq "dingtalk @168 --force-device-scale-factor (old gave 1.00)" \
      "STUB GDK_SCALE=unset GDK_DPI_SCALE=unset ARGS=--force-device-scale-factor=1.75" "$out"
  fi

  # --- no wrapper may re-derive the scale itself
  local hits
  hits="$(grep -rn 'xrdb' "$REPO/dot_local/bin" 2>/dev/null | grep -vE '^[^:]+:[0-9]+: *#' || true)"
  if [ -n "$hits" ]; then
    no "a wrapper still reads xrdb:"; printf '%s\n' "$hits" | sed 's/^/        /'
  else
    ok "no wrapper reads xrdb outside comments (single source of truth)"
  fi

  # --- rofi: every pre-existing variable must be untouched at 168
  git -C "$REPO" show "$BASE":dot_config/display/post-switch.d/executable_20-rofi-dpi >"$TMP/old-rofi.sh"
  chmod +x "$TMP/old-rofi.sh"
  local bak="$TMP/rofi.bak"
  [ -f /tmp/rofi-dpi.rasi ] && cp /tmp/rofi-dpi.rasi "$bak"
  DISPLAYCTL_DPI=168 sh "$TMP/old-rofi.sh" 2>/dev/null
  cp /tmp/rofi-dpi.rasi "$TMP/rofi.old"
  DISPLAYCTL_DPI=168 sh "$REPO/dot_config/display/post-switch.d/executable_20-rofi-dpi" 2>/dev/null
  cp /tmp/rofi-dpi.rasi "$TMP/rofi.new"
  norm_rofi() { grep -oE '^ *rofi-[a-z0-9-]+: *[^;]+' "$1" | sed 's/^ *//; s/ *$//' | sort; }
  local oldvars newvars common_old common_new
  norm_rofi "$TMP/rofi.old" >"$TMP/rofi.old.vars"
  norm_rofi "$TMP/rofi.new" >"$TMP/rofi.new.vars"
  # only the variables that existed before are gated (the launchpad ones are new)
  grep -E '^rofi-' "$TMP/rofi.old.vars" >"$TMP/rofi.common"
  local n=0 bad=0
  while IFS= read -r line; do
    local key="${line%%:*}"
    n=$((n + 1))
    if ! grep -qxF "$line" "$TMP/rofi.new.vars"; then
      bad=$((bad + 1))
      no "rofi var changed at 168: $line"
    fi
  done <"$TMP/rofi.common"
  [ "$bad" -eq 0 ] && ok "rofi: all $n pre-existing variables identical at 168 (launchpad vars are new)"
  if [ -f "$bak" ]; then cp "$bak" /tmp/rofi-dpi.rasi; fi
}

echo "phase : $PHASE   repo: $REPO   baseline: $BASE"
echo
case "$PHASE" in
  1) phase1 ;;
  3) phase3 ;;
  *) echo "verify-scale-behavior: phase $PHASE is not implemented yet" >&2; exit 2 ;;
esac
echo
echo "--------------------------------------------------------------------"
printf 'behavior assertions: %d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  printf '== verify-scale-behavior --phase %s: FAIL\n' "$PHASE"
  exit 1
fi
printf '== verify-scale-behavior --phase %s: PASS\n' "$PHASE"
