"""Keep-awake collector (常亮).

Replaces nothing — the whole switch is new — but follows the same rule as every
other collector here: one topic, one JSON object, pure file reads, no blocking
subprocesses in the loop.

Source of truth is the engine's state file, written by
``~/.config/eww/scripts/keepawake.py``::

    ${XDG_RUNTIME_DIR:-/run/user/$UID}/keepawake/state

Self-healing: ``active`` is reported as ``"0"`` when the recorded holder pid is
dead (crash, suspend, external kill) even if the file still says ``1``, so the
bar never shows a stale "常亮" after the session really lost its inhibitor.

Emits (all values strings, eww compares strings)::

  {"active","preset","icon","label","detail","screen","sleep","lid","lid_ok"}

`icon` is the resolved bar glyph (off / solid cup = 无限期 / hollow cup = 定时).
No `remaining`/`until`: the bar shows the icon only, so nothing here changes
once per second — the topic only moves when the session does, and `deflisten`
stays silent in between. The countdown is rendered by the rofi menu from
`keepawake status --json`.

``lid_ok`` probes ``/usr/local/sbin/lid-watchdog`` for the forced-suspend
command line (``--check-inhibitors=no``) and is cached for 60s — deploy the
change and the UI follows within a minute.
"""
from __future__ import annotations

import json
import os
import time

from framework import PollCollector, collector

# Bar glyphs. The font has no literal half-filled cup: "timed" uses the
# hollow silhouette of the same cup (solid = 无限期, hollow = 定时, zz = 关闭).
ICON_ON = os.environ.get("KEEPAWAKE_ICON_ON") or "\U000f0176"        # nf-md-coffee
ICON_TIMED = os.environ.get("KEEPAWAKE_ICON_TIMED") or "\U000f06ca"  # nf-md-coffee_outline
ICON_OFF = os.environ.get("KEEPAWAKE_ICON_OFF") or "\U000f04b2"      # nf-md-power_sleep
LABEL = "常亮"

LID_WATCHDOG = "/usr/local/sbin/lid-watchdog"
LID_CACHE_SEC = 60.0

_state_path = None


def state_path() -> str:
    """Resolved lazily so a test can set KEEPAWAKE_DIR after import."""
    global _state_path
    if _state_path is None:
        base = (os.environ.get("XDG_RUNTIME_DIR")
                or "/run/user/%d" % os.getuid())
        directory = os.environ.get("KEEPAWAKE_DIR") or os.path.join(base, "keepawake")
        _state_path = os.path.join(directory, "state")
    return _state_path


def read_state() -> dict:
    """key=value file -> dict of strings; missing file == engine off."""
    st: dict[str, str] = {}
    try:
        with open(state_path(), "rb") as f:
            text = f.read().decode("ascii", "replace")
    except OSError:
        return st
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        if sep:
            st[key.strip()] = value.strip()
    return st


def alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def as_int(value: str, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


_lid_cache: tuple[str, float] = ("0", 0.0)


def lid_ok() -> str:
    """1 iff the deployed lid-watchdog forces suspend past inhibitor locks.

    Since 2026-12-10 that path runs `systemctl suspend --check-inhibitors=no`,
    so this switch's `sleep` lock can no longer wedge a lid close (it once
    could: 997 denials over 3h04m with the machine awake behind a closed lid).
    """
    global _lid_cache
    value, stamp = _lid_cache
    now = time.time()
    if stamp and now - stamp < LID_CACHE_SEC:
        return value
    try:
        with open(LID_WATCHDOG, "rb") as f:
            value = "1" if b"--check-inhibitors=no" in f.read() else "0"
    except OSError:
        value = "0"
    _lid_cache = (value, now)
    return value


def fmt_remaining(seconds: float) -> str:
    """M:SS below an hour, H:MM:SS above; never negative.

    Kept for parity with the engine's `status --json`; the collector itself no
    longer publishes a countdown (the bar is icon-only, the rofi menu shows it).
    """
    secs = max(0, int(seconds))
    hours, rest = divmod(secs, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return "%d:%02d:%02d" % (hours, minutes, secs)
    return "%d:%02d" % (minutes, secs)


def detail(screen: bool, sleep: bool) -> str:
    parts = ["不锁屏"]           # implied whenever active
    if screen:
        parts.append("不熄屏")
    if sleep:
        parts.append("不睡眠")
    return " · ".join(parts)


@collector
class KeepAwake(PollCollector):
    name = "keepawake"
    topics = ("keepawake",)
    interval = 1.0

    async def collect(self):
        st = read_state()
        holder = as_int(st.get("holder_pid", "0"))
        active = st.get("active") == "1" and alive(holder)
        deadline = as_int(st.get("deadline", "0"))
        screen = active and st.get("screen") == "1"
        sleep = active and st.get("sleep") == "1"

        # Icon-only bar: one resolved glyph, and deliberately no `remaining` /
        # `until` — a per-second countdown here would rewrite the topic every
        # second just to feed a label that no longer exists. The countdown is
        # read from `keepawake status --json` by the rofi menu.
        if not active:
            icon = ICON_OFF
        else:
            icon = ICON_ON if deadline == 0 else ICON_TIMED

        payload = {
            "active": "1" if active else "0",
            "preset": st.get("preset") or "full",
            "icon": icon,
            "label": LABEL,
            "detail": detail(screen, sleep) if active else "",
            "screen": "1" if screen else "0",
            "sleep": "1" if sleep else "0",
            "lid": "1" if active and st.get("lid") == "1" else "0",
            "lid_ok": lid_ok(),
        }
        return {"keepawake": json.dumps(payload, ensure_ascii=False,
                                        separators=(",", ":"))}
