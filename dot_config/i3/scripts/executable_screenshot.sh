#!/bin/bash
# screenshot.sh — region screenshots with a FROZEN screen.
#
# select/ocr modes: capture the full virtual desktop the instant the hotkey
# fires, overlay every monitor with its frozen image (freeze-overlay:
# override-redirect + MIT-SHM, maps all screens in one XSync), let the user
# drag a region over the frozen picture (slop), then crop the region from
# the frozen frame — never from a second live capture. Handles any number
# of monitors (parsed from xrandr at runtime).

set -euo pipefail

dir="${SCREENSHOT_DIR:-$HOME/Pictures/screenshots}"
mkdir -p "$dir"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HOME/.config/eww/scripts/eww-guard.sh"

timestamp=$(date +%Y%m%d-%H%M%S)

tmp=$(mktemp -t screenshot.XXXXXX.png)
work=""                 # freeze-overlay workspace (select/ocr only)
pre=""                  # OCR preprocessing image
clip_tmp=""            # compressed clipboard copy (large images only)
overlay_pids=()
shot_region_geo=""              # "rw rh rx ry" of the last freeze_select() selection

# --- RapidOCR non-resident preload (ocr mode only) ---------------------------
# One short-lived ocr-preload.py per hotkey: started after the overlay is
# ready (before slop), fed the crop path via $work/ocr.request, exits after
# writing $work/ocr.out. No daemon is ever left behind.
#   OCR_GPU=auto|on|off   GPU preference (default auto; needs a GPU venv)
#   OCR_CPU_PYTHON / OCR_GPU_PYTHON / OCR_CACHE_DIR / OCR_STATE_DIR
#   OCR_TIMEOUT           total wait budget after the request is written (default 15, 1-120)
#   OCR_GPU_TIMEOUT       single GPU attempt cap inside that budget (default 8, 1-60)
#   OCR_TESSERACT_TIMEOUT tesseract fallback cap (default 8, 1-60; total OCR wait ≈ OCR_TIMEOUT + this + magick)
#   OCR_GPU_FAIL_TTL      GPU failure marker TTL seconds (default 86400, 0-604800; 0 = always retry)
#   OCR_NO_VENV_WARN_TTL  RapidOCR-not-installed tail-line throttle seconds (default 604800 = 7 days, 0-604800; 0 = always warn)
#   OCR_FALLBACK_TESSERACT 1 (default) = tesseract fallback when RapidOCR fails
#   OCR_NO_COLUMN_SORT=1  passed through to ocr-preload.py
# Numeric vars are validated with a strict regex before any arithmetic use:
# invalid values fall back to defaults (never evaluated as expressions).
_ocr_validate_int() {  # $1=value $2=default $3=min $4=max $5=name
    local v="$1" def="$2" lo="$3" hi="$4" name="$5"
    if [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v >= lo && 10#$v <= hi )); then
        printf '%s\n' "$((10#$v))"
    else
        echo "screenshot.sh: invalid $name='$v' (want ${lo}-${hi}), using $def" >&2
        printf '%s\n' "$def"
    fi
}
OCR_TIMEOUT="$(_ocr_validate_int "${OCR_TIMEOUT:-15}" 15 1 120 OCR_TIMEOUT)"
OCR_GPU_TIMEOUT="$(_ocr_validate_int "${OCR_GPU_TIMEOUT:-8}" 8 1 60 OCR_GPU_TIMEOUT)"
OCR_TESSERACT_TIMEOUT="$(_ocr_validate_int "${OCR_TESSERACT_TIMEOUT:-8}" 8 1 60 OCR_TESSERACT_TIMEOUT)"
OCR_FALLBACK_TESSERACT="${OCR_FALLBACK_TESSERACT:-1}"
OCR_GPU="${OCR_GPU:-auto}"
OCR_CACHE_DIR="${OCR_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ocr}"
OCR_STATE_DIR="${OCR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ocr}"
OCR_CPU_PYTHON="${OCR_CPU_PYTHON:-$HOME/.local/share/ocr/venv-cpu/bin/python}"
OCR_GPU_PYTHON="${OCR_GPU_PYTHON:-$HOME/.local/share/ocr/venv-gpu/bin/python}"
OCR_GPU_FAIL_TTL="$(_ocr_validate_int "${OCR_GPU_FAIL_TTL:-86400}" 86400 0 604800 OCR_GPU_FAIL_TTL)"
OCR_NO_VENV_WARN_TTL="$(_ocr_validate_int "${OCR_NO_VENV_WARN_TTL:-604800}" 604800 0 604800 OCR_NO_VENV_WARN_TTL)"
ocr_pid=""            # preload leader pid (also process-group leader via setsid)
ocr_mode=""           # cpu|gpu actually attempted
ocr_deadline=0        # epoch seconds: total budget end (0 = not yet set; set ONCE on first request)
# --- UX: progress toast / terminal notifications / delayed clipboard ---------
# dunst has markup=yes: every dynamic OCR string MUST be markup-escaped.
ocr_notify_id=""      # progress toast id (notify-send -p), replaced on terminal state
ocr_saved_img=""      # $dir/$timestamp.png set after cp (notification icon)
OCR_COLORS_SCSS="${OCR_COLORS_SCSS:-$HOME/.config/eww/styles/colors.scss}"
OCR_LOCK_DIR="${OCR_LOCK_DIR:-${XDG_RUNTIME_DIR:-$OCR_STATE_DIR}/ocr-screenshot-${UID:-$(id -u)}}"
ocr_lock_held=0       # 1 while fixed fd 9 holds the single-instance flock
ocr_lock_file=""      # $OCR_LOCK_DIR/instance.lock
ocr_phase=""          # select|wait (published in state file for the next hotkey)
ocr_cancel_seen=0     # 1 once $work/ocr.cancelled was observed by this instance
_OCR_NO_VENV=0        # 1 when BOTH venv interpreters are missing (set in ocr_run_rapid, main shell)

# --- OCR HUD (Viewfinder Lock) state (ocr mode only) -------------------------
hud_pid=""            # active/terminal ocr-hud pid (own session via setsid)
hud_started=0         # 1 once the HUD wrote its ready handshake
hud_terminal=0        # 1 once a terminal signal was sent (leave HUD to fade)
hud_ready_fifo=""     # $work/hud.ready

kill_ocr_group() {
    if [[ -n "${ocr_pid:-}" ]]; then
        kill -TERM -- "-$ocr_pid" 2>/dev/null || kill "$ocr_pid" 2>/dev/null || true
        local _i
        for _i in 1 2 3 4 5; do
            kill -0 "$ocr_pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL -- "-$ocr_pid" 2>/dev/null || true
        wait "$ocr_pid" 2>/dev/null || true
        ocr_pid=""
    fi
}

ocr_gpu_marker_fresh() {
    local marker="$OCR_STATE_DIR/gpu-failed.marker" now mt
    [[ -f "$marker" ]] || return 1
    (( OCR_GPU_FAIL_TTL > 0 )) || return 1
    now=$(date +%s); mt=$(stat -c %Y "$marker" 2>/dev/null || echo 0)
    (( now - mt < OCR_GPU_FAIL_TTL ))
}

_mark_gpu_failed() {
    mkdir -p "$OCR_STATE_DIR" 2>/dev/null || return 0
    local tmpm="$OCR_STATE_DIR/.gpu-failed.marker.tmp.$$"
    if printf '%s\n' "$(date +%s)" > "$tmpm" 2>/dev/null; then
        mv -f "$tmpm" "$OCR_STATE_DIR/gpu-failed.marker" 2>/dev/null || rm -f "$tmpm" 2>/dev/null || true
    fi
    return 0
}

# "RapidOCR not installed" throttle marker, mirroring the GPU-failure marker
# above. Fresh while mtime is within OCR_NO_VENV_WARN_TTL (TTL=0 => never
# fresh, warn every time). Written ONLY after a terminal notification
# actually carried the tail line. Once a venv is installed the dual -x check
# goes false and the warning disappears by itself — no cleanup needed.
_ocr_no_venv_marker_fresh() {
    local marker="$OCR_STATE_DIR/venv-missing.marker" now mt
    [[ -f "$marker" ]] || return 1
    (( OCR_NO_VENV_WARN_TTL > 0 )) || return 1
    now=$(date +%s); mt=$(stat -c %Y "$marker" 2>/dev/null || echo 0)
    (( now - mt < OCR_NO_VENV_WARN_TTL ))
}

_mark_no_venv_warned() {
    mkdir -p "$OCR_STATE_DIR" 2>/dev/null || return 0
    local tmpm="$OCR_STATE_DIR/.venv-missing.marker.tmp.$$"
    if printf '%s\n' "$(date +%s)" > "$tmpm" 2>/dev/null; then
        mv -f "$tmpm" "$OCR_STATE_DIR/venv-missing.marker" 2>/dev/null || rm -f "$tmpm" 2>/dev/null || true
    fi
    return 0
}

# Pick python+mode for one preload attempt. Echoes "<mode> <python>" or empty.
ocr_pick_attempt() {
    case "$OCR_GPU" in
        off) ;;
        on|auto)
            if [[ -x "$OCR_GPU_PYTHON" ]] && ! ocr_gpu_marker_fresh; then
                printf 'gpu %s\n' "$OCR_GPU_PYTHON"; return 0
            fi
            ;;
        *) echo "screenshot.sh: invalid OCR_GPU='$OCR_GPU' (want auto|on|off), using cpu" >&2 ;;
    esac
    if [[ -x "$OCR_CPU_PYTHON" ]]; then
        printf 'cpu %s\n' "$OCR_CPU_PYTHON"; return 0
    fi
    return 1
}

# Start (or restart) the preload worker in its own session. Sets ocr_pid/ocr_mode.
ocr_start() {
    local mode="$1" py="$2"
    local preload="$script_dir/ocr-preload.py"
    [[ -f "$preload" && -x "$py" ]] || return 1
    ocr_mode="$mode"
    setsid "$py" "$preload" --work-dir "$work" --mode "$mode" \
        --parent-pid "$$" >>"$work/ocr.log" 2>&1 < /dev/null 9>&- &
    ocr_pid=$!
    return 0
}

# Write the crop path for the worker. The total budget deadline is set ONLY
# on the first request of this hotkey; GPU->CPU retries reuse it so the
# whole post-request wait stays within OCR_TIMEOUT (never reset).
ocr_send_request() {
    printf '%s\n' "$tmp" > "$work/.ocr.request.tmp.$$"
    mv -f "$work/.ocr.request.tmp.$$" "$work/ocr.request"
    if (( ocr_deadline <= 0 )); then
        ocr_deadline=$(( $(date +%s) + OCR_TIMEOUT ))
    fi
}

# Effective deadline for the current attempt: min(total budget, now+attempt cap).
# $1 = attempt cap seconds (validated int). If the total deadline is unset
# (0) or already passed, returns now so the wait fails immediately.
ocr_attempt_deadline() {
    local cap="$1" now total
    now=$(date +%s)
    total="$ocr_deadline"
    if (( total <= now )); then
        printf '%s\n' "$now"
        return 0
    fi
    local d=$(( now + cap ))
    (( d < total )) && printf '%s\n' "$d" || printf '%s\n' "$total"
}

# Wait for the worker until $1 (epoch deadline). Returns 0 on success (ocr.out
# present), 42 when the worker reported GPU unavailable, 3 when cancelled via
# $work/ocr.cancelled, 1 on failure/timeout.
ocr_wait_until() {
    local deadline="$1" rc=0 now
    [[ -n "${ocr_pid:-}" ]] || return 1
    while kill -0 "$ocr_pid" 2>/dev/null; do
        if _ocr_cancel_requested; then
            ocr_cancel_seen=1
            kill_ocr_group
            return 3
        fi
        now=$(date +%s)
        if (( now >= deadline )); then
            kill_ocr_group
            [[ "$ocr_mode" == gpu ]] && _mark_gpu_failed
            return 1
        fi
        sleep 0.1
    done
    wait "$ocr_pid" 2>/dev/null; rc=$?
    ocr_pid=""
    if _ocr_cancel_requested; then ocr_cancel_seen=1; return 3; fi
    if (( rc == 0 )) && [[ -f "$work/ocr.out" ]]; then
        return 0
    fi
    [[ "$ocr_mode" == gpu ]] && _mark_gpu_failed
    if (( rc == 42 )); then return 42; fi
    return 1
}

_ocr_check_cancelled() {  # 0 = cancelled (caller must abort before any clipboard/tesseract)
    if _ocr_cancel_requested; then ocr_cancel_seen=1; return 0; fi
    return 1
}

# Full RapidOCR attempt for the current crop (starts worker if not already
# started in freeze_select). Total wait is bounded by OCR_TIMEOUT from the
# moment the request is written; a GPU attempt additionally caps at
# OCR_GPU_TIMEOUT, and the CPU retry only gets the remaining budget.
# Returns 0 on success; on GPU failure retries once with a fresh CPU process.
ocr_run_rapid() {
    local started="${1:-}"
    [[ -n "$work" && -f "$tmp" ]] || return 1
    if [[ "$started" != "already-started" ]]; then
        local pick mode py
        pick="$(ocr_pick_attempt)" || {
            # Back in the main shell (the pick ran in a subshell): flag ONLY
            # when both venv interpreters are missing. A present-but-
            # suppressed/failing GPU venv must not read as "not installed".
            if [[ ! -x "$OCR_GPU_PYTHON" && ! -x "$OCR_CPU_PYTHON" ]]; then
                _OCR_NO_VENV=1
            fi
            return 1
        }
        read -r mode py <<< "$pick"
        ocr_start "$mode" "$py" || return 1
    fi
    ocr_send_request
    local cap="$OCR_TIMEOUT"
    [[ "$ocr_mode" == gpu ]] && cap="$OCR_GPU_TIMEOUT"
    if ocr_wait_until "$(ocr_attempt_deadline "$cap")"; then
        return 0
    fi
    local _wrc=$?
    (( _wrc == 3 )) && return 3
    if [[ "$ocr_mode" == gpu ]]; then
        _ocr_check_cancelled && return 3
        _mark_gpu_failed
        kill_ocr_group
        rm -f "$work/ocr.out" "$work/ocr.ready"
        [[ -x "$OCR_CPU_PYTHON" ]] || return 1
        # CPU retry shares the original total deadline (no fresh 15s).
        _ocr_check_cancelled && return 3
        ocr_start cpu "$OCR_CPU_PYTHON" || return 1
        ocr_send_request
        ocr_wait_until "$(ocr_attempt_deadline "$OCR_TIMEOUT")" && return 0
        local _wrc2=$?
        (( _wrc2 == 3 )) && return 3
        return 1
    fi
    return 1
}

# Tesseract fallback. Echoes text on stdout; returns 0 if tesseract ran,
# 1 if it timed out/failed (caller distinguishes empty vs failed).
ocr_tesseract_fallback() {
    pre="$(mktemp -t screenshot.pre.XXXXXX.png)" || pre=""
    if [[ -n "$pre" ]]; then
        timeout --kill-after=2 10 magick "$tmp" -colorspace Gray -resize 200% "$pre" 2>/dev/null || pre="$tmp"
    else
        pre="$tmp"
    fi
    timeout --kill-after=2 "$OCR_TESSERACT_TIMEOUT" \
        tesseract "$pre" stdout -l chi_sim+eng --psm 6 --oem 1 2>/dev/null
}

_on_signal() {
    # In OCR wait phase: tell the HUD to cancel, kill the worker group, then
    # exit without touching tesseract/clipboard. No toast on cancel (the HUD
    # icon is the only feedback); cleanup still handles an active HUD.
    trap - TERM INT  # no recursion
    if [[ "${ocr_phase:-}" == "wait" ]]; then
        ocr_hud_signal cancelled
        kill_ocr_group
    fi
    exit 130
}

# --- OCR UX helpers (test-extractable: inside the helper banner..tesseract range) --

_ocr_escape_markup() {  # $1 = raw text -> stdout, dunst markup escaped (& first)
    local s="${1:-}"
    s="${s//&/&amp;}"
    s="${s//</\&lt;}"
    s="${s//>/\&gt;}"
    printf '%s' "$s"
}

# Trim + collapse whitespace runs; counts are UTF-8 bash character counts.
# Chars = length of whitespace-collapsed text (single line). Lines = number of
# NON-EMPTY lines (blank lines anywhere, incl. trailing, do not count).
# Echoes: <chars> <lines>
_ocr_text_stats() {
    local s="${1:-}" flat lines chars line
    flat="$(printf '%s' "$s" | tr '\n\t\r' '   ' | tr -s ' ' | sed 's/^ //; s/ $//')"
    chars="${#flat}"
    lines=0
    if [[ -n "$flat" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ [^[:space:]] ]] && lines=$((lines + 1))
        done <<< "$s"
    fi
    printf '%s %s' "$chars" "$lines"
}

# Build a dunst-safe preview: escape, first 3 non-empty-ish lines, <=120 chars
# (counted on the raw collapsed text), append … when truncated.
# Echoes the preview (may be empty).
ocr_build_preview() {
    local s="${1:-}" out="" line kept=0 truncated=0
    local flat
    flat="$(printf '%s' "$s" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$flat" ]] && { printf ''; return 0; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        # collapse internal whitespace runs per line
        line="$(printf '%s' "$line" | tr -s ' \t' | sed 's/^ //; s/ $//')"
        [[ -z "$line" ]] && { (( kept > 0 )) && truncated=1; continue; }
        if (( kept >= 3 )); then truncated=1; break; fi
        if [[ -n "$out" ]]; then
            if (( ${#out} + 1 + ${#line} > 120 )); then truncated=1; break; fi
            out+=$'\n'"$line"
        else
            if (( ${#line} > 120 )); then
                out="${line:0:120}"; truncated=1; break
            fi
            out="$line"
        fi
        kept=$((kept + 1))
    done <<< "$flat"
    if (( truncated )) || (( kept > 3 )); then out+="…"; fi
    _ocr_escape_markup "$out"
}

_image_ok=0
OCR_IMAGE_NOTE=""
# Writes the fallback image clipboard IN THE PARENT SHELL (never via $(...),
# which would lose _image_ok/clip_tmp side effects). Sets _image_ok and
# OCR_IMAGE_NOTE; clip_tmp stays visible to cleanup().
_image_write_fallback() {
    if write_image_clipboard; then
        _image_ok=1; OCR_IMAGE_NOTE="截图图片已复制到剪贴板"
    else
        _image_ok=0; OCR_IMAGE_NOTE="截图已保存到 ${ocr_saved_img}（图片剪贴板写入失败）"
    fi
}

# Start (or reuse) the progress toast. Sets ocr_notify_id (best effort).
# $1 = body hint (model-ready|loading), $2 = icon path
ocr_notify_start() {
    local hint="${1:-loading}" icon="${2:-}"
    local body="模型加载中，随后识别…"
    [[ "$hint" == "ready" ]] && body="模型已就绪，正在识别"
    local args=(-a screenshot -p -u low -t 30000)
    [[ -n "$icon" ]] || icon="accessories-screenshot"
    args+=(-i "$icon")
    ocr_notify_id="$(notify-send "${args[@]}" "正在识别文字…" "$body" 2>/dev/null || true)"
    [[ "$ocr_notify_id" =~ ^[0-9]+$ ]] || ocr_notify_id=""
    return 0
}

# Tail line for terminal notifications when neither venv interpreter exists
# (RapidOCR not installed, tesseract took over). Empty unless _OCR_NO_VENV=1
# and the throttle marker is stale. The install path is dynamic, so it goes
# through _ocr_escape_markup. Printed on stdout (may be empty).
_ocr_no_venv_note() {
    [[ "${_OCR_NO_VENV:-0}" == "1" ]] || return 0
    _ocr_no_venv_marker_fresh && return 0
    local inst="${script_dir:-$HOME/.config/i3/scripts}/ocr-install.sh"
    printf 'RapidOCR 未安装，本次由 Tesseract 代替。安装：%s' "$(_ocr_escape_markup "$inst")"
}

# Terminal notification: replace progress id when possible, else plain send.
# $1=urgency $2=timeout_ms $3=title $4=body $5=icon
ocr_notify_terminal() {
    local urg="$1" tmo="$2" title="$3" body="$4" icon="${5:-}"
    local args=(-a screenshot -u "$urg" -t "$tmo")
    [[ -n "${ocr_notify_id:-}" ]] && args+=(-r "$ocr_notify_id")
    [[ -n "$icon" ]] || icon="accessories-screenshot"
    args+=(-i "$icon")
    if notify-send "${args[@]}" "$title" "$body" 2>/dev/null; then
        return 0
    fi
    # Replace failed (expired id?): fall back to a fresh notification.
    local args2=(-a screenshot -u "$urg" -t "$tmo")
    args2+=(-i "$icon")
    notify-send "${args2[@]}" "$title" "$body" 2>/dev/null || true
    return 0
}

# Close/replace the progress toast with the cancelled terminal state.
ocr_notify_cancelled() {
    ocr_notify_terminal low 1500 "已取消" "" "${ocr_saved_img:-}"
}

# --- single instance (OCR mode only): flock + atomic state file -------------
# State: $OCR_LOCK_DIR/instance.state (pid/work/phase/notify_id/mtime, atomic).
# Lock:  $OCR_LOCK_DIR/instance.lock held on fixed fd 9 for this process only.
# Any child that can outlive screenshot.sh (xclip owner, preload worker,
# freeze-overlay) MUST close fd 9 (9>&-) so it cannot keep the lock after exit.
_ocr_state_publish() {  # $1=phase ; pipe-delimited so work paths may contain spaces
    [[ -n "${work:-}" && -n "${OCR_LOCK_DIR:-}" ]] || return 0
    mkdir -p "$OCR_LOCK_DIR" 2>/dev/null || return 0
    local tmp_s="$OCR_LOCK_DIR/.instance.state.tmp.$$"
    {
        printf 'pid|%s\n' "$$"
        printf 'work|%s\n' "$work"
        printf 'phase|%s\n' "$1"
        printf 'notify_id|%s\n' "${ocr_notify_id:-}"
        printf 'mtime|%s\n' "$(date +%s)"
    } > "$tmp_s" 2>/dev/null || return 0
    mv -f "$tmp_s" "$OCR_LOCK_DIR/instance.state" 2>/dev/null || rm -f "$tmp_s" 2>/dev/null || true
    return 0
}

_ocr_read_state() {  # echoes: pid|phase|work|notify_id (pipe-delimited, space-safe)
    local f="${OCR_LOCK_DIR:-}/instance.state" w="" ph="" pid="" nid=""
    [[ -f "$f" ]] || { printf '|||'; return 0; }
    local k v
    while IFS='|' read -r k v; do
        case "$k" in
            work) w="$v" ;; phase) ph="$v" ;; pid) pid="$v" ;; notify_id) nid="$v" ;;
        esac
    done < "$f"
    printf '%s|%s|%s|%s' "$pid" "$ph" "$w" "$nid"
}

# Signal an old instance in wait-phase to cancel: write marker + TERM its pid.
_ocr_request_cancel_old() {
    local old_work="$1" old_pid="$2"
    [[ -n "$old_work" && -d "$old_work" ]] && : > "$old_work/ocr.cancelled" 2>/dev/null || true
    [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -TERM "$old_pid" 2>/dev/null || true
}

_ocr_cancel_requested() {
    [[ -n "${work:-}" && -e "$work/ocr.cancelled" ]]
}

# Release lock/state. Only removes files owned by this pid (state pid check).
_ocr_release_instance() {
    if [[ "${ocr_lock_held:-0}" == "1" ]]; then
        exec 9>&- 2>/dev/null || true
        ocr_lock_held=0
    fi
    # Remove state only if it still names us (never delete another instance's).
    local f="${OCR_LOCK_DIR:-}/instance.state"
    if [[ -f "$f" ]]; then
        local _pid=""
        _pid="$(sed -n 's/^pid|//p' "$f" 2>/dev/null | head -1)"
        [[ "$_pid" == "$$" ]] && rm -f "$f" 2>/dev/null || true
    fi
    return 0
}

# Acquire the OCR single-instance lock. Held on fixed fd 9; sets
# ocr_lock_held=1 on success.
# Returns: 0 acquired, 1 selection-phase busy (caller ignores), 2 wait-phase
# cancelled old but lock still not free within bound (caller exits quietly).
# $1 = max seconds to wait for a cancelled old instance (default 5).
ocr_acquire_instance() {
    local max_wait="${1:-5}" waited=0
    mkdir -p "$OCR_LOCK_DIR" 2>/dev/null || return 2
    ocr_lock_file="$OCR_LOCK_DIR/instance.lock"
    : >> "$ocr_lock_file" 2>/dev/null || return 2
    exec 9>"$ocr_lock_file" 2>/dev/null || return 2
    while true; do
        if flock -n 9 2>/dev/null; then
            ocr_lock_held=1
            _ocr_state_publish "select" || true
            return 0
        fi
        local old_work old_phase old_pid old_nid
        IFS='|' read -r old_pid old_phase old_work old_nid <<< "$(_ocr_read_state)"
        if [[ "$old_phase" == "wait" && -n "$old_work" ]]; then
            _ocr_request_cancel_old "$old_work" "$old_pid"
            if (( waited >= max_wait )); then
                exec 9>&- 2>/dev/null || true; ocr_lock_held=0
                return 2
            fi
            sleep 0.2; waited=$((waited + 1)); continue
        fi
        # Selection phase (or unknown/stale without wait marker): ignore silently.
        exec 9>&- 2>/dev/null || true; ocr_lock_held=0
        return 1
    done
}

_ocr_set_phase() {  # $1 = select|wait
    ocr_phase="$1"
    [[ "${ocr_lock_held:-0}" == "1" ]] && _ocr_state_publish "$1"
    return 0
}

# --- slop themed selection (reads eww $accent; safe fallback to slop defaults) -
_slop_theme_args() {  # echoes args: -b 3 -c r,g,b,0.95  (or nothing on parse failure)
    local f="${OCR_COLORS_SCSS:-}" hex="" r g b
    [[ -n "$f" && -r "$f" ]] || return 0
    hex="$(sed -n 's/^[[:space:]]*\$accent:[[:space:]]*\(#[0-9A-Fa-f]\{6\}\).*/\1/p' "$f" 2>/dev/null | head -1)"
    [[ "$hex" =~ ^#[0-9A-Fa-f]{6}$ ]] || return 0
    r=$((16#${hex:1:2})); g=$((16#${hex:3:2})); b=$((16#${hex:5:2}))
    printf -- '-b 3 -c %s,%s,%s,0.95' \
        "$(awk -v v="$r" 'BEGIN{printf "%.4f", v/255}')" \
        "$(awk -v v="$g" 'BEGIN{printf "%.4f", v/255}')" \
        "$(awk -v v="$b" 'BEGIN{printf "%.4f", v/255}')"
}

# greenclip drops X11 selections sent via INCR (> 1,048,575 B), so keep the
# clipboard copy under 1 MB while the saved original stays untouched.
CLIP_MAX_BYTES=1000000

# Delayed image clipboard (1MB greenclip compression preserved).
# Returns 0 on success, 1 on failure; sets globals clip_src/clip_mime/clip_tmp.
write_image_clipboard() {
    clip_src="$tmp"; clip_mime="image/png"
    if (( $(stat -c%s "$tmp" 2>/dev/null || echo 0) > CLIP_MAX_BYTES )); then
        clip_tmp="$(mktemp -t screenshot-clip.XXXXXX)" || clip_tmp=""
        if [[ -n "$clip_tmp" ]] && pngquant --force --strip --quality=80-100 --output "$clip_tmp" "$tmp" 2>/dev/null \
            && [[ -s "$clip_tmp" ]] && (( $(stat -c%s "$clip_tmp") <= CLIP_MAX_BYTES )); then
            clip_src="$clip_tmp"
        elif [[ -n "$clip_tmp" ]] && pngquant --force --strip --quality=70-95 --output "$clip_tmp" "$tmp" 2>/dev/null \
            && [[ -s "$clip_tmp" ]] && (( $(stat -c%s "$clip_tmp") <= CLIP_MAX_BYTES )); then
            clip_src="$clip_tmp"
        else
            local q ok=0
            for q in 90 80 70; do
                if [[ -n "$clip_tmp" ]] && magick "$tmp" -strip -quality "$q" "jpeg:$clip_tmp" \
                    && [[ -s "$clip_tmp" ]] && (( $(stat -c%s "$clip_tmp") <= CLIP_MAX_BYTES )); then
                    clip_src="$clip_tmp"; clip_mime="image/jpeg"; ok=1; break
                fi
            done
            (( ok )) || clip_src="$tmp"
        fi
    fi
    xclip -selection clipboard -t "$clip_mime" < "$clip_src" 9>&-
}

# --- OCR HUD (Viewfinder Lock): helpers (test-extractable, before cleanup) ---
_ocr_strip_zero() {  # normalize unsigned digit string (avoid octal arithmetic)
    local v="${1:-0}"
    while [[ "$v" == 0?* ]]; do v="${v#0}"; done
    printf '%s' "${v:-0}"
}

_ocr_scss_color() {  # $1=NAME $2=DEFAULT -> #RRGGBB
    local name="${1:-}" def="${2:-}" file="${OCR_COLORS_SCSS:-$HOME/.config/eww/styles/colors.scss}"
    local line val="" nm hex
    local re='^[[:space:]]*\$([A-Za-z0-9_-]+):[[:space:]]*(#[0-9A-Fa-f]{6})[[:space:]]*;?[[:space:]]*$'
    if [[ -n "$name" && -r "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ $re ]]; then
                nm="${BASH_REMATCH[1]}"; hex="${BASH_REMATCH[2]}"
                if [[ "$nm" == "$name" ]]; then
                    val="$hex"
                    break
                fi
            fi
        done < "$file"
    fi
    if [[ -n "$name" && "$val" =~ ^#[0-9A-Fa-f]{6}$ ]]; then
        printf '%s\n' "$val"
    else
        printf '%s\n' "$def"
    fi
}

_ocr_motion_mode() {  # first line of desktop-motion/mode is off -> off, else on
    local f="${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/mode"
    local first=""
    if [[ -r "$f" ]]; then
        IFS= read -r first < "$f" 2>/dev/null || true
        first="${first%$'\r'}"
        [[ "$first" == "off" ]] && { printf 'off\n'; return 0; }
    fi
    printf 'on\n'
}

_ocr_parse_geo() {  # $1=GEO -> "rw rh rx ry" (rx/ry may be negative); rc 1 malformed
    local geo="${1:-}"
    local re='^([0-9]+)x([0-9]+)([+-][0-9]+)([+-][0-9]+)$'
    [[ "$geo" =~ $re ]] || return 1
    local rw rh rs rt rsign rmag tsign tmag
    rw="$(_ocr_strip_zero "${BASH_REMATCH[1]}")"
    rh="$(_ocr_strip_zero "${BASH_REMATCH[2]}")"
    rs="${BASH_REMATCH[3]}"; rt="${BASH_REMATCH[4]}"
    rsign="${rs:0:1}"; rmag="$(_ocr_strip_zero "${rs:1}")"
    tsign="${rt:0:1}"; tmag="$(_ocr_strip_zero "${rt:1}")"
    [[ "$rmag" == "0" ]] && rsign=""
    [[ "$tmag" == "0" ]] && tsign=""
    [[ "$rsign" == "+" ]] && rsign=""
    [[ "$tsign" == "+" ]] && tsign=""
    printf '%s %s %s %s\n' "$rw" "$rh" "${rsign}${rmag}" "${tsign}${tmag}"
}

# --- screenshot-popup target screen (multi-monitor) ------------------------
# Decide which monitor the preview popup opens on, layout-agnostic (no
# hardcoded connector names/coords/resolutions; hotplug/negative offsets
# are handled by parsing whatever the session reports at open time):
#   select/ocr : the monitor containing the selection CENTER (a selection
#                straddling two screens follows its centre, not its origin)
#   full       : i3 focused output -> monitor under the cursor -> primary
# Sources, in order: i3-msg get_outputs (fast; retry with env -u I3SOCK
# when I3SOCK is stale), then xrandr --query (cold-start ~1.6s, only on
# i3 failure). Every failure degrades to "no --screen" (legacy behaviour:
# eww default monitor) and never aborts the screenshot flow.
# Output line format shared by both parsers: "name x y w h primary(0|1)".
# eww 0.5 `open --screen <name>` accepts the connector name verbatim
# (verified live: a secondary connector name lands on the secondary
# screen, the primary connector name on the primary screen).
_shot_outputs_i3() {
    command -v i3-msg >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    local json=""
    json="$(i3-msg -t get_outputs 2>/dev/null)" || json=""
    [[ -n "$json" ]] || json="$(env -u I3SOCK i3-msg -t get_outputs 2>/dev/null)" || json=""
    [[ -n "$json" ]] || return 1
    printf '%s' "$json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
rows = []
for o in data:
    if not o.get("active"):
        continue
    r = o.get("rect") or {}
    try:
        rows.append("%s %d %d %d %d %d" % (o["name"], int(r["x"]), int(r["y"]),
                                          int(r["width"]), int(r["height"]),
                                          1 if o.get("primary") else 0))
    except Exception:
        continue
if not rows:
    sys.exit(1)
print("\n".join(rows))
'
}

_shot_outputs_xrandr() {
    command -v xrandr >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    xrandr --query 2>/dev/null | python3 -c '
import re, sys
pat = re.compile(r"^(\S+)\s+connected\s+(primary\s+)?(\d+)x(\d+)\+(-?\d+)\+(-?\d+)")
rows = []
for line in sys.stdin:
    m = pat.match(line.strip())
    if m:
        rows.append("%s %s %s %s %s %d" % (m.group(1), m.group(5), m.group(6),
                                          m.group(3), m.group(4),
                                          1 if m.group(2) else 0))
if not rows:
    sys.exit(1)
print("\n".join(rows))
'
}

_shot_outputs() {
    local out=""
    out="$(_shot_outputs_i3 2>/dev/null || true)"
    [[ -n "$out" ]] && { printf '%s\n' "$out"; return 0; }
    out="$(_shot_outputs_xrandr 2>/dev/null || true)"
    [[ -n "$out" ]] && { printf '%s\n' "$out"; return 0; }
    return 1
}

_shot_pick_point() {  # $1=outputs $2=CX $3=CY -> name containing the point
    local outputs="${1:-}" cx="${2:-}" cy="${3:-}"
    [[ "$cx" =~ ^-?[0-9]+$ && "$cy" =~ ^-?[0-9]+$ ]] || return 0
    local name ox oy mw mh prim
    while read -r name ox oy mw mh prim; do
        [[ "$ox" =~ ^-?[0-9]+$ && "$oy" =~ ^-?[0-9]+$ && "$mw" =~ ^[0-9]+$ && "$mh" =~ ^[0-9]+$ ]] || continue
        if (( cx >= ox && cx < ox + mw && cy >= oy && cy < oy + mh )); then
            printf '%s\n' "$name"
            return 0
        fi
    done <<< "$outputs"
    return 0
}

_shot_pick_primary() {  # $1=outputs -> primary name (empty when none flagged)
    local name ox oy mw mh prim
    while read -r name ox oy mw mh prim; do
        [[ "$prim" == "1" ]] && { printf '%s\n' "$name"; return 0; }
    done <<< "${1:-}"
    return 0
}

_shot_focused_output() {  # i3 focused workspace's output name (may be empty)
    command -v i3-msg >/dev/null 2>&1 || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    local json=""
    json="$(i3-msg -t get_workspaces 2>/dev/null)" || json=""
    [[ -n "$json" ]] || json="$(env -u I3SOCK i3-msg -t get_workspaces 2>/dev/null)" || json=""
    [[ -n "$json" ]] || return 0
    printf '%s' "$json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for ws in data:
    if ws.get("focused") and ws.get("output"):
        print(ws["output"])
        break
' 2>/dev/null || true
    return 0
}

_shot_cursor_point() {  # "X Y" of the pointer (empty on any failure)
    command -v xdotool >/dev/null 2>&1 || return 0
    local loc="" x="" y=""
    loc="$(xdotool getmouselocation --shell 2>/dev/null)" || return 0
    x="$(printf '%s\n' "$loc" | sed -n 's/^X=//p' | head -n 1)"
    y="$(printf '%s\n' "$loc" | sed -n 's/^Y=//p' | head -n 1)"
    [[ "$x" =~ ^-?[0-9]+$ && "$y" =~ ^-?[0-9]+$ ]] || return 0
    printf '%s %s\n' "$x" "$y"
    return 0
}

_shot_target_screen_for_point() {  # $1=CX $2=CY -> name (empty = no --screen)
    local outputs=""
    outputs="$(_shot_outputs 2>/dev/null || true)"
    [[ -n "$outputs" ]] || return 0
    _shot_pick_point "$outputs" "${1:-}" "${2:-}"
    return 0
}

_shot_target_screen_for_full() {  # focused output -> cursor -> primary
    local outputs="" focused="" pt="" cx="" cy="" name=""
    outputs="$(_shot_outputs 2>/dev/null || true)"
    [[ -n "$outputs" ]] || return 0
    focused="$(_shot_focused_output 2>/dev/null || true)"
    if [[ -n "$focused" ]]; then
        local n ox oy mw mh prim
        while read -r n ox oy mw mh prim; do
            if [[ "$n" == "$focused" ]]; then printf '%s\n' "$n"; return 0; fi
        done <<< "$outputs"
    fi
    pt="$(_shot_cursor_point 2>/dev/null || true)"
    if [[ -n "$pt" ]]; then
        read -r cx cy <<< "$pt"
        name="$(_shot_pick_point "$outputs" "$cx" "$cy" || true)"
        [[ -n "$name" ]] && { printf '%s\n' "$name"; return 0; }
    fi
    _shot_pick_primary "$outputs"
    return 0
}

_shot_target_screen() {  # [CX CY] -> target monitor name, empty = legacy default
    if [[ $# -ge 2 ]]; then
        _shot_target_screen_for_point "$1" "$2"
        return 0
    fi
    if [[ -n "${shot_region_geo:-}" ]]; then
        local rw="" rh="" rx="" ry=""
        read -r rw rh rx ry <<< "$shot_region_geo"
        if [[ "$rw" =~ ^[0-9]+$ && "$rh" =~ ^[0-9]+$ && "$rx" =~ ^-?[0-9]+$ && "$ry" =~ ^-?[0-9]+$ ]]; then
            _shot_target_screen_for_point "$(( rx + rw / 2 ))" "$(( ry + rh / 2 ))"
            return 0
        fi
    fi
    _shot_target_screen_for_full
    return 0
}

# Open screenshot-popup on the resolved monitor; any detection/open failure
# falls back to a plain open (legacy behaviour) and never returns nonzero,
# so the caller's update/timer flow is unaffected.
_shot_open_popup() {  # [CX CY] optional explicit centre point
    local screen=""
    screen="$(_shot_target_screen "$@" 2>/dev/null || true)"
    if [[ -n "$screen" ]]; then
        ewwc open --screen "$screen" screenshot-popup || ewwc open screenshot-popup || true
    else
        ewwc open screenshot-popup || true
    fi
    return 0
}

# Compile $script_dir/ocr-hud.c -> $script_dir/ocr-hud when missing or stale.
# Returns nonzero on compile failure; callers fall back silently (no HUD).
ensure_hud_bin() {
    local bin="$script_dir/ocr-hud" src="$script_dir/ocr-hud.c"
    if [[ -x "$bin" && ( ! -f "$src" || ! "$src" -nt "$bin" ) ]]; then
        return 0
    fi
    [[ -f "$src" ]] || return 1
    local cflags libs tmpbin="$bin.tmp.$$"
    cflags="$(pkg-config --cflags cairo-xlib x11 xext xrender 2>/dev/null || true)"
    libs="$(pkg-config --libs cairo-xlib x11 xext xrender 2>/dev/null || true)"
    # shellcheck disable=SC2086
    if ! gcc -O2 -Wall -Wextra -o "$tmpbin" "$src" $cflags $libs -lm 2>/dev/null; then
        rm -f "$tmpbin" 2>/dev/null || true
        return 1
    fi
    if ! mv -f "$tmpbin" "$bin" 2>/dev/null; then
        rm -f "$tmpbin" 2>/dev/null || true
        return 1
    fi
    return 0
}

# Compile $script_dir/selection-overlay.c -> $script_dir/selection-overlay
# when missing or stale. Same style as ensure_hud_bin; nonzero on failure
# (callers fall back to freeze-overlay + slop).
ensure_selector_bin() {
    local bin="$script_dir/selection-overlay" src="$script_dir/selection-overlay.c"
    if [[ -x "$bin" && ( ! -f "$src" || ! "$src" -nt "$bin" ) ]]; then
        return 0
    fi
    [[ -f "$src" ]] || return 1
    local cflags libs tmpbin="$bin.tmp.$$"
    cflags="$(pkg-config --cflags cairo-xlib x11 xext xinerama 2>/dev/null || true)"
    libs="$(pkg-config --libs cairo-xlib x11 xext xinerama 2>/dev/null || true)"
    # shellcheck disable=SC2086
    if ! gcc -O2 -Wall -Wextra -o "$tmpbin" "$src" $cflags $libs -lm 2>/dev/null; then
        rm -f "$tmpbin" 2>/dev/null || true
        return 1
    fi
    if ! mv -f "$tmpbin" "$bin" 2>/dev/null; then
        rm -f "$tmpbin" 2>/dev/null || true
        return 1
    fi
    return 0
}

# Start the HUD for the selection, wait for its ready handshake (~500 ms).
# It maps above the freeze overlay; caller hides overlays only after this.
ocr_hud_start() {  # $1=RW $2=RH $3=RX $4=RY
    local rw="${1:-}" rh="${2:-}" rx="${3:-}" ry="${4:-}"
    [[ -n "${work:-}" && -d "$work" ]] || return 1
    ensure_hud_bin || return 1
    local bin="$script_dir/ocr-hud"
    [[ -x "$bin" ]] || return 1
    local fifo="$work/hud.ready"
    rm -f "$fifo" 2>/dev/null || true
    mkfifo "$fifo" 2>/dev/null || return 1
    local accent accent_bright success error warn fg fg_secondary bg_base ink_text motion
    accent="$(_ocr_scss_color accent '#9ec8c0')"
    accent_bright="$(_ocr_scss_color accent-bright '#b8dcd4')"
    success="$(_ocr_scss_color success '#8fbf8f')"
    error="$(_ocr_scss_color error '#cc6650')"
    warn="$(_ocr_scss_color warn '#d8a23c')"
    fg="$(_ocr_scss_color fg-primary '#eae8e1')"
    fg_secondary="$(_ocr_scss_color fg-secondary '#a4aaa5')"
    bg_base="$(_ocr_scss_color bg-base '#131619')"
    ink_text="$(_ocr_scss_color on-accent '#111814')"
    motion="$(_ocr_motion_mode)"
    hud_pid=""
    hud_started=0
    hud_terminal=0
    hud_ready_fifo="$fifo"
    setsid "$bin" \
        --x "$rx" --y "$ry" --w "$rw" --h "$rh" \
        --crop-bmp "$work/full.bmp" \
        --ready-fifo "$fifo" \
        --parent-pid "$$" \
        --accent "$accent" --accent-bright "$accent_bright" \
        --success "$success" --error "$error" --warn "$warn" \
        --fg "$fg" --fg-secondary "$fg_secondary" \
        --bg-base "$bg_base" --ink-text "$ink_text" \
        --motion "$motion" \
        9>&- </dev/null >>"$work/hud.log" 2>&1 &
    hud_pid=$!
    local _ready=""
    if ! read -r -t 0.5 _ready <> "$fifo" 2>/dev/null; then
        if [[ -n "$hud_pid" ]]; then
            kill -TERM "$hud_pid" 2>/dev/null || true
            sleep 0.05
            kill -KILL "$hud_pid" 2>/dev/null || true
            wait "$hud_pid" 2>/dev/null || true
        fi
        hud_pid=""
        hud_ready_fifo=""
        rm -f "$fifo" 2>/dev/null || true
        return 1
    fi
    hud_started=1
    return 0
}

# Send the terminal state signal to the live HUD. First terminal state wins.
# Never fails the script; no-op when the HUD was not started or is gone.
ocr_hud_signal() {  # $1=success|empty|failed|cancelled
    local state="${1:-}"
    [[ "${hud_terminal:-0}" == "1" ]] && return 0
    if [[ -z "${hud_pid:-}" ]] || ! kill -0 "$hud_pid" 2>/dev/null; then
        return 0
    fi
    case "$state" in
        success)   kill -USR1 "$hud_pid" 2>/dev/null || true ;;
        empty)     kill -USR2 "$hud_pid" 2>/dev/null || true ;;
        failed)    kill -HUP  "$hud_pid" 2>/dev/null || true ;;
        cancelled) kill -QUIT "$hud_pid" 2>/dev/null || true ;;
        *) return 0 ;;
    esac
    hud_terminal=1
    return 0
}

cleanup() {
    local p
    for p in "${overlay_pids[@]:-}"; do
        kill "$p" 2>/dev/null || true
    done
    kill_ocr_group
    if [[ -n "${hud_pid:-}" && "${hud_terminal:-0}" != "1" ]]; then
        kill -TERM "$hud_pid" 2>/dev/null || true
        # Short bounded reap; the HUD exits immediately on SIGTERM. A terminal
        # HUD (hud_terminal=1) is left running to finish its hold/fade.
        local _i _st=""
        for _i in 1 2 3 4; do
            [[ -e "/proc/$hud_pid" ]] || break
            _st="$(sed -n 's/^.*) \([A-Z]\) .*/\1/p' "/proc/$hud_pid/stat" 2>/dev/null || true)"
            [[ "$_st" == "Z" ]] && break
            sleep 0.05
        done
        kill -KILL "$hud_pid" 2>/dev/null || true
        wait "$hud_pid" 2>/dev/null || true
    fi
    _ocr_release_instance
    [[ -n "$work" ]] && rm -rf "$work"
    [[ -n "$pre" ]] && rm -f "$pre"
    [[ -n "$clip_tmp" ]] && rm -f "$clip_tmp"
    rm -f "$tmp"
}
trap cleanup EXIT
trap _on_signal TERM INT

ensure_overlay_bin() {
    local bin="$script_dir/freeze-overlay" src="$script_dir/freeze-overlay.c"
    if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
        gcc -O2 -o "$bin" "$src" -lX11 -lXext -lXinerama
    fi
}

overlays_hide() {
    local p
    for p in "${overlay_pids[@]:-}"; do
        kill "$p" 2>/dev/null || true
    done
    overlay_pids=()
}

# Freeze-then-select: crops the chosen region into $tmp.
# Returns 1 when the user cancels.
freeze_select() {
    work=$(mktemp -d -t screenshot-freeze.XXXXXX)
    maim -u -f bmp "$work/full.bmp"
    # Preferred: self-drawn selection-overlay over the frozen frame.
    # Fallback (compile fails / selector exits 2): freeze-overlay + slop
    # (original flow, kept intact below).
    local _selector_ok=0
    if ensure_selector_bin; then
        local _sel_accent _sel_accent_bright _sel_bg_base _sel_fg
        _sel_accent="$(_ocr_scss_color accent '#9ec8c0')"
        _sel_accent_bright="$(_ocr_scss_color accent-bright '#b8dcd4')"
        _sel_bg_base="$(_ocr_scss_color bg-base '#131619')"
        _sel_fg="$(_ocr_scss_color fg-primary '#eae8e1')"
        local _geo="" _src=0
        _geo=$("$script_dir/selection-overlay" "$work/full.bmp" \
            --accent "$_sel_accent" --accent-bright "$_sel_accent_bright" \
            --bg-base "$_sel_bg_base" --fg "$_sel_fg" 9>&-) || _src=$?
        if (( _src == 0 )) && [[ -n "$_geo" ]]; then
            _selector_ok=1
        elif (( _src == 1 )); then
            # User cancelled in the self-drawn selector: stay silent,
            # never fall through to slop (would double-prompt).
            return 1
        fi
        # rc 2 (startup/X error) or empty geometry: fall back to slop.
    fi
    if (( _selector_ok == 0 )); then
        mkfifo "$work/ready"
        ensure_overlay_bin
        "$script_dir/freeze-overlay" "$work/ready" "$work/full.bmp" 9>&- &
        overlay_pids+=("$!")
        if ! read -r -t 5 _ <> "$work/ready"; then
            return 1
        fi
    fi
    if [[ "$mode" == "ocr" ]]; then
        # Pre-compile once before selection: compile cost hides under the
        # frozen overlay/drag, and a failure silently falls back to no HUD.
        ensure_hud_bin || true
        local _pick _m _py
        if _pick="$(ocr_pick_attempt)"; then
            read -r _m _py <<< "$_pick"
            : > "$work/ocr.log" 2>/dev/null || true
            ocr_start "$_m" "$_py" || true
        fi
    fi
    local geo="" rc=0
    if (( _selector_ok )); then
        geo="$_geo"
    else
        local _theme_args=""
        _theme_args="$(_slop_theme_args)"
        local -a _slop_args=(-t 0 -f "%wx%h+%x+%y")
        if [[ -n "$_theme_args" ]]; then
            local -a _ta=()
            read -r -a _ta <<< "$_theme_args"
            _slop_args=("${_ta[@]}" -t 0 -f "%wx%h+%x+%y")
        fi
        geo=$(slop "${_slop_args[@]}") || rc=$?
    fi
    if [[ -z "$geo" ]] || { (( _selector_ok == 0 )) && (( rc != 0 )); }; then
        overlays_hide
        return 1
    fi
    local rw rh rx ry _parsed=""
    if ! _parsed="$(_ocr_parse_geo "$geo")"; then
        overlays_hide
        return 1
    fi
    read -r rw rh rx ry <<< "$_parsed"
    # Persist for the post-capture popup: centre-of-selection picks the screen.
    shot_region_geo="$rw $rh $rx $ry"
    if (( rw < 8 || rh < 8 )); then
        overlays_hide
        return 1
    fi
    if [[ "$mode" == "ocr" ]]; then
        ocr_hud_start "$rw" "$rh" "$rx" "$ry" || true
    fi
    # Only hide the full-screen overlay after the HUD is mapped/ready (or
    # failed): the HUD window must stay above the overlay; outside the
    # selection the live desktop returns immediately. (No-op-safe when the
    # self-drawn selector was used: there is no overlay left to hide.)
    overlays_hide
    magick "$work/full.bmp" -crop "$geo" +repage "$tmp"
    if [[ "$mode" == "ocr" && -n "${ocr_pid:-}" ]]; then
        ocr_send_request || true
    fi
    return 0
}

mode="${1:-full}"
case "$mode" in
    ocr)
        if ! ocr_acquire_instance 5; then
            exit 0
        fi
        freeze_select || { exit 0; }
        ;;
    select)
        freeze_select || { exit 0; }
        ;;
    full)
        maim "$tmp"
        ;;
    *)
        echo "Usage: screenshot.sh [full|select|ocr]" >&2
        exit 1
        ;;
esac

cp "$tmp" "$dir/$timestamp.png"
ocr_saved_img="$dir/$timestamp.png"

if [[ "$mode" != "ocr" ]]; then
    write_image_clipboard || true
    thumb="/tmp/screenshot-thumb.png"
    magick "$tmp" -resize 400x300 "$thumb" 2>/dev/null || cp "$tmp" "$thumb"
    # Real display size for the popup image: original aspect, fitted into
    # 455x292 (popup agent's box), at least 1px per side.
    _thumb_w=455; _thumb_h=292
    _orig="$(magick identify -format '%wx%h' "$tmp" 2>/dev/null || true)"
    if [[ "$_orig" =~ ^([0-9]+)x([0-9]+)$ ]]; then
        _ow="${BASH_REMATCH[1]}"; _oh="${BASH_REMATCH[2]}"
        _ow=$((10#$_ow)); _oh=$((10#$_oh))
        if (( _ow > 0 && _oh > 0 )); then
            _thumb_w=$_ow; _thumb_h=$_oh
            # Integer fit without float: shrink the larger ratio first.
            if (( _thumb_w > 455 )); then
                _thumb_h=$(( _thumb_h * 455 / _thumb_w ))
                _thumb_w=455
            fi
            if (( _thumb_h > 292 )); then
                _thumb_w=$(( _thumb_w * 292 / _thumb_h ))
                _thumb_h=292
            fi
            (( _thumb_w < 1 )) && _thumb_w=1
            (( _thumb_h < 1 )) && _thumb_h=1
        fi
    fi
    eww_ensure
    ewwc update screenshot_path="$dir/$timestamp.png" screenshot_thumb="$thumb" screenshot_kind=png \
        screenshot_thumb_w="$_thumb_w" screenshot_thumb_h="$_thumb_h" \
        screenshot_text="" screenshot_delete_armed=false || true
    _shot_open_popup || true
    timer_pid_file="/tmp/eww-screenshot-timer.pid"
    if [ -f "$timer_pid_file" ]; then
        kill "$(cat "$timer_pid_file")" 2>/dev/null || true
    fi
    # Prefer the popup agent's dedicated timer (10s); fall back to inline 6s.
    _timer_script="$HOME/.config/eww/scripts/screenshot-popup-timer.sh"
    if [[ -x "$_timer_script" ]]; then
        "$_timer_script" 10 9>&- &
        echo $! > "$timer_pid_file"
    else
        (
            sleep 6
            eww_ensure
            ewwc close screenshot-popup 2>/dev/null || true
            rm -f "$timer_pid_file"
        ) &
        echo $! > "$timer_pid_file"
    fi
    exit 0
fi

# Phase=wait so a second hotkey can cancel us. No progress toast: the HUD
# badge/spinner is the progress indicator (text notifications are terminal-only
# for empty/failure/copy failure).
_ocr_set_phase "wait"
_ocr_state_publish "wait"

_text=""
_ocr_state="failed"   # success|empty|failed|cancelled
if [[ -n "${ocr_pid:-}" ]]; then
    _cap="$OCR_TIMEOUT"
    [[ "$ocr_mode" == gpu ]] && _cap="$OCR_GPU_TIMEOUT"
    # ocr_deadline was set by ocr_send_request in freeze_select.
    _wrc=0
    ocr_wait_until "$(ocr_attempt_deadline "$_cap")" || _wrc=$?
    if (( _wrc == 3 )); then
        _ocr_state="cancelled"
    elif (( _wrc == 0 )); then
        _ocr_state="success"
    elif [[ "$ocr_mode" == gpu ]] && ! _ocr_check_cancelled; then
        _mark_gpu_failed
        kill_ocr_group
        rm -f "$work/ocr.out" "$work/ocr.ready"
        if [[ -x "$OCR_CPU_PYTHON" ]] && ocr_start cpu "$OCR_CPU_PYTHON"; then
            ocr_send_request || true
            _wrc2=0
            ocr_wait_until "$(ocr_attempt_deadline "$OCR_TIMEOUT")" || _wrc2=$?
            if (( _wrc2 == 3 )); then _ocr_state="cancelled";
            elif (( _wrc2 == 0 )); then _ocr_state="success"; fi
        fi
    fi
else
    _wrc=0
    ocr_run_rapid "" || _wrc=$?
    if (( _wrc == 3 )); then _ocr_state="cancelled";
    elif (( _wrc == 0 )); then _ocr_state="success"; fi
fi
[[ -n "${ocr_pid:-}" ]] && kill_ocr_group

# Deep defence: never fall through to tesseract/clipboard once cancelled.
if [[ "$_ocr_state" == "cancelled" ]] || _ocr_check_cancelled; then
    kill_ocr_group
    ocr_hud_signal cancelled
    exit 0
fi

if [[ "$_ocr_state" == "success" && -f "$work/ocr.out" ]]; then
    _text="$(< "$work/ocr.out")"
    _text="${_text%"${_text##*[![:space:]]}"}"
    if [[ -z "$_text" ]]; then
        _ocr_state="empty"
    fi
fi

if [[ "$_ocr_state" == "failed" && "$OCR_FALLBACK_TESSERACT" == "1" ]]; then
    _ocr_check_cancelled && { ocr_hud_signal cancelled; exit 0; }
    _tess_rc=0
    _text="$(ocr_tesseract_fallback)" || _tess_rc=$?
    _text="${_text%"${_text##*[![:space:]]}"}"
    if (( _tess_rc == 0 )); then
        if [[ -n "$_text" ]]; then _ocr_state="success"; else _ocr_state="empty"; fi
    else
        _ocr_state="failed"
    fi
fi

# Not-installed tail line (empty when flag unset or throttle marker fresh);
# _OCR_NO_VENV_SHOWN gates the marker write after the terminal case below.
_OCR_NO_VENV_NOTE="$(_ocr_no_venv_note)"
_OCR_NO_VENV_SHOWN=0

case "$_ocr_state" in
    cancelled)
        ocr_hud_signal cancelled
        ;;
    success)
        _ocr_check_cancelled && { ocr_hud_signal cancelled; exit 0; }
        # Use xclip's default UTF8_STRING target: `-t text/plain` advertises only
        # TARGETS=text/plain, which some apps reject on direct paste even though
        # greenclip captures it; greenclip's own re-copy uses UTF8_STRING.
        if printf '%s' "$_text" | xclip -selection clipboard 9>&-; then
            # Success is HUD-only: no dunst toast (the HUD badge is terminal).
            ocr_hud_signal success
            # OCR preview card: same popup as select/full, plus a <=3-line /
            # <=120-char excerpt of the recognized text. Newlines are kept
            # (eww vars carry them as \n via %q); quotes/backslashes escaped
            # by printf %q quoting below.
            thumb="/tmp/screenshot-thumb.png"
            magick "$tmp" -resize 400x300 "$thumb" 2>/dev/null || cp "$tmp" "$thumb"
            _thumb_w=455; _thumb_h=292
            _orig="$(magick identify -format '%wx%h' "$tmp" 2>/dev/null || true)"
            if [[ "$_orig" =~ ^([0-9]+)x([0-9]+)$ ]]; then
                _ow="${BASH_REMATCH[1]}"; _oh="${BASH_REMATCH[2]}"
                _ow=$((10#$_ow)); _oh=$((10#$_oh))
                if (( _ow > 0 && _oh > 0 )); then
                    _thumb_w=$_ow; _thumb_h=$_oh
                    if (( _thumb_w > 455 )); then _thumb_h=$(( _thumb_h * 455 / _thumb_w )); _thumb_w=455; fi
                    if (( _thumb_h > 292 )); then _thumb_w=$(( _thumb_w * 292 / _thumb_h )); _thumb_h=292; fi
                    (( _thumb_w < 1 )) && _thumb_w=1
                    (( _thumb_h < 1 )) && _thumb_h=1
                fi
            fi
            _excerpt="$(printf '%s' "$_text" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | awk 'NF{print; c++} c>=3{exit}' | tr -s ' \t' ' ' | head -c 360)"
            # Collapse to at most 3 lines / 120 chars (incl. ellipsis hook):
            _excerpt="$(printf '%s' "$_excerpt" | awk 'BEGIN{n=0} {if(n<3){print; n++}}' | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
            if (( ${#_excerpt} > 120 )); then _excerpt="${_excerpt:0:119}…"; fi
            # Keep a single safe line for eww update: no double quotes or
            # backslashes (eww would parse them as expression syntax).
            _excerpt="$(printf '%s' "$_excerpt" | sed 's/["\\]/ /g; s/  */ /g; s/^ //; s/ $//')"
            eww_ensure
            ewwc update screenshot_path="$dir/$timestamp.png" screenshot_thumb="$thumb" screenshot_kind=png \
                screenshot_thumb_w="$_thumb_w" screenshot_thumb_h="$_thumb_h" \
                screenshot_text="$_excerpt" screenshot_delete_armed=false || true
            _shot_open_popup || true
            timer_pid_file="/tmp/eww-screenshot-timer.pid"
            if [ -f "$timer_pid_file" ]; then kill "$(cat "$timer_pid_file")" 2>/dev/null || true; fi
            _timer_script="$HOME/.config/eww/scripts/screenshot-popup-timer.sh"
            if [[ -x "$_timer_script" ]]; then
                "$_timer_script" 10 9>&- &
                echo $! > "$timer_pid_file"
            else
                ( sleep 6; eww_ensure; ewwc close screenshot-popup 2>/dev/null || true; rm -f "$timer_pid_file" ) &
                echo $! > "$timer_pid_file"
            fi
        else
            _image_write_fallback
            ocr_hud_signal failed
            _body="已识别文字但写入剪贴板失败，${OCR_IMAGE_NOTE}（截图：$ocr_saved_img）"
            if [[ -n "$_OCR_NO_VENV_NOTE" ]]; then
                _body+=$'\n'"$_OCR_NO_VENV_NOTE"; _OCR_NO_VENV_SHOWN=1
            fi
            ocr_notify_terminal normal 6000 "文字复制失败" "$_body" "$ocr_saved_img"
        fi
        ;;
    empty)
        _image_write_fallback
        if (( _image_ok )); then
            _urg=low; _tmo=5000; _body="截图图片已复制到剪贴板"
        else
            _urg=normal; _tmo=6000; _body="$OCR_IMAGE_NOTE"
        fi
        if [[ -n "$_OCR_NO_VENV_NOTE" ]]; then
            _body+=$'\n'"$_OCR_NO_VENV_NOTE"; _OCR_NO_VENV_SHOWN=1
        fi
        ocr_hud_signal empty
        ocr_notify_terminal "$_urg" "$_tmo" "未识别到文字" "$_body" "$ocr_saved_img"
        ;;
    *)
        _image_write_fallback
        if (( _image_ok )); then
            _body="截图图片已复制到剪贴板，可重试或缩小选区"
        else
            _body="${OCR_IMAGE_NOTE}，可重试或缩小选区"
        fi
        if [[ -n "$_OCR_NO_VENV_NOTE" ]]; then
            _body+=$'\n'"$_OCR_NO_VENV_NOTE"; _OCR_NO_VENV_SHOWN=1
        fi
        ocr_hud_signal failed
        ocr_notify_terminal normal 6000 "文字识别失败" "$_body" "$ocr_saved_img"
        ;;
esac

# Throttle: only now (line actually shown) start the 7-day marker window.
if [[ "$_OCR_NO_VENV_SHOWN" == "1" ]]; then
    _mark_no_venv_warned
fi
