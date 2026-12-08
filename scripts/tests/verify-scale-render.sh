#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# verify-scale-render.sh — HiDPI gate G2b: "N 档零回归" (逐字节).
#
# For one phase, renders a phase-specific file list with BOTH trees
#   old = git HEAD of this repo (extracted read-only via `git archive`)
#   new = the working tree
# and requires byte-identical output at the phase's DPI tiers.
#
# The old tree never reads $CHEZMOI_SCALE (it predates the scale partial), so
# both tiers are injected through a fake `xrdb` on PATH -- that also exercises
# the real session path (`xrdb -query Xft.dpi`) in the new tree instead of the
# test override. The override path is cross-checked once per tier on top.
#
# Phases are extensible: phase 0 is hard-coded (the partial + discovered consumers);
# phases 1+ read `scripts/tests/manifest/phase-N.txt`, one entry per line:
#   path                       — same path in old and new tree
#   oldpath<TAB>newpath        — renamed (e.g. a file converted to `.tmpl`)
# Entries absent from git HEAD (new files, or untracked WIP) are SKIPped: they
# have no baseline, so byte-identity is meaningless for them.
#
# Only dpi values where `rel` is exactly 1.0 (168) are asserted for phases 1+:
# every other tier is *supposed* to differ from HEAD (that is the point).
#
# Usage: scripts/tests/verify-scale-render.sh --phase N
#   --phase 0   .chezmoitemplates/eww-sizes + the 34 eww consumers, dpi 144/168/192
#
# Env: SCALE_VERIFY_BASE (default 025d8a2 = pre-scale baseline commit),
#      SCALE_VERIFY_OLD (scratch dir), CHEZMOI (binary).
#   --phase 1/2/3   manifest-driven, dpi 168 (168 reference frame => rel=1)
#
# Exit: 0 = zero diffs, 1 = at least one diff/failure, 2 = bad usage.
# ---------------------------------------------------------------------------
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OLD="${SCALE_VERIFY_OLD:-/tmp/scale-verify-old}"
# The OLD tree MUST be the state before the scale work started, not HEAD:
# once the work is committed, `git archive HEAD` equals the working tree and
# every comparison below becomes a vacuous "tree equals itself" pass.
# 025d8a2 is the commit immediately before .chezmoitemplates/scale existed;
# override with SCALE_VERIFY_BASE=<rev> when rebasing onto a new history.
BASE="${SCALE_VERIFY_BASE:-025d8a2}"
CHEZMOI_BIN="${CHEZMOI:-chezmoi}"
PHASE=""

usage() {
  cat <<'EOF'
usage: verify-scale-render.sh --phase N

  --phase 0     eww-sizes partial + all 34 eww consumers, byte-identical to
                git HEAD at dpi 144/168/192 (G2b, phase 0 scope)
  --phase 1|2|3 manifest-driven (scripts/tests/manifest/phase-N.txt),
                byte-identical to git HEAD at dpi 168 (rel=1)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --phase)  PHASE="${2-}"; shift; [ $# -gt 0 ] && shift ;;
    --phase=*) PHASE="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "verify-scale-render: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done
[ -n "$PHASE" ] || { echo "verify-scale-render: --phase N is required" >&2; usage; exit 2; }

# --- per-phase contract ----------------------------------------------------
phase_dpis() {
  case "$1" in
    0) echo "144 168 192" ;;
    1|2|3) echo "168" ;;
    *) return 1 ;;
  esac
}

phase_files() {
  case "$1" in
    0)
      # the partial itself, then every consumer, discovered dynamically so a
      # new eww file cannot quietly escape the gate.
      printf '%s\n' ".chezmoitemplates/eww-sizes"
      ( cd "$REPO" && grep -rl 'includeTemplate "eww-sizes"' dot_config | LC_ALL=C sort )
      ;;
    1|2|3)
      # `old<TAB>new` for renames, plain `path` otherwise. Maintained by the
      # phase owner; the parent never edits a phase manifest.
      local mf="$REPO/scripts/tests/manifest/phase-$1.txt"
      [ -f "$mf" ] || return 1
      grep -v '^[[:space:]]*#' "$mf" | grep -v '^[[:space:]]*$'
      ;;
    *) return 1 ;;
  esac
}

DPIS="$(phase_dpis "$PHASE")" || { echo "verify-scale-render: phase $PHASE is not implemented yet" >&2; exit 2; }
mapfile -t FILES < <(phase_files "$PHASE") || exit 2
[ "${#FILES[@]}" -gt 0 ] || { echo "verify-scale-render: phase $PHASE has an empty file list" >&2; exit 2; }

command -v "$CHEZMOI_BIN" >/dev/null || { echo "FAIL: chezmoi not found" >&2; exit 1; }

# --- old tree: git HEAD, read only ----------------------------------------
case "$OLD" in
  /tmp/*) ;;
  *) echo "FAIL: refusing to rm -rf \$SCALE_VERIFY_OLD outside /tmp ($OLD)" >&2; exit 2 ;;
esac
rm -rf "$OLD" && mkdir -p "$OLD" || { echo "FAIL: cannot prepare $OLD" >&2; exit 1; }
if ! git -C "$REPO" archive "$BASE" | tar -x -C "$OLD"; then
  echo "FAIL: could not extract baseline $BASE into $OLD" >&2; exit 1
fi
echo "old tree : $OLD (baseline $(git -C "$REPO" rev-parse --short "$BASE"))"
# Anti-vacuity: a baseline that already contains the partial is a post-change
# tree, and comparing it against the working tree proves nothing.
if [ -e "$OLD/.chezmoitemplates/scale" ]; then
  echo "FAIL: baseline $BASE already contains .chezmoitemplates/scale -- that is a post-change tree, refusing a vacuous pass" >&2
  exit 1
fi
echo "new tree : $REPO (working tree, no apply)"
echo "phase    : $PHASE   tiers: $DPIS   files: ${#FILES[@]}"
echo

TMP="$(mktemp -d /tmp/scale-verify.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

fake_xrdb() { # fake_xrdb <dpi> -> dir containing a stub xrdb
  local dpi="$1" dir="$TMP/bin-$1"
  mkdir -p "$dir"
  printf '#!/bin/sh\nprintf "Xft.dpi:\\t%s\\n"\n' "$dpi" >"$dir/xrdb"
  chmod +x "$dir/xrdb"
  printf '%s\n' "$dir"
}

total=0
failed=0
missing=0

for dpi in $DPIS; do
  bin="$(fake_xrdb "$dpi")"

  # (a) cross-check: the CHEZMOI_SCALE override must equal the xrdb path.
  PATH="$bin:$PATH" "$CHEZMOI_BIN" --source "$REPO" \
    execute-template '{{ includeTemplate "eww-sizes" . }}' >"$TMP/eww-xrdb-$dpi.json" 2>"$TMP/e"
  if [ $? -ne 0 ]; then
    echo "FAIL  @$dpi override/xrdb cross-check: xrdb path failed to render"
    sed 's/^/        /' "$TMP/e"; failed=$((failed + 1))
  else
    CHEZMOI_SCALE="$dpi" "$CHEZMOI_BIN" --source "$REPO" \
      execute-template '{{ includeTemplate "eww-sizes" . }}' >"$TMP/eww-ovr-$dpi.json" 2>"$TMP/e"
    if cmp -s "$TMP/eww-xrdb-$dpi.json" "$TMP/eww-ovr-$dpi.json"; then
      echo "PASS  @$dpi CHEZMOI_SCALE override == xrdb path"
      total=$((total + 1))
    else
      echo "FAIL  @$dpi CHEZMOI_SCALE override != xrdb path"
      failed=$((failed + 1))
    fi
  fi

  for entry in "${FILES[@]}"; do
    # manifest entry: `newpath` or `oldpath<TAB>newpath`
    old_f="${entry%%$'\t'*}"
    new_f="$old_f"
    case "$entry" in *$'\t'*) new_f="${entry#*$'\t'}" ;; esac
    if [ ! -f "$OLD/$old_f" ] || [ ! -f "$REPO/$new_f" ]; then
      echo "SKIP  @$dpi $new_f (no baseline: absent in git HEAD or new file)"
      missing=$((missing + 1)); continue
    fi
    total=$((total + 1))
    PATH="$bin:$PATH" "$CHEZMOI_BIN" --source "$OLD" execute-template <"$OLD/$old_f" \
      >"$TMP/old.out" 2>"$TMP/old.err"
    orc=$?
    PATH="$bin:$PATH" "$CHEZMOI_BIN" --source "$REPO" execute-template <"$REPO/$new_f" \
      >"$TMP/new.out" 2>"$TMP/new.err"
    nrc=$?
    if [ $orc -ne 0 ] || [ $nrc -ne 0 ]; then
      echo "FAIL  @$dpi $new_f (render error: old=$orc new=$nrc)"
      sed 's/^/        old: /' "$TMP/old.err" | head -3
      sed 's/^/        new: /' "$TMP/new.err" | head -3
      failed=$((failed + 1)); continue
    fi
    if [ ! -s "$TMP/new.out" ]; then
      # an empty render would compare "equal" to a broken old render -- the
      # gate must not be satisfiable by producing nothing.
      echo "FAIL  @$dpi $new_f (new render is empty; refusing a vacuous pass)"
      failed=$((failed + 1)); continue
    fi
    if cmp -s "$TMP/old.out" "$TMP/new.out"; then
      echo "PASS  @$dpi $new_f"
    else
      echo "FAIL  @$dpi $new_f ($(wc -c <"$TMP/old.out") vs $(wc -c <"$TMP/new.out") bytes)"
      diff -u "$TMP/old.out" "$TMP/new.out" | head -8 | sed 's/^/        /'
      failed=$((failed + 1))
    fi
  done
  echo
done

echo "--------------------------------------------------------------------"
printf 'checked %d render(s), %d diff/failure(s), %d skipped\n' "$total" "$failed" "$missing"
if [ "$failed" -ne 0 ]; then
  printf '== verify-scale-render --phase %s: FAIL\n' "$PHASE"
  exit 1
fi
printf '== verify-scale-render --phase %s: PASS (byte-identical at %s)\n' "$PHASE" "$DPIS"
