"""Regression tests for the speech wait's deadline and restart rules.

Covers the worker deadline (counted from worker start), the client timeout margin
(``speech_stack.client`` waits ``timeout`` + 15 s for a reply), and which failed status
calls count toward a daemon restart.
"""

from __future__ import annotations

import subprocess
import threading
import time
from unittest.mock import patch

import pytest
from speech_stack import client, isolated

from wilted import speech_daemon_calls
from wilted.transcribe import (
    COHERE_TRANSCRIBE_2_0_Q4_MODEL,
    COHERE_TRANSCRIBE_2_0_Q4_REVISION,
    TranscriptionServiceUnavailable,
    transcribe_audio,
)

pytestmark = pytest.mark.usefixtures("execution_capability")

_RESULT = {
    "text": "Welcome back to the show.",
    "model": COHERE_TRANSCRIBE_2_0_Q4_MODEL,
    "model_revision": COHERE_TRANSCRIBE_2_0_Q4_REVISION,
    "segments": [{"start_s": 0.5, "end_s": 2.5, "text": "Welcome back to the show."}],
}


class FakeClock:
    """Deterministic monotonic clock + sleep pair."""

    def __init__(self, start: float = 0.0) -> None:
        self.now = start
        self.sleeps: list[float] = []

    def clock(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.now += seconds

    def advance(self, seconds: float) -> None:
        self.now += seconds


def _reply_timeout() -> client.ConnectionLost:
    """The ConnectionLost the real client raises when a silent broker never replies."""
    try:
        raise TimeoutError("timed out")
    except TimeoutError as exc:
        try:
            raise client.ConnectionLost("speech daemon reply timed out after 25s") from exc
        except client.ConnectionLost as lost:
            return lost


@pytest.fixture(autouse=True)
def clean_env(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    for name in (
        "SPEECH_STACK_STATE_DIR",
        "WILTED_PIPELINE_TIMEOUT_S",
        "WILTED_SPEECH_WAIT_S",
        "WILTED_TRANSCRIBE_TIMEOUT_S",
    ):
        monkeypatch.delenv(name, raising=False)


def _run_failed_service(tmp_path, status_errors, *, clock: FakeClock):
    """Run a wait that never recovers; return the ``launchctl`` commands that ran."""
    kickstarts: list[list[str]] = []
    errors = iter(status_errors)

    def fake_status(**_kwargs):
        raise next(errors, client.Busy("out of scripted errors"))

    def fake_run(cmd, **_kwargs):
        kickstarts.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, "", "")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.stt_pcm", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.status", side_effect=fake_status),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            subprocess_run=fake_run,
        )
    return kickstarts


def test_worker_deadline_counts_from_worker_start_not_from_stt_entry(tmp_path):
    """Earlier worker stages use up the deadline: no call may start when 20 s of reserve cannot fit."""
    # The worker started at 0.0, so its deadline is 100.0; speech-to-text only starts at 90.0.
    # 10 s left less the 20 s reserve leaves nothing: not even the first call is made.
    clock = FakeClock(start=90.0)
    stt_calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        raise isolated.Timeout("stalled")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=AssertionError("no probe fits")),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=100.0,
        )

    assert stt_calls == 0
    assert clock.sleeps == []


def test_worker_deadline_bounds_probe_started_late_in_a_long_worker(tmp_path):
    """A probe at 25 s of a 100 s deadline gets 55 s: 75 s left less the 20 s reserve."""
    clock = FakeClock(start=10.0)
    probe_timeouts: list[float] = []
    stt_calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        if stt_calls == 1:
            raise isolated.Timeout("stalled")
        return _RESULT

    def fake_stt_pcm(_audio, *, timeout, **_kwargs):
        probe_timeouts.append(timeout)
        assert clock.now + timeout + 15.0 <= 100.0
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=100.0,
        )

    assert probe_timeouts == [55.0]


def test_probe_is_skipped_when_less_than_five_seconds_of_client_timeout_fit(tmp_path):
    """With 24 s left, minus the 20 s reserve, only 4 s remain: the probe never starts."""
    clock = FakeClock()
    stt_calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        clock.advance(60.0 - 24.0 - 15.0)  # 21 s in; the 15 s probe delay leaves exactly 24 s
        raise isolated.Timeout("stalled")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=AssertionError("probe must be skipped")),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=60.0,
        )

    assert stt_calls == 1


def test_retry_timeout_leaves_the_client_read_margin(tmp_path):
    """A passing probe with 40 s left retries with a 20 s client timeout, never the full 40 s."""
    clock = FakeClock()
    retry_timeouts: list[float] = []
    stt_calls = 0

    def fake_stt_path(_audio_path, *, timeout, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        if stt_calls == 1:
            clock.advance(20.0)
            raise isolated.Timeout("stalled")
        retry_timeouts.append(timeout)
        return _RESULT

    def fake_stt_pcm(_audio, *, timeout, **_kwargs):
        clock.advance(timeout)
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=135.0,
        )

    # 20 s fault + 15 s delay + 60 s probe leaves 40 s of the 135 s deadline.
    assert retry_timeouts == [20.0]


def test_status_check_timeout_leaves_the_client_read_margin(tmp_path):
    """The status call keeps the same margin: its timeout plus 15 s fits the time left."""
    clock = FakeClock()
    status_timeouts: list[float] = []

    def fake_status(*, timeout):
        status_timeouts.append(timeout)
        raise client.Busy("alive")

    probes = 0

    def fake_stt_pcm(_audio, **_kwargs):
        nonlocal probes
        probes += 1
        clock.advance(10.0)
        raise client.Busy("queue full")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=isolated.Timeout("stalled")),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
        patch("wilted.transcribe.client.status", side_effect=fake_status),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=100.0,
        )

    # Probe 1 at 15 s fails at 25 s: 75 s left, 10 s status timeout. Probe 2 waits 30 s to 55 s,
    # fails at 65 s with 35 s left: status timeout 10. Probe 3 would wait 60 s: nothing fits.
    assert status_timeouts == [10.0, 10.0]
    for timeout in status_timeouts:
        assert timeout + 15.0 <= 100.0 - 25.0


@pytest.mark.parametrize(
    "status_errors",
    [
        [client.ConnectionLost("unexpected frame"), client.ConnectionLost("unexpected frame")],
        [client.ConnectionLost("stream dropped during reply")] * 6,
        [isolated.Timeout("broker timeout frame")] * 6,
        [client.Busy("busy")] * 6,
        [client.ProtocolMismatch("1 != 2")] * 6,
    ],
)
def test_status_errors_from_a_running_broker_never_trigger_a_restart(tmp_path, status_errors):
    """ConnectionLost (not a reply timeout), Timeout, Busy and ProtocolMismatch mean the broker is up."""
    kickstarts = _run_failed_service(tmp_path, status_errors, clock=FakeClock())
    assert kickstarts == []


def test_unexpected_frame_between_failed_status_calls_resets_the_count(tmp_path):
    """A running broker's odd reply between two dead-looking calls restarts the count."""
    errors = [client.DaemonUnavailable("absent"), client.ConnectionLost("unexpected frame")] * 4
    assert _run_failed_service(tmp_path, errors, clock=FakeClock()) == []


@pytest.mark.parametrize(
    "status_errors",
    [
        [client.DaemonUnavailable("absent"), client.DaemonUnavailable("refused")],
        [client.DaemonUnavailable("absent"), _reply_timeout()],
        [_reply_timeout(), _reply_timeout()],
    ],
)
def test_absent_socket_and_reply_timeout_each_count_toward_a_restart(tmp_path, status_errors):
    """Two failed status calls in a row, absent/refused socket or reply timeout, restart once."""
    kickstarts = _run_failed_service(tmp_path, status_errors, clock=FakeClock())
    assert len(kickstarts) == 1
    assert kickstarts[0][:3] == ["launchctl", "kickstart", "-k"]


# --- Wall-clock cap enforced outside the client ---------------------------------------------
#
# The client's own timeout applies per socket read (timeout + 15 s each), so a reply header
# that arrives late followed by a stalled body outlives it. These tests model a call that never
# returns in time: it blocks on an event for up to 3 real seconds, then returns a normal
# result. Without the cap the call "succeeds" late, so the assertions below fail.


class StalledDaemon:
    """Blocks daemon calls (as a silent or body-stalled broker does) and fakes the cap's expiry."""

    def __init__(self, clock: FakeClock) -> None:
        self.clock = clock
        self.release = threading.Event()
        self.caps: list[float] = []

    def block(self, result):
        """Return a fake daemon function that stalls, then (too late) returns ``result``."""

        def stalled(*_args, **_kwargs):
            self.release.wait(3.0)
            return result

        return stalled

    def wait_for_call(self, done: threading.Event, cap_s: float) -> bool:
        """Stand-in for the real wait: quick calls finish, stalled ones burn the whole cap."""
        if done.wait(0.5):
            return True
        self.caps.append(cap_s)
        self.clock.advance(cap_s)
        return False


@pytest.fixture
def stalled(monkeypatch):
    daemon = StalledDaemon(FakeClock())
    monkeypatch.setattr(speech_daemon_calls, "_wait_for_call", daemon.wait_for_call)
    yield daemon
    daemon.release.set()


def test_wall_clock_cap_abandons_a_call_that_never_returns():
    """The real wait stops after the cap and raises an untagged Timeout, not a culprit fault."""
    release = threading.Event()
    started = time.monotonic()
    try:
        with pytest.raises(isolated.Timeout) as caught:
            speech_daemon_calls.call_with_wall_clock_cap(lambda: release.wait(5.0), cap_s=0.05)
    finally:
        release.set()

    assert time.monotonic() - started < 2.0
    assert not speech_daemon_calls.is_culprit_fault(caught.value)


def test_wall_clock_cap_passes_results_and_exceptions_through():
    assert speech_daemon_calls.call_with_wall_clock_cap(lambda x: x + 1, 1, cap_s=5.0) == 2
    error = client.Busy("queue full")

    def fails():
        raise error

    with pytest.raises(client.Busy) as caught:
        speech_daemon_calls.call_with_wall_clock_cap(fails, cap_s=5.0)
    assert caught.value is error


def test_retry_whose_body_stalls_is_capped_at_time_left_less_reserve(tmp_path, stalled):
    """200 s left: the retry gets a 180 s request timeout AND a 180 s wall-clock cap, never 330 s."""
    clock = stalled.clock
    stt_timeouts: list[float] = []
    stt_calls = 0

    def fake_stt_path(_audio_path, *, timeout, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        stt_timeouts.append(timeout)
        if stt_calls == 1:
            raise isolated.Timeout("stalled")
        return stalled.block(_RESULT)()

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", return_value={"text": ""}),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=215.0,  # the probe delay uses 15 s: the retry starts with 200 s left
        )

    # The stalled retry was cut off after 180 s, leaving the 20 s reserve before the deadline.
    assert stt_timeouts == [195.0, 180.0]
    assert 180.0 in stalled.caps
    assert clock.now <= 215.0 - 20.0


def test_silent_broker_cannot_hold_the_initial_call_past_the_worker_deadline(tmp_path, stalled):
    """The first call is capped too: a silent broker ends in speech-service-unavailable in time."""
    clock = stalled.clock
    stt_timeouts: list[float] = []

    def fake_stt_path(_audio_path, *, timeout, **_kwargs):
        stt_timeouts.append(timeout)
        return stalled.block(_RESULT)()

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.status", side_effect=client.DaemonUnavailable("down")),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=100.0,
        )

    # 100 s left: the 1,800 s initial timeout shrinks to 80 s and the wall-clock cap is 80 s.
    assert stt_timeouts == [80.0]
    assert stalled.caps[0] == 80.0
    assert clock.now <= 100.0


def test_probe_that_stalls_is_capped_and_never_succeeds_late(tmp_path, stalled):
    """A probe whose body stalls ends at its cap as a failed probe, not as a late pass."""
    clock = stalled.clock
    probe_timeouts: list[float] = []
    stt_calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        if stt_calls == 1:
            raise isolated.Timeout("stalled")
        return _RESULT

    def fake_stt_pcm(_audio, *, timeout, **_kwargs):
        probe_timeouts.append(timeout)
        return stalled.block({"text": ""})()

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
        patch("wilted.transcribe.client.status", side_effect=client.Busy("busy")),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=400.0,
        )

    # 15 s delay, then 385 s left: client timeout 60 s, cap 365 s. The stalled probe fails.
    assert probe_timeouts == [60.0]
    assert stalled.caps == [365.0]
    assert stt_calls == 1
    assert clock.now <= 400.0 - 20.0


def test_status_call_that_stalls_is_capped_and_counts_as_a_silent_broker(tmp_path, monkeypatch, stalled):
    """A status call that outlives its cap shows a silent broker, like a reply timeout."""
    monkeypatch.setenv("WILTED_SPEECH_WAIT_S", "100")
    clock = stalled.clock
    status_timeouts: list[float] = []

    def fake_status(*, timeout):
        status_timeouts.append(timeout)
        return stalled.block({})()

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=isolated.Timeout("stalled")),
        patch("wilted.transcribe.client.stt_pcm", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.status", side_effect=fake_status),
        pytest.raises(TranscriptionServiceUnavailable),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            clock=clock.clock,
            sleep=clock.sleep,
            worker_deadline=7000.0,
        )

    # The wait budget ends at 100 s: after the 15 s probe delay 85 s remain, so the status
    # call gets a 10 s timeout and a 65 s cap, and no call runs past the 80 s mark.
    assert status_timeouts == [10.0]
    assert stalled.caps == [65.0]
    assert clock.now <= 100.0 - 20.0
    assert speech_daemon_calls.status_proves_broker_dead(speech_daemon_calls.CallCapExpired("cap"))
