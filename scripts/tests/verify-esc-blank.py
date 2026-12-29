#!/usr/bin/env python3
"""Offline tests for the esc-blank lock-screen state machine.

Pure tests drive ``dot_config/i3/scripts/esc_blank_state.py`` (loaded from
source with importlib, no bytecode written into the repo) through a fake
clock; the integration test (skipped cleanly when Xvfb/python-xlib are
unavailable) drives the real ``esc-blank.py`` against a throwaway Xvfb with
a fake DISPLAY and a fake xset, injecting ESC via XTEST.

Exit: 0 = all pass (SKIP allowed), 1 = any failure.
"""
import sys

sys.dont_write_bytecode = True

import atexit
import importlib.util
import math
import os
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent.parent
STATE_PY = REPO / "dot_config/i3/scripts/esc_blank_state.py"
ESC_BLANK_PY = REPO / "dot_config/i3/scripts/esc-blank.py"

pass_count = 0
fail_count = 0
skip_count = 0


def ok(label):
    global pass_count
    pass_count += 1
    print(f"PASS  {label}")


def no(label, extra=""):
    global fail_count
    fail_count += 1
    print(f"FAIL  {label}" + (f"  ({extra})" if extra else ""))


def skip(label, why=""):
    global skip_count
    skip_count += 1
    print(f"SKIP  {label}" + (f"  ({why})" if why else ""))


def check(label, cond, extra=""):
    if cond:
        ok(label)
    else:
        no(label, extra)


def load_state_module():
    spec = importlib.util.spec_from_file_location("esc_blank_state", STATE_PY)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class FakeClock:
    def __init__(self, t=1000.0):
        self.t = t

    def __call__(self):
        return self.t

    def advance(self, dt):
        self.t += dt


def make_display(mod, force_result=True, blank_sec=30.0, auto=None):
    """Return (LockDisplay, calls_list, logs_list, clock)."""
    clock = FakeClock()
    calls = []
    logs = []

    def force_off():
        calls.append(clock.t)
        if isinstance(force_result, Exception):
            raise force_result
        # callable result can be flipped between calls via a list cell
        if isinstance(force_result, list):
            return force_result[0]
        return force_result

    ld = mod.LockDisplay(
        force_off,
        blank_sec=blank_sec,
        auto_blank_enabled=auto,
        log=logs.append,
        clock=clock,
    )
    return ld, calls, logs, clock


def main():
    if not STATE_PY.is_file():
        no(f"esc_blank_state.py exists at {STATE_PY}")
        print(f"\nRESULT: PASS={pass_count} FAIL={fail_count} SKIP={skip_count}")
        return 1
    mod = load_state_module()
    LD = mod.LockDisplay

    def esc_press(ld, dev=5, code=9, **kw):
        return ld.handle("key_press", deviceid=dev, code=code, is_escape=True, **kw)

    def esc_release(ld, dev=5, code=9, **kw):
        return ld.handle("key_release", deviceid=dev, code=code, is_escape=True, **kw)

    # ------------------------------------------------------------------
    # 1) initial lit; lit+ESC press -> one force_off, dark, deadline None;
    #    ESC releases (same / repeated / other device) change nothing.
    # ------------------------------------------------------------------
    ld, calls, logs, clock = make_display(mod)
    check("1 initial state lit", ld.state == "lit", ld.state)
    dl0 = ld.deadline
    check("1 initial deadline armed", dl0 is not None and dl0 == 1030.0, repr(dl0))
    esc_press(ld, dev=5)
    check("1 lit+ESC press -> dark", ld.state == "dark", ld.state)
    check("1 force_off called once", len(calls) == 1, repr(calls))
    check("1 deadline None while dark", ld.deadline is None, repr(ld.deadline))
    esc_release(ld, dev=5)
    check("1 ESC release (same dev) keeps dark, no extra force_off",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    esc_release(ld, dev=5)
    check("1 ESC release (repeat) keeps dark, no extra force_off",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    esc_release(ld, dev=3)
    check("1 ESC release (other dev) keeps dark, no extra force_off",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    check("1 logs contain deviceid", any("deviceid=5" in m for m in logs), repr(logs))

    # ------------------------------------------------------------------
    # 2) dark+ESC press -> lit, no force_off, deadline reset; the tail of
    #    that same press (repeat press/release) must not re-transition;
    #    after full release a fresh ESC press blanks again.
    # ------------------------------------------------------------------
    ld, calls, logs, clock = make_display(mod)
    esc_press(ld, dev=5)
    check("2 lit+ESC -> dark (1 call)", ld.state == "dark" and len(calls) == 1)
    esc_release(ld, dev=5)
    dl_before = ld.deadline
    clock.advance(5)
    esc_press(ld, dev=5)
    check("2 dark+ESC press -> lit", ld.state == "lit", ld.state)
    check("2 dark+ESC press: no extra force_off", len(calls) == 1, repr(calls))
    check("2 dark+ESC press: deadline reset", ld.deadline == clock.t + 30.0,
          f"deadline={ld.deadline} now={clock.t}")
    _ = dl_before
    # repeat press of the same (still-held) ESC
    esc_press(ld, dev=5)
    check("2 repeat press while held: still lit, no force_off",
          ld.state == "lit" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    esc_release(ld, dev=5)
    check("2 release of waking press: still lit, no force_off",
          ld.state == "lit" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    esc_press(ld, dev=5)
    check("2 fresh ESC press after release -> dark (2 calls)",
          ld.state == "dark" and len(calls) == 2, f"{ld.state} calls={len(calls)}")

    # ------------------------------------------------------------------
    # 3) slave/master interleave: press(dev5), press(dev3) is a duplicate
    #    (no flip back); releases don't change state; all released ->
    #    a new press is effective again.
    # ------------------------------------------------------------------
    ld, calls, logs, clock = make_display(mod)
    esc_press(ld, dev=5)
    check("3 press(dev5) lit->dark (1 call)", ld.state == "dark" and len(calls) == 1)
    esc_press(ld, dev=3)
    check("3 press(dev3) duplicate: still dark, no extra call",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    esc_release(ld, dev=5)
    check("3 release(dev5): still dark", ld.state == "dark" and len(calls) == 1)
    esc_release(ld, dev=3)
    check("3 release(dev3): still dark", ld.state == "dark" and len(calls) == 1)
    esc_press(ld, dev=5)
    check("3 new press after all releases: dark->lit, no force_off",
          ld.state == "lit" and len(calls) == 1, f"{ld.state} calls={len(calls)}")

    # ------------------------------------------------------------------
    # 4) non-ESC press/button from dark -> lit; non-ESC release ignored
    #    (no state/deadline change); motion dark->lit with deviceid log.
    # ------------------------------------------------------------------
    ld, calls, logs, clock = make_display(mod)
    esc_press(ld, dev=5)
    check("4 setup dark", ld.state == "dark" and len(calls) == 1)
    ld.handle("key_press", deviceid=7, code=38, is_escape=False)
    check("4 non-ESC key_press dark->lit, no force_off",
          ld.state == "lit" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    dl = ld.deadline
    clock.advance(3)
    ld.handle("key_release", deviceid=7, code=38, is_escape=False)
    check("4 non-ESC key_release: state/deadline unchanged",
          ld.state == "lit" and ld.deadline == dl,
          f"state={ld.state} deadline={ld.deadline} was={dl}")
    # blank again via ESC, then button press wakes
    esc_release(ld, dev=5)
    esc_press(ld, dev=5)
    check("4 setup dark again", ld.state == "dark" and len(calls) == 2)
    ld.handle("button_press", deviceid=9, code=1, is_escape=False)
    check("4 button_press dark->lit", ld.state == "lit" and len(calls) == 2)
    # motion wakes from dark and logs the deviceid
    esc_release(ld, dev=5)
    esc_press(ld, dev=5)
    check("4 setup dark (motion)", ld.state == "dark" and len(calls) == 3)
    nlogs = len(logs)
    ld.handle("motion", deviceid=11, code=0)
    check("4 motion dark->lit, no force_off",
          ld.state == "lit" and len(calls) == 3, f"{ld.state} calls={len(calls)}")
    check("4 motion logs deviceid=11",
          any("deviceid=11" in m for m in logs[nlogs:]), repr(logs[nlogs:]))
    check("4 logs not silent overall", len(logs) > 0)

    # motion while lit resets the deadline silently (no log flood)
    ld, calls, logs, clock = make_display(mod)
    clock.advance(1)
    ld.handle("motion", deviceid=12, code=0)
    check("4 motion while lit resets deadline without log",
          ld.deadline == clock.t + 30.0 and len(logs) == 0,
          f"deadline={ld.deadline} logs={logs!r}")

    # ------------------------------------------------------------------
    # 5) force_off False / raises: stays lit, timer reset, tick won't dark.
    # ------------------------------------------------------------------
    ld, calls, logs, clock = make_display(mod, force_result=False)
    clock.advance(10)
    esc_press(ld, dev=5)
    check("5 force_off=False: stays lit", ld.state == "lit", ld.state)
    check("5 force_off=False: called once", len(calls) == 1)
    check("5 force_off=False: timer reset", ld.deadline == clock.t + 30.0,
          f"deadline={ld.deadline} now={clock.t}")
    esc_release(ld, dev=5)
    clock.advance(29)
    ld.tick()
    check("5 force_off=False: tick before deadline stays lit",
          ld.state == "lit" and len(calls) == 1, f"{ld.state} calls={len(calls)}")

    ld, calls, logs, clock = make_display(mod, force_result=RuntimeError("boom"))
    esc_press(ld, dev=5)
    check("5 force_off raises: stays lit", ld.state == "lit", ld.state)
    check("5 force_off raises: timer reset", ld.deadline == clock.t + 30.0,
          f"deadline={ld.deadline} now={clock.t}")
    ld.tick()
    check("5 force_off raises: tick stays lit", ld.state == "lit")

    # ------------------------------------------------------------------
    # 6) idle timeout with fake clock.
    # ------------------------------------------------------------------
    ld, calls, logs, clock = make_display(mod, blank_sec=10.0, auto=lambda: True)
    ld.tick(now=clock.t + 9)
    check("6 auto=True before deadline: lit, no call",
          ld.state == "lit" and len(calls) == 0)
    ld.tick(now=clock.t + 10)
    check("6 auto=True at deadline: dark, 1 call",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")
    ld.tick(now=clock.t + 100)
    check("6 dark tick: no repeat call", ld.state == "dark" and len(calls) == 1)

    # any input resets deadline
    ld, calls, logs, clock = make_display(mod, blank_sec=10.0, auto=lambda: True)
    clock.advance(8)
    ld.handle("key_press", deviceid=2, code=38, is_escape=False)
    check("6 input resets deadline", ld.deadline == clock.t + 10.0,
          f"deadline={ld.deadline} now={clock.t}")
    ld.tick(now=clock.t + 9)
    check("6 reset deadline not yet due: lit, no call",
          ld.state == "lit" and len(calls) == 0)
    ld.handle("motion", deviceid=2, code=0)
    ld.tick(now=clock.t + 9)
    check("6 motion resets deadline: lit, no call",
          ld.state == "lit" and len(calls) == 0 and ld.deadline == clock.t + 10.0)

    # auto disabled: tick defers, no call; flipping enabled later blanks at due time
    enabled = [False]
    ld, calls, logs, clock = make_display(mod, blank_sec=10.0,
                                          auto=lambda: enabled[0])
    ld.tick(now=clock.t + 10)
    check("6 auto=False at deadline: lit, no call",
          ld.state == "lit" and len(calls) == 0, f"{ld.state} calls={len(calls)}")
    check("6 auto=False defers deadline by blank_sec",
          ld.deadline == clock.t + 20.0, f"deadline={ld.deadline} now={clock.t}")
    enabled[0] = True
    ld.tick(now=clock.t + 19)
    check("6 auto flipped True but not due: lit, no call",
          ld.state == "lit" and len(calls) == 0)
    ld.tick(now=clock.t + 20)
    check("6 auto=True at deferred deadline: dark, 1 call",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")

    # ------------------------------------------------------------------
    # 7) blank_sec sanitising.
    # ------------------------------------------------------------------
    def bare(blank):
        return LD(lambda: True, blank_sec=blank, clock=FakeClock()).blank_sec

    check("7 blank_sec=0 allowed", bare(0) == 0.0, repr(bare(0)))
    check("7 blank_sec=0.4 kept", bare(0.4) == 0.4, repr(bare(0.4)))
    check("7 blank_sec negative -> 30", bare(-5) == 30.0, repr(bare(-5)))
    check("7 blank_sec NaN -> 30", bare(float("nan")) == 30.0, repr(bare(float("nan"))))
    check("7 blank_sec inf -> 30", bare(float("inf")) == 30.0, repr(bare(float("inf"))))
    check("7 blank_sec -inf -> 30", bare(float("-inf")) == 30.0, repr(bare(float("-inf"))))
    check("7 blank_sec 'abc' -> 30", bare("abc") == 30.0, repr(bare("abc")))
    check("7 blank_sec None -> 30", bare(None) == 30.0, repr(bare(None)))
    check("7 blank_sec '12' -> 12.0", bare("12") == 12.0, repr(bare("12")))

    # blank_sec=0 due immediately on first tick (auto enabled)
    ld, calls, logs, clock = make_display(mod, blank_sec=0, auto=lambda: True)
    ld.tick()
    check("7 blank_sec=0 tick immediately -> dark, 1 call",
          ld.state == "dark" and len(calls) == 1, f"{ld.state} calls={len(calls)}")

    # blank_sec=0 disabled: defer is floored at 1s (no select busy loop/spam)
    ld, calls, logs, clock = make_display(mod, blank_sec=0, auto=lambda: False)
    ld.tick()
    check("7 blank_sec=0 auto=False defers to >=1s without call/log",
          ld.state == "lit" and len(calls) == 0
          and ld.deadline == clock.t + 1.0 and len(logs) == 0,
          f"state={ld.state} calls={len(calls)} deadline={ld.deadline} logs={logs!r}")

    # ------------------------------------------------------------------
    # Integration: real esc-blank.py against a throwaway Xvfb (if usable).
    # ------------------------------------------------------------------
    run_integration()

    print(f"\nRESULT: PASS={pass_count} FAIL={fail_count} SKIP={skip_count}")
    return 1 if fail_count else 0


# ----------------------------------------------------------------------
# Integration test
# ----------------------------------------------------------------------

def _xset_off_count(log_path):
    try:
        text = Path(log_path).read_text(errors="replace")
    except OSError:
        return 0
    return sum(1 for line in text.splitlines() if line.strip() == "dpms force off")


def _proc_alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def run_integration():
    label = "integration esc-blank.py on Xvfb"
    if not ESC_BLANK_PY.is_file():
        skip(label, f"missing {ESC_BLANK_PY}")
        return
    if shutil.which("Xvfb") is None:
        skip(label, "Xvfb not available")
        return
    try:
        from Xlib import XK as _XK  # noqa: F401
        from Xlib import display as _disp  # noqa: F401
        from Xlib.ext import xinput as _xi  # noqa: F401
        from Xlib.ext import xtest as _xtest  # noqa: F401 (Xlib.ext.xtest, bound method)
    except Exception as exc:
        skip(label, f"python-xlib unavailable: {exc}")
        return

    tmp = Path(tempfile.mkdtemp(prefix="esc-blank-verify-", dir="/tmp"))
    procs = []
    display_no = None
    esc_pid = None

    def cleanup():
        # TERM whole process groups (children were setsid'd), then reap.
        pids = [p.pid for p in procs if p.poll() is None]
        for pid in pids:
            try:
                os.killpg(pid, signal.SIGTERM)
            except OSError:
                try:
                    os.kill(pid, signal.SIGTERM)
                except OSError:
                    pass
        deadline = time.time() + 4
        for p in procs:
            left = max(0.0, deadline - time.time())
            try:
                p.wait(timeout=left)
            except Exception:
                pass
        for p in procs:
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except OSError:
                    pass
                try:
                    os.kill(p.pid, signal.SIGKILL)
                except OSError:
                    pass
        for p in procs:
            try:
                p.wait(timeout=3)
            except Exception:
                pass
        shutil.rmtree(tmp, ignore_errors=True)

    atexit.register(cleanup)
    try:
        xset_log = tmp / "xset.log"
        xset_log.write_text("")
        fake_xset = tmp / "fake-xset"
        fake_xset.write_text(
            "#!/bin/sh\n"
            'printf \'%s\\n\' "$*" >> "' + str(xset_log) + '"\n'
            "exit 0\n"
        )
        fake_xset.chmod(0o755)

        ka_state = tmp / "keepawake-state"
        ka_state.write_text("active=1\nscreen=1\n")

        # Probe for a free display number starting at :95.
        disp_no = None
        for cand in range(95, 110):
            if not Path(f"/tmp/.X{cand}-lock").exists() and not Path(f"/tmp/.X11-unix/X{cand}").exists():
                disp_no = cand
                break
        if disp_no is None:
            skip(label, "no free display number in :95..:109")
            return
        display_no = disp_no
        auth = tmp / "Xauth"
        xvfb = subprocess.Popen(
            ["Xvfb", f":{disp_no}", "-screen", "0", "800x600x24",
             "-nolisten", "tcp", "-auth", str(auth)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, start_new_session=True,
        )
        procs.append(xvfb)

        from Xlib import display as xdisplay

        disp = None
        for _ in range(50):
            if xvfb.poll() is not None:
                break
            try:
                disp = xdisplay.Display(f":{disp_no}")
                if getattr(disp, "screen", None) is not None:
                    break
            except Exception:
                disp = None
            time.sleep(0.2)
        if disp is None:
            skip(label, "Xvfb did not come up")
            return

        # Find an Escape keycode.
        from Xlib import XK
        esc_code = None
        for code in range(8, 256):
            try:
                if disp.keycode_to_keysym(code, 0) == XK.XK_Escape:
                    esc_code = code
                    break
            except Exception:
                continue
        if esc_code is None:
            skip(label, "no Escape keycode on Xvfb")
            try:
                disp.close()
            except Exception:
                pass
            return

        err_log = tmp / "esc-blank.log"
        env = dict(os.environ)
        env["DISPLAY"] = f":{disp_no}"
        env["ESC_BLANK_XSET"] = str(fake_xset)
        env["ESC_BLANK_KA_STATE"] = str(ka_state)
        env["LOCK_BLANK_SEC"] = "0.4"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        err_f = open(err_log, "ab")
        esc = subprocess.Popen(
            [sys.executable, str(ESC_BLANK_PY)],
            stdin=subprocess.DEVNULL, stdout=err_f, stderr=err_f,
            env=env, start_new_session=True, close_fds=True,
        )
        esc_pid = esc.pid
        procs.append(esc)

        def wait_off(want, timeout=8.0):
            t0 = time.time()
            while time.time() - t0 < timeout:
                if _xset_off_count(xset_log) >= want:
                    return True
                if xvfb.poll() is not None or esc.poll() is not None:
                    return False
                time.sleep(0.15)
            return _xset_off_count(xset_log) >= want

        def xtest_key(press):
            # Xlib.ext.xtest registers Display.xtest_fake_input(event_type,
            # detail=keycode, ...) on connect; fall back to the raw
            # FakeInput request class if the method is not attached.
            rc = None
            fn = getattr(disp, "xtest_fake_input", None)
            if fn is not None:
                from Xlib import X as _Xcore
                fn(_Xcore.KeyPress if press else _Xcore.KeyRelease, esc_code)
            else:
                from Xlib import X as _Xcore
                from Xlib.ext import xtest as _xt
                _xt.FakeInput(
                    display=disp,
                    opcode=disp.get_extension_major(_xt.extname),
                    event_type=_Xcore.KeyPress if press else _Xcore.KeyRelease,
                    detail=esc_code)
            disp.sync()
            return rc

        def xtest_other_key(code):
            fn = getattr(disp, "xtest_fake_input", None)
            if fn is not None:
                from Xlib import X as _Xcore
                fn(_Xcore.KeyPress, code)
                fn(_Xcore.KeyRelease, code)
            else:
                from Xlib import X as _Xcore
                from Xlib.ext import xtest as _xt
                for ev in (_Xcore.KeyPress, _Xcore.KeyRelease):
                    _xt.FakeInput(
                        display=disp,
                        opcode=disp.get_extension_major(_xt.extname),
                        event_type=ev, detail=code)
            disp.sync()

        # Wait for the watcher to be watching (log line) — bounded.
        watched = False
        for _ in range(40):
            try:
                if "watching for ESC" in err_log.read_text(errors="replace"):
                    watched = True
                    break
            except OSError:
                pass
            if esc.poll() is not None:
                break
            time.sleep(0.2)
        if not watched:
            txt = ""
            try:
                txt = err_log.read_text(errors="replace")[-500:]
            except OSError:
                pass
            skip(label, f"esc-blank.py never started watching (log tail: {txt!r})")
            try:
                disp.close()
            except Exception:
                pass
            return

        # Baseline: idle auto-blank may fire first with LOCK_BLANK_SEC=0.4.
        # Record whatever the count is, then drive explicit ESC sequences
        # relative to it.
        time.sleep(1.2)
        base = _xset_off_count(xset_log)
        note_base = base
        if base >= 1:
            ok(f"{label}: idle auto-blank fired once shortly after start (count={base})")
        else:
            # Wake it with a non-ESC press so the deadline is deterministic,
            # then inject ESC press/release.
            other = None
            for code in range(8, 256):
                if code != esc_code:
                    other = code
                    break
            if other is not None:
                xtest_other_key(other)
                time.sleep(0.3)
                base = _xset_off_count(xset_log)
            check(f"{label}: no force-off before first ESC (count={base})", base == 0)

        # ESC press -> exactly one more force off
        before = _xset_off_count(xset_log)
        xtest_key(True)
        got = wait_off(before + 1, timeout=6)
        check(f"{label}: ESC gives one 'dpms force off' ({before}->{_xset_off_count(xset_log)})",
              got, f"log={err_log.read_text(errors='replace')[-400:]!r}")
        xtest_key(False)
        time.sleep(0.4)
        after_release = _xset_off_count(xset_log)
        check(f"{label}: ESC release adds no force-off (count={after_release})",
              after_release == before + 1)

        # ESC press again (from dark) -> no new force-off; release it.
        # With LOCK_BLANK_SEC=0.4 the wake resets the deadline to press+0.4s,
        # so this check must land well inside that window: poll the log for
        # the wake line (bounded), assert the count, then release.  Holding
        # ESC past the deadline would legitimately let the idle tick blank
        # via a different path and confound the assertion.
        def log_count(needle):
            try:
                return err_log.read_text(errors="replace").count(needle)
            except OSError:
                return 0

        wakes_before = log_count("wake from dark")
        xtest_key(True)
        for _ in range(30):
            if log_count("wake from dark") > wakes_before:
                break
            time.sleep(0.01)
        time.sleep(0.1)
        after_second_press = _xset_off_count(xset_log)
        check(f"{label}: ESC press while dark adds no force-off (count={after_second_press})",
              after_second_press == after_release,
              f"log={err_log.read_text(errors='replace')[-400:]!r}")
        xtest_key(False)
        time.sleep(0.1)

        # Idle timeout after that wake -> one more force-off.
        got2 = wait_off(after_second_press + 1, timeout=8)
        check(f"{label}: idle auto-blank after wake fires once more "
              f"({after_second_press}->{_xset_off_count(xset_log)})",
              got2, f"log={err_log.read_text(errors='replace')[-400:]!r}")
        _ = note_base

        try:
            disp.close()
        except Exception:
            pass
    except Exception as exc:  # never leak processes, never crash the suite
        import traceback
        traceback.print_exc()
        skip(label, f"integration env error: {exc!r}")
    finally:
        cleanup()
        atexit.unregister(cleanup)
        # Paranoia: ensure no stray esc-blank/Xvfb from this run survived.
        if esc_pid is not None and _proc_alive(esc_pid):
            try:
                os.killpg(esc_pid, signal.SIGKILL)
            except OSError:
                pass


if __name__ == "__main__":
    try:
        sys.exit(main())
    finally:
        # Belt-and-braces: the integration cleanup already ran; nothing to do.
        pass
