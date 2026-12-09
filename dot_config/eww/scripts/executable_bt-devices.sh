#!/bin/bash
# Called by defpoll bt_devices. Emits a SINGLE root (box ...) yuck element
# listing known Bluetooth devices with per-device actions (eww `literal`
# needs exactly one root).
# Each row: [type icon] name / status .......... [connect|disconnect|pair] [forget]
# States: Connected / Paired (bond valid, not connected) / Stale (Trusted
# leftover but bond lost — phone still bonded, needs repair pair) / Not paired.

esc() { printf '%s' "$1" | sed -e 's/"/\\"/g'; }

# bluetoothctl BLOCKS indefinitely when no controller exists (measured
# 2026-12-09: `bluetoothctl show` still hanging after 3 s with no output), so
# every call below goes through a bounded wrapper — an unbounded one freezes
# the 2 s defpoll and with it the bar.
bctl() { timeout 3 bluetoothctl "$@" 2>/dev/null; }

# No hci device at all = the MediaTek radio fell off the USB bus (see
# eos-bootstrap docs/runbook.md "Bluetooth disappears"). Reporting that as
# "蓝牙已关闭" hides the only actionable fact (power drain needed), and without
# this branch the check below would be a 3 s hang on every poll.
if ! compgen -G '/sys/class/bluetooth/hci*' >/dev/null; then
    echo "(box :class \"bt-list\" :orientation \"v\" (label :class \"bt-hint\" :xalign 0 :text \"蓝牙适配器未出现（USB 层卡死，需断电泄放）\"))"
    exit 0
fi

if ! bctl show | grep -q "Powered: yes"; then
    echo "(box :class \"bt-list\" :orientation \"v\" (label :class \"bt-hint\" :xalign 0 :text \"蓝牙已关闭\"))"
    exit 0
fi

# Devices only show up in `bluetoothctl devices` while a discovery session is
# running (BlueZ drops unpaired devices when the discovering client exits).
# Hold a scan open for as long as the popup is visible, stop it afterwards.
if wmctrl -l 2>/dev/null | grep -q 'Eww - bluetooth-popup'; then
    ~/.config/eww/scripts/bt-scan.sh on
else
    ~/.config/eww/scripts/bt-scan.sh off
fi

paired_rows=""
other_rows=""
while read -r _ mac name; do
    case "$mac" in *:*) ;; *) continue ;; esac
    # Skip unnamed devices — BlueZ substitutes the MAC as name, pure noise.
    [ -z "$name" ] || [ "$name" = "$(printf '%s' "$mac" | tr ':' '-')" ] && continue

    info=$(bctl info "$mac")
    connected=0; paired=0; trusted=0
    echo "$info" | grep -q "Connected: yes" && connected=1
    # Bonded covers LE-only devices where BlueZ reports Bonded without Paired.
    echo "$info" | grep -qE "(Paired|Bonded): yes" && paired=1
    echo "$info" | grep -q "Trusted: yes" && trusted=1
    icon_name=$(echo "$info" | awk -F': ' '/Icon: / {print $2; exit}')

    case "$icon_name" in
        audio-headphones)       dev_icon="󰋋" ;;
        audio-headset)          dev_icon="󰋎" ;;
        audio-card)             dev_icon="󰓃" ;;
        audio-input-microphone) dev_icon="󰍬" ;;
        input-keyboard)         dev_icon="󰌌" ;;
        input-mouse)            dev_icon="󰍽" ;;
        input-gaming)           dev_icon="󰊴" ;;
        input-tablet)           dev_icon="󰓶" ;;
        phone|modem)            dev_icon="󰄜" ;;
        computer|display)       dev_icon="󰍹" ;;
        camera-photo)           dev_icon="󰄀" ;;
        camera-video)           dev_icon="󰕧" ;;
        printer)                dev_icon="󰐪" ;;
        scanner)                dev_icon="󰐫" ;;
        *)                      dev_icon="󰂯" ;;
    esac

    if [ "$connected" -eq 1 ]; then
        rowcls="bt-device connected"
        primary_tip="断开"; primary_act="disconnect"
    elif [ "$paired" -eq 1 ]; then
        rowcls="bt-device"
        primary_tip="连接"; primary_act="connect"
    elif [ "$trusted" -eq 1 ]; then
        rowcls="bt-device stale"
        primary_tip="连接"; primary_act="connect"
    else
        rowcls="bt-device"
        primary_tip="配对"; primary_act="pair"
    fi

    battery_pct=""
    case "$icon_name" in
        phone|modem|computer|display) ;;
        *) battery_pct=$(echo "$info" | grep -oP 'Battery Percentage:.*\(\K\d+' | head -1) ;;
    esac

    e_name=$(esc "$name")

    row="(eventbox :class \"${rowcls}\" :cursor \"pointer\""
    row="${row} :onclick \"~/.config/eww/scripts/bt-action.sh ${primary_act} ${mac}\""
    row="${row}(box :orientation \"h\" :spacing 10 :valign \"center\" :space-evenly false"
    row="${row}(label :class \"bt-dev-icon\" :text \"${dev_icon}\")"
    row="${row}(label :class \"bt-dev-name\" :xalign 0 :limit-width 16 :hexpand true :text \"${e_name}\")"
    if [ -n "$battery_pct" ]; then
        row="${row}(label :class \"bt-battery\" :text \"${battery_pct}%\")"
    fi
    row="${row}(button :class \"bt-act bt-danger\" :tooltip \"忘记\""
    row="${row} :onclick \"~/.config/eww/scripts/bt-action.sh forget ${mac}\""
    row="${row}(label :class \"bt-act-icon\" :text \"󰆴\"))))"

    if [ "$connected" -eq 1 ] || [ "$paired" -eq 1 ] || [ "$trusted" -eq 1 ]; then
        paired_rows="${paired_rows}${row}"
    else
        other_rows="${other_rows}${row}"
    fi
done < <(bctl devices)

rows=""
if [ -n "$paired_rows" ]; then
    rows="${rows}${paired_rows}"
fi
if [ -n "$other_rows" ]; then
    rows="${rows}${other_rows}"
fi

if [ -z "$rows" ]; then
    if bctl show | grep -q "Discovering: yes"; then
        rows="(label :class \"bt-hint\" :xalign 0 :text \"扫描中…\")"
    else
        rows="(label :class \"bt-hint\" :xalign 0 :text \"未发现设备\")"
    fi
fi
echo "(box :class \"bt-list\" :orientation \"v\" :spacing 2 ${rows})"
