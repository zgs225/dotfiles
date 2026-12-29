#!/usr/bin/env python3
"""esc-blank.py — ESC/idle panel blanking on the lock screen.

Started by lock.sh for the lifetime of i3lock (it exits when its parent dies),
so it can never blank the screen in an unlocked session.

Why a watcher instead of an i3lock option
-----------------------------------------
i3lock-color 2.13 is based on i3lock 2.13, which *removed* DPMS support: the
classic "-d/--dpms: ESC (or backspace) with an empty password buffer turns the
monitors off" behaviour is gone and upstream refuses to readd it ("DPMS support
has been removed from i3lock").

Why XInput2 raw events
----------------------
While locked, i3lock holds an *active* keyboard grab, so key events are
delivered to i3lock only — a normal X client never sees the ESC, and i3's
bindsym grabs / xdotool / xinput do not either. XI2 *raw* events are generated
at the device layer and are exempt from grabs, so XI_RawKeyPress on the root
window still reports every key i3lock swallows. Verified on this machine
against a real i3lock grab: RawKeyPress detail=9 / keysym=Escape arrives.

Behaviour (state machine: esc_blank_state.LockDisplay)
-------------------------------------------------------
* ESC press on a lit lock screen -> ``xset dpms force off`` (independent
  subprocess) and stay dark until the next input.
* Any input on a dark lock screen only *wakes* it (X already woke the DPMS
  panel before delivering the raw event): it never re-blanks.  An ESC
  release never changes state, so the release/repeat tail of the press that
  blanked the panel cannot flip it straight back.
* While keepawake holds the screen on (state file ``active=1, screen=1``),
  manual lock auto-blanks after ``LOCK_BLANK_SEC`` idle seconds (default
  30; ``0`` = immediately due).  The state file is re-read on every check —
  read-only, never written, no shell fork.

Long-connection hygiene: this client issues *no* request/reply round-trip
after setup (DPMS goes through a separate ``xset`` process, the keepawake
state is a plain file read) — python-xlib is known to desync its
request/reply matching over a long session, and a wedged watcher would
silently lose the feature.

Test seams (env): ``ESC_BLANK_XSET`` (xset path, default ``xset``),
``ESC_BLANK_KA_STATE`` (keepawake state path override),
``LOCK_BLANK_SEC`` (idle blank seconds; invalid/negative falls back to 30).

Tested with a /dev/uinput virtual keyboard (real input path, so the DPMS wake
behaves exactly like a physical key) against i3lock -n, plus SIGTERM/SIGKILL
of lock.sh to confirm the watcher never outlives the lock.
"""

import ctypes
import datetime
import os
import select
import signal
import struct
import subprocess
import sys
import time

# lock.sh runs this script by path; make the sibling state module importable
# regardless of the caller's cwd / PYTHONPATH.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from Xlib import XK, display
from Xlib.ext import xinput

from esc_blank_state import LockDisplay


def log(msg):
    now = datetime.datetime.now()
    stamp = now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}"
    print(f"{stamp} esc-blank: {msg}", file=sys.stderr, flush=True)


def die_with_parent():
    """Leave with lock.sh — a stale watcher would blank the screen on every
    ESC in a normal session."""
    pr_set_pdeathsig = 1
    try:
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(pr_set_pdeathsig, signal.SIGTERM)
    except OSError as exc:  # pragma: no cover — odd libc
        log(f"prctl(PDEATHSIG) failed: {exc}")
    if os.getppid() == 1:  # parent vanished before prctl took effect
        sys.exit(0)


def parse_blank_sec(raw):
    """LOCK_BLANK_SEC: default 30; invalid/negative -> 30; 0 allowed."""
    if raw is None or raw == "":
        return 30.0
    try:
        value = float(raw)
    except (TypeError, ValueError):
        return 30.0
    if value != value or value in (float("inf"), float("-inf")) or value < 0:
        return 30.0
    return value


def ka_state_path():
    """Keepawake state file: ESC_BLANK_KA_STATE override, else the
    ${XDG_RUNTIME_DIR:-/run/user/$UID}/keepawake/state default."""
    override = os.environ.get("ESC_BLANK_KA_STATE")
    if override:
        return override
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return os.path.join(runtime, "keepawake", "state")


def auto_blank_enabled(state_path=None):
    """True iff keepawake is holding the screen on (active=1 and screen=1).

    Read-only plain-file parse (``key=value`` lines); a missing/corrupt
    file or missing keys reads as disabled.  Never writes the file and
    never forks a shell.
    """
    path = state_path or ka_state_path()
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            fields = {}
            for line in fh:
                key, sep, value = line.partition("=")
                if sep:
                    fields[key.strip()] = value.strip()
    except OSError:
        return False
    return fields.get("active") == "1" and fields.get("screen") == "1"


def make_force_off(xset_path=None):
    """DPMS off via an independent ``xset`` subprocess (no request/reply
    round-trip on this client's long-lived connection)."""
    xset = xset_path or os.environ.get("ESC_BLANK_XSET") or "xset"

    def force_off():
        try:
            return subprocess.run(
                [xset, "dpms", "force", "off"],
                capture_output=True,
                timeout=5,
            ).returncode == 0
        except (OSError, subprocess.SubprocessError):
            return False

    return force_off


def event_deviceid(ev):
    """Source deviceid of an XI2 raw event.

    python-xlib registers DeviceEventData parsing only for the *non-raw*
    evtypes (KeyPress/ButtonPress/Motion/...), so a Raw* GenericEvent
    arrives as opaque ``ev.data`` bytes in the XI2 wire layout:
    ``deviceid`` (CARD16) at offset 0, ``detail`` (keycode/button) at
    offset 6.  Fall back to structured attrs if a future python-xlib
    starts parsing raw events.
    """
    for attr in ("deviceid", "sourceid"):
        value = getattr(ev, attr, None)
        if isinstance(value, int):
            return value
    data = getattr(ev, "data", b"") or b""
    try:
        raw = bytes(data)
    except Exception:
        return 0
    if len(raw) >= 2:
        return struct.unpack_from("<H", raw, 0)[0]
    return 0


def event_code(ev):
    """Keycode/button detail of an XI2 raw event (CARD32 at data offset 6)."""
    for attr in ("detail", "code"):
        value = getattr(ev, attr, None)
        if isinstance(value, int):
            return value
    data = getattr(ev, "data", b"") or b""
    try:
        raw = bytes(data)
    except Exception:
        return 0
    if len(raw) >= 10:
        return struct.unpack_from("<I", raw, 6)[0]
    return 0


def main():
    die_with_parent()

    dsp = display.Display()
    if not dsp.has_extension("XInputExtension"):
        log("no XInputExtension on this server — ESC blanking disabled")
        return 0
    # python-xlib initialises every extension the server advertises at connect
    # time, so the XI2 request helpers are already registered.
    info = dsp.query_extension("XInputExtension")

    root = dsp.screen().root
    root.xinput_select_events([(
        xinput.AllDevices,
        xinput.RawKeyPressMask
        | xinput.RawKeyReleaseMask
        | xinput.RawButtonPressMask
        | xinput.RawMotionMask,
    )])
    dsp.sync()

    # Every keycode currently bound to Escape (keyd/layout changes included).
    escape_codes = {
        code for code in range(8, 256)
        if dsp.keycode_to_keysym(code, 0) == XK.XK_Escape
    }

    state_path = ka_state_path()
    lock_display = LockDisplay(
        make_force_off(),
        blank_sec=parse_blank_sec(os.environ.get("LOCK_BLANK_SEC")),
        auto_blank_enabled=lambda: auto_blank_enabled(state_path),
        log=log,
        clock=time.monotonic,
    )

    log(f"watching for ESC (escape keycodes: {sorted(escape_codes)}); "
        f"blank_sec={lock_display.blank_sec:g} ka_state={state_path}")

    fds = [dsp.fileno()]
    while True:
        timeout = lock_display.next_timeout()
        if timeout is None:
            wait = 1.0  # poll so keepawake state changes are noticed
        else:
            wait = min(1.0, timeout)
        try:
            select.select(fds, [], [], wait)
        except InterruptedError:
            pass

        while dsp.pending_events():
            ev = dsp.next_event()
            if ev.__class__.__name__ != "GenericEvent":
                continue
            if ev.extension != info.major_opcode:
                continue

            deviceid = event_deviceid(ev)
            code = event_code(ev)
            now = time.monotonic()
            if ev.evtype == xinput.RawKeyPress:
                lock_display.handle(
                    "key_press", deviceid=deviceid, code=code,
                    is_escape=code in escape_codes, now=now)
            elif ev.evtype == xinput.RawKeyRelease:
                lock_display.handle(
                    "key_release", deviceid=deviceid, code=code,
                    is_escape=code in escape_codes, now=now)
            elif ev.evtype == xinput.RawButtonPress:
                lock_display.handle(
                    "button_press", deviceid=deviceid, code=code,
                    is_escape=False, now=now)
            elif ev.evtype == xinput.RawMotion:
                lock_display.handle(
                    "motion", deviceid=deviceid, code=code,
                    is_escape=False, now=now)
            # Any other evtype: ignored — never clear display state.

        lock_display.tick()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(0)
