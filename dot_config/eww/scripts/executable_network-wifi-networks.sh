#!/bin/bash
# Called by defpoll/deflisten. Emits a SINGLE root (box ...) yuck element listing
# available Wi-Fi networks (eww `literal` needs exactly one root).
# Each row: [connected dot] SSID .......... [lock] [signal]

source "$(dirname "$0")/network-common.sh"

if ! nmcli radio wifi 2>/dev/null | grep -q "enabled"; then
    echo "(box :class \"wifi-list\" :orientation \"v\" (label :class \"wifi-off-hint\" :xalign 0 :text \"无线网已关闭\"))"
    exit 0
fi

connected_ssid=$(real_wifi_conns | head -1 | cut -d: -f1)

# "Connecting" state arrives via a temp file written by wifi-connect.sh — NOT an
# `eww get`. A defpoll script calling back into eww deadlocks the GTK main thread
# (the popup freezes: clicks die, window won't close). The age guard lets an
# orphaned file (connect killed with -9) expire instead of pinning a row at
# "连接中…" forever (the connect timeout is 30s).
connecting=""
_cf=/tmp/eww-wifi-connecting
if [ -f "$_cf" ]; then
    _age=$(( $(date +%s) - $(stat -c %Y "$_cf" 2>/dev/null || echo 0) ))
    [ "$_age" -lt 40 ] && connecting=$(cat "$_cf" 2>/dev/null)
fi

rows=""
while IFS=':' read -r in_use ssid signal security; do
    [ -z "$ssid" ] && continue

    if [ "${signal:-0}" -ge 75 ]; then sig="󰤨"
    elif [ "${signal:-0}" -ge 50 ]; then sig="󰤥"
    elif [ "${signal:-0}" -ge 25 ]; then sig="󰤢"
    else sig="󰤟"; fi

    lock="󰤾"
    secured=0
    case "$security" in *WPA*|*WEP*|*802*) lock="󰌾"; secured=1 ;; esac

    if [ "$ssid" = "$connected_ssid" ]; then
        dot="(box :class \"wifi-dot wifi-dot-on\" :halign \"center\" :valign \"center\")"
        rowcls="wifi-network connected"
    elif [ -n "$connecting" ] && [ "$ssid" = "$connecting" ]; then
        dot="(box :class \"wifi-dot\" :halign \"center\" :valign \"center\")"
        rowcls="wifi-network connecting"
    else
        dot="(box :class \"wifi-dot\" :halign \"center\" :valign \"center\")"
        rowcls="wifi-network"
    fi

    e_ssid=$(printf '%s' "$ssid" | sed -e 's/"/\\"/g')

    if [ -n "$connecting" ] && [ "$ssid" = "$connecting" ]; then
        tailw="(box :class \"wifi-tail\" :orientation \"h\" :spacing 8 :valign \"center\" (label :class \"wifi-signal\" :text \"连接中…\"))"
    else
        if [ "$secured" -eq 1 ]; then lockw=" (label :class \"wifi-lock\" :halign \"center\" :valign \"center\" :text \"$lock\")"; else lockw=""; fi
        tailw="(box :class \"wifi-tail\" :orientation \"h\" :spacing 8 :valign \"center\" (box :class \"wifi-lock-slot\" :orientation \"h\" :halign \"center\" :valign \"center\"${lockw}) (box :class \"wifi-signal-slot\" :orientation \"h\" :halign \"center\" :valign \"center\" (label :class \"wifi-signal\" :halign \"center\" :valign \"center\" :text \"${sig}\")))"
    fi

    rows="${rows}(button :class \"${rowcls}\" :onclick \"~/.config/eww/scripts/wifi-connect.sh '${e_ssid}'\""
    rows="${rows}(box :class \"wifi-row\" :orientation \"h\" :spacing 12 :valign \"center\" :space-evenly false"
    rows="${rows}(box :class \"wifi-rail\" :orientation \"h\" :halign \"center\" :valign \"center\" ${dot})"
    rows="${rows}(label :class \"wifi-ssid\" :xalign 0 :hexpand true :limit-width 16 :text \"${e_ssid}\")"
    rows="${rows}${tailw}))"
done < <(nmcli -t -f IN-USE,SSID,SIGNAL,SECURITY device wifi list --rescan no 2>/dev/null | awk -F: 'NF>=2 && $2!="" && !seen[$2]++' | head -6)

if [ -z "$rows" ]; then
    rows="(label :class \"wifi-off-hint\" :xalign 0 :text \"未发现网络\")"
fi
echo "(box :class \"wifi-list\" :orientation \"v\" :spacing 2 ${rows})"