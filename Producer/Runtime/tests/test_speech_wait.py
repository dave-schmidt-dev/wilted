"""Tests for speech-daemon wait, probing, kickstart, and culprit fault detection."""

from __future__ import annotations

import os
import subprocess
from unittest.mock import patch

import pytest
from speech_stack import client, isolated

from wilted.transcribe import (
    COHERE_TRANSCRIBE_2_0_Q4_MODEL,
    COHERE_TRANSCRIBE_2_0_Q4_REVISION,
    PARAKEET_TDT_0_6B_V3_INT8_MODEL,
    PARAKEET_TDT_0_6B_V3_MODEL,
    TranscriptionEpisodeFault,
    TranscriptionServiceUnavailable,
    TranscriptionTimeout,
    transcribe_audio,
)

pytestmark = pytest.mark.usefixtures("execution_capability")

_COHERE_RESULT = {
    "text": "Welcome back to the show.",
    "model": COHERE_TRANSCRIBE_2_0_Q4_MODEL,
    "model_revision": COHERE_TRANSCRIBE_2_0_Q4_REVISION,
    "segments": [{"start_s": 0.5, "end_s": 2.5, "text": "Welcome back to the show."}],
}

_PARAKEET_RESULT = {
    "text": "Hello from parakeet.",
    "segments": [{"start_s": 0.0, "end_s": 2.0, "text": "Hello from parakeet."}],
}


class FakeClock:
    """Deterministic monotonic clock + sleep pair for speech wait tests."""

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


def _with_culprit(exc: Exception, *, culprit: bool, via_details: bool = True) -> Exception:
    if via_details:
        exc.details = {"culprit": culprit}
    else:
        exc.culprit = culprit
    return exc


def _reply_timeout() -> client.ConnectionLost:
    """The ConnectionLost the real client raises when a silent broker never replies."""
    try:
        raise TimeoutError("timed out")
    except TimeoutError as exc:
        try:
            raise client.ConnectionLost("speech daemon reply timed out after 25s") from exc
        except client.ConnectionLost as lost:
            return lost


# speech_stack.client waits `timeout` + this long for a reply after connecting and uploading.
_CLIENT_READ_MARGIN_S = 15.0


@pytest.fixture(autouse=True)
def cached_weights(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("SPEECH_STACK_STATE_DIR", raising=False)
    monkeypatch.delenv("WILTED_PIPELINE_TIMEOUT_S", raising=False)
    monkeypatch.delenv("WILTED_SPEECH_WAIT_S", raising=False)
    monkeypatch.delenv("WILTED_TRANSCRIBE_TIMEOUT_S", raising=False)
    with patch(
        "huggingface_hub.hf_hub_download",
        side_effect=lambda repo, filename, **kwargs: "/fixture/bf16/" + filename,
    ):
        yield


def test_cohere_timeout_then_passing_probe_then_success_uses_cohere_model(tmp_path):
    """A Cohere Timeout, passing probe on cohere-transcribe-2.0-q4, then success returns cues."""
    clock = FakeClock()
    progress: list[tuple[str, str]] = []
    stt_calls: list[dict] = []
    probe_calls: list[tuple[bytes, dict]] = []
    kickstarts: list[list[str]] = []

    def fake_stt_path(audio_path, **kwargs):
        stt_calls.append({"audio_path": audio_path, **kwargs})
        if len(stt_calls) == 1:
            raise isolated.Timeout("stalled: no progress for 180s")
        return _COHERE_RESULT

    def fake_stt_pcm(audio, **kwargs):
        probe_calls.append((audio, kwargs))
        return {"text": ""}

    audio = tmp_path / "episode.mp3"
    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        segments = transcribe_audio(
            audio,
            model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL,
            chunk_duration=90.0,
            overlap_duration=10.0,
            on_progress=lambda stage, detail: progress.append((stage, detail)),
            clock=clock.clock,
            sleep=clock.sleep,
            subprocess_run=lambda cmd, **kw: kickstarts.append(cmd),
        )

    assert [(s.start_s, s.end_s, s.text) for s in segments] == [(0.5, 2.5, "Welcome back to the show.")]
    assert len(probe_calls) == 1
    pcm, probe_kwargs = probe_calls[0]
    assert pcm == bytes(4 * 16000)
    assert probe_kwargs == {
        "sample_rate": 16000,
        "model": COHERE_TRANSCRIBE_2_0_Q4_MODEL,
        "timeout": 60.0,
        "__probe__": True,
    }
    assert len(stt_calls) == 2
    assert stt_calls[0]["model"] == COHERE_TRANSCRIBE_2_0_Q4_MODEL
    assert stt_calls[1]["model"] == COHERE_TRANSCRIBE_2_0_Q4_MODEL
    assert stt_calls[1]["chunk_duration"] == 90.0
    assert stt_calls[1]["overlap_duration"] == 10.0
    assert clock.sleeps == [15.0]
    assert kickstarts == []
    assert progress == [
        ("speech.wait", "Waiting \u00b7 Speech service not responding"),
        ("transcript.stt.resume", f"episode.mp3 \u00b7 {COHERE_TRANSCRIBE_2_0_Q4_MODEL}"),
    ]


@pytest.mark.parametrize(
    "fault",
    [
        isolated.Timeout("stalled"),
        client.ConnectionLost("socket closed"),
        client.DaemonUnavailable("socket refused"),
        isolated.GpuAborted("SIGABRT"),
        isolated.GpuSegfault("SIGSEGV"),
    ],
)
def test_every_daemon_fault_enters_wait_and_preserves_int8_model_and_settings(tmp_path, fault):
    """Every retryable speech-daemon fault waits, probes the exact daemon model, and retries."""
    clock = FakeClock()
    attempts = 0
    probe_models: list[str] = []
    retry_kwargs: list[dict] = []

    def fake_stt_path(_audio_path, **kwargs):
        nonlocal attempts
        attempts += 1
        retry_kwargs.append(kwargs)
        if attempts == 1:
            raise fault
        return _PARAKEET_RESULT

    def fake_stt_pcm(_audio, **kwargs):
        probe_models.append(kwargs["model"])
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        segments = transcribe_audio(
            tmp_path / "ep.mp3",
            model_name=PARAKEET_TDT_0_6B_V3_INT8_MODEL,
            chunk_duration=75.0,
            overlap_duration=12.0,
            clock=clock.clock,
            sleep=clock.sleep,
        )

    assert len(segments) == 1
    assert probe_models == ["/fixture/bf16#linear-int8-g64"]
    assert retry_kwargs[0]["model"] == retry_kwargs[1]["model"] == "/fixture/bf16#linear-int8-g64"
    assert retry_kwargs[0]["chunk_duration"] == retry_kwargs[1]["chunk_duration"] == 75.0
    assert retry_kwargs[0]["overlap_duration"] == retry_kwargs[1]["overlap_duration"] == 12.0
    assert retry_kwargs[0]["sentence_split"] == retry_kwargs[1]["sentence_split"] is True


def test_transcript_stt_resume_follows_speech_wait_before_retry(tmp_path):
    """Order: fault -> speech.wait -> probe -> transcript.stt.resume -> retry."""
    clock = FakeClock()
    events: list[str] = []
    attempts = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal attempts
        attempts += 1
        events.append(f"stt_path:{attempts}")
        if attempts == 1:
            raise client.ConnectionLost("dropped")
        return _PARAKEET_RESULT

    def fake_stt_pcm(_audio, **_kwargs):
        events.append("stt_pcm")
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            on_progress=lambda stage, _detail: events.append(f"progress:{stage}"),
            clock=clock.clock,
            sleep=clock.sleep,
        )

    assert events == [
        "stt_path:1",
        "progress:speech.wait",
        "stt_pcm",
        "progress:transcript.stt.resume",
        "stt_path:2",
    ]


def test_probe_busy_does_not_end_wait_and_status_busy_never_triggers_kickstart(tmp_path):
    """Busy on probe keeps waiting; Busy on status proves broker is alive so no kickstart runs."""
    clock = FakeClock()
    stt_calls = 0
    probe_calls = 0
    status_calls = 0
    kickstarts: list[list[str]] = []

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        if stt_calls == 1:
            raise isolated.Timeout("stalled")
        return _PARAKEET_RESULT

    def fake_stt_pcm(_audio, **_kwargs):
        nonlocal probe_calls
        probe_calls += 1
        if probe_calls <= 2:
            raise client.Busy("queue full")
        return {"text": ""}

    def fake_status(**_kwargs):
        nonlocal status_calls
        status_calls += 1
        raise client.Busy("queue full")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
        patch("wilted.transcribe.client.status", side_effect=fake_status),
    ):
        segments = transcribe_audio(
            tmp_path / "ep.mp3",
            clock=clock.clock,
            sleep=clock.sleep,
            subprocess_run=lambda cmd, **kw: kickstarts.append(cmd),
        )

    assert len(segments) == 1
    assert probe_calls == 3
    assert status_calls == 2
    assert clock.sleeps == [15.0, 30.0, 60.0]
    assert kickstarts == []


def test_status_protocol_mismatch_resets_consecutive_failures_and_never_kickstarts(tmp_path):
    """ProtocolMismatch proves the broker is alive and resets the consecutive failure counter."""
    clock = FakeClock()
    stt_calls = 0
    probe_calls = 0
    status_responses = iter([
        client.DaemonUnavailable("absent"),
        client.ProtocolMismatch("version 1 != 2"),
        client.DaemonUnavailable("absent"),
    ])
    kickstarts: list[list[str]] = []

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        if stt_calls == 1:
            raise client.DaemonUnavailable("absent")
        return _PARAKEET_RESULT

    def fake_stt_pcm(_audio, **_kwargs):
        nonlocal probe_calls
        probe_calls += 1
        if probe_calls <= 3:
            raise client.DaemonUnavailable("absent")
        return {"text": ""}

    def fake_status(**_kwargs):
        raise next(status_responses)

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
        patch("wilted.transcribe.client.status", side_effect=fake_status),
    ):
        transcribe_audio(
            tmp_path / "ep.mp3",
            clock=clock.clock,
            sleep=clock.sleep,
            subprocess_run=lambda cmd, **kw: kickstarts.append(cmd),
        )

    assert probe_calls == 4
    assert clock.sleeps == [15.0, 30.0, 60.0, 120.0]
    assert kickstarts == []


def test_exhausted_budget_kickstarts_once_after_two_failed_status_calls(tmp_path):
    """Budget exhaustion raises TranscriptionServiceUnavailable; kickstart runs once after 2 failed status calls."""
    clock = FakeClock()
    events: list[str] = []
    kickstart_calls: list[tuple[list[str], float]] = []

    def fake_status(**_kwargs):
        events.append("status_fail")
        if events.count("status_fail") == 1:
            raise client.DaemonUnavailable("socket absent")
        raise _reply_timeout()

    def fake_run(cmd, **kwargs):
        events.append("kickstart")
        kickstart_calls.append((cmd, kwargs["timeout"]))
        return subprocess.CompletedProcess(cmd, 0, "", "")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.stt_pcm", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.status", side_effect=fake_status),
    ):
        with pytest.raises(TranscriptionServiceUnavailable):
            transcribe_audio(
                tmp_path / "ep.mp3",
                clock=clock.clock,
                sleep=clock.sleep,
                subprocess_run=fake_run,
            )

    assert clock.sleeps[:5] == [15.0, 30.0, 60.0, 120.0, 120.0]
    assert sum(clock.sleeps) < 1800.0
    assert events == ["status_fail", "status_fail", "kickstart"]
    assert kickstart_calls == [
        (["launchctl", "kickstart", "-k", f"gui/{os.getuid()}/local.speechd"], 10.0),
    ]


def test_kickstart_not_run_when_speech_stack_state_dir_is_set(tmp_path, monkeypatch):
    """A non-default daemon (SPEECH_STACK_STATE_DIR set) is never kickstarted via launchctl."""
    monkeypatch.setenv("SPEECH_STACK_STATE_DIR", str(tmp_path / "alt-state"))
    clock = FakeClock()
    kickstarts: list[list[str]] = []

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.stt_pcm", side_effect=client.DaemonUnavailable("down")),
        patch("wilted.transcribe.client.status", side_effect=client.DaemonUnavailable("down")),
    ):
        with pytest.raises(TranscriptionServiceUnavailable):
            transcribe_audio(
                tmp_path / "ep.mp3",
                clock=clock.clock,
                sleep=clock.sleep,
                subprocess_run=lambda cmd, **kw: kickstarts.append(cmd),
            )

    assert kickstarts == []


def test_retried_transcription_and_probes_never_run_past_worker_deadline(tmp_path, monkeypatch):
    """Every probe and retry caps its timeout to the worker deadline (WILTED_PIPELINE_TIMEOUT_S - 120)."""
    monkeypatch.setenv("WILTED_PIPELINE_TIMEOUT_S", "240")  # worker deadline = 120.0
    monkeypatch.setenv("WILTED_SPEECH_WAIT_S", "1800")
    worker_deadline = 120.0

    clock = FakeClock()
    probe_windows: list[tuple[float, float]] = []
    retry_windows: list[tuple[float, float]] = []
    stt_calls = 0

    def fake_stt_path(_audio_path, *, timeout, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        if stt_calls == 1:
            clock.advance(20.0)
            raise isolated.Timeout("stalled")
        retry_windows.append((clock.now, timeout))
        clock.advance(5.0)
        return _PARAKEET_RESULT

    def fake_stt_pcm(_audio, *, timeout, **_kwargs):
        probe_windows.append((clock.now, timeout))
        if len(probe_windows) == 1:
            clock.advance(10.0)
            raise client.Busy("still busy")
        clock.advance(5.0)
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
        patch("wilted.transcribe.client.status", side_effect=client.Busy("busy")),
    ):
        segments = transcribe_audio(
            tmp_path / "ep.mp3",
            clock=clock.clock,
            sleep=clock.sleep,
        )

    assert len(segments) == 1
    # Every client timeout leaves 20 s of the time left: the client waits timeout + 15 s for a reply.
    # Probe 1 starts at 35.0 (85.0 left -> timeout 60.0), ends at 45.0.
    # Probe 2 starts at 75.0 (45.0 left -> timeout 25.0), ends at 80.0.
    # Retry starts at 80.0 (40.0 left -> timeout 20.0).
    assert probe_windows == [(35.0, 60.0), (75.0, 25.0)]
    assert retry_windows == [(80.0, 20.0)]
    for start, timeout in (*probe_windows, *retry_windows):
        assert start + timeout + _CLIENT_READ_MARGIN_S <= worker_deadline


def test_wait_ends_without_retry_when_probe_finishes_at_worker_deadline(tmp_path, monkeypatch):
    """If a passing probe lands on the deadline, no retry is started past it."""
    monkeypatch.setenv("WILTED_PIPELINE_TIMEOUT_S", "180")  # worker deadline = 60.0
    clock = FakeClock()
    stt_calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        clock.advance(20.0)
        raise isolated.Timeout("stalled")

    def fake_stt_pcm(_audio, *, timeout, **_kwargs):
        assert clock.now + timeout + _CLIENT_READ_MARGIN_S <= 60.0
        clock.advance(timeout)
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        with pytest.raises(TranscriptionServiceUnavailable):
            transcribe_audio(
                tmp_path / "ep.mp3",
                clock=clock.clock,
                sleep=clock.sleep,
            )

    # Probe starts at 35.0 with 25.0 left -> timeout 5.0; only 20.0 remains for a retry, which
    # cannot fit a client timeout once the 20 s reserve is held back.
    assert stt_calls == 1
    assert clock.now == 40.0


def test_untagged_daemon_faults_never_count_toward_episode_fault(tmp_path):
    """SR-1: a pre-update daemon sends no culprit tag, so faults never trigger episode fault."""
    clock = FakeClock()
    faults = [
        isolated.Timeout("stalled"),
        isolated.GpuAborted("SIGABRT"),
        isolated.GpuSegfault("SIGSEGV"),
        isolated.Timeout("stalled again"),
    ]
    calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal calls
        calls += 1
        if calls <= len(faults):
            raise faults[calls - 1]
        return _PARAKEET_RESULT

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", return_value={"text": ""}),
    ):
        segments = transcribe_audio(tmp_path / "ep.mp3", clock=clock.clock, sleep=clock.sleep)

    assert len(segments) == 1
    assert calls == 5


def test_untagged_gpu_aborted_fanout_and_transport_errors_never_count_toward_episode_fault(tmp_path):
    """Untagged GpuAborted fan-out errors and transport errors never count toward episode fault."""
    clock = FakeClock()
    faults = [
        _with_culprit(isolated.GpuAborted("fan-out 1"), culprit=False, via_details=True),
        isolated.GpuAborted("fan-out 2"),
        _with_culprit(isolated.GpuAborted("fan-out 3"), culprit=False, via_details=False),
        _with_culprit(client.DaemonUnavailable("down"), culprit=True, via_details=True),
        _with_culprit(client.ConnectionLost("lost"), culprit=True, via_details=True),
    ]
    calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal calls
        calls += 1
        if calls <= len(faults):
            raise faults[calls - 1]
        return _PARAKEET_RESULT

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", return_value={"text": ""}),
    ):
        segments = transcribe_audio(tmp_path / "ep.mp3", clock=clock.clock, sleep=clock.sleep)

    assert len(segments) == 1
    assert calls == 6


def test_three_culprit_tagged_faults_each_followed_by_passing_probe_raise_episode_fault(tmp_path):
    """Three culprit-tagged faults (Timeout/GpuAborted/GpuSegfault), each probed healthy, raise episode fault."""
    clock = FakeClock()
    faults = [
        _with_culprit(isolated.Timeout("stalled: no progress for 180s"), culprit=True, via_details=True),
        _with_culprit(isolated.GpuAborted("SIGABRT"), culprit=True, via_details=False),
        _with_culprit(isolated.GpuSegfault("SIGSEGV"), culprit=True, via_details=True),
    ]
    stt_calls = 0
    probe_calls = 0
    stages: list[str] = []

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        raise faults[stt_calls - 1]

    def fake_stt_pcm(_audio, **_kwargs):
        nonlocal probe_calls
        probe_calls += 1
        return {"text": ""}

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
    ):
        with pytest.raises(TranscriptionEpisodeFault):
            transcribe_audio(
                tmp_path / "ep.mp3",
                model_name=PARAKEET_TDT_0_6B_V3_MODEL,
                on_progress=lambda stage, _detail: stages.append(stage),
                clock=clock.clock,
                sleep=clock.sleep,
            )

    assert stt_calls == 3
    assert probe_calls == 3
    assert stages == [
        "speech.wait",
        "transcript.stt.resume",
        "speech.wait",
        "transcript.stt.resume",
        "speech.wait",
    ]


def test_third_culprit_fault_without_passing_probe_raises_service_unavailable(tmp_path):
    """If the service never recovers after the third culprit fault, it is service-unavailable, not episode-fault."""
    clock = FakeClock()
    stt_calls = 0
    probe_calls = 0

    def fake_stt_path(_audio_path, **_kwargs):
        nonlocal stt_calls
        stt_calls += 1
        raise _with_culprit(isolated.GpuAborted(f"crash {stt_calls}"), culprit=True)

    def fake_stt_pcm(_audio, **_kwargs):
        nonlocal probe_calls
        probe_calls += 1
        if probe_calls <= 2:
            return {"text": ""}
        raise client.DaemonUnavailable("dead")

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=fake_stt_path),
        patch("wilted.transcribe.client.stt_pcm", side_effect=fake_stt_pcm),
        patch("wilted.transcribe.client.status", side_effect=client.DaemonUnavailable("dead")),
    ):
        with pytest.raises(TranscriptionServiceUnavailable):
            transcribe_audio(
                tmp_path / "ep.mp3",
                clock=clock.clock,
                sleep=clock.sleep,
                subprocess_run=lambda cmd, **kw: subprocess.CompletedProcess(cmd, 0, "", ""),
            )

    assert stt_calls == 3


def test_wait_for_service_false_fails_fast_for_refill_passes(tmp_path):
    """Refill passes disable waiting and immediately receive the direct TranscriptionError subclass."""
    clock = FakeClock()
    progress: list[tuple[str, str]] = []

    with (
        patch("wilted.transcribe.client.stt_path", side_effect=isolated.Timeout("crop timed out")),
        patch("wilted.transcribe.client.stt_pcm", side_effect=AssertionError("must not probe")),
    ):
        with pytest.raises(TranscriptionTimeout):
            transcribe_audio(
                tmp_path / "crop.wav",
                wait_for_service=False,
                on_progress=lambda stage, detail: progress.append((stage, detail)),
                clock=clock.clock,
                sleep=clock.sleep,
            )

    assert clock.sleeps == []
    assert progress == []
