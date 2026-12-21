"""End-to-end worker tests for speech-service waiting, refill isolation, and failure codes."""
from __future__ import annotations

import contextlib
import importlib
import io
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

from wilted_worker import cue_timing as _worker_cue_timing
from wilted_worker import stt_refill as _worker_stt_refill
from wilted_worker import transcript_sources as _worker_transcript_sources
from worker_test_support import REPO_ROOT, install_fake_wilted, wp


_RUNTIME_SRC = str(REPO_ROOT / "Producer" / "Runtime" / "src")

_COHERE_OK_REPLY = {
    "text": "Welcome back to the show.",
    "model": wp.ALIGNED_STT_COHERE_MODEL,
    "model_revision": wp.ALIGNED_STT_COHERE_REVISION,
    "segments": [{"start_s": 0.5, "end_s": 2.5, "text": "Welcome back to the show."}],
}


class _FakeClock:
    def __init__(self, start: float = 0.0) -> None:
        self.now = start
        self.sleeps: list[float] = []

    def clock(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.now += seconds


@contextlib.contextmanager
def _real_wilted_runtime():
    """Load the real wilted.transcribe and speech_stack.client, restoring sys.modules on exit."""
    saved_modules = {
        name: mod
        for name, mod in sys.modules.items()
        if name == "wilted"
        or name.startswith("wilted.")
        or name == "speech_stack"
        or name.startswith("speech_stack.")
    }
    added_path = False
    if _RUNTIME_SRC not in sys.path:
        sys.path.insert(0, _RUNTIME_SRC)
        added_path = True
    try:
        for name in list(saved_modules):
            sys.modules.pop(name, None)
        speech_client = importlib.import_module("speech_stack.client")
        speech_isolated = importlib.import_module("speech_stack.isolated")
        transcribe_mod = importlib.import_module("wilted.transcribe")
        yield transcribe_mod, speech_client, speech_isolated
    finally:
        for name in list(sys.modules):
            if (
                name == "wilted"
                or name.startswith("wilted.")
                or name == "speech_stack"
                or name.startswith("speech_stack.")
            ):
                sys.modules.pop(name, None)
        sys.modules.update(saved_modules)
        if added_path and _RUNTIME_SRC in sys.path:
            sys.path.remove(_RUNTIME_SRC)


def _parse_stderr_records(raw: str) -> list[dict]:
    records = []
    for line in raw.splitlines():
        line = line.strip()
        if line.startswith("{"):
            records.append(json.loads(line))
    return records


class _FakeSpeechDaemon:
    """A fake speech daemon on a real Unix socket, speaking the frame protocol.

    ``reply(kind)`` returns the encoded frame to send back for each REQUEST. Every decoded
    request is kept in ``requests``, and the byte length of each AUDIO upload in ``audio_bytes``.
    """

    def __init__(self, state_dir: str, protocol, reply) -> None:
        self._protocol = protocol
        self._reply = reply
        self.requests: list[dict] = []
        self.audio_bytes: list[int] = []
        self._stop = threading.Event()
        self._server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        path = os.path.join(state_dir, "speechd.sock")
        # sun_path is 104 bytes on macOS and a deep scratch directory can exceed it. Then the
        # socket is bound and dialled by a relative name from inside ``state_dir``.
        self.relative = len(os.fsencode(path)) >= 100
        if self.relative:
            with contextlib.chdir(state_dir):
                self._server.bind("speechd.sock")
        else:
            self._server.bind(path)
        self._server.listen(8)
        self._server.settimeout(0.1)
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self) -> "_FakeSpeechDaemon":
        self._thread.start()
        return self

    def __exit__(self, *_exc) -> None:
        self._stop.set()
        self._thread.join(timeout=5)
        self._server.close()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with conn:
                conn.settimeout(5)
                try:
                    self._handle(conn)
                except (OSError, ConnectionError, ValueError):
                    continue

    def _handle(self, conn: socket.socket) -> None:
        protocol = self._protocol
        _ftype, body = protocol.read_frame_blocking(conn.recv)
        request = protocol.decode_json(body)
        self.requests.append(request)
        if request["kind"] == "stt_pcm":
            _atype, audio = protocol.read_frame_blocking(conn.recv)
            self.audio_bytes.append(len(audio))
        conn.sendall(self._reply(request["kind"]))


class SpeechWaitWorkerPipelineTests(unittest.TestCase):
    """Worker entry-point and pipeline tests for speech-service recovery."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="wilted-speech-wait-")
        self.addCleanup(self.temporary.cleanup)
        self.audio = Path(REPO_ROOT / "Producer" / "Workers" / "test_wilted_pipeline.py")

    def _run_main(self, request: dict) -> tuple[int, dict, list[dict]]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(wp.signal, "signal"),
            mock.patch.object(wp.os, "setpgid"),
            mock.patch.object(wp.faulthandler, "enable"),
            mock.patch("sys.stdin", io.StringIO(json.dumps(request))),
            mock.patch("sys.stdout", stdout),
            redirect_stderr(stderr),
        ):
            code = wp.main()
        return code, json.loads(stdout.getvalue()), _parse_stderr_records(stderr.getvalue())

    def test_worker_entrypoint_emits_speech_wait_and_resume_to_stderr_on_timeout_recovery(self):
        """PM-2: against a fake daemon on a real Unix socket, stderr gets speech.wait then resume.

        The real speech_stack client encodes every request, so the probe's ``__probe__`` flag,
        model, sample rate and PCM upload are checked on the wire, not on a mocked call.
        """
        clock = _FakeClock()
        with _real_wilted_runtime() as (transcribe_mod, _speech_client, speech_isolated):
            protocol = importlib.import_module("speech_stack.daemon.protocol")
            state_dir = tempfile.mkdtemp(prefix="sd-")
            self.addCleanup(shutil.rmtree, state_dir, ignore_errors=True)
            stt_calls = 0

            def reply(kind: str) -> bytes:
                nonlocal stt_calls
                if kind == "stt_path":
                    stt_calls += 1
                    if stt_calls == 1:
                        return protocol.encode_json(
                            protocol.FrameType.ERROR,
                            {"error_class": "Timeout", "message": "stalled: no progress for 180s"},
                        )
                    return protocol.encode_json(protocol.FrameType.RESULT, {"result": _COHERE_OK_REPLY})
                return protocol.encode_json(protocol.FrameType.RESULT, {"result": {"text": ""}})

            request = {
                "audioPath": str(self.audio),
                "workDir": self.temporary.name,
                "removeAds": False,
                "transcriptPolicy": "alwaysTranscribe",
                "sourceHash": "sha256:pm2-timeout-recovery",
                "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
                "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
            }
            with contextlib.ExitStack() as stack:
                daemon = stack.enter_context(_FakeSpeechDaemon(state_dir, protocol, reply))
                stack.enter_context(mock.patch.dict(os.environ, {"SPEECH_STACK_STATE_DIR": state_dir}))
                if daemon.relative:
                    stack.enter_context(contextlib.chdir(state_dir))
                    stack.enter_context(mock.patch.object(_speech_client, "socket_path", return_value="speechd.sock"))
                stack.enter_context(mock.patch.object(transcribe_mod.time, "monotonic", side_effect=clock.clock))
                stack.enter_context(mock.patch.object(transcribe_mod.time, "sleep", side_effect=clock.sleep))
                stack.enter_context(mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0))
                exit_code, response, records = self._run_main(request)

        self.assertEqual(exit_code, 0)
        self.assertTrue(response["ok"])
        self.assertEqual(response["text"], "Welcome back to the show.")
        self.assertEqual(clock.sleeps, [15.0])
        self.assertEqual([r["kind"] for r in daemon.requests], ["stt_path", "stt_pcm", "stt_path"])
        probe = daemon.requests[1]
        self.assertIs(probe["params"]["__probe__"], True)
        self.assertEqual(probe["params"]["model"], wp.ALIGNED_STT_COHERE_MODEL)
        self.assertEqual(probe["params"]["sample_rate"], 16000)
        self.assertEqual(probe["timeout"], 60.0)
        self.assertEqual(daemon.audio_bytes, [4 * 16000])
        for kind_request in (daemon.requests[0], daemon.requests[2]):
            self.assertEqual(kind_request["params"]["model"], wp.ALIGNED_STT_COHERE_MODEL)

        wait_indices = [
            i for i, rec in enumerate(records)
            if rec.get("stage") == "speech.wait"
            and rec.get("detail") == "Waiting \u00b7 Speech service not responding"
        ]
        resume_indices = [
            i for i, rec in enumerate(records)
            if rec.get("stage") == "transcript.stt.resume"
        ]
        self.assertEqual(len(wait_indices), 1, f"expected one speech.wait record, got {records}")
        self.assertEqual(len(resume_indices), 1, f"expected one transcript.stt.resume record, got {records}")
        self.assertLess(wait_indices[0], resume_indices[0])

    def test_worker_deadline_counts_from_worker_start_not_from_speech_entry(self):
        """Earlier worker stages use the time: recovery never starts a probe past the worker deadline."""
        clock = _FakeClock()

        def slow_probe_duration(_path):
            clock.now += 7070.0  # earlier stages ran 7070 s of the 7200 s worker limit
            return 10.0

        with _real_wilted_runtime() as (transcribe_mod, speech_client, speech_isolated):
            request = {
                "audioPath": str(self.audio),
                "workDir": self.temporary.name,
                "removeAds": False,
                "transcriptPolicy": "alwaysTranscribe",
                "sourceHash": "sha256:worker-deadline",
                "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
                "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
            }
            env_without_limit = {k: v for k, v in os.environ.items() if k != "WILTED_PIPELINE_TIMEOUT_S"}
            with (
                mock.patch.dict(os.environ, env_without_limit, clear=True),
                mock.patch.object(speech_client, "stt_path", side_effect=speech_isolated.Timeout("stalled")),
                mock.patch.object(speech_client, "stt_pcm", side_effect=AssertionError("no probe may start")),
                mock.patch.object(transcribe_mod.time, "monotonic", side_effect=clock.clock),
                mock.patch.object(transcribe_mod.time, "sleep", side_effect=clock.sleep),
                mock.patch.object(_worker_cue_timing, "probe_duration", side_effect=slow_probe_duration),
            ):
                exit_code, response, _records = self._run_main(request)

        self.assertEqual(exit_code, 1)
        self.assertEqual(response["code"], "speech-service-waiting")
        self.assertEqual(clock.sleeps, [])

    def test_refill_pass_fault_keeps_todays_handling_and_does_not_enter_wait(self):
        """A daemon fault during a refill crop fails fast and never enters speech.wait."""
        stt_calls = 0

        with _real_wilted_runtime() as (transcribe_mod, speech_client, speech_isolated):
            def fake_stt_path(_audio_path, **_kwargs):
                nonlocal stt_calls
                stt_calls += 1
                if stt_calls == 1:
                    # Large hole from 5 s to 50 s triggers refill_holes.
                    return {
                        "text": "Opening. Closing.",
                        "segments": [
                            {
                                "start_s": 0.0,
                                "end_s": 5.0,
                                "text": "Opening.",
                                "tokens": [{"text": "Opening.", "start_s": 0.0, "end_s": 1.0}],
                            },
                            {
                                "start_s": 50.0,
                                "end_s": 55.0,
                                "text": "Closing.",
                                "tokens": [{"text": "Closing.", "start_s": 50.0, "end_s": 51.0}],
                            },
                        ],
                    }
                raise speech_isolated.Timeout("refill crop timed out")

            cap_mod = importlib.import_module("wilted.execution_capability")
            stderr = io.StringIO()
            with (
                cap_mod.execution_capability_scope(
                    owner_id="test-refill",
                    data_dir=Path(self.temporary.name),
                ),
                mock.patch.object(transcribe_mod, "_daemon_model", return_value="/fixture/bf16"),
                mock.patch.object(speech_client, "stt_path", side_effect=fake_stt_path),
                mock.patch.object(
                    speech_client,
                    "stt_pcm",
                    side_effect=AssertionError("refill pass must never probe"),
                ),
                mock.patch.object(
                    transcribe_mod.time,
                    "sleep",
                    side_effect=AssertionError("refill pass must never sleep"),
                ),
                mock.patch.object(_worker_stt_refill, "TranscriptionError", transcribe_mod.TranscriptionError),
                mock.patch.object(_worker_stt_refill.subprocess, "run"),
                mock.patch.object(_worker_cue_timing, "probe_duration", return_value=60.0),
                redirect_stderr(stderr),
            ):
                segments = _worker_transcript_sources.transcribe_with_daemon(
                    self.audio,
                    wp.ALIGNED_STT_MODEL,
                )

        self.assertGreater(stt_calls, 1)
        self.assertEqual([s.text for s in segments], ["Opening.", "Closing."])
        stages = [rec["stage"] for rec in _parse_stderr_records(stderr.getvalue())]
        self.assertIn("transcript.stt.refill.failed", stages)
        self.assertNotIn("speech.wait", stages)
        self.assertNotIn("transcript.stt.resume", stages)

    def test_three_culprit_tagged_faults_yield_speech_episode_fault_on_cohere_and_parakeet(self):
        """Three culprit-tagged faults each followed by a passing probe yield speech-episode-fault."""
        for model, extra in (
            (
                wp.ALIGNED_STT_COHERE_MODEL,
                {"alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION},
            ),
            (wp.ALIGNED_STT_MODEL, {}),
        ):
            with self.subTest(model=model):
                clock = _FakeClock()
                with _real_wilted_runtime() as (transcribe_mod, speech_client, speech_isolated):
                    faults = [
                        speech_isolated.Timeout("stalled"),
                        speech_isolated.GpuAborted("SIGABRT"),
                        speech_isolated.GpuSegfault("SIGSEGV"),
                    ]
                    for exc in faults:
                        exc.details = {"culprit": True}
                    attempts = 0

                    def fake_stt_path(_audio_path, **_kwargs):
                        nonlocal attempts
                        attempts += 1
                        raise faults[attempts - 1]

                    request = {
                        "audioPath": str(self.audio),
                        "workDir": self.temporary.name,
                        "removeAds": False,
                        "transcriptPolicy": "alwaysTranscribe",
                        "sourceHash": f"sha256:episode-fault-{model}",
                        "alignedTranscriptModel": model,
                        **extra,
                    }
                    with (
                        mock.patch.object(transcribe_mod, "_daemon_model", return_value=model),
                        mock.patch.object(speech_client, "stt_path", side_effect=fake_stt_path),
                        mock.patch.object(speech_client, "stt_pcm", return_value={"text": ""}),
                        mock.patch.object(transcribe_mod.time, "monotonic", side_effect=clock.clock),
                        mock.patch.object(transcribe_mod.time, "sleep", side_effect=clock.sleep),
                        mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0),
                    ):
                        exit_code, response, _records = self._run_main(request)

                self.assertEqual(exit_code, 1)
                self.assertFalse(response["ok"])
                self.assertEqual(response["code"], "speech-episode-fault")
                self.assertEqual(response["message"], "The speech model fails on this episode's audio")
                self.assertEqual(attempts, 3)

    def test_exhausted_budget_yields_speech_service_waiting_and_kickstarts_after_two_failed_status(self):
        """Exhausted wait yields speech-service-waiting; kickstart runs once after two failed status calls."""
        clock = _FakeClock()
        events: list[str] = []
        kickstart_cmds: list[list[str]] = []

        with _real_wilted_runtime() as (transcribe_mod, speech_client, _speech_isolated):
            def fake_status(**_kwargs):
                events.append("status_fail")
                raise speech_client.DaemonUnavailable("socket absent")

            def fake_run(cmd, **kwargs):
                events.append("kickstart")
                kickstart_cmds.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, "", "")

            request = {
                "audioPath": str(self.audio),
                "workDir": self.temporary.name,
                "removeAds": False,
                "transcriptPolicy": "alwaysTranscribe",
                "sourceHash": "sha256:exhausted-budget",
                "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
                "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
            }
            env_without_state = {k: v for k, v in os.environ.items() if k != "SPEECH_STACK_STATE_DIR"}
            with (
                mock.patch.dict(os.environ, env_without_state, clear=True),
                mock.patch.object(speech_client, "stt_path", side_effect=speech_client.DaemonUnavailable("down")),
                mock.patch.object(speech_client, "stt_pcm", side_effect=speech_client.DaemonUnavailable("down")),
                mock.patch.object(speech_client, "status", side_effect=fake_status),
                mock.patch.object(transcribe_mod.time, "monotonic", side_effect=clock.clock),
                mock.patch.object(transcribe_mod.time, "sleep", side_effect=clock.sleep),
                mock.patch.object(transcribe_mod.subprocess, "run", side_effect=fake_run),
                mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0),
            ):
                exit_code, response, _records = self._run_main(request)

        self.assertEqual(exit_code, 1)
        self.assertFalse(response["ok"])
        self.assertEqual(response["code"], "speech-service-waiting")
        self.assertEqual(response["message"], "The speech service did not recover within 30 minutes")
        self.assertEqual(events, ["status_fail", "status_fail", "kickstart"])
        self.assertEqual(kickstart_cmds, [["launchctl", "kickstart", "-k", f"gui/{os.getuid()}/local.speechd"]])

    def test_speech_probe_request_returns_ok_or_unavailable_with_one_probe_call(self):
        """The app's recurring check: one one-second probe, reported as ok or unavailable, never a failure."""
        with _real_wilted_runtime() as (_transcribe_mod, speech_client, speech_isolated):
            with mock.patch.object(speech_client, "stt_pcm", return_value={"text": ""}) as probe:
                exit_code, response, _records = self._run_main({"operation": "speech-probe"})
            self.assertEqual(exit_code, 0)
            self.assertEqual(response["ok"], True)
            self.assertEqual(response["speech"], "ok")
            self.assertEqual(probe.call_count, 1)
            self.assertTrue(probe.call_args.kwargs["__probe__"])
            self.assertEqual(len(probe.call_args.args[0]), 4 * 16000)  # one second of float32 silence

            for fault in (speech_isolated.Timeout("stalled"), speech_client.DaemonUnavailable("down")):
                with self.subTest(fault=type(fault).__name__):
                    with mock.patch.object(speech_client, "stt_pcm", side_effect=fault) as probe:
                        exit_code, response, _records = self._run_main({"operation": "speech-probe"})
                    self.assertEqual(exit_code, 0)
                    self.assertEqual(response["speech"], "unavailable")
                    self.assertEqual(probe.call_count, 1, "no backoff loop and no kickstart")

    def test_non_aligned_parakeet_fails_instead_of_returning_empty_transcript(self):
        """Non-aligned Parakeet runs re-raise speech-service-waiting and speech-episode-fault."""
        class TranscriptionServiceUnavailable(RuntimeError):
            pass

        class TranscriptionEpisodeFault(RuntimeError):
            pass

        cases = [
            (
                TranscriptionServiceUnavailable("timed out waiting"),
                "speech-service-waiting",
                "The speech service did not recover within 30 minutes",
            ),
            (
                TranscriptionEpisodeFault("3 culprit faults"),
                "speech-episode-fault",
                "The speech model fails on this episode's audio",
            ),
        ]
        for exc, expected_code, expected_message in cases:
            with self.subTest(code=expected_code):
                install_fake_wilted()
                sys.modules["wilted.transcribe"].TranscriptionServiceUnavailable = TranscriptionServiceUnavailable
                sys.modules["wilted.transcribe"].TranscriptionEpisodeFault = TranscriptionEpisodeFault
                sys.modules["wilted.transcribe"].transcribe_audio = mock.Mock(side_effect=exc)
                request = {
                    "audioPath": str(self.audio),
                    "workDir": self.temporary.name,
                    "removeAds": False,
                    "transcriptPolicy": "alwaysTranscribe",
                    "alignedTranscriptModel": wp.ALIGNED_STT_MODEL,
                }
                with redirect_stderr(io.StringIO()), self.assertRaises(wp.WorkerError) as raised:
                    wp.run(request)
                self.assertEqual(raised.exception.code, expected_code)
                self.assertEqual(str(raised.exception), expected_message)


if __name__ == "__main__":
    unittest.main()
