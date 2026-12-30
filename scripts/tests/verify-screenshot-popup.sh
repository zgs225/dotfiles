#!/bin/bash
# verify-screenshot-popup.sh — rendered-template + stubbed-action tests for
# the screenshot preview card. No real eww daemon, no real :0 desktop:
#   - chezmoi execute-template renders screenshot-popup.yuck/.scss and
#     rec-controls.scss; assert no meta line, icon+text buttons,
#     screenshot_text block, arm-delete branch, new stroke tokens
#   - bash -n (+ shellcheck when available) on screenshot-action.sh and
#     screenshot-popup-timer.sh
#   - stub PATH (eww/xdotool/satty/xclip/notify-send/xdg-open) exercises
#     screenshot-action.sh: annotate/copy/open/arm-delete/armed-delete and
#     the unarmed-delete guard (must NOT remove the file)
#   - screenshot-popup-timer.sh with a 1s budget and stub eww/xdotool:
#     closes the popup and removes its pid file
#
# The action script's detach guard (EWW_SCREENSHOT_ACTION_DETACHED) respawns
# via setsid+nohup when unset; the test exports it so the stub run is direct
# and synchronous. The timer/action pid files live at fixed /tmp paths —
# they are backed up before the test and restored afterwards.
# Exit 0 = all executed checks passed.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ACTION_SH="$REPO_ROOT/dot_config/eww/scripts/executable_screenshot-action.sh"
TIMER_SH="$REPO_ROOT/dot_config/eww/scripts/executable_screenshot-popup-timer.sh"
YUCK_TMPL="$REPO_ROOT/dot_config/eww/components/screenshot-popup.yuck.tmpl"
POPUP_SCSS_TMPL="$REPO_ROOT/dot_config/eww/styles/screenshot-popup.scss.tmpl"
REC_SCSS_TMPL="$REPO_ROOT/dot_config/eww/styles/rec-controls.scss.tmpl"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/screenshot-popup-test.XXXXXX")"
fail=0
note() { echo "  $*"; }
check() { if eval "$2"; then note "ok   $1"; else note "FAIL $1"; fail=1; fi; }

TIMER_PID_FILE="/tmp/eww-screenshot-timer.pid"
DELETE_PID_FILE="/tmp/eww-screenshot-delete-timer.pid"
restore_pidfiles() {
    rm -f "$TIMER_PID_FILE" "$DELETE_PID_FILE" 2>/dev/null || true
    [[ -f "$WORK/backup-timer.pid" ]] && cp "$WORK/backup-timer.pid" "$TIMER_PID_FILE" 2>/dev/null || true
    [[ -f "$WORK/backup-delete.pid" ]] && cp "$WORK/backup-delete.pid" "$DELETE_PID_FILE" 2>/dev/null || true
}
cleanup_all() {
    # Kill any delete-arm background sleeper the action script spawned.
    if [[ -f "$DELETE_PID_FILE" ]]; then
        local p; p="$(cat "$DELETE_PID_FILE" 2>/dev/null || true)"
        [[ "$p" =~ ^[0-9]+$ ]] && kill "$p" 2>/dev/null || true
    fi
    restore_pidfiles
    rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup_all EXIT INT TERM

for f in "$ACTION_SH" "$TIMER_SH" "$YUCK_TMPL" "$POPUP_SCSS_TMPL" "$REC_SCSS_TMPL"; do
    [[ -f "$f" ]] || { echo "FAIL missing: $f" >&2; exit 1; }
done
# Back up any live pid files (never clobber a real popup timer).
[[ -f "$TIMER_PID_FILE" ]] && cp "$TIMER_PID_FILE" "$WORK/backup-timer.pid" 2>/dev/null || true
[[ -f "$DELETE_PID_FILE" ]] && cp "$DELETE_PID_FILE" "$WORK/backup-delete.pid" 2>/dev/null || true
rm -f "$TIMER_PID_FILE" "$DELETE_PID_FILE"

render() { # $1=tmpl $2=out
    chezmoi --source "$REPO_ROOT" execute-template < "$1" > "$2" 2>"$WORK/render.err"
}

echo "== template renders =="
render_ok=1
for pair in "$YUCK_TMPL:yuck" "$POPUP_SCSS_TMPL:popup.scss" "$REC_SCSS_TMPL:rec.scss"; do
    tmpl="${pair%%:*}"; name="${pair##*:}"
    if render "$tmpl" "$WORK/$name"; then
        note "ok   renders: $name ($(wc -c < "$WORK/$name") bytes)"
    else
        note "FAIL render $name:"; sed 's/^/  /' "$WORK/render.err" | head -5; render_ok=0
    fi
done
ROG="$WORK/yuck"; RSCSS="$WORK/popup.scss"; REC="$WORK/rec.scss"
check "all three templates render" "[[ $render_ok -eq 1 ]]"

echo "== rendered yuck: no meta, text block, icon buttons, arm-delete =="
check 'no meta line (no screenshot_meta / filename / dims label)' \
    "! grep -qiE 'screenshot-meta|screenshot_meta' '$ROG' && ! grep -qE ':text \"[^\"]*\\.(png|jpg|gif|mp4)\"' '$ROG' && ! grep -qE 'screenshot-(filename|dims|meta)' '$ROG'"
check 'thumb uses screenshot_thumb_w/h vars (natural ratio widget)' \
    "grep -q ':image-width {screenshot_thumb_w}' '$ROG' && grep -q ':image-height {screenshot_thumb_h}' '$ROG'"
check 'screenshot_text block present + visible-gated' \
    "grep -q 'screenshot-text-block' '$ROG' && grep -q \"screenshot_text != ''\" '$ROG' && grep -q ':text \"\${screenshot_text}\"' '$ROG'"
check 'annotate/copy/open/delete buttons each icon+text' \
    "[[ \$(grep -c 'screenshot-btn-icon' '$ROG') -ge 4 && \$(grep -c 'screenshot-btn-label' '$ROG') -ge 4 ]]"
for act in annotate copy open arm-delete; do
    check "button wires screenshot-action.sh $act" "grep -q \"screenshot-action.sh $act\" '$ROG'"
done
check 'delete button switches onclick on armed state' \
    "grep -q \"screenshot_delete_armed == 'true' ? '~/.config/eww/scripts/screenshot-action.sh delete'\" '$ROG'"
check 'delete button shows 确认删除 when armed, 删除 otherwise' \
    "grep -q '确认删除' '$ROG' && grep -q \"? '确认删除' : '删除'\" '$ROG'"
check 'no leftover {{ }} template markers in rendered yuck' \
    "! grep -q '{{' '$ROG'"

echo "== rendered scss: tokens =="
check 'popup scss: \$stroke-rim button border + \$stroke-bold armed + \$stroke-hairline text block' \
    "grep -q 'border: \\\$stroke-rim solid' '$RSCSS' && grep -q 'border-width: \\\$stroke-bold' '$RSCSS' && grep -q 'border: \\\$stroke-hairline solid' '$RSCSS'"
check 'popup scss: .screenshot-delete.armed rule exists' "grep -q '.screenshot-delete.armed' '$RSCSS'"
check 'rec-controls scss renders with \$stroke-rim/-\$stroke-hairline tokens' \
    "grep -q 'border: \\\$stroke-rim solid' '$REC' && grep -q 'border: \\\$stroke-hairline solid' '$REC' && grep -q 'glass-shell' '$REC'"
check 'no leftover {{ }} markers in rendered scss' "! grep -q '{{' '$RSCSS' && ! grep -q '{{' '$REC'"

echo "== shell syntax / shellcheck =="
check 'bash -n screenshot-action.sh' "bash -n '$ACTION_SH'"
check 'bash -n screenshot-popup-timer.sh' "bash -n '$TIMER_SH'"
if command -v shellcheck >/dev/null 2>&1; then
    # shellcheck the *deployed* filenames via copies (SC2086 etc. are not
    # expected; keep this strict but only report — see below).
    if shellcheck "$ACTION_SH" "$TIMER_SH" >"$WORK/shellcheck.log" 2>&1; then
        note "ok   shellcheck clean"
    else
        note "FAIL shellcheck findings:"; sed 's/^/  /' "$WORK/shellcheck.log" | head -30; fail=1
    fi
else
    note "skip shellcheck (not installed) — bash -n already passed"
fi

echo "== stubbed screenshot-action.sh =="
STUB="$WORK/stubbin"; mkdir -p "$STUB"
TARGET_FILE="$WORK/target.png"
printf 'PNGDATA' > "$TARGET_FILE"
# Stub eww: `get screenshot_path` → $TARGET_FILE, `get screenshot_kind` → png,
# `get screenshot_delete_armed` → $ARMED_STATE, update/close logged.
cat > "$STUB/eww" <<EOF2
#!/bin/bash
echo "eww \$*" >> "$WORK/eww.log"
case "\${1:-}" in
  get)
    case "\${2:-}" in
      screenshot_path) printf '%s\n' "$TARGET_FILE" ;;
      screenshot_kind) printf 'png\n' ;;
      screenshot_delete_armed) printf '%s\n' "\${ARMED_STATE:-false}" ;;
      *) printf '\n' ;;
    esac ;;
  *) : ;;
esac
exit 0
EOF2
for tool in satty xclip notify-send xdg-open; do
    case "$tool" in
        xclip)    printf '#!/bin/bash\necho "xclip $*" >> "%s/tool.log"\ncat >/dev/null 2>&1 || true\nexit 0\n' "$WORK" > "$STUB/$tool" ;;
        satty)    printf '#!/bin/bash\necho "satty $*" >> "%s/tool.log"\nexit 0\n' "$WORK" > "$STUB/$tool" ;;
        notify-send) printf '#!/bin/bash\necho "notify-send $*" >> "%s/tool.log"\nexit 0\n' "$WORK" > "$STUB/$tool" ;;
        xdg-open) printf '#!/bin/bash\necho "xdg-open $*" >> "%s/tool.log"\nexit 0\n' "$WORK" > "$STUB/$tool" ;;
    esac
    chmod +x "$STUB/$tool"
done
chmod +x "$STUB/eww"
# xdotool stub for the timer test (not hovering: search finds nothing).
cat > "$STUB/xdotool" <<'EOF2'
#!/bin/bash
echo "xdotool $*" >> "__WORK__/tool.log"
case "${1:-}" in
  search) exit 1 ;;
  getmouselocation) printf 'X=1\nY=1\n'; exit 0 ;;
  getwindowgeometry) printf 'X=0\nY=0\nWIDTH=10\nHEIGHT=10\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF2
sed -i "s|__WORK__|$WORK|g" "$STUB/xdotool"; chmod +x "$STUB/xdotool"

run_action() { # $1=action $2=armed-state
    : > "$WORK/eww.log"; : > "$WORK/tool.log"
    rm -f "$TIMER_PID_FILE" "$DELETE_PID_FILE"
    printf '999999\n' > "$TIMER_PID_FILE"   # dead pid: kill_timer must tolerate
    ARMED_STATE="$2" EWW_SCREENSHOT_ACTION_DETACHED=1 PATH="$STUB:$PATH" \
        bash "$ACTION_SH" "$1" >"$WORK/action.out" 2>"$WORK/action.err"
}

# copy
run_action copy false; rc=$?
check "copy rc=0 (got $rc)" "[[ $rc -eq 0 ]]"
check "copy closes popup + clears armed" \
    "grep -q 'eww close screenshot-popup' '$WORK/eww.log' && grep -q 'screenshot_delete_armed=false' '$WORK/eww.log'"
check "copy writes image/png clipboard + notify" \
    "grep -q 'xclip -selection clipboard -t image/png' '$WORK/tool.log' && grep -q 'notify-send' '$WORK/tool.log'"
check "copy keeps target file" "[[ -f '$TARGET_FILE' ]]"

# annotate
run_action annotate false; rc=$?
check "annotate rc=0 (got $rc)" "[[ $rc -eq 0 ]]"
check "annotate launches satty with --filename target" \
    "grep -q 'satty --filename $TARGET_FILE' '$WORK/tool.log'"

# open
run_action open false; rc=$?
check "open rc=0 (got $rc)" "[[ $rc -eq 0 ]]"
# xdg-open is launched backgrounded by the action script; give the stub a moment.
for _i in 1 2 3 4 5 6 7 8 9 10; do grep -q 'xdg-open' "$WORK/tool.log" 2>/dev/null && break; sleep 0.1; done
check "open calls xdg-open target" "grep -q 'xdg-open $TARGET_FILE' '$WORK/tool.log'"

# arm-delete (unarmed entry point)
run_action arm-delete false; rc=$?
check "arm-delete rc=0 (got $rc)" "[[ $rc -eq 0 ]]"
check "arm-delete sets screenshot_delete_armed=true" \
    "grep -q 'eww update screenshot_delete_armed=true' '$WORK/eww.log'"
check "arm-delete does NOT close popup and keeps file" \
    "! grep -q 'eww close screenshot-popup' '$WORK/eww.log' && [[ -f '$TARGET_FILE' ]]"
check "arm-delete writes delete-timer pid file" "[[ -s '$DELETE_PID_FILE' ]]"
# stop the 3s reset sleeper so it cannot fire during later checks
if [[ -f "$DELETE_PID_FILE" ]]; then
    _dp="$(cat "$DELETE_PID_FILE" 2>/dev/null || true)"
    [[ "$_dp" =~ ^[0-9]+$ ]] && kill "$_dp" 2>/dev/null || true
    rm -f "$DELETE_PID_FILE"
fi

# unarmed delete → treated as arm (file survives)
run_action delete false; rc=$?
check "unarmed delete rc=0 + arms instead (got $rc)" \
    "[[ $rc -eq 0 ]] && grep -q 'screenshot_delete_armed=true' '$WORK/eww.log'"
check "unarmed delete does NOT remove file" "[[ -f '$TARGET_FILE' ]]"
if [[ -f "$DELETE_PID_FILE" ]]; then
    _dp="$(cat "$DELETE_PID_FILE" 2>/dev/null || true)"
    [[ "$_dp" =~ ^[0-9]+$ ]] && kill "$_dp" 2>/dev/null || true
    rm -f "$DELETE_PID_FILE"
fi

# armed delete → file removed, popup closed
run_action delete true; rc=$?
check "armed delete rc=0 (got $rc)" "[[ $rc -eq 0 ]]"
check "armed delete removes target file" "[[ ! -e '$TARGET_FILE' ]]"
check "armed delete closes popup" "grep -q 'eww close screenshot-popup' '$WORK/eww.log'"
printf 'PNGDATA' > "$TARGET_FILE"

# unknown action → rc1 + usage
ARMED_STATE=false EWW_SCREENSHOT_ACTION_DETACHED=1 PATH="$STUB:$PATH" \
    bash "$ACTION_SH" bogus-action >"$WORK/action.out" 2>"$WORK/action.err"; rc=$?
check "unknown action rc=1 with usage (got $rc)" \
    "[[ $rc -eq 1 ]] && grep -qi 'usage' '$WORK/action.err'"

echo "== screenshot-popup-timer.sh (1s, no DISPLAY, stubbed) =="
: > "$WORK/eww.log"; : > "$WORK/tool.log"
rm -f "$TIMER_PID_FILE"
# PATH stub first so `eww`/`xdotool` resolve to stubs; DISPLAY unset proves
# the no-X fallback path (hover check fails → countdown proceeds).
env -u DISPLAY PATH="$STUB:$PATH" bash "$TIMER_SH" 1 >"$WORK/timer.out" 2>"$WORK/timer.err" &
timer_pid=$!
# The script claims the pid file itself; wait boundedly for it to finish.
timer_done=0
for _i in $(seq 1 80); do
    kill -0 "$timer_pid" 2>/dev/null || { timer_done=1; break; }
    sleep 0.1
done
if (( timer_done )); then wait "$timer_pid" 2>/dev/null; timer_rc=$?; else timer_rc=124; kill "$timer_pid" 2>/dev/null || true; fi
check "timer(1s) exits 0 promptly (rc=$timer_rc)" "[[ '$timer_rc' == '0' ]]"
check "timer called stub eww close screenshot-popup" "grep -q 'eww close screenshot-popup' '$WORK/eww.log'"
check "timer removed its pid file" "[[ ! -e '$TIMER_PID_FILE' ]]"

echo
if (( fail )); then echo "FAILED"; exit 1; fi
echo "OK: all screenshot-popup checks passed"
exit 0
