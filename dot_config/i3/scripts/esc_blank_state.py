"""esc_blank_state.py — pure lock-screen display state machine for esc-blank.py.

This module deliberately contains no Xlib and no subprocess code: it is the
testable core of the lock-screen blanking watcher.  ``esc-blank.py`` feeds it
XI2 raw events; unit tests feed it synthetic events with a fake clock.

State model
-----------
``state`` is one of:

* ``'lit'``   — the panel is (believed to be) on.  An idle deadline is armed:
  once it passes, :meth:`LockDisplay.tick` blanks the panel *iff*
  ``auto_blank_enabled()`` says the keepawake engine is holding the screen on
  (``active==1 and screen==1`` at lock time).  Any input resets the deadline.
* ``'dark'``  — we blanked the panel (ESC press or idle timeout) and no wake
  input has been seen since.  The next input wakes the panel in X *before*
  the raw event reaches us, so that waking press must only flip us back to
  ``'lit'`` — never blank again.

Per-device ESC bookkeeping
--------------------------
A single physical ESC press surfaces as XI2 raw events from both the slave
keyboard device and its master device, and holding ESC down generates
auto-repeat presses.  Down-state is therefore tracked per ``(deviceid,
code)`` pair in a set — never as one global boolean, whose release handling
would mis-fire when slave/master press/release interleave.

On top of the per-device set, an ESC press is only *effective* (allowed to
drive a lit/dark transition) when no device currently holds the same code
down: the master-device duplicate of the slave press that just blanked the
panel is recorded in the down set but must not flip the machine straight
back to ``'lit'``.  A genuinely new press — after every device's release
for that code — is effective again.

Crucially, an ESC *release* only removes its ``(deviceid, code)`` entry from
the down set.  It never changes ``state`` and never touches the idle timer.
That is what stops the release (or a late master-device repeat) of the very
press that blanked the panel from immediately re-lighting/re-blanking the
state machine: while any device still holds the code down, further presses
of that code are duplicates and never reach the transition logic; the next
genuine ESC press (after all releases) transitions exactly once.

Interface
---------
``LockDisplay(force_off, *, blank_sec=30.0, auto_blank_enabled=None,
log=None, clock=time.monotonic)``

* ``force_off`` — zero-arg callable returning ``True`` on success (it runs
  ``xset dpms force off`` as an independent subprocess in esc-blank.py).
  Exceptions raised by it are treated as failure.
* ``blank_sec`` — idle seconds after the last input before auto-blank.
  ``0`` means "due immediately" (the first ``tick`` fires once).  Negative,
  NaN or infinite values fall back to 30.0.
* ``auto_blank_enabled`` — zero-arg callable returning ``bool``; ``None``
  means always enabled.  Exceptions are treated as ``False``.
* ``log`` — one-string-arg callable, or ``None`` for a no-op logger.
  Exceptions raised by it are swallowed so logging can never break the
  state machine.  Every state transition (and every ignored repeat/wake)
  emits a line containing the deviceid and the trigger source.
* ``clock`` — zero-arg callable returning monotonic seconds (injectable
  for tests).

Attributes: ``state`` (``'lit'``/``'dark'``), ``deadline`` (monotonic
timestamp or ``None`` while dark), ``blank_sec``, and ``esc_down``
(read-only frozenset snapshot of the per-device ESC down set).

Methods: ``handle(kind, *, deviceid=0, code=0, is_escape=False, now=None)``
with ``kind`` in ``{'key_press', 'key_release', 'button_press', 'motion'}``;
``tick(now=None)``; ``next_timeout(now=None)``.  All return the resulting
``state`` (``next_timeout`` returns seconds or ``None``).
"""

import math
import time

__all__ = ["LockDisplay"]

_DEFAULT_BLANK_SEC = 30.0


class LockDisplay:
    """ESC/idle blanking state machine for the lock screen.

    See the module docstring for the full contract.  In short:

    * lit + ESC press (new per-device down, code not held by any device)
      -> force_off; ok => dark, fail => stay lit with a fresh deadline.
    * dark + ESC press (same effective condition) -> lit only (X already
      woke the panel), never force_off, fresh idle deadline.
    * ESC press while any device holds the same code down (auto-repeat
      or slave/master duplicate) -> recorded in the per-device down set
      but never drives a transition.
    * ESC release -> drop the per-device down entry only; never touches
      state or the timer, however often repeated.
    * non-ESC key/button press or motion -> lit (with a wake log when
      coming from dark) and a fresh idle deadline.
    * non-ESC key release -> ignored completely.
    * tick at/past the deadline while lit -> force_off when
      auto-blank is enabled (ok => dark, fail => deadline += blank_sec);
      when disabled, just push the deadline out by one blank_sec period
      so the enabled check re-runs at most once per period.
    """

    def __init__(self, force_off, *, blank_sec=30.0, auto_blank_enabled=None,
                 log=None, clock=time.monotonic):
        if not callable(force_off):
            raise TypeError("force_off must be callable")
        self._force_off = force_off
        self.blank_sec = self._sanitise_blank_sec(blank_sec)
        self._auto_blank_enabled = auto_blank_enabled
        self._log_fn = log
        self._clock = clock
        self.state = "lit"
        self._esc_down = set()
        # Armed from the start: a lock screen nobody touches blanks after
        # blank_sec (tick decides, per auto_blank_enabled, whether to act).
        self.deadline = self._clock() + self.blank_sec

    # -- introspection ----------------------------------------------------

    @property
    def esc_down(self):
        """Frozenset snapshot of ``(deviceid, code)`` ESC keys currently down."""
        return frozenset(self._esc_down)

    def next_timeout(self, now=None):
        """Seconds until the idle deadline, or ``None`` when not armed."""
        if self.state != "lit" or self.deadline is None:
            return None
        if now is None:
            now = self._clock()
        return max(0.0, self.deadline - now)

    # -- event entry point --------------------------------------------------

    def handle(self, kind, *, deviceid=0, code=0, is_escape=False, now=None):
        """Feed one raw input event; returns the resulting ``state``."""
        if now is None:
            now = self._clock()

        if kind == "key_release":
            if is_escape:
                # Remove only this device's down entry.  NEVER change
                # state, NEVER reset/clear the blank bookkeeping: the
                # release of the press that blanked (or woke) the panel
                # must be a no-op for the display state.
                self._esc_down.discard((deviceid, code))
            # Non-ESC releases are ignored completely as well.
            return self.state

        if kind == "key_press" and is_escape:
            key = (deviceid, code)
            if key in self._esc_down:
                self._log(
                    f"ESC key_press deviceid={deviceid} code={code} "
                    f"source=key_press: repeat on same device ignored "
                    f"(state={self.state})"
                )
                return self.state
            if any(held_code == code for _, held_code in self._esc_down):
                # Slave/master duplicate (or another keyboard already
                # holding this code): register the per-device down entry
                # for release accounting, but a code already logically
                # down must not drive another transition — this is the
                # duplicate of the very press that just blanked/woke.
                self._esc_down.add(key)
                self._log(
                    f"ESC key_press deviceid={deviceid} code={code} "
                    f"source=key_press: duplicate press, code already "
                    f"down on another device, ignored (state={self.state})"
                )
                return self.state
            self._esc_down.add(key)
            if self.state == "lit":
                if self._try_force_off():
                    self.state = "dark"
                    self.deadline = None
                    self._log(
                        f"ESC key_press deviceid={deviceid} code={code} "
                        f"source=key_press: panel off"
                    )
                else:
                    self._reset_timer(now)
                    self._log(
                        f"ESC key_press deviceid={deviceid} code={code} "
                        f"source=key_press: force_off failed, staying lit, "
                        f"timer reset"
                    )
            else:  # dark: this press is the one that woke the panel in X.
                self.state = "lit"
                self._reset_timer(now)
                self._log(
                    f"ESC key_press deviceid={deviceid} code={code} "
                    f"source=key_press: wake from dark, no force_off, "
                    f"timer reset"
                )
            return self.state

        if kind in ("key_press", "button_press"):
            # Non-ESC press (button presses always land here, even if a
            # caller mistakenly flags is_escape).
            self._wake(kind, deviceid, code, now)
            return self.state

        if kind == "motion":
            self._wake(kind, deviceid, code, now)
            return self.state

        self._log(
            f"kind={kind!r} deviceid={deviceid} code={code} "
            f"source={kind}: unknown kind ignored (state={self.state})"
        )
        return self.state

    # -- idle deadline ------------------------------------------------------

    def tick(self, now=None):
        """Advance the idle check; returns the resulting ``state``."""
        if now is None:
            now = self._clock()
        if self.state != "lit" or self.deadline is None or now < self.deadline:
            return self.state
        if self._auto_blank():
            if self._try_force_off():
                self.state = "dark"
                self.deadline = None
                self._log(
                    f"idle timeout source=tick: panel off "
                    f"(blank_sec={self.blank_sec:g})"
                )
            else:
                self.deadline = now + max(self.blank_sec, 1.0)
                self._log(
                    f"idle timeout source=tick: force_off failed, "
                    f"staying lit, timer reset"
                )
        else:
            # Keepawake is not holding the screen on (or its state is
            # unreadable): do not blank, just re-check next period.  Floor
            # the re-check at 1s so blank_sec=0 cannot spin select() or
            # flood the log (disabled is not a state transition).
            self.deadline = now + max(self.blank_sec, 1.0)
        return self.state

    # -- internals ----------------------------------------------------------

    @staticmethod
    def _sanitise_blank_sec(blank_sec):
        try:
            value = _DEFAULT_BLANK_SEC if blank_sec is None else float(blank_sec)
        except (TypeError, ValueError):
            return _DEFAULT_BLANK_SEC
        if not math.isfinite(value) or value < 0:
            return _DEFAULT_BLANK_SEC
        return value

    def _reset_timer(self, now):
        self.deadline = now + self.blank_sec

    def _wake(self, kind, deviceid, code, now):
        """Shared non-ESC press / motion path: wake + reset idle timer.

        Only a dark->lit transition is logged: key presses (including
        password typing) and pointer motion while lit are normal input and
        must not flood the journal.
        """
        if self.state == "dark":
            self.state = "lit"
            self._log(
                f"{kind} deviceid={deviceid} code={code} source={kind}: "
                f"wake from dark, timer reset"
            )
        self._reset_timer(now)

    def _try_force_off(self):
        try:
            return bool(self._force_off())
        except Exception:
            return False

    def _auto_blank(self):
        if self._auto_blank_enabled is None:
            return True
        try:
            return bool(self._auto_blank_enabled())
        except Exception:
            return False

    def _log(self, msg):
        if self._log_fn is None:
            return
        try:
            self._log_fn(msg)
        except Exception:
            pass
