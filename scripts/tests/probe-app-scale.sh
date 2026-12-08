#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# probe-app-scale.sh — Phase 5 gate: does an application follow Xft.dpi?
#
# The question Phase 5 must answer per app is NOT "how do I scale it" but
# "does it already scale itself".  Adding --force-device-scale-factor to an app
# that already follows Xft.dpi double-scales it, which is worse than leaving it
# alone.  This probe answers that empirically.
#
# Method: run the app twice in a nested Xvfb at the SAME resolution but
# different session DPI (96 vs 192), with a throwaway HOME each time so the
# window size cannot be restored from a saved config.  The main window's
# device-pixel geometry is the signal:
#   * a window whose geometry grows with the DPI already follows it;
#   * a window that stays the same is painting 1 device px per CSS px.
# A screenshot of each run is kept for eyeballing (Xvfb has no WM, so the
# geometry is the client area, not a decorated frame).
#
# Usage: scripts/tests/probe-app-scale.sh <wm-class> <command> [args...]
#   PROBE_ARGS="--no-sandbox --disable-gpu"   extra args for every run
#   PROBE_DISPLAY=:9                          nested display to use
#   PROBE_DPI="96 192"                        tiers to compare
#   PROBE_WAIT=15                             seconds to wait for a window
# Exit: 0 = probe ran (see classification), 1 = probe failed to observe a window.
# ---------------------------------------------------------------------------
set -uo pipefail

[ $# -ge 2 ] || { echo "usage: probe-app-scale.sh <wm-class> <command> [args...]" >&2; exit 2; }
CLASS="$1"; shift
CMD=("$@")
DPIS="${PROBE_DPI:-96 192}"
DPY="${PROBE_DISPLAY:-:9}"
WAIT="${PROBE_WAIT:-15}"
EXTRA="${PROBE_ARGS:-}"
OUT="${PROBE_OUT:-/tmp/probe-$(date +%s)}"
mkdir -p "$OUT"

log() { printf '%s\n' "$*"; }

kill_group() { # kill_group <pid>: the app's whole session, nothing else
  local pid="${1:-}"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  kill -TERM -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$pid" 2>/dev/null || { sleep 0.2; return 0; }
    sleep 0.2
  done
  kill -KILL -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
  sleep 0.2
  return 0
}

start_xvfb() {
  if DISPLAY="$DPY" xdpyinfo >/dev/null 2>&1; then
    log "xvfb     : reusing $DPY"
    return 0
  fi
  Xvfb "$DPY" -screen 0 2560x1600x24 -nolisten tcp >"$OUT/xvfb.log" 2>&1 &
  XVFB_PID=$!
  for _ in $(seq 1 40); do
    DISPLAY="$DPY" xdpyinfo >/dev/null 2>&1 && { log "xvfb     : started $DPY (pid $XVFB_PID)"; return 0; }
    sleep 0.1
  done
  log "FAIL: Xvfb did not come up on $DPY"; exit 1
}

# biggest mapped window of <class> -> "WxH+X+Y id"
main_window() {
  local id best="" bestarea=0 bestw=0 besth=0 w h area
  for id in $(DISPLAY="$DPY" xdotool search --class "$CLASS" 2>/dev/null); do
    w=""; h=""
    eval "$(DISPLAY="$DPY" xwininfo -id "$id" 2>/dev/null |
      awk '/Width:/{print "w="$2} /Height:/{print "h="$2}')"
    [ -n "${w:-}" ] && [ -n "${h:-}" ] || continue
    area=$((w * h))
    if [ "$area" -gt "$bestarea" ]; then
      bestarea=$area; best="$id"; bestw="$w"; besth="$h"
    fi
  done
  if [ -n "$best" ]; then
    printf '%s %sx%s\n' "$best" "$bestw" "$besth"
  else
    # Discovery aid: show what the app actually mapped, so the caller can pick
    # the right WM_CLASS instead of guessing.
    DISPLAY="$DPY" xwininfo -root -children 2>/dev/null |
      grep -E '\(has no name\)|\("' | head -12 | sed 's/^/   mapped: /' >&2
  fi
  return 0
}

start_xvfb
declare -A WIDTH HEIGHT
for dpi in $DPIS; do
  # displayctl sets BOTH: xrandr's reported DPI (for anything reading RandR)
  # and the Xft.dpi X resource (which is what GTK/Qt/Chromium actually consult).
  # Setting only xrandr leaves Xft.dpi empty, GTK then sees no DPI at all and
  # every app looks like a 1x painter -- a false IGNORES.
  DISPLAY="$DPY" xrandr --dpi "$dpi" >/dev/null 2>&1
  printf 'Xft.dpi: %s\nXcursor.size: %s\n' "$dpi" "$((24 * dpi / 96))" |
    DISPLAY="$DPY" xrdb -merge >/dev/null 2>&1
  home="$OUT/home-$dpi"; rm -rf "$home"; mkdir -p "$home"
  log
  log "== dpi $dpi  (xrdb Xft.dpi=$(DISPLAY="$DPY" xrdb -query 2>/dev/null | awk "/Xft.dpi/{print \$2}")) =="
  # shellcheck disable=SC2086
  DISPLAY="$DPY" HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_CACHE_HOME="$home/.cache" \
    setsid "${CMD[@]}" $EXTRA >"$OUT/app-$dpi.log" 2>&1 &
  app_pid=$!
  found=""
  for _ in $(seq 1 $((WAIT * 10))); do
    found="$(main_window)"
    [ -n "$found" ] && break
    kill -0 "$app_pid" 2>/dev/null || break
    sleep 0.1
  done
  if [ -z "$found" ]; then
    log "   no window for class '$CLASS' (app exited? see $OUT/app-$dpi.log)"
    tail -3 "$OUT/app-$dpi.log" | sed 's/^/   | /'
    kill_group "$app_pid"
    continue
  fi
  read -r wid geom <<<"$found"
  WIDTH[$dpi]="${geom%x*}"; HEIGHT[$dpi]="${geom#*x}"
  log "   window  : $wid  ${WIDTH[$dpi]}x${HEIGHT[$dpi]}"
  DISPLAY="$DPY" import -window "$wid" "$OUT/$dpi.png" 2>/dev/null \
    && log "   shot    : $OUT/$dpi.png"
  # kill the whole process group: Electron/Qt spawn children.  `setsid` made
  # the app its own session leader, so -PGID is exactly that app.
  kill_group "$app_pid"
done

log
log "--------------------------------------------------------------------"
if [ "${#WIDTH[@]}" -lt 2 ]; then
  log "INCONCLUSIVE — did not observe a window at every tier"
  exit 1
fi
first="${DPIS%% *}"; last="${DPIS##* }"
wr=$(awk -v a="${WIDTH[$first]}" -v b="${WIDTH[$last]}" 'BEGIN{printf "%.2f", b/a}')
hr=$(awk -v a="${HEIGHT[$first]}" -v b="${HEIGHT[$last]}" 'BEGIN{printf "%.2f", b/a}')
dr=$(awk -v a="$first" -v b="$last" 'BEGIN{printf "%.2f", b/a}')
log "dpi ratio      : $last/$first = $dr"
log "window W ratio : $wr"
log "window H ratio : $hr"
# A follower's geometry tracks the DPI ratio; a 1x painter stays at ~1.00.
verdict=$(awk -v wr="$wr" -v hr="$hr" -v dr="$dr" 'BEGIN{
  m = (wr + hr) / 2
  if (m >= dr * 0.75) print "FOLLOWS";
  else if (m <= 1.10)  print "IGNORES";
  else                 print "PARTIAL";
}')
log "verdict        : $verdict"
log
case "$verdict" in
  FOLLOWS) log "→ already scales itself: do NOT add a lever (that would double-scale)." ;;
  IGNORES) log "→ paints 1 device px per CSS px: add a lever (flags file / wrapper)." ;;
  PARTIAL) log "→ scales some chrome only: inspect $OUT/*.png before deciding." ;;
esac
exit 0
