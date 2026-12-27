"""Synthetic subprocess, meter and cancellation checks for podcast loudness."""
from __future__ import annotations

import contextlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import types
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest import mock

from wilted_worker import cue_timing, labeller_cues, loudness
from wilted_worker.reporting import WorkerError
from worker_test_support import FakeSegment, WORKER_PATH, install_fake_wilted, synthetic_render, wp

ORIGINAL_MEASUREMENT = '{"input_i": -24.0, "input_tp": -3.0}'
FILTERED_MEASUREMENT = '{"input_i": -20.0, "input_tp": -3.5}'
ORIGINAL_VALUES = (-24.0, -3.0)
FILTERED_VALUES = (-20.0, -3.5)

_SYNTHETIC_CHILD = """
import json, os, sys, time
from pathlib import Path

payload = json.loads(sys.argv[1])
if payload.get("started"):
    Path(payload["started"]).write_text("started", encoding="utf-8")
gates = [Path(gate) for gate in payload.get("waitFor", [])]
deadline = time.monotonic() + 8
while any(not gate.exists() for gate in gates):
    if time.monotonic() > deadline:
        sys.exit(9)
    time.sleep(0.005)
noise = payload.get("noiseBlocks", 0)
if noise:
    block = b"chapter-like noise without any braces\\n" * 2048
    for _ in range(int(noise)):
        sys.stderr.buffer.write(block)
    sys.stderr.buffer.flush()
for piece in payload.get("hexPieces", []):
    sys.stderr.buffer.write(bytes.fromhex(piece))
    sys.stderr.buffer.flush()
    time.sleep(float(payload.get("pieceSeconds", 0)))
if payload.get("oversized"):
    sys.stderr.buffer.write(b"{" + b"a" * payload["oversized"] + b"}")
if payload.get("emit"):
    sys.stderr.buffer.write(payload["emit"].encode("utf-8"))
    sys.stderr.buffer.flush()
if payload.get("done"):
    Path(payload["done"]).write_text("done", encoding="utf-8")
if payload.get("closeStderr"):
    os.close(2)
hold = float(payload.get("holdSeconds", 0))
if hold:
    time.sleep(hold)
sys.exit(int(payload.get("exitCode", 0)))
"""


def child_script(payload: dict) -> list[str]:
    """A synthetic measurement child driven by one JSON payload argument."""
    return [sys.executable, "-c", _SYNTHETIC_CHILD, json.dumps(payload)]


@contextlib.contextmanager
def tracked_children(fail_second=False):
    """Track only our Popen handles. Never inspect other running processes."""
    popen = subprocess.Popen
    children = []

    def start(*args, **kwargs):
        if children and fail_second:
            raise OSError("second launch failed")
        proc = popen(*args, **kwargs)
        children.append(proc)
        return proc

    try:
        with mock.patch.object(loudness.subprocess, "Popen", side_effect=start):
            yield children
    finally:
        for proc in children:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
            proc.stderr.close()


def run_pair(original: dict, filtered: dict):
    return loudness._run_measurement_pair([child_script(original), child_script(filtered)])


class MeasurementPairOwnershipTests(unittest.TestCase):
    def test_both_children_begin_before_either_finishes_in_both_exit_orders(self):
        # A serial owner cannot pass the startup barrier. A second marker
        # controls the order in which the children publish their results.
        for first_to_finish in ("original", "filtered"):
            with self.subTest(first_to_finish=first_to_finish), \
                    tempfile.TemporaryDirectory(prefix="wilted-pair-begin-") as scratch:
                root = Path(scratch)
                started = [root / "original-started", root / "filtered-started"]
                done = [root / "original-done", root / "filtered-done"]
                original = {"started": str(started[0]), "waitFor": [str(started[1])],
                            "emit": ORIGINAL_MEASUREMENT, "done": str(done[0])}
                filtered = {"started": str(started[1]), "waitFor": [str(started[0])],
                            "emit": FILTERED_MEASUREMENT, "done": str(done[1])}
                if first_to_finish == "original":
                    filtered["waitFor"].append(str(done[0]))
                else:
                    original["waitFor"].append(str(done[1]))
                pair = run_pair(original, filtered)
                self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))
                self.assertTrue(all(marker.is_file() for marker in started + done))

    def test_failure_stops_and_reaps_the_peer_in_either_order(self):
        for failing in (0, 1):
            with self.subTest(failing=failing), tracked_children() as children:
                args = [{"holdSeconds": 30}, {"holdSeconds": 30}]
                args[failing] = {"exitCode": 3 + failing}
                started = time.monotonic()
                with self.assertRaises(WorkerError) as raised:
                    run_pair(*args)
                self.assertLess(time.monotonic() - started, 5)
                self.assertEqual(raised.exception.code, "cut-render-failed")
                self.assertIn(f"exited {3 + failing}", str(raised.exception))
                self.assertEqual(len(children), 2)
                self.assertTrue(all(p.returncode is not None and p.stderr.closed for p in children))

    def test_partial_launch_reaps_the_first_child(self):
        with tracked_children(fail_second=True) as children:
            with self.assertRaisesRegex(OSError, "second launch failed"):
                run_pair({"holdSeconds": 30}, {})
            self.assertEqual(len(children), 1)
            self.assertIsNotNone(children[0].returncode)
            self.assertTrue(children[0].stderr.closed)

    def test_exit_between_polls_cannot_publish_an_unparsed_result(self):
        # The first poll after EOF says the child is still alive. A second
        # poll can see its exit before the next result collection pass.
        children = []
        for payload in (ORIGINAL_MEASUREMENT, FILTERED_MEASUREMENT):
            read, write = os.pipe()
            with os.fdopen(write, "wb") as out:
                out.write(payload.encode())
            proc = mock.Mock(stderr=os.fdopen(read, "rb"), returncode=0)
            self.addCleanup(proc.stderr.close)
            after_eof = iter((None,))

            def poll(child=proc, pending=after_eof):
                return next(pending, 0) if child.stderr.closed else None

            proc.poll.side_effect = poll
            children.append(proc)
        with mock.patch.object(loudness.subprocess, "Popen", side_effect=children):
            self.assertEqual(run_pair({}, {}), (ORIGINAL_VALUES, FILTERED_VALUES))

    def test_simultaneous_failures_prefer_the_originals_own_error(self):
        children = []
        for code in (3, 4):
            read, write = os.pipe()
            os.close(write)
            proc = mock.Mock(stderr=os.fdopen(read, "rb"), returncode=code)
            self.addCleanup(proc.stderr.close)
            proc.poll.return_value = code
            children.append(proc)
        with mock.patch.object(loudness.subprocess, "Popen", side_effect=children), \
                self.assertRaises(WorkerError) as raised:
            run_pair({}, {})
        self.assertEqual(raised.exception.code, "cut-render-failed")
        self.assertIn("exited 3", str(raised.exception))
        for proc in children:
            proc.terminate.assert_not_called()
            proc.kill.assert_not_called()


class MeasurementPairDrainTests(unittest.TestCase):
    def test_only_one_active_stage_reports_and_elapsed_is_per_child(self):
        original = mock.Mock(started=1.0, running=True, stage="audio.loudness.measure.progress")
        leveled = mock.Mock(started=1.25, running=True, stage="audio.loudness.measure.level.progress")
        children = [original, leveled]
        stream = StringIO()
        with redirect_stderr(stream):
            loudness._report_pair_heartbeat(children, 2.0)
            original.running = False
            loudness._report_pair_heartbeat(children, 4.6)
            leveled.running = False
            loudness._report_pair_heartbeat(children, 7.25)
        self.assertEqual([json.loads(line) for line in stream.getvalue().splitlines()], [
            {"stage": original.stage, "detail": "ffmpeg running for 1s"},
            {"stage": leveled.stage, "detail": "ffmpeg running for 3s"},
        ])

    def test_heartbeats_follow_only_unfinished_work(self):
        for first in ("original", "filtered"):
            with self.subTest(first=first), tempfile.TemporaryDirectory() as scratch:
                a, b = Path(scratch) / "a", Path(scratch) / "b"
                stages = []

                def progress(stage, detail):
                    self.assertRegex(detail, r"^ffmpeg running for \d+s$")
                    stages.append(stage)
                    if first == "filtered" or stage == "audio.loudness.measure.level.progress":
                        b.touch()
                    if first == "original" or children[1].poll() is not None:
                        a.touch()

                with tracked_children() as children, \
                        mock.patch.object(loudness.reporting, "progress", side_effect=progress), \
                        mock.patch.object(loudness, "RENDER_PROGRESS_INTERVAL_S", 0.05), \
                        mock.patch.object(loudness, "RENDER_TIMEOUT_S", 5.0):
                    result = run_pair({"waitFor": [str(a)], "emit": ORIGINAL_MEASUREMENT},
                                      {"waitFor": [str(b)], "emit": FILTERED_MEASUREMENT})
                self.assertEqual(result, (ORIGINAL_VALUES, FILTERED_VALUES))
                expected = ["audio.loudness.measure.progress"]
                if first == "original":
                    expected.append("audio.loudness.measure.level.progress")
                self.assertEqual(list(dict.fromkeys(stages)), expected)
                self.assertEqual(stages, sorted(stages, key=expected.index))

    def test_chatty_children_drain_without_deadlock_or_losing_the_object(self):
        # Both children push megabytes of chapter-like noise past the 64 KiB
        # pipe while their sibling does the same, then print the measurement.
        stream = StringIO()
        with redirect_stderr(stream), mock.patch.object(loudness, "RENDER_TIMEOUT_S", 20.0):
            started = time.monotonic()
            pair = run_pair({"noiseBlocks": 60, "emit": ORIGINAL_MEASUREMENT},
                            {"noiseBlocks": 60, "emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))
        self.assertLess(time.monotonic() - started, 20)

    def test_a_noisy_child_that_ends_its_stream_early_is_waited_on_without_a_hang(self):
        stream = StringIO()
        with redirect_stderr(stream), mock.patch.object(loudness, "RENDER_TIMEOUT_S", 10.0):
            started = time.monotonic()
            pair = run_pair({"emit": "noisy prefix without braces " * 64 + ORIGINAL_MEASUREMENT,
                             "closeStderr": True, "holdSeconds": 0.5},
                            {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))
        self.assertLess(time.monotonic() - started, 10)

    def test_unbounded_noise_before_the_first_brace_is_discarded(self):
        pair = run_pair({"noiseBlocks": 4, "emit": ORIGINAL_MEASUREMENT},
                        {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))

    def test_an_oversized_first_object_is_rejected_not_replaced_by_a_later_one(self):
        oversized = loudness._MEASURE_CAPTURE_LIMIT_BYTES + 4096
        with self.assertRaises(WorkerError) as raised:
            run_pair({"oversized": oversized, "emit": ORIGINAL_MEASUREMENT},
                     {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(raised.exception.code, "loudness-measure-failed")
        self.assertIn("64 KiB", str(raised.exception))

    def test_a_nested_opening_resets_the_candidate_as_the_regex_would(self):
        with self.assertRaises(WorkerError) as raised:
            run_pair({"emit": 'intro {tags {artist: X} tail} ' + ORIGINAL_MEASUREMENT},
                     {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(raised.exception.code, "loudness-measure-failed")
        self.assertIn("invalid loudness measurements", str(raised.exception))
        # A nested pair holding a valid measurement is the first match, and a
        # later standalone object does not take its place.
        pair = run_pair({"emit": '{outer {"input_i": -24.0, "input_tp": -3.0} tail} '
                                '{"input_i": -1.0, "input_tp": -2.0}'},
                        {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))

    def test_the_first_complete_object_wins_even_when_a_later_one_looks_right(self):
        pair = run_pair({"emit": '{"input_i": -1.0, "input_tp": -2.0} trailing ' + ORIGINAL_MEASUREMENT},
                        {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, ((-1.0, -2.0), FILTERED_VALUES))

    def test_non_ascii_json_split_across_writes_still_measures(self):
        whole = '{"note": "measure \U0001F600 level", "input_i": -24.0, "input_tp": -3.0}'.encode("utf-8")
        split = whole.index(bytes([0xf0])) + 2
        pair = run_pair({"hexPieces": [whole[:split].hex(), whole[split:].hex()], "pieceSeconds": 0.05},
                        {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))

    def test_arbitrary_chunk_boundaries_and_oversized_nested_prefix(self):
        valid = '{"note": "αβ", "input_i": -24.0, "input_tp": -3.0}'.encode()
        payload = b"chapter } { " + b"x" * 65537 + valid + b"} {later}"
        for chunk in (1, 13, 65536):
            with self.subTest(chunk=chunk):
                capture = loudness._FirstBraceObject()
                for start in range(0, len(payload), chunk):
                    capture.feed(payload[start:start + chunk])
                self.assertEqual(capture.measurement(), ORIGINAL_VALUES)

    def test_malformed_bytes_are_handled_safely(self):
        inside_value = b'{"input_i": -24.0, "input_tp": -3.0, "note": "\xff\xfe"}'
        pair = run_pair({"hexPieces": [inside_value.hex()]}, {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(pair, (ORIGINAL_VALUES, FILTERED_VALUES))
        inside_number = b'{"input_i": -24.\xff0, "input_tp": -3.0}'
        with self.assertRaises(WorkerError) as raised:
            run_pair({"hexPieces": [inside_number.hex()]}, {"emit": FILTERED_MEASUREMENT})
        self.assertEqual(raised.exception.code, "loudness-measure-failed")

    def test_invalid_missing_or_non_finite_measurements_fail_closed(self):
        cases = (
            ("plain noise", "no braces at all"),
            ("unclosed object", '{"input_i": -24.0, "input_tp": -3.0'),
            ("wrong types", '{"input_i": "loud", "input_tp": -3.0}'),
            ("missing keys", '{"input_i": -24.0}'),
            ("null values", '{"input_i": null, "input_tp": -3.0}'),
            ("out of range", '{"input_i": ' + "9" * 400 + ', "input_tp": -3.0}'),
            ("non-finite", '{"input_i": -Infinity, "input_tp": -3.0}'),
        )
        for name, emit in cases:
            with self.subTest(case=name):
                with self.assertRaises(WorkerError) as raised:
                    run_pair({"emit": emit}, {"emit": FILTERED_MEASUREMENT})
                self.assertEqual(raised.exception.code, "loudness-measure-failed")

    def test_deadline_and_heartbeats_survive_continuous_output(self):
        noisy = [sys.executable, "-c", "import os\nwhile True: os.write(2, b'x' * 8192)"]
        with tracked_children() as children, \
                mock.patch.object(loudness, "RENDER_TIMEOUT_S", 0.3), \
                mock.patch.object(loudness, "RENDER_PROGRESS_INTERVAL_S", 0.05), \
                mock.patch.object(loudness.reporting, "progress") as progress:
            with self.assertRaises(WorkerError) as raised:
                loudness._run_measurement_pair([noisy, noisy])
            self.assertEqual(raised.exception.code, "cut-render-timeout")
            self.assertGreater(progress.call_count, 0)
            self.assertTrue(all(p.returncode is not None and p.stderr.closed for p in children))

    def test_timeout_is_shared_and_reaps_both_children(self):
        with tracked_children() as children, mock.patch.object(loudness, "RENDER_TIMEOUT_S", 0.25):
            started = time.monotonic()
            with self.assertRaises(WorkerError) as raised:
                run_pair({"holdSeconds": 30}, {"holdSeconds": 30})
            self.assertEqual(raised.exception.code, "cut-render-timeout")
            self.assertLess(time.monotonic() - started, 5)
            self.assertTrue(all(p.returncode is not None and p.stderr.closed for p in children))


class CorrectionCleanupTests(unittest.TestCase):
    """normalize's correction leaves neither temporary name behind."""

    def _normalize(self, root: Path, verify: list[str], on_correct):
        source, output = root / "source.mp3", root / "prepared.mp3"
        source.write_bytes(b"source")
        output.write_bytes(b"prior render")
        measures = iter(verify)

        def render(command, *, timeout_s, stage):
            if command[-1] == "-":
                return next(measures)
            if stage == "audio.loudness.correct.progress":
                return on_correct(command)
            Path(command[-1]).write_bytes(b"render")
            return ""

        with mock.patch.object(loudness, "_measure_pair", return_value=(ORIGINAL_VALUES, FILTERED_VALUES)), \
                mock.patch.object(cue_timing, "_run_render_with_progress", side_effect=render), \
                mock.patch.object(cue_timing, "probe_duration", return_value=15.0), \
                mock.patch.object(loudness.reporting, "progress"):
            result = loudness.normalize(source, output)
        return result, source, output

    def test_a_failed_or_rejected_correction_cleans_both_temporary_names(self):
        def failing_render(command):
            Path(command[-1]).write_bytes(b"corrected")
            raise WorkerError("cut-render-failed", "synthetic correction failure")

        def rejected_render(command):
            Path(command[-1]).write_bytes(b"corrected")
            return ""

        verify_correction_needed = '{"input_i": -18.0, "input_tp": -3.0}'
        for name, on_correct, verify, reason in (
            ("render failed", failing_render, [verify_correction_needed], "cut-render-failed"),
            ("verification rejected", rejected_render, [verify_correction_needed, "no measurement object"],
             "loudness-measure-failed"),
        ):
            with self.subTest(case=name), \
                    tempfile.TemporaryDirectory(prefix="wilted-pair-correct-") as scratch:
                (metrics, skipped), source, output = self._normalize(Path(scratch), verify, on_correct)
                self.assertIsNone(metrics)
                self.assertEqual(skipped, reason)
                # Both temporary names are gone; the source and the prior
                # destination are byte-for-byte unchanged.
                self.assertEqual(sorted(path.name for path in source.parent.iterdir()),
                                 ["prepared.mp3", "source.mp3"])
                self.assertEqual(source.read_bytes(), b"source")
                self.assertEqual(output.read_bytes(), b"prior render")

    def test_an_interrupted_correction_cleans_both_temporary_names(self):
        # SystemExit is what SIGTERM raises inside the worker, so this is the
        # interrupted-correction path: it must propagate after cleanup.
        def interrupted(command):
            Path(command[-1]).write_bytes(b"corrected")
            raise SystemExit(143)

        with tempfile.TemporaryDirectory(prefix="wilted-pair-interrupt-") as scratch:
            root = Path(scratch)
            with self.assertRaises(SystemExit):
                self._normalize(root, ['{"input_i": -18.0, "input_tp": -3.0}'], interrupted)
            self.assertEqual(sorted(path.name for path in root.iterdir()),
                             ["prepared.mp3", "source.mp3"])
            self.assertEqual((root / "source.mp3").read_bytes(), b"source")
            self.assertEqual((root / "prepared.mp3").read_bytes(), b"prior render")


# The test owns the worker's new session. Its two children deliberately
# ignore TERM so a successful cleanup must escalate and reap them together.
_CANCELLATION_WORKER = r"""
import os, signal, subprocess, sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from wilted_pipeline import _terminate
from wilted_worker import loudness
signal.signal(signal.SIGTERM, _terminate)
root = Path(sys.argv[2])
child = '''
import os, signal, sys, time
from pathlib import Path
signal.signal(signal.SIGTERM, signal.SIG_IGN)
Path(sys.argv[1]).write_text(str(os.getpid()))
time.sleep(20)
'''
commands = [[sys.executable, "-I", "-c", child, str(root / name)] for name in ("a", "b")]
if sys.argv[3] == "launch":
    popen = subprocess.Popen
    def interrupt_launch(*args, **kwargs):
        process = popen(*args, **kwargs)
        deadline = time.monotonic() + 4
        while not (root / "a").exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        os.kill(os.getpid(), signal.SIGTERM)
        return process
    subprocess.Popen = interrupt_launch
loudness._run_measurement_pair(commands)
"""


class MeasurementCancellationTests(unittest.TestCase):
    def test_worker_and_group_termination_reap_stubborn_children_even_during_launch(self):
        for mode in ("pid", "group", "launch"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as scratch:
                markers = [Path(scratch) / name for name in ("a", "b")]
                if mode == "launch":
                    markers.pop()
                worker = subprocess.Popen(
                    [sys.executable, "-I", "-B", "-c", _CANCELLATION_WORKER,
                     str(WORKER_PATH.parent), scratch, mode],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                try:
                    deadline = time.monotonic() + 8
                    while not all(p.exists() and p.stat().st_size for p in markers):
                        self.assertLess(time.monotonic(), deadline)
                        self.assertIsNone(worker.poll(), "worker exited before both children were ready")
                        time.sleep(0.01)
                    pids = [int(p.read_text()) for p in markers]
                    started = time.monotonic()
                    if mode != "launch":
                        self.assertEqual(os.getpgid(worker.pid), worker.pid)
                        self.assertTrue(all(os.getpgid(pid) == worker.pid for pid in pids))
                        if mode == "group":
                            os.killpg(worker.pid, signal.SIGTERM)
                        else:
                            worker.terminate()
                    self.assertEqual(worker.wait(timeout=5), 143)
                    self.assertLess(time.monotonic() - started, 5)
                    for pid in pids:
                        with self.assertRaises(ProcessLookupError):
                            os.kill(pid, 0)
                finally:
                    # A failed assertion must never leave our test process group alive.
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(worker.pid, signal.SIGKILL)
                    worker.wait(timeout=3)


class CloudLoudnessDeadlineTests(unittest.TestCase):
    def setUp(self) -> None:
        saved = {name: mod for name, mod in sys.modules.items()
                 if name == "wilted" or name.startswith("wilted.")}

        def restore() -> None:
            for name in [n for n in sys.modules if n == "wilted" or n.startswith("wilted.")]:
                if name not in saved:
                    del sys.modules[name]
            sys.modules.update(saved)

        self.addCleanup(restore)

    def test_optional_limits_reserve_cleanup_and_required_cut_time(self) -> None:
        twelve = cue_timing.CloudRenderBounds(hard_deadline=112.0, hard_duration_s=12.0)
        self.assertEqual((twelve.cleanup_reserve_s, twelve.optional_deadline), (4.0, 108.0))
        self.assertAlmostEqual(twelve.silence_detect_limit_s, 2.4, places=6)
        self.assertAlmostEqual(twelve.trim_render_limit_s, 6.0, places=6)
        long_bounds = cue_timing.CloudRenderBounds(hard_deadline=3000.0, hard_duration_s=2270.4)
        self.assertEqual((long_bounds.cleanup_reserve_s, long_bounds.optional_deadline), (20.0, 2980.0))
        self.assertAlmostEqual(long_bounds.silence_detect_limit_s, 454.08, places=6)
        self.assertAlmostEqual(long_bounds.trim_render_limit_s, 1135.2, places=6)

    def test_normalize_reports_loudness_timeout_at_every_stage_with_no_late_overwrite(self) -> None:
        stages = ("entry", "before_probe", "measure_pair", "encode", "verify",
                  "correct", "verify_final", "after_probe", "before_replace")
        for fail_at in stages:
            with self.subTest(stage=fail_at), tempfile.TemporaryDirectory(prefix="wilted-loud-stage-") as scratch:
                root = Path(scratch)
                source, output = root / "source.mp3", root / "prepared.mp3"
                source.write_bytes(b"pre-level source")
                output.write_bytes(b"pre-level cut")
                now = [108.0 if fail_at == "entry" else 100.0]
                bounds = cue_timing.CloudRenderBounds(hard_deadline=112.0, hard_duration_s=12.0)
                probes = [0]

                def fake_run_probe(cmd, *, capture_output, text, check, timeout):
                    probes[0] += 1
                    if (probes[0] == 1 and fail_at == "before_probe") or (probes[0] == 2 and fail_at == "after_probe"):
                        now[0] = 108.0
                        raise subprocess.TimeoutExpired(cmd, timeout)
                    if probes[0] == 2 and fail_at == "before_replace":
                        now[0] = 108.0
                    return mock.Mock(stdout="15.0\n")

                def fake_pair(_path):
                    if fail_at == "measure_pair":
                        now[0] = 108.0
                        cue_timing.check_stage_deadline("loudness-timeout")
                    return ORIGINAL_VALUES, FILTERED_VALUES

                def fake_render(command, *, timeout_s, stage):
                    if ((stage == "audio.loudness.render.progress" and fail_at == "encode")
                            or (stage == "audio.loudness.verify.progress" and fail_at == "verify")
                            or (stage == "audio.loudness.correct.progress" and fail_at == "correct")
                            or (stage == "audio.loudness.verify.final.progress" and fail_at == "verify_final")):
                        now[0] = 108.0
                        cue_timing.check_stage_deadline("loudness-timeout")
                    if stage == "audio.loudness.verify.progress":
                        return '{"input_i": -18.0, "input_tp": -3.0}'
                    if stage == "audio.loudness.verify.final.progress":
                        return '{"input_i": -16.0, "input_tp": -2.0}'
                    Path(command[-1]).write_bytes(b"temporary leveled bytes")
                    return ""

                with cue_timing.cloud_render_bounds(bounds), \
                        mock.patch.object(cue_timing.time, "monotonic", side_effect=lambda: now[0]), \
                        mock.patch.object(loudness.time, "monotonic", side_effect=lambda: now[0]), \
                        mock.patch.object(cue_timing.subprocess, "run", side_effect=fake_run_probe), \
                        mock.patch.object(loudness, "_measure_pair", side_effect=fake_pair), \
                        mock.patch.object(cue_timing, "_run_render_with_progress", side_effect=fake_render), \
                        mock.patch.object(loudness.reporting, "progress"):
                    metrics, reason = loudness.normalize(source, output)
                self.assertIsNone(metrics)
                self.assertEqual(reason, "loudness-timeout")
                self.assertEqual(source.read_bytes(), b"pre-level source")
                self.assertEqual(output.read_bytes(), b"pre-level cut")
                self.assertEqual(sorted(p.name for p in root.iterdir()), ["prepared.mp3", "source.mp3"])
                if fail_at == "entry":
                    self.assertEqual(probes[0], 0)

    def test_stalled_pair_under_cloud_bounds_reaps_stubborn_children_within_hard_deadline(self) -> None:
        stubborn = (
            "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)"
        )
        stall_cmd = [sys.executable, "-c", stubborn]
        with tempfile.TemporaryDirectory(prefix="wilted-cloud-pair-") as scratch:
            root = Path(scratch)
            source, output = root / "source.mp3", root / "prepared.mp3"
            source.write_bytes(b"pre-level cut bytes")
            output.write_bytes(b"pre-level cut bytes")
            started = time.monotonic()
            bounds = cue_timing.CloudRenderBounds(hard_deadline=started + 1.8, hard_duration_s=1.8)
            with tracked_children() as children, \
                    cue_timing.cloud_render_bounds(bounds), \
                    mock.patch.object(cue_timing, "probe_duration", return_value=15.0), \
                    mock.patch.object(loudness, "_measurement_command", return_value=stall_cmd), \
                    mock.patch.object(loudness.reporting, "progress"):
                metrics, reason = loudness.normalize(output, output)
            elapsed = time.monotonic() - started
            self.assertIsNone(metrics)
            self.assertEqual(reason, "loudness-timeout")
            self.assertLess(elapsed, 3.0)
            self.assertEqual(len(children), 2)
            self.assertTrue(all(p.returncode is not None and p.stderr.closed for p in children))
            self.assertEqual(output.read_bytes(), b"pre-level cut bytes")
            self.assertEqual(sorted(p.name for p in root.iterdir()), ["prepared.mp3", "source.mp3"])

    def _run_main_with_fake_capability(self, request: dict, argv: list[str], *, env_extra: dict | None = None):
        cap_mod = types.ModuleType("wilted.execution_capability")

        @contextlib.contextmanager
        def _scope(**_kwargs):
            yield

        cap_mod.execution_capability_scope = _scope  # type: ignore[attr-defined]
        sys.modules["wilted.execution_capability"] = cap_mod
        if "wilted" in sys.modules:
            sys.modules["wilted"].execution_capability = cap_mod  # type: ignore[attr-defined]
        out, err = StringIO(), StringIO()
        previous_sigterm = signal.getsignal(signal.SIGTERM)
        try:
            with mock.patch.dict(os.environ, env_extra or {}, clear=False), \
                    mock.patch.object(wp.os, "setpgid", lambda *_a: None), \
                    mock.patch.object(sys, "stdin", StringIO(json.dumps(request))), \
                    redirect_stdout(out), redirect_stderr(err):
                code = wp.main(argv)
        finally:
            signal.signal(signal.SIGTERM, previous_sigterm)
        return code, json.loads(out.getvalue()), err.getvalue()

    def test_private_argv_fallback_preserves_cut_and_uncut_fails_required_cut_and_never_leaks(self) -> None:
        segments = [FakeSegment(0.0, 5.0, "intro"), FakeSegment(5.0, 10.0, "sponsor"),
                    FakeSegment(10.0, 15.0, "body")]
        digest = labeller_cues.serialize_labeller_cues(labeller_cues.build_labeller_cues(segments))[1]
        stall_cmd = [sys.executable, "-c", "import time; time.sleep(30)"]

        with tempfile.TemporaryDirectory(prefix="wilted-argv-e2e-") as scratch:
            root = Path(scratch)
            source, output = root / "source.mp3", root / "prepared.mp3"
            source.write_bytes(b"original audio bytes")
            install_fake_wilted(transcriptions={wp.ALIGNED_STT_MODEL: segments})
            # 1. Cut succeeds, then paired leveling stalls -> returns pre-level cut bytes + loudness-timeout.
            cut_request = {
                "protocolVersion": 2, "adStage": "cut", "audioPath": str(source),
                "outputPath": str(output), "removeAds": True, "evenOutVoiceLoudness": True,
                "labelledBreaks": [{"start": 5.0, "end": 10.0, "kind": "sponsor",
                                    "label": "must-cut", "advertisers": []}],
                "labellerCuesDigest": digest, "labellerModelID": "gemini-helium",
                "labellerLevel": "low", "labellerPromptVersion": "v1", "workDir": str(root),
            }
            hard = time.monotonic() + 1.2
            with tracked_children() as children, synthetic_render(15.0, ""), \
                    mock.patch.object(loudness, "_measurement_command", return_value=stall_cmd):
                code, answer, stderr_text = self._run_main_with_fake_capability(
                    cut_request, ["--cloud-render-deadline", f"{hard:.6f}", "--cloud-render-budget", "1.2"])
            self.assertEqual((code, answer["ok"], answer["audioChanged"]), (0, True, True))
            self.assertEqual(answer["audioPath"], str(output))
            self.assertEqual(answer["audioLoudnessSkippedReason"], "loudness-timeout")
            self.assertNotIn("audioLoudness", answer)
            self.assertEqual(output.read_bytes(), b"synthetic")
            self.assertEqual([(c["startSeconds"], c["endSeconds"]) for c in answer["cues"]],
                             [(0.0, 5.0), (5.0, 10.0)])
            self.assertEqual(len(children), 2)
            self.assertTrue(all(p.returncode is not None and p.stderr.closed for p in children))
            self.assertIn("loudness-timeout", stderr_text)
            self.assertIsNone(cue_timing.active_cloud_bounds())

            # 2. Uncut + leveling stalls -> preserves original bytes and audioChanged=False.
            output.unlink()
            uncut_request = {
                "protocolVersion": 2, "audioPath": str(source), "outputPath": str(output),
                "removeAds": False, "allowSpeechToText": False, "evenOutVoiceLoudness": True,
                "workDir": str(root),
            }
            hard = time.monotonic() + 1.2
            with tracked_children() as children, \
                    mock.patch.object(cue_timing, "probe_duration", return_value=15.0), \
                    mock.patch.object(loudness, "_measurement_command", return_value=stall_cmd):
                code, answer, _err = self._run_main_with_fake_capability(
                    uncut_request, ["--cloud-render-deadline", f"{hard:.6f}", "--cloud-render-budget", "1.2"])
            self.assertEqual((code, answer["ok"], answer["audioChanged"]), (0, True, False))
            self.assertEqual(answer["audioPath"], str(source))
            self.assertEqual(answer["keepIntervals"], [])
            self.assertEqual(answer["audioLoudnessSkippedReason"], "loudness-timeout")
            self.assertFalse(output.exists())
            self.assertEqual(source.read_bytes(), b"original audio bytes")
            self.assertTrue(all(p.returncode is not None and p.stderr.closed for p in children))

            # 3. Required ad cut stalls -> fails with cut-render-timeout, never false success.
            hard = time.monotonic() + 0.35
            real_popen = subprocess.Popen
            spawned = []

            def stalled_ffmpeg(cmd, *args, **kwargs):
                proc = real_popen(stall_cmd, *args, **kwargs)
                spawned.append(proc)
                return proc

            with mock.patch.object(cue_timing, "probe_duration", return_value=15.0), \
                    mock.patch.object(wp._worker_silence_trim, "trimmed_keeps", side_effect=lambda _p, k: k), \
                    mock.patch.object(cue_timing.subprocess, "Popen", side_effect=stalled_ffmpeg):
                code, answer, _err = self._run_main_with_fake_capability(
                    cut_request, ["--cloud-render-deadline", f"{hard:.6f}", "--cloud-render-budget", "0.35"])
            self.assertEqual((code, answer["ok"], answer["code"]), (1, False, "cut-render-timeout"))
            self.assertFalse(output.exists())
            self.assertEqual(list(root.glob(".prepared*")), [])
            self.assertEqual(len(spawned), 1)
            self.assertIsNotNone(spawned[0].returncode)
            self.assertIsNone(cue_timing.active_cloud_bounds())

            # 4. Local run ignores env/request deadline fields; bad argv is rejected; normalize_short unchanged.
            seen_bounds = []
            real_run = wp.run

            def spy_run(req):
                seen_bounds.append(cue_timing.active_cloud_bounds())
                return real_run(req)

            local_req = {"protocolVersion": 2, "audioPath": str(source), "removeAds": False,
                         "allowSpeechToText": False, "cloudRenderDeadline": 0.0,
                         "renderTimeoutSeconds": 0.1, "workDir": str(root)}
            with mock.patch.object(wp, "run", side_effect=spy_run), \
                    mock.patch.object(cue_timing, "probe_duration", return_value=15.0):
                code, answer, _err = self._run_main_with_fake_capability(
                    local_req, [], env_extra={"WILTED_PIPELINE_TIMEOUT_S": "1",
                                              "WILTED_CLOUD_RENDER_DEADLINE": "0"})
            self.assertEqual((code, answer["ok"], seen_bounds), (0, True, [None]))
            bad_code, bad_ans, _err = self._run_main_with_fake_capability(
                local_req, ["--cloud-render-deadline", "10.0"])
            self.assertEqual((bad_code, bad_ans["ok"], bad_ans["code"]), (2, False, "bad-request"))

            short_timeouts = []
            short_out = root / "short.m4a"
            with cue_timing.cloud_render_bounds(
                cue_timing.CloudRenderBounds(hard_deadline=time.monotonic() - 10.0, hard_duration_s=12.0)
            ), mock.patch.object(cue_timing, "probe_duration", return_value=5.0), \
                    mock.patch.object(loudness, "_probe_sample_rate", return_value=24000), \
                    mock.patch.object(loudness, "measure", side_effect=[(-26.0, -8.0), (-16.0, -2.0)]), \
                    mock.patch.object(cue_timing, "_run_render_with_progress",
                                      side_effect=lambda cmd, *, timeout_s, stage: (
                                          short_timeouts.append((timeout_s, cue_timing.active_cloud_bounds())),
                                          Path(cmd[-1]).write_bytes(b"short"),
                                      )[1]):
                metrics, skipped = loudness.normalize_short(source, short_out)
            self.assertIsNone(skipped)
            self.assertIsNotNone(metrics)
            self.assertEqual(short_timeouts, [(loudness.RENDER_TIMEOUT_S, None)])


if __name__ == "__main__":
    unittest.main()
