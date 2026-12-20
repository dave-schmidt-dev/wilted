"""Bounded speech-daemon calls for the transcription wait (see ``wilted.transcribe``).

Every call the worker makes to the speech daemon (the primary transcription, the
readiness probes, retries and status checks) goes through :func:`bounded_call`, which
holds it to a wall-clock cap enforced outside the client.
"""

from __future__ import annotations

import logging
import os
import subprocess
import threading
from typing import TYPE_CHECKING

from speech_stack import client, isolated

if TYPE_CHECKING:
    from collections.abc import Callable
    from typing import Any

logger = logging.getLogger(__name__)

# speech_stack.client waits ``timeout`` + 15 s for a reply on every socket read, so
# its own timeout bounds neither a stalled body nor the sum of several reads. Every
# daemon call therefore also runs under a wall-clock cap enforced outside the client
# (see ``_call_with_wall_clock_cap``): the time left before the deadline less this
# reserve. The same reserve bounds the timeout handed to the client.
CLIENT_ATTEMPT_RESERVE_S = 20.0
MIN_ATTEMPT_TIMEOUT_S = 5.0
KICKSTART_TIMEOUT_S = 10.0

CULPRIT_FAULT_ERRORS = (
    isolated.Timeout,
    isolated.GpuAborted,
    isolated.GpuSegfault,
)


class NoTimeLeft(isolated.Timeout):
    """Too little time remains before the deadline to start a speech-daemon call."""


class CallCapExpired(isolated.Timeout):
    """A speech-daemon call outlived its wall-clock cap.

    A plain, untagged ``Timeout``: it carries no ``culprit`` tag, so it never counts
    toward an episode fault.
    """


def client_timeout(requested: float, time_left: float) -> float | None:
    """Return the timeout to hand the daemon client, or None when no attempt fits.

    The client may block for ``timeout`` + 15 s after connecting, so the timeout is
    capped at ``time_left`` minus a 20 s reserve. An attempt under 5 s is skipped.
    """
    allowed = min(requested, time_left - CLIENT_ATTEMPT_RESERVE_S)
    return allowed if allowed >= MIN_ATTEMPT_TIMEOUT_S else None


def _wait_for_call(done: threading.Event, cap_s: float) -> bool:
    """Block up to ``cap_s`` real seconds for ``done``; return whether it was set."""
    return done.wait(max(0.0, cap_s))


def call_with_wall_clock_cap(func: Callable[..., Any], *args: Any, cap_s: float, **kwargs: Any) -> Any:
    """Run ``func`` in a daemon thread and stop waiting after ``cap_s`` seconds.

    The client's own timeouts apply per socket read, so a slow header followed by a
    stalled body can outlive any single timeout. This cap holds regardless. On expiry
    the call is abandoned (its thread cannot outlive the process) and an untagged
    ``Timeout`` is raised; otherwise the call's result or exception is passed through.
    """
    done = threading.Event()
    outcome: dict[str, Any] = {}

    def run() -> None:
        try:
            outcome["value"] = func(*args, **kwargs)
        except BaseException as exc:  # noqa: BLE001 - re-raised on the calling thread
            outcome["error"] = exc
        finally:
            done.set()

    threading.Thread(target=run, name="speech-daemon-call", daemon=True).start()
    if not _wait_for_call(done, cap_s):
        raise CallCapExpired(f"speech daemon call exceeded its {cap_s:.0f}s wall-clock cap")
    if "error" in outcome:
        raise outcome["error"]
    return outcome["value"]


def bounded_call(
    func: Callable[..., Any],
    *args: Any,
    requested_timeout: float,
    deadline: float,
    clock: Callable[[], float],
    **kwargs: Any,
) -> Any:
    """Call ``func`` with a client timeout and wall-clock cap that both end before ``deadline``.

    The cap is the time left less the 20 s reserve; the client timeout is the smaller of
    ``requested_timeout`` and that cap. Raises ``NoTimeLeft`` without calling when
    fewer than 5 s fit.
    """
    time_left = deadline - clock()
    timeout = client_timeout(requested_timeout, time_left)
    if timeout is None:
        raise NoTimeLeft("no time left before the worker deadline for a speech daemon call")
    cap_s = time_left - CLIENT_ATTEMPT_RESERVE_S
    return call_with_wall_clock_cap(func, *args, cap_s=cap_s, timeout=timeout, **kwargs)


def status_proves_broker_dead(exc: BaseException) -> bool:
    """Return whether a failed ``status`` call shows the broker is gone or silent.

    Only an absent/refused socket (``DaemonUnavailable``), a reply timeout or a call
    that outlived its wall-clock cap counts.
    ``ConnectionLost`` for any other reason (dropped stream, unexpected frame) comes
    from a broker that is running, as do ``Busy`` and ``ProtocolMismatch``.
    """
    if isinstance(exc, client.DaemonUnavailable | CallCapExpired):
        return True
    return isinstance(exc, client.ConnectionLost) and isinstance(exc.__cause__, TimeoutError)


def is_culprit_fault(exc: BaseException) -> bool:
    """Return whether the daemon explicitly tagged ``exc`` as the culprit for this request.

    A pre-update daemon sends no ``culprit`` tag; treat missing or false as False.
    Only stall ``Timeout``, ``GpuAborted`` and ``GpuSegfault`` may ever count.
    """
    if not isinstance(exc, CULPRIT_FAULT_ERRORS):
        return False
    if getattr(exc, "culprit", None) is True:
        return True
    details = getattr(exc, "details", None)
    return isinstance(details, dict) and details.get("culprit") is True


def check_broker_and_maybe_kickstart(
    consecutive_failures: int,
    *,
    status_timeout: float,
    deadline: float,
    clock: Callable[[], float],
    subprocess_run: Callable[..., Any],
) -> tuple[int, bool]:
    """Check broker liveness after a failed probe and kickstart once after two dead-broker checks."""
    try:
        bounded_call(
            client.status,
            requested_timeout=status_timeout,
            deadline=deadline,
            clock=clock,
        )
    except NoTimeLeft:
        return consecutive_failures, False
    except isolated.IsolatedError as status_err:
        if not status_proves_broker_dead(status_err):
            # Busy, ProtocolMismatch, a dropped stream or an ERROR frame: the broker answered.
            logger.info("Speech daemon broker answered status with %s; not restarting", type(status_err).__name__)
            return 0, False
        consecutive_failures += 1
        logger.warning(
            "Speech daemon status check failed (%d consecutive): %s",
            consecutive_failures,
            status_err,
        )
    else:
        return 0, False

    if consecutive_failures < 2:
        return consecutive_failures, False

    if os.environ.get("SPEECH_STACK_STATE_DIR"):
        logger.info("Skipping launchctl kickstart because SPEECH_STACK_STATE_DIR is set")
        return consecutive_failures, True

    kickstart_left = deadline - clock()
    if kickstart_left <= 0:
        return consecutive_failures, False

    command = ["launchctl", "kickstart", "-k", f"gui/{os.getuid()}/local.speechd"]
    logger.warning("Restarting unresponsive speech daemon via %s", " ".join(command))
    try:
        subprocess_run(
            command,
            capture_output=True,
            text=True,
            timeout=min(KICKSTART_TIMEOUT_S, kickstart_left),
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as kickstart_err:
        logger.warning("launchctl kickstart failed: %s", kickstart_err)
    return consecutive_failures, True
