"""keepawake.py — engine for the 常亮 (keep-awake) switch.

Invoked through the POSIX-sh wrapper ``~/.config/eww/scripts/keepawake``.
Everything the switch does is a function of one small state file plus a
``systemd-inhibit`` holder process, so the bar widget, the rofi menu, the i3
launcher and the power-stack services (idle-lock.sh / dpms-auto.sh) all read
the same source of truth::

    ${XDG_RUNTIME_DIR:-/run/user/$UID}/keepawake/
        state          key=value, atomic + flocked (see KEYS below)
        holder.pid     mirror of state.holder_pid (for shell readers)
        display.json   saved `xset q` values, restored verbatim on off
        lock           flock target serialising all mutations

Commands (see the wrapper for the user-facing list)::

    status [--json]  on [--preset P]  off  toggle
    for <dur>  extend <dur>  set k=v[,k=v]  _hold (internal)

Environment overrides (all optional; the verifier drives every path with them):

    KEEPAWAKE_DIR        state directory (default as above)
    KEEPAWAKE_AC_PATH    /sys/class/power_supply/AC0/online
    KEEPAWAKE_BAT_PATH   /sys/class/power_supply/BAT0 (capacity + status)
    KEEPAWAKE_BAT_MIN    battery floor in percent (default 15)
    KEEPAWAKE_WARN_SEC   pre-deadline heads-up in seconds (default 60, 0 = off)
    KEEPAWAKE_INHIBIT    systemd-inhibit
    KEEPAWAKE_XSET       xset
    KEEPAWAKE_NOTIFY     notify-send
    KEEPAWAKE_EWW        eww
    KEEPAWAKE_SYSTEMCTL  systemctl (test seam for the USR1 service poke)
    KEEPAWAKE_NO_NOTIFY  "1" = never notify
    KEEPAWAKE_NO_EWW     "1" = never call eww
    KEEPAWAKE_ICON_ON / _TIMED / _OFF   Nerd Font bar glyphs

Test hook: ``KEEPAWAKE_NO_INHIBIT=1`` spawns the holder as a plain python
process (``keepawake.py _hold``) instead of wrapping it in systemd-inhibit, so
the deadline/battery paths can be exercised without a session bus. Production
always goes through systemd-inhibit.

Linux only (flock, sysfs, X11 `xset`).
"""
from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time

# ── paths & environment ─────────────────────────────────────────────────────
# This runs from eww onclicks, i3 binds, rofi and a 1s holder loop: no argparse,
# no imports beyond the stdlib, every external command overridable.

ENV = os.environ


def _runtime_base() -> str:
    return ENV.get("XDG_RUNTIME_DIR") or "/run/user/%d" % os.getuid()


DIR = ENV.get("KEEPAWAKE_DIR") or os.path.join(_runtime_base(), "keepawake")
STATE_PATH = os.path.join(DIR, "state")
LOCK_PATH = os.path.join(DIR, "lock")
HOLDER_PID_PATH = os.path.join(DIR, "holder.pid")
DISPLAY_PATH = os.path.join(DIR, "display.json")

AC_PATH = ENV.get("KEEPAWAKE_AC_PATH") or "/sys/class/power_supply/AC0/online"
BAT_PATH = ENV.get("KEEPAWAKE_BAT_PATH") or "/sys/class/power_supply/BAT0"
try:
    BAT_MIN = int(ENV.get("KEEPAWAKE_BAT_MIN") or 15)
except ValueError:
    BAT_MIN = 15

# Pre-deadline heads-up. Read once at holder start; the holder is respawned on
# every axis/preset/deadline change, so a new session re-arms it naturally.
try:
    WARN_SEC = int(ENV.get("KEEPAWAKE_WARN_SEC") or 60)
except ValueError:
    WARN_SEC = 60
WARN_TIMEOUT_MS = 8000      # overrides dunstrc's 5s in [urgency_normal]

INHIBIT = ENV.get("KEEPAWAKE_INHIBIT") or "systemd-inhibit"
XSET = ENV.get("KEEPAWAKE_XSET") or "xset"
NOTIFY = ENV.get("KEEPAWAKE_NOTIFY") or "notify-send"
EWW = ENV.get("KEEPAWAKE_EWW") or "eww"
SYSTEMCTL = ENV.get("KEEPAWAKE_SYSTEMCTL") or "systemctl"

NO_NOTIFY = ENV.get("KEEPAWAKE_NO_NOTIFY") == "1"
NO_EWW = ENV.get("KEEPAWAKE_NO_EWW") == "1"
NO_INHIBIT = ENV.get("KEEPAWAKE_NO_INHIBIT") == "1"

# Bar glyphs, resolved per state by bar_icon(). The font has no literal
# half-filled cup, so "timed" uses the hollow silhouette of the same cup:
# solid cup = 无限期, hollow cup = 定时, zz = 关闭。
# (Codepoints verified against /usr/share/fonts/TTF/SymbolsNerdFont-Regular.ttf.)
ICON_ON = ENV.get("KEEPAWAKE_ICON_ON") or "\U000f0176"        # nf-md-coffee
ICON_TIMED = ENV.get("KEEPAWAKE_ICON_TIMED") or "\U000f06ca"  # nf-md-coffee_outline
ICON_OFF = ENV.get("KEEPAWAKE_ICON_OFF") or "\U000f04b2"      # nf-md-power_sleep

SELF = os.path.abspath(__file__)
PYTHON = sys.executable or "/usr/bin/python3"

# preset -> (screen, sleep, lid)
PRESETS = {"full": (1, 1, 1), "noscreen": (0, 1, 1), "lockonly": (0, 0, 0)}
AXIS_KEYS = ("screen", "sleep", "lid")
INT_KEYS = ("active", "gen", "deadline", "screen", "sleep", "lid", "holder_pid", "since", "locked", "lock_pid")
# Written in this exact order — readers do not care, diffs do.
KEYS = ("active", "gen", "preset", "deadline", "screen", "sleep", "lid",
        "holder_pid", "since", "reason", "locked", "lock_pid")

USAGE = """usage: keepawake status [--json]
       keepawake on [--preset full|noscreen|lockonly]
       keepawake off
       keepawake toggle
       keepawake for <dur>          (e.g. 30m, 1h30m, 0 = indefinite)
       keepawake extend <dur>
       keepawake set k=v[,k=v]      (k in screen,sleep,lid,preset)"""


def warn(msg: str) -> None:
    """Diagnostics go to stderr — `status --json` owns stdout."""
    sys.stderr.write("keepawake: %s\n" % msg)


# ── tiny process helpers ────────────────────────────────────────────────────
# Never raise: a missing/failing xset, eww, notify-send or systemctl must not
# abort a state change. 2s cap — this is not the ewwstate event loop, so a
# blocking subprocess.run is acceptable here.

def run(argv: list[str], timeout: float = 2.0) -> bool:
    try:
        subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=timeout, check=False)
        return True
    except (OSError, subprocess.SubprocessError) as exc:
        warn("failed: %s (%s)" % (" ".join(argv), exc))
        return False


def run_out(argv: list[str], timeout: float = 2.0) -> str:
    try:
        res = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=timeout, check=False)
        return res.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError) as exc:
        warn("failed: %s (%s)" % (" ".join(argv), exc))
        return ""


def read_file(path: str, default: str = "") -> str:
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True          # exists, owned by someone else
    except OSError:
        return False
    return True


def kill_pid(pid: int) -> None:
    if pid <= 0 or pid == os.getpid():
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass                 # ESRCH: already gone


# ── state read/write (atomic, flocked) ──────────────────────────────────────

DEFAULT_STATE = {
    "active": 0, "gen": 0, "preset": "full", "deadline": 0,
    "screen": 0, "sleep": 0, "lid": 0, "holder_pid": 0, "since": 0, "reason": "", "locked": 0, "lock_pid": 0,
}


def ensure_dir() -> bool:
    try:
        os.makedirs(DIR, exist_ok=True)
        return True
    except OSError as exc:
        warn("cannot create %s (%s)" % (DIR, exc))
        return False


def atomic_write(path: str, text: str) -> None:
    """mkstemp in the same dir + write + fchmod + rename (never a torn read)."""
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".", prefix=".tmp.")
    try:
        os.fchmod(fd, 0o600)
        data = text.encode("ascii", "replace")
        while data:
            data = data[os.write(fd, data):]
    finally:
        os.close(fd)
    os.replace(tmp, path)


def read_state() -> dict:
    """Missing file == all defaults (engine off)."""
    st = dict(DEFAULT_STATE)
    try:
        with open(STATE_PATH, "rb") as f:
            text = f.read().decode("ascii", "replace")
    except OSError:
        return st
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        key = key.strip()
        if not sep or key not in st:
            continue
        value = value.strip()
        if key in INT_KEYS:
            try:
                st[key] = int(value)
            except ValueError:
                continue
        else:
            st[key] = value
    if st["preset"] not in PRESETS:
        st["preset"] = "full"
    return st


def write_state(st: dict) -> None:
    ensure_dir()
    body = "".join("%s=%s\n" % (key, st.get(key, "")) for key in KEYS)
    atomic_write(STATE_PATH, body)


def write_pid_mirror(pid: int) -> None:
    try:
        ensure_dir()
        atomic_write(HOLDER_PID_PATH, "%d\n" % pid)
    except OSError as exc:
        warn("cannot write holder.pid (%s)" % exc)


@contextlib.contextmanager
def locked():
    """Serialize all mutations on <dir>/lock: non-blocking, ~2s of retries."""
    fh = None
    if ensure_dir():
        try:
            fh = open(LOCK_PATH, "a+")
        except OSError as exc:
            warn("lock unavailable (%s); continuing unlocked" % exc)
    if fh is None:
        yield
        return
    deadline = time.time() + 2.0
    got = False
    while True:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            got = True
            break
        except OSError:
            if time.time() >= deadline:
                break
            time.sleep(0.05)
    if not got:
        warn("lock busy for 2s; continuing unlocked")
    try:
        yield
    finally:
        try:
            fh.close()        # closing the fd releases the flock
        except OSError:
            pass


# ── durations & formatting ──────────────────────────────────────────────────

_DUR_PART = re.compile(r"(\d+)([smh])", re.IGNORECASE)
_UNITS = {"s": 1, "m": 60, "h": 3600}


def parse_duration(text: str):
    """``<int><s|m|h>`` or combos (``1h30m``, ``90m``); bare int = seconds.

    ``0`` means "indefinite" and returns 0. Returns None on a usage error.
    """
    text = (text or "").strip().lower()
    if not text:
        return None
    if text.isdigit():
        return int(text)
    total = 0
    pos = 0
    matched = False
    while pos < len(text):
        part = _DUR_PART.match(text, pos)
        if not part:
            # Any unconsumed text is junk: "1x", "1h 30", "1h30" (bare tail).
            return None if text[pos:].strip() else total
        matched = True
        total += int(part.group(1)) * _UNITS[part.group(2).lower()]
        pos = part.end()
    if not matched:
        return None
    return total


def fmt_hms(seconds: float) -> str:
    """M:SS below an hour, H:MM:SS above; clamped at 0:00."""
    secs = max(0, int(seconds))
    hours, rest = divmod(secs, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return "%d:%02d:%02d" % (hours, minutes, secs)
    return "%d:%02d" % (minutes, secs)


def remaining_str(st: dict, live: bool) -> str:
    if st["active"] != 1 or not live:
        return ""
    if st["deadline"] == 0:
        return "∞"
    return fmt_hms(st["deadline"] - time.time())


def until_str(st: dict, live: bool) -> str:
    if st["active"] != 1 or not live or st["deadline"] == 0:
        return ""
    return time.strftime("%H:%M", time.localtime(st["deadline"]))


def detail_str(st: dict) -> str:
    """"不锁屏" is implied whenever we are active; axes add to it."""
    if st["active"] != 1:
        return ""
    parts = ["不锁屏"]
    if st["screen"] == 1:
        parts.append("不熄屏")
    if st["sleep"] == 1:
        parts.append("不睡眠")
    return " · ".join(parts)


def lid_ok() -> str:
    """1 iff the deployed lid-watchdog forces suspend past inhibitor locks.

    Since 2026-12-10 the lid path runs `systemctl suspend
    --check-inhibitors=no`, so this switch's `sleep` lock can no longer wedge
    a lid close. It once did — 997 denials over 3h04m with the machine fully
    awake behind a closed lid, ~50% of the battery (see keepawake.md). The
    probe is therefore the deployed command line, not a marker string.
    """
    try:
        with open("/usr/local/sbin/lid-watchdog", "rb") as f:
            return "1" if b"--check-inhibitors=no" in f.read() else "0"
    except OSError:
        return "0"


def bar_icon(st: dict, active: bool) -> str:
    """The single glyph the bar draws: off / solid cup (∞) / hollow cup (timed)."""
    if not active:
        return ICON_OFF
    return ICON_ON if st["deadline"] == 0 else ICON_TIMED


def build_topic(st: dict, live: bool) -> dict:
    """What the bar needs: no clock-derived field, so the topic only changes
    when the session changes. The countdown lives in the rofi menu."""
    active = st["active"] == 1 and live
    shown = dict(st, active=1 if active else 0)
    return {
        "active": "1" if active else "0",
        "preset": st["preset"],
        "icon": bar_icon(st, active),
        "label": "常亮",
        "detail": detail_str(shown),
        "screen": "1" if active and st["screen"] == 1 else "0",
        "sleep": "1" if active and st["sleep"] == 1 else "0",
        "lid": "1" if active and st["lid"] == 1 else "0",
        "lid_ok": lid_ok(),
    }


def build_payload(st: dict, live: bool) -> dict:
    """`status --json`: the topic plus the clock-derived fields rofi renders."""
    active = st["active"] == 1 and live
    shown = dict(st, active=1 if active else 0)
    payload = build_topic(st, live)
    payload["remaining"] = remaining_str(shown, live)
    payload["until"] = until_str(shown, live)
    return payload


# ── display keep-awake (xset) ───────────────────────────────────────────────

XSET_SCRIPT = [
    ["s", "off"],
    ["s", "reset"],
    ["+dpms"],
    ["dpms", "0", "0", "0"],
    ["dpms", "force", "on"],
]


def parse_xset(out: str) -> dict:
    """Parse `xset q` into the values display.json replays on restore."""
    info = {
        "s_timeout": 600, "s_cycle": 600, "s_blank": 1,
        "dpms": 1, "dpms_standby": 600, "dpms_suspend": 600, "dpms_off": 600,
    }
    m = re.search(r"timeout:\s*(\d+)\s+cycle:\s*(\d+)", out)
    if m:
        info["s_timeout"], info["s_cycle"] = int(m.group(1)), int(m.group(2))
    m = re.search(r"prefer blanking:\s*(yes|no)", out)
    if m:
        info["s_blank"] = 1 if m.group(1) == "yes" else 0
    m = re.search(r"DPMS is\s+(Enabled|Disabled)", out)
    if m:
        info["dpms"] = 1 if m.group(1) == "Enabled" else 0
    m = re.search(r"Standby:\s*(\d+)\s+Suspend:\s*(\d+)\s+Off:\s*(\d+)", out)
    if m:
        info["dpms_standby"] = int(m.group(1))
        info["dpms_suspend"] = int(m.group(2))
        info["dpms_off"] = int(m.group(3))
    return info


def apply_display() -> None:
    """Keep the display awake. A dead X must never abort the state change."""
    if read_state().get("locked", 0) == 1:
        return  # locked: never force-on the lock screen; _lock_exit replays
    if not os.path.exists(DISPLAY_PATH):
        saved = parse_xset(run_out([XSET, "q"]))
        try:
            atomic_write(DISPLAY_PATH, json.dumps(saved, sort_keys=True) + "\n")
        except OSError as exc:
            warn("cannot save display.json (%s)" % exc)
    for args in XSET_SCRIPT:
        run([XSET] + args)


def restore_display() -> None:
    """Replay display.json exactly, then drop it. Never guess."""
    if read_state().get("locked", 0) == 1:
        return  # locked: keep snapshot; _lock_exit restores after unlock
    try:
        with open(DISPLAY_PATH) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        # No snapshot: let dpms-auto re-apply the per-power-source values.
        # --kill-whom=main: the default (all) would also signal udevadm inside
        # the unit cgroup, which reads as an EOF and bounces the service.
        run([SYSTEMCTL, "--user", "kill", "--kill-whom=main", "--signal=USR1",
             "dpms-auto.service"])
        return

    def num(key: str, default: int) -> int:
        try:
            return int(saved.get(key, default))
        except (TypeError, ValueError):
            return default

    run([XSET, "s", str(num("s_timeout", 600)), str(num("s_cycle", 600))])
    run([XSET, "s", "blank" if num("s_blank", 1) else "noblank"])
    run([XSET, "+dpms" if num("dpms", 1) else "-dpms"])
    run([XSET, "dpms", str(num("dpms_standby", 600)),
         str(num("dpms_suspend", 600)), str(num("dpms_off", 600))])
    try:
        os.unlink(DISPLAY_PATH)
    except OSError:
        pass


# ── holder spawn + `_hold` loop ─────────────────────────────────────────────
# The holder is what actually keeps the machine awake: systemd-inhibit blocks
# sleep/idle/lid-switch while it is alive, and the loop enforces the deadline
# and the battery floor.

def spawn_holder() -> int:
    argv = [] if NO_INHIBIT else [
        INHIBIT,
        "--what=sleep:idle:handle-lid-switch",
        "--mode=block",
        "--who=keepawake",
        "--why=keep-awake active",
    ]
    argv += [PYTHON, SELF, "_hold"]
    try:
        proc = subprocess.Popen(
            argv, cwd="/",
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, close_fds=True, start_new_session=True,
        )
    except (OSError, ValueError) as exc:
        warn("cannot spawn holder (%s)" % exc)
        return 0
    return proc.pid


def install_holder(old_pid: int, st: dict) -> dict:
    """Spawn the holder for the already-written state and record its pid."""
    pid = spawn_holder()
    st["holder_pid"] = pid
    write_state(st)
    write_pid_mirror(pid)
    kill_pid(old_pid)
    # Every activation path (on / for / extend / set) lands here, so the power
    # stack never waits for its 30s re-check after the axes changed.
    poke_services()
    return st


def battery_low() -> bool:
    """AC unplugged and the battery is under KEEPAWAKE_BAT_MIN."""
    if read_file(AC_PATH) != "0":
        return False                     # on AC, or AC unknown: do not guess
    cap = read_file(os.path.join(BAT_PATH, "capacity"))
    if not cap.isdigit():
        return False                     # no battery (desktop) or odd driver
    if read_file(os.path.join(BAT_PATH, "status")) in ("Charging", "Full"):
        return False
    return int(cap) < BAT_MIN


def cmd_hold() -> int:
    """Deadline + battery enforcement. Launched only by install_holder()."""
    st0 = read_state()
    gen = st0["gen"]
    # Arm the pre-deadline warning only when there is runway left: a `for 40s`
    # session under a 60s lead must not notify the instant it starts. This also
    # keeps holder respawns quiet — `set`/`extend` start a new holder, and by
    # then the remaining time usually already sits inside the lead window.
    armed = (WARN_SEC > 0 and st0["deadline"] > 0
             and st0["deadline"] - WARN_SEC > time.time())
    last_battery = 0.0

    def on_term(_signum, _frame):
        raise SystemExit(0)              # exit quietly, state is the CLI's job

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    while True:
        time.sleep(1)
        st = read_state()
        # Someone else mutated the state (CLI) or turned it off: the CLI owns
        # that transition, so leave without writing anything.
        if st["active"] != 1 or st["gen"] != gen:
            return 0
        now = time.time()
        # Heads-up first, once per holder, and never in the same tick the
        # session expires (a tiny KEEPAWAKE_WARN_SEC must not double-notify).
        if armed and now < st["deadline"] and now >= st["deadline"] - WARN_SEC:
            armed = False
            notify_warning(st)
        if st["deadline"] > 0 and now >= st["deadline"]:
            with locked():
                warn("deadline reached; turning off")
                do_off("expire")
            return 0
        if now - last_battery >= 15.0:
            last_battery = now
            if st["sleep"] == 1 and battery_low():
                with locked():
                    warn("battery below %d%%; turning off" % BAT_MIN)
                    do_off("battery")
                return 0


# ── reconcile ───────────────────────────────────────────────────────────────

def reconcile() -> bool:
    """active==1 with a dead holder == a lost session (suspend, crash, kill).

    Also self-heals a stale lock: locked==1 whose lock_pid is dead/<=0 is
    cleared (and services poked) without any force-on — if the screen is
    in fact still locked the next _lock_enter will re-assert it, and the
    holder-loss path below (do_off) still runs restore/poke as usual.
    """
    changed = False
    st = read_state()
    if st.get("locked", 0) == 1 and (st.get("lock_pid", 0) <= 0
                                     or not pid_alive(st["lock_pid"])):
        warn("lock pid %s is gone; clearing stale locked state" % st.get("lock_pid", 0))
        st = dict(st, locked=0, lock_pid=0)
        write_state(st)
        st = read_state()
        # Replay only when the desired display is NOT keepawake-screen-on:
        # restoring a deferred display.json is safe (no force on), whereas
        # applying active/screen=1 here could force-on a lock screen if the
        # killed lock.sh left an orphaned i3lock still holding the grab.
        if st["active"] != 1 or st["screen"] != 1:
            restore_display()
        poke_services()
        changed = True
        st = read_state()
    if st["active"] != 1 or pid_alive(st["holder_pid"]):
        return changed
    warn("holder is gone; turning off")
    do_off("lost")
    return True


# ── notifications / eww push / service poke ─────────────────────────────────

def notify(summary: str, body: str = "", urgency: str = "low",
           timeout: int = 0, appname: str = "keepawake", icon: str = "alarm-clock") -> None:
    if NO_NOTIFY:
        return
    argv = [NOTIFY, "-u", urgency]
    if timeout:
        argv += ["-t", str(timeout)]
    if appname:
        argv += ["-a", appname]
    if icon:
        argv += ["-i", icon]
    argv += [summary] + ([body] if body else [])
    run(argv)


def lead_label(seconds: int) -> str:
    """Lead time as it reads in the title: "1 分钟" / "45 秒"."""
    if seconds >= 60 and seconds % 60 == 0:
        return "%d 分钟" % (seconds // 60)
    return "%d 秒" % seconds


def notify_warning(st: dict) -> None:
    """One-shot heads-up before the deadline expires.

    No seconds counter and no bar text: the bar is icon-only and the countdown
    lives in the rofi menu. This notification is for the one case where being
    interrupted actually matters — an unattended "常亮" session is exactly how
    a laptop ends up awake all night.
    """
    body = "%s · 截止 %s\n按 $mod+Shift+p 可延长（+15 分钟）" % (
        detail_str(st),
        time.strftime("%H:%M", time.localtime(st["deadline"])))
    notify("常亮将在 %s后结束" % lead_label(WARN_SEC), body,
           urgency="normal", timeout=WARN_TIMEOUT_MS,
           appname="keepawake", icon="alarm-clock")


def notify_off(reason: str) -> None:
    if reason == "expire":
        notify("常亮已到期，恢复自动锁屏/睡眠", urgency="normal")
    elif reason == "battery":
        notify("电量低，已关闭常亮", urgency="critical")
    else:
        notify("常亮已关闭", urgency="low", timeout=2500)


def push_eww(st: dict) -> None:
    if NO_EWW:
        return
    payload = json.dumps(build_topic(st, pid_alive(st["holder_pid"])),
                         ensure_ascii=False, separators=(",", ":"))
    run([EWW, "update", "keepawake=" + payload])


def poke_services() -> None:
    """Ask the two power loops to re-evaluate now instead of on their 30s tick.

    --kill-whom=main is load-bearing: the default (all) signals every process
    in the unit cgroup, which kills the shell running idle-lock.sh itself
    ("Main process exited, code=killed, status=10/USR1") and burns a systemd
    restart credit on every toggle — five quick toggles would trip
    StartLimitBurst and leave the unit failed. Only the main bash process
    carries the KW_FORCE trap.
    """
    run([SYSTEMCTL, "--user", "kill", "--kill-whom=main", "--signal=USR1",
         "idle-lock.service", "dpms-auto.service"])


# ── commands ────────────────────────────────────────────────────────────────

def do_off(reason: str) -> int:
    """The single "turn it off" path: CLI off/toggle, expire, battery, lost."""
    st = read_state()
    old_pid = st["holder_pid"]
    st = dict(st, active=0, gen=st["gen"] + 1, deadline=0,
              holder_pid=0, reason=reason)
    write_state(st)
    write_pid_mirror(0)
    restore_display()
    poke_services()
    kill_pid(old_pid)
    if reason == "expire":
        notify("常亮已到期，恢复自动锁屏/睡眠", urgency="normal")
    elif reason == "battery":
        notify("电量低，已关闭常亮", urgency="critical")
    else:
        notify("常亮已关闭", urgency="low", timeout=2500)
    push_eww(read_state())
    return 0


def activate(st: dict, preset: str, deadline: int, axes=None, reason: str = "cli") -> int:
    """Write a live session, (re)spawn the holder, apply the display, notify."""
    if axes is None:
        axes = PRESETS[preset]
    screen, sleep_axis, lid = axes
    now = int(time.time())
    old_pid = st["holder_pid"]
    since = st["since"] if (st["active"] == 1 and st["since"]) else now
    new = {
        "active": 1, "gen": st["gen"] + 1, "preset": preset,
        "deadline": int(deadline), "screen": screen, "sleep": sleep_axis,
        "lid": lid, "holder_pid": 0, "since": since, "reason": reason,
        "locked": st.get("locked", 0), "lock_pid": st.get("lock_pid", 0),
    }
    write_state(new)                     # the holder must see its own session first
    install_holder(old_pid, new)
    if screen == 1:
        apply_display()
    else:
        restore_display()                # screen axis off: give X back
    notify("常亮已开启",
           detail_str(new) + " · " + ("∞" if new["deadline"] == 0 else
                                      "剩余 " + fmt_hms(new["deadline"] - time.time())),
           urgency="low", timeout=2500)
    push_eww(new)
    if new["holder_pid"] == 0:
        warn("no holder running; the session will not survive the next command")
        return 1
    return 0


def cmd_on(argv: list[str]) -> int:
    preset = None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--preset", "-p"):
            if i + 1 >= len(argv):
                return usage_error()
            preset = argv[i + 1]
            i += 2
        elif arg.startswith("--preset="):
            preset = arg.split("=", 1)[1]
            i += 1
        else:
            return usage_error()
    st = read_state()
    preset = preset or st["preset"] or "full"
    if preset not in PRESETS:
        return usage_error("unknown preset: %s" % preset)
    # Already exactly this (remembered preset, indefinite): no new gen, no
    # restarted holder.
    if (st["active"] == 1 and st["preset"] == preset and st["deadline"] == 0
            and tuple(st[k] for k in AXIS_KEYS) == PRESETS[preset]
            and pid_alive(st["holder_pid"])):
        push_eww(st)
        return 0
    return activate(st, preset, 0)


def cmd_for(argv: list[str]) -> int:
    if len(argv) != 1:
        return usage_error()
    secs = parse_duration(argv[0])
    if secs is None:
        return usage_error("bad duration: %s" % argv[0])
    st = read_state()
    deadline = 0 if secs == 0 else int(time.time()) + secs
    if st["active"] == 1:
        # "for" implies on but keeps the current axes.
        return activate(st, st["preset"], deadline,
                        axes=tuple(st[k] for k in AXIS_KEYS))
    return activate(st, st["preset"] or "full", deadline)


def cmd_extend(argv: list[str]) -> int:
    if len(argv) != 1:
        return usage_error()
    secs = parse_duration(argv[0])
    if secs is None:
        return usage_error("bad duration: %s" % argv[0])
    st = read_state()
    if st["active"] != 1 or st["deadline"] == 0:
        return 0                         # no-op: inactive, or already indefinite
    old_pid = st["holder_pid"]
    new = dict(st, gen=st["gen"] + 1, deadline=st["deadline"] + secs,
               holder_pid=0, reason="cli")
    write_state(new)
    install_holder(old_pid, new)
    notify("常亮已延长", detail_str(new) + " · 剩余 "
           + fmt_hms(new["deadline"] - time.time()), urgency="low", timeout=2500)
    push_eww(new)
    return 0


def cmd_set(argv: list[str]) -> int:
    if len(argv) != 1:
        return usage_error()
    st = read_state()
    new = dict(st)
    changed = False
    for pair in argv[0].split(","):
        key, sep, value = pair.partition("=")
        key, value = key.strip().lower(), value.strip().lower()
        if not sep or not key:
            return usage_error("bad assignment: %s" % pair)
        if key in AXIS_KEYS:
            if value in ("on", "true"):
                value = "1"
            elif value in ("off", "false"):
                value = "0"
            if value not in ("0", "1"):
                return usage_error("bad value for %s: %s" % (key, value))
            new[key] = int(value)
            changed = changed or st[key] != new[key]
        elif key == "preset":
            if value not in PRESETS:
                return usage_error("unknown preset: %s" % value)
            new["preset"] = value
            new["screen"], new["sleep"], new["lid"] = PRESETS[value]
            changed = True
        else:
            return usage_error("unknown key: %s" % key)
    if not changed:
        push_eww(new)
        return 0
    new["gen"] = st["gen"] + 1
    if new["active"] != 1:
        write_state(new)                 # remembered for the next `on`
        push_eww(new)
        return 0
    old_pid = st["holder_pid"]
    new["holder_pid"] = 0
    write_state(new)
    install_holder(old_pid, new)
    if new["screen"] == 1:
        apply_display()
    else:
        restore_display()
    push_eww(new)
    return 0


def cmd_off(_argv: list[str]) -> int:
    st = read_state()
    if st["active"] != 1 and not pid_alive(st["holder_pid"]):
        # Idempotent: still clean up a stale snapshot, but do not bump gen.
        if os.path.exists(DISPLAY_PATH):
            restore_display()
        push_eww(st)
        return 0
    return do_off("cli")


def cmd_toggle(_argv: list[str]) -> int:
    st = read_state()
    if st["active"] == 1 and pid_alive(st["holder_pid"]):
        return do_off("cli")
    # Reuse the stored axes, not the preset's: `set screen=1` on a noscreen
    # session must not be silently undone by the next bar click.
    if st["active"] == 0 and st["since"]:
        return activate(st, st["preset"], 0,
                        axes=tuple(st[k] for k in AXIS_KEYS))
    return activate(st, st["preset"] or "full", 0)


def _parse_lock_pid(argv: list[str]):
    """Parse ``--pid PID`` for _lock_enter/_lock_exit; None on usage error."""
    pid = None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--pid":
            if i + 1 >= len(argv):
                return None
            pid = argv[i + 1]
            i += 2
        elif arg.startswith("--pid="):
            pid = arg.split("=", 1)[1]
            i += 1
        else:
            return None
    if pid is None:
        return None
    try:
        pid_int = int(pid)
    except ValueError:
        return None
    if str(pid_int) != pid.strip() and not (pid.strip().isdigit()):
        return None
    if pid_int <= 0:
        return None
    return pid_int


def cmd_lock_enter(argv: list[str]) -> int:
    """Internal: the lock screen is up. Only touches locked/lock_pid."""
    pid = _parse_lock_pid(argv)
    if pid is None:
        return usage_error("bad --pid for _lock_enter")
    st = read_state()
    if st.get("locked", 0) == 1 and st.get("lock_pid", 0) == pid:
        return 0
    cur = st.get("lock_pid", 0)
    if st.get("locked", 0) == 1 and cur > 0 and cur != pid and pid_alive(cur):
        warn("lock already held by pid %d; refusing _lock_enter from pid %d" % (cur, pid))
        return 1
    new = dict(st, locked=1, lock_pid=pid)
    write_state(new)
    poke_services()
    return 0


def cmd_lock_exit(argv: list[str]) -> int:
    """Internal: the lock screen is down. Replay the deferred display."""
    pid = _parse_lock_pid(argv)
    if pid is None:
        return usage_error("bad --pid for _lock_exit")
    st = read_state()
    if st.get("locked", 0) != 1:
        return 0
    cur = st.get("lock_pid", 0)
    if cur != pid and pid_alive(cur):
        warn("lock held by pid %d; refusing _lock_exit from pid %d" % (cur, pid))
        return 1
    write_state(dict(st, locked=0, lock_pid=0))
    st = read_state()
    if st["active"] == 1 and st["screen"] == 1:
        apply_display()
    else:
        restore_display()
    poke_services()
    return 0


def cmd_status(argv: list[str]) -> int:
    as_json = False
    for arg in argv:
        if arg == "--json":
            as_json = True
        else:
            return usage_error("bad option: %s" % arg)
    st = read_state()
    live = pid_alive(st["holder_pid"])
    payload = build_payload(st, live)
    if as_json:
        sys.stdout.write(json.dumps(payload, ensure_ascii=False,
                                    separators=(",", ":")) + "\n")
        return 0
    for key in KEYS:
        sys.stdout.write("%s=%s\n" % (key, st[key]))
    sys.stdout.write("holder_alive=%d\n" % (1 if live else 0))
    sys.stdout.write("remaining=%s\n" % payload["remaining"])
    sys.stdout.write("until=%s\n" % payload["until"])
    return 0


# ── CLI dispatch (argparse-lite: one hop, no import cost) ───────────────────

MUTATORS = {
    "on": cmd_on,
    "off": cmd_off,
    "toggle": cmd_toggle,
    "for": cmd_for,
    "extend": cmd_extend,
    "set": cmd_set,
    "_lock_enter": cmd_lock_enter,
    "_lock_exit": cmd_lock_exit,
}


def usage_error(msg: str = "") -> int:
    if msg:
        warn(msg)
    sys.stderr.write(USAGE + "\n")
    return 2


def main(argv: list[str]) -> int:
    if not argv:
        return usage_error()
    cmd, rest = argv[0], argv[1:]

    if cmd in ("-h", "--help", "help"):
        sys.stdout.write(USAGE + "\n")
        return 0
    if cmd == "_hold":
        return cmd_hold()
    if cmd == "status":
        try:
            with locked():
                reconcile()
        except Exception as exc:         # a read must never fail the caller
            warn("reconcile failed (%s)" % exc)
        return cmd_status(rest)

    handler = MUTATORS.get(cmd)
    if handler is None:
        return usage_error("unknown command: %s" % cmd)

    with locked():
        try:
            reconcile()
        except Exception as exc:
            warn("reconcile failed (%s)" % exc)
        return handler(rest)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BrokenPipeError:
        sys.exit(0)
    except KeyboardInterrupt:
        sys.exit(1)
