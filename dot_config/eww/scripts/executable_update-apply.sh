#!/bin/bash
# Update widget launcher.
#
# Runs the full system upgrade in a wezterm window, teeing output to
# ~/.cache/eww/update.log so failures survive the window closing, then
# keeps the window open until the user acknowledges it.
#
# Usage:
#   update-apply.sh          # repo + AUR + local packages (paru -Syu)
#   update-apply.sh aur      # AUR only (paru -Sua)
#   update-apply.sh repo     # official repos only (pacman -Syu)
#
# "Local packages" are ones repacked outside both the repos and the AUR — today
# just arto-bin (eos-bootstrap: ansible/roles/packages/tasks/arto.yml). The
# update check sees them via /usr/local/bin/arto-check-update, and they are
# upgraded by /usr/local/bin/arto-upgrade, which runs that role.

# --- stale pacman lock guard ---------------------------------------------
# paru answers a held /var/lib/pacman/db.lck with
#   :: Pacman is currently in use, please wait...
# and then polls forever — it never times out. A lock left behind by an
# interrupted transaction (crash, closed window, reboot) is never released, so
# every later update click just hangs in that loop. Seen for real on
# 2026-12-07: a 09:10 upgrade died mid-download, the machine rebooted, and the
# 11:26 / 14:04 clicks each opened a window that sat there until the lock file
# was deleted by hand. Check whether anything actually holds the lock: drop it
# when it is stale, refuse loudly when it is not.
# Called as `update-apply.sh --guard-lock` from inside the update window, so the
# verdict is visible and, when a real pacman is running, the window closes
# instead of waiting forever. Must stay above the detach guard below: the
# detached copy sends its output to /dev/null and would lose the verdict.
LOCK=/var/lib/pacman/db.lck

guard_lock() {
    if [ ! -e "$LOCK" ]; then
        return 0
    fi
    # fuser lists the PIDs really holding the lock. `sudo -n` because the
    # caller may run without a terminal to prompt on.
    holders=$(sudo -n fuser "$LOCK" 2>/dev/null | tr -s '[:space:]' ' ')
    if [ -z "${holders// /}" ]; then
        # fuser missing or blocked: fall back to a bare name check before
        # touching root's lock file.
        holders=$(pgrep -x -d' ' 'pacman|paru' 2>/dev/null)
    fi
    if [ -n "${holders// /}" ]; then
        echo "!! $LOCK 正被占用 (PID:${holders})，本次更新放弃。"
        echo "   等它结束，或确认后手动: sudo rm $LOCK"
        return 1
    fi
    echo "!! $LOCK 是残留锁 (创建于 $(stat -c '%y' "$LOCK" 2>/dev/null | cut -d. -f1))，"
    echo "   没有进程持有它，已删除并继续。"
    sudo -n rm -f "$LOCK"
}

if [ "${1:-}" = "--guard-lock" ]; then
    guard_lock
    exit $?
fi

# --- eww kill guard -------------------------------------------------------
# eww runs button :onclick commands with a ~200ms timeout and SIGKILLs whatever
# is still running (crates/eww/src/widgets/mod.rs; open-popup.sh works around
# the same thing). Everything below is far slower than that: the local-package
# probe is a GitHub API call (~1.5s) and wezterm itself takes a moment to
# start, so the click used to die silently during the probe and no window ever
# appeared. Detach first and let the detached copy do the real work.
if [ -z "$EWW_UPDATE_APPLY_DETACHED" ]; then
    EWW_UPDATE_APPLY_DETACHED=1 setsid nohup "$(readlink -f "$0")" "$@" >/dev/null 2>&1 &
    exit 0
fi

CACHE_DIR="$HOME/.cache/eww"
LOG_FILE="$CACHE_DIR/update.log"
CHECK="$HOME/.config/eww/scripts/check-updates.sh"
SELF=$(readlink -f "$0")
mkdir -p "$CACHE_DIR"

mode="${1:-all}"

if command -v paru > /dev/null 2>&1; then
    case "$mode" in
        aur)  upgrade_cmd="paru -Sua --noconfirm" ;;
        repo) upgrade_cmd="paru -Sy --noconfirm && sudo pacman -Syu --noconfirm" ;;
        *)    upgrade_cmd="paru -Syu --noconfirm" ;;
    esac
    label="paru ($mode)"
else
    upgrade_cmd="sudo pacman -Syu --noconfirm"
    label="pacman (repo)"
fi

# Append the local packages when one is pending. Chained with && so a broken
# repo transaction leaves them alone; the *-upgrade helpers escalate by
# themselves.
if [ "$mode" != "repo" ] && command -v arto-upgrade > /dev/null 2>&1 \
        && [ -n "$(arto-check-update 2>/dev/null)" ]; then
    upgrade_cmd="$upgrade_cmd && arto-upgrade"
    label="$label + 本地包"
fi

if ! command -v wezterm > /dev/null 2>&1; then
    # No wezterm: run in-place so output still lands in the log.
    echo "===== $(date '+%F %T') $label =====" >> "$LOG_FILE"
    if guard_lock; then
        eval "$upgrade_cmd" 2>&1 | tee -a "$LOG_FILE"
        rc=${PIPESTATUS[0]}
    else
        rc=1
    fi
    echo "[$label] exit=$rc" | tee -a "$LOG_FILE"
    "$CHECK"
    exit "$rc"
fi

echo "===== $(date '+%F %T') $label =====" >> "$LOG_FILE"

# Command executed inside the terminal window. Kept as a single quoted string
# because wezterm re-parses it via the shell.
read -r -d '' inner <<EOF
set -o pipefail
echo "=== $label @ $(date '+%F %T') ==="
echo "=== 命令: $upgrade_cmd ==="
"$SELF" --guard-lock 2>&1 | tee -a "$LOG_FILE"
guard_rc=\${PIPESTATUS[0]}
if [ "\$guard_rc" -eq 0 ]; then
    { ${upgrade_cmd}; } 2>&1 | tee -a "$LOG_FILE"
    rc=\${PIPESTATUS[0]}
else
    rc=\$guard_rc
fi
echo
if [ "\$rc" -eq 0 ]; then
    echo "=== 更新完成 (exit=0) ===" | tee -a "$LOG_FILE"
else
    echo "=== 更新失败 (exit=\$rc) 见 $LOG_FILE ===" | tee -a "$LOG_FILE"
fi
"$CHECK" >/dev/null 2>&1
echo "--- 按任意键关闭窗口 ---"
read -r -n 1 -s
EOF

wezterm start -- bash -c "$inner" &
disown
