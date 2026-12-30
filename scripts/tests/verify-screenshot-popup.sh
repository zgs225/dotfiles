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
#   - screenshot.sh _shot_* screen helpers with a stub PATH
#     (i3-msg/xrandr/xdotool/eww): selection-centre screen pick, cross-
#     screen centre rule, negative offsets, xrandr fallback, full-path
#     focused->cursor->primary chain, and no-signal plain-open fallback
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
SHOT_SH="$REPO_ROOT/dot_config/i3/scripts/executable_screenshot.sh"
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

for f in "$ACTION_SH" "$TIMER_SH" "$SHOT_SH" "$YUCK_TMPL" "$POPUP_SCSS_TMPL" "$REC_SCSS_TMPL"; do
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
check 'bash -n screenshot.sh' "bash -n '$SHOT_SH'"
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

echo "== screenshot.sh popup screen selection (stubbed i3-msg/xrandr/xdotool) =="
# Extract only the _shot_* helpers (through _shot_open_popup) from
# screenshot.sh and drive them with a fake display layout. Both real
# open sites (non-OCR and OCR-success) call _shot_open_popup with the
# shot_region_geo persisted by freeze_select(), so exercising the helper
# with that state covers both paths; wiring is asserted statically below.
SHOT_STUB="$WORK/stubbin2"; mkdir -p "$SHOT_STUB" "$WORK/fakes"
FAKE_OUTPUTS_FILE="$WORK/fakes/outputs.json"
FAKE_WORKSPACES_FILE="$WORK/fakes/workspaces.json"
FAKE_XRANDR_FILE="$WORK/fakes/xrandr.txt"
export FAKE_OUTPUTS_FILE FAKE_WORKSPACES_FILE FAKE_XRANDR_FILE
export FAKE_I3_MODE=ok FAKE_XRANDR_FAIL=0 FAKE_MOUSE_FAIL=0 FAKE_EWW_SCREEN_FAIL=0 FAKE_MOUSE_X=100 FAKE_MOUSE_Y=100
awk '/^_shot_outputs_i3\(\) \{/{f=1} /^ensure_hud_bin\(\) \{/{f=0} f' "$SHOT_SH" > "$WORK/helpers.sh"
check 'helpers extracted from screenshot.sh' "grep -q '_shot_open_popup()' '$WORK/helpers.sh'"
cat > "$SHOT_STUB/eww" <<EOF2
#!/bin/bash
echo "eww \$*" >> "$WORK/eww2.log"
if [[ "\$*" == *"--screen"* && "\${FAKE_EWW_SCREEN_FAIL:-0}" == "1" ]]; then exit 1; fi
exit 0
EOF2
cat > "$SHOT_STUB/i3-msg" <<EOF2
#!/bin/bash
echo "i3-msg \$*" >> "$WORK/tool2.log"
f=""
case " \$* " in
  *"get_outputs"*) f="\${FAKE_OUTPUTS_FILE:-}" ;;
  *"get_workspaces"*) f="\${FAKE_WORKSPACES_FILE:-}" ;;
  *) exit 1 ;;
esac
if [[ "\${FAKE_I3_MODE:-ok}" == "fail" ]]; then exit 1; fi
if [[ "\${FAKE_I3_MODE:-ok}" == "retry" && -n "\${I3SOCK:-}" ]]; then exit 1; fi
[[ -n "\$f" && -f "\$f" ]] || exit 1
cat "\$f"
EOF2
cat > "$SHOT_STUB/xrandr" <<EOF2
#!/bin/bash
echo "xrandr \$*" >> "$WORK/tool2.log"
if [[ "\${FAKE_XRANDR_FAIL:-0}" == "1" ]]; then exit 1; fi
cat "\${FAKE_XRANDR_FILE:-}"
EOF2
cat > "$SHOT_STUB/xdotool" <<EOF2
#!/bin/bash
echo "xdotool \$*" >> "$WORK/tool2.log"
if [[ "\${1:-}" == "getmouselocation" ]]; then
  if [[ "\${FAKE_MOUSE_FAIL:-0}" == "1" ]]; then exit 1; fi
  printf 'X=%s\nY=%s\n' "\${FAKE_MOUSE_X:-0}" "\${FAKE_MOUSE_Y:-0}"
  exit 0
fi
exit 0
EOF2
chmod +x "$SHOT_STUB/eww" "$SHOT_STUB/i3-msg" "$SHOT_STUB/xrandr" "$SHOT_STUB/xdotool"
write_outputs_ab() {
cat > "$FAKE_OUTPUTS_FILE" <<'JSON'
[{"name":"OUT-A","active":true,"primary":true,"rect":{"x":0,"y":0,"width":2560,"height":1600},"current_workspace":"1"},{"name":"xroot-0","active":false,"primary":false,"rect":{"x":0,"y":0,"width":6400,"height":2160},"current_workspace":null},{"name":"OUT-B","active":true,"primary":false,"rect":{"x":2560,"y":0,"width":3840,"height":2160},"current_workspace":"2"}]
JSON
}
write_outputs_neg() {
cat > "$FAKE_OUTPUTS_FILE" <<'JSON'
[{"name":"OUT-L","active":true,"primary":false,"rect":{"x":-1920,"y":0,"width":1920,"height":1080},"current_workspace":"1"},{"name":"OUT-A","active":true,"primary":true,"rect":{"x":0,"y":0,"width":2560,"height":1600},"current_workspace":"2"}]
JSON
}
write_ws_focused_b() {
cat > "$FAKE_WORKSPACES_FILE" <<'JSON'
[{"name":"1","output":"OUT-A","focused":false},{"name":"2","output":"OUT-B","focused":true}]
JSON
}
write_ws_none() {
cat > "$FAKE_WORKSPACES_FILE" <<'JSON'
[{"name":"1","output":"OUT-A","focused":false},{"name":"2","output":"OUT-B","focused":false}]
JSON
}
write_ws_unknown_focused() {
cat > "$FAKE_WORKSPACES_FILE" <<'JSON'
[{"name":"1","output":"OUT-A","focused":false},{"name":"9","output":"OUT-Z","focused":true}]
JSON
}
write_xrandr_ab() {
cat > "$FAKE_XRANDR_FILE" <<'TXT'
Screen 0: minimum 320 x 200, current 6400 x 2160, maximum 16384 x 16384
OUT-A connected primary 2560x1600+0+0 (normal left inverted right x axis y axis) 344mm x 215mm
OUT-B connected 3840x2160+2560+0 (normal left inverted right x axis y axis) 619mm x 348mm
OUT-C disconnected (normal left inverted right x axis y axis)
TXT
}
write_xrandr_neg() {
cat > "$FAKE_XRANDR_FILE" <<'TXT'
Screen 0: minimum 320 x 200, current 3840 x 1080, maximum 16384 x 16384
OUT-L connected 1920x1080+-1920+0 (normal left inverted right x axis y axis) 510mm x 287mm
OUT-A connected primary 1920x1080+0+0 (normal left inverted right x axis y axis) 344mm x 215mm
TXT
}
reset_fake_flags() {
    FAKE_I3_MODE=ok; FAKE_XRANDR_FAIL=0; FAKE_MOUSE_FAIL=0; FAKE_EWW_SCREEN_FAIL=0
    FAKE_MOUSE_X=100; FAKE_MOUSE_Y=100
}
run_shot_open() { # $1 = shot_region_geo ("" = full path, no selection)
    : > "$WORK/eww2.log"; : > "$WORK/tool2.log"; rm -f "$WORK/open.rc"
    (
        export I3SOCK="${I3SOCK:-/tmp/fake-i3.sock}"
        PATH="$SHOT_STUB:$PATH"
        # shellcheck disable=SC1090
        source "$WORK/helpers.sh"
        ewwc() { eww "$@"; }
        shot_region_geo="${1:-}"
        _shot_open_popup
        printf '%s\n' "$?" > "$WORK/open.rc"
    ) >"$WORK/open.out" 2>"$WORK/open.err"
}
expect_screen() { # $1 = label, $2 = expected screen ("" = plain open)
    local logtxt="$(tr '\n' ';' < "$WORK/eww2.log" 2>/dev/null)"
    if [[ -n "$2" ]]; then
        if grep -q -- "--screen $2 screenshot-popup" "$WORK/eww2.log" && [[ "$(cat "$WORK/open.rc" 2>/dev/null)" == "0" ]]; then
            note "ok   $1"
        else
            note "FAIL $1 (eww log: $logtxt)"; fail=1
        fi
    else
        if grep -q 'eww open screenshot-popup' "$WORK/eww2.log" && ! grep -q -- '--screen' "$WORK/eww2.log" && [[ "$(cat "$WORK/open.rc" 2>/dev/null)" == "0" ]]; then
            note "ok   $1"
        else
            note "FAIL $1 (eww log: $logtxt)"; fail=1
        fi
    fi
}
reset_fake_flags; write_outputs_ab; write_ws_none; write_xrandr_ab
# selection centre on secondary (same shot_region_geo state both the
# select/full and OCR-success paths hand to _shot_open_popup)
run_shot_open "600 400 3200 400"; expect_screen "selection centre on secondary -> --screen OUT-B" "OUT-B"
run_shot_open "600 400 200 200"; expect_screen "selection centre on primary -> --screen OUT-A" "OUT-A"
# cross-screen selections: centre decides, not the origin corner
run_shot_open "1600 600 1800 0"; expect_screen "cross-screen origin A centre B -> OUT-B" "OUT-B"
run_shot_open "1000 600 2000 0"; expect_screen "cross-screen origin A centre A -> OUT-A" "OUT-A"
# stale I3SOCK: first i3-msg fails, env -u I3SOCK retry succeeds
reset_fake_flags; FAKE_I3_MODE=retry
run_shot_open "600 400 3200 400"; expect_screen "stale I3SOCK retry -> OUT-B" "OUT-B"
check "retry issued >=2 get_outputs calls" "[[ \$(grep -c 'get_outputs' '$WORK/tool2.log') -ge 2 ]]"
# i3 fully down: xrandr fallback, negative offset (+-1920) parsing
reset_fake_flags; FAKE_I3_MODE=fail; write_xrandr_neg
run_shot_open "400 400 -1200 100"; expect_screen "i3 down, xrandr negative offset -> OUT-L" "OUT-L"
check "xrandr fallback was used" "grep -q 'xrandr --query' '$WORK/tool2.log'"
# negative offsets straight from i3 rects
reset_fake_flags; write_outputs_neg
run_shot_open "400 400 -1200 100"; expect_screen "i3 negative-offset rect -> OUT-L" "OUT-L"
# full path (no selection): focused output wins over cursor
reset_fake_flags; write_outputs_ab; write_ws_focused_b; FAKE_MOUSE_X=100; FAKE_MOUSE_Y=100
run_shot_open ""; expect_screen "full: focused OUT-B beats cursor on OUT-A" "OUT-B"
# full: no focused workspace -> cursor monitor
reset_fake_flags; write_ws_none; FAKE_MOUSE_X=3000; FAKE_MOUSE_Y=500
run_shot_open ""; expect_screen "full: cursor on OUT-B -> OUT-B" "OUT-B"
# full: focused output unknown -> falls through to cursor
reset_fake_flags; write_ws_unknown_focused; FAKE_MOUSE_X=100; FAKE_MOUSE_Y=100
run_shot_open ""; expect_screen "full: unknown focused falls through to cursor OUT-A" "OUT-A"
# full: cursor probe fails -> primary
reset_fake_flags; write_ws_none; FAKE_MOUSE_FAIL=1
run_shot_open ""; expect_screen "full: cursor probe fails -> primary OUT-A" "OUT-A"
# no signal at all: plain open, still rc=0 (legacy behaviour)
reset_fake_flags; FAKE_I3_MODE=fail; FAKE_XRANDR_FAIL=1
run_shot_open "600 400 3200 400"; expect_screen "no signals -> plain open without --screen, rc=0" ""
# --screen open rejected by eww: plain-open fallback, rc=0
reset_fake_flags; write_outputs_ab; FAKE_EWW_SCREEN_FAIL=1
run_shot_open "600 400 3200 400"
if grep -q -- '--screen OUT-B screenshot-popup' "$WORK/eww2.log" && grep -q 'eww open screenshot-popup' "$WORK/eww2.log" && [[ "$(cat "$WORK/open.rc" 2>/dev/null)" == "0" ]]; then
    note "ok   --screen open failure falls back to plain open, rc=0"
else
    note "FAIL --screen open failure fallback (eww log: $(tr '\n' ';' < "$WORK/eww2.log"))"; fail=1
fi
check 'both popup open sites use _shot_open_popup' "[[ \$(grep -c '_shot_open_popup || true' '$SHOT_SH') -eq 2 ]]"
check 'ewwc open screenshot-popup only inside _shot_open_popup fallback lines' "[[ \$(grep -c 'ewwc open.*screenshot-popup' '$SHOT_SH') -eq 2 ]]"
check 'screen helpers carry no hardcoded connector/coords' "! grep -qE 'eDP-1|DP-1-1|2560|3840|2160|1600' '$WORK/helpers.sh'"
check 'freeze_select persists shot_region_geo' "grep -q 'shot_region_geo=' '$SHOT_SH'"
_ex_line="$(grep -n 'screenshot_text="$_excerpt"' "$SHOT_SH" | head -n 1 | cut -d: -f1)"
_open_last="$(grep -n '_shot_open_popup || true' "$SHOT_SH" | tail -n 1 | cut -d: -f1)"
if [[ -n "$_ex_line" && -n "$_open_last" && $_ex_line -lt $_open_last ]]; then
    note "ok   OCR-success branch opens via _shot_open_popup after the excerpt update"
else
    note "FAIL OCR-success branch open wiring (excerpt line $_ex_line, open line $_open_last)"; fail=1
fi

echo
if (( fail )); then echo "FAILED"; exit 1; fi
echo "OK: all screenshot-popup checks passed"
exit 0
