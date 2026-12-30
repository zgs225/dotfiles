#!/usr/bin/env bash
# bt-wedge-watch — detect the built-in MediaTek MT7922 Bluetooth radio falling
# off the USB bus, notify once, and capture forensics before journald rotates
# them away.
#
# Why poll sysfs instead of bluetoothctl: `bluetoothctl show`/`list` block
# indefinitely when no controller exists (measured 2026-12-09: still hanging at
# 3 s, no output), so it cannot be used from a timer. `/sys/class/bluetooth/hci*`
# is the exact condition systemd's own ConditionPathIsDirectory uses for
# bluetooth.service.
#
# Only the transition is acted on: a wedged radio stays wedged until a full
# power drain, so re-notifying every minute would be pure noise.
#
# Background: eos-bootstrap docs/runbook.md "Bluetooth disappears (MT7922 combo
# card, usb 3-10)". In-band recovery is impossible — a hot xHCI reset was tried
# and failed on 2026-12-09 — so this watcher's job is early warning plus a
# surviving forensic trail, not repair.
set -uo pipefail

CLASS_DIR="${BT_SYSFS_CLASS:-/sys/class/bluetooth}"   # overridable, for testing
STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
STATE_DIR="$STATE_HOME/bt-wedge"
STATE_FILE="$STATE_DIR/state"
EVENTS_LOG="$STATE_DIR/events.log"
KEEP_DUMPS=10     # newest N forensic dumps retained
BOOT_GRACE="${BT_BOOT_GRACE:-300}"  # seconds after boot before "no adapter"
                  # counts as wedged (btusb probes a few seconds in; do not cry
                  # wolf at boot). Overridable so the guard itself is testable.

mkdir -p "$STATE_DIR"

ts() { date -Is; }
uptime_s=$(cut -d. -f1 /proc/uptime)
prev=$(cat "$STATE_FILE" 2>/dev/null || echo unknown)

# --- adapter present ---------------------------------------------------------
if compgen -G "$CLASS_DIR/hci*" >/dev/null; then
    printf 'ok\n' > "$STATE_FILE"
    if [ "$prev" = wedged ]; then
        printf '%s recovered (adapter back)\n' "$(ts)" >> "$EVENTS_LOG"
        logger -t bt-wedge-watch "adapter back after wedge"
        notify-send -a bt-wedge-watch -i blueman -u normal \
            "蓝牙适配器已恢复" "hci 控制器重新出现，可正常使用" || true
    fi
    exit 0
fi

# --- adapter absent ----------------------------------------------------------
if [ "$uptime_s" -lt "$BOOT_GRACE" ]; then
    exit 0   # too early in boot to conclude anything
fi

printf 'wedged\n' > "$STATE_FILE"
[ "$prev" = wedged ] && exit 0   # already reported: stay quiet

dump="$STATE_DIR/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$dump"

{
    echo "detected: $(ts)   uptime=${uptime_s}s"
    echo "host: $(cat /sys/class/dmi/id/product_name 2>/dev/null) / $(cat /sys/class/dmi/id/bios_version 2>/dev/null)"
    echo
    echo "=== lsusb -t ==="
    lsusb -t 2>&1
    echo
    echo "=== /sys/class/bluetooth ==="
    ls -l "$CLASS_DIR" 2>&1
    echo
    echo "=== usb device power/control ==="
    for d in /sys/bus/usb/devices/*/; do
        n=${d#/sys/bus/usb/devices/}
        [ -f "$d/power/control" ] || continue
        printf '%s control=%s autosuspend_delay_ms=%s\n' \
            "${n%/}" "$(cat "$d/power/control")" \
            "$(cat "$d/power/autosuspend_delay_ms" 2>/dev/null)"
    done
    echo
    echo "=== usb3 port10 portsc (xHCI link state: Polling vs U0/PED) ==="
    # The single most useful bit of evidence, but debugfs is root-only. This is
    # NOPASSWD sudo on this host; if that ever changes, fall back to failing
    # softly — the rest of the dump is still worth having.
    if sudo -n true 2>/dev/null; then
        sudo -n cat /sys/kernel/debug/usb/xhci/0000:00:14.0/ports/port10/portsc 2>&1
    else
        cat /sys/kernel/debug/usb/xhci/0000:00:14.0/ports/port10/portsc 2>&1
    fi
    echo
    echo "=== journalctl -k -b (usb/bluetooth filtered) ==="
    journalctl -k -b --no-pager -o short-monotonic 2>&1 \
        | grep -iE 'usb [0-9]+-[0-9]+|usb3-port|btusb|btmtk|bluetooth' | tail -120
    echo
    echo "=== journalctl -b -u bluetooth (tail) ==="
    journalctl -b -u bluetooth --no-pager 2>&1 | tail -40
    echo
    echo "=== udev: is the radio on the bus right now? ==="
    ls -d /sys/bus/usb/devices/*/idVendor 2>/dev/null | while read -r v; do
        d=$(dirname "$v")
        printf '%s %s:%s\n' "${d#/sys/bus/usb/devices/}" \
            "$(cat "$v")" "$(cat "$d/idProduct")"
    done
} > "$dump/summary.txt" 2>&1

# Keep only the newest KEEP_DUMPS dumps.
ls -1d "$STATE_DIR"/[0-9]*-[0-9]* 2>/dev/null | head -n "-$KEEP_DUMPS" | xargs -r rm -rf

printf '%s WEDGED -> %s\n' "$(ts)" "$dump" >> "$EVENTS_LOG"
logger -t bt-wedge-watch "BT adapter gone from the USB bus; dump: $dump"
notify-send -a bt-wedge-watch -i blueman -u critical "蓝牙适配器从 USB 总线消失" \
    "内置 MT7922 蓝牙锁死，带内无法恢复。需：关机 → 拔电源 → 长按电源键 30-60s → 开机。现场已存 ${dump}"
exit 0
