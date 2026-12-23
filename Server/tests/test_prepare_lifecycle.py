"""The prepare job's length measurement, and what a stop signal leaves behind."""

from __future__ import annotations

import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from Server import media_shims, prepare_job, prepare_render
from Server.tests import test_prepare_job as base

_REPOSITORY = Path(prepare_job.__file__).resolve().parents[1]
_SLEEPER = ("subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], "
            "stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)")


class LengthTests(unittest.TestCase):
    def _run(self, probe):
        storage = base.FakeStorage({base.REQUEST: base._request(audio_seconds=5.0)})
        engines = []

        def engine(_path):
            return base.FakeEngine()

        def windows(path, media_type):
            engines.append(path)
            return iter([(0, base._pcm(5.0))])

        patches = [*base.render_patches(),
                   patch.object(prepare_job.media_shims, "measure_duration", probe),
                   patch.object(prepare_job.ffmpeg, "iter_pcm_windows", windows)]
        for context in patches:
            context.start()
        try:
            with redirect_stdout(io.StringIO()):
                prepare_job.main(["prepare", base.REQUEST_ID], base._env(), transport=storage,
                                 fetcher=base.FakeDownload(), engine_factory=engine)
        finally:
            for context in reversed(patches):
                context.stop()
        return storage, json.loads(storage.objects[base.RESULT])

    def test_the_file_length_bounds_cues_and_the_result(self) -> None:
        _storage, document = self._run(lambda _path: 4.997)
        self.assertEqual(document["audioSeconds"], 4.997)
        self.assertEqual(document["cues"][-1]["end"], 4.997)

    def test_an_unreadable_length_has_its_own_code(self) -> None:
        def broken(_path):
            raise media_shims.ShimRejected("decode")

        for probe in (broken, lambda _path: 0.0):
            storage, document = self._run(probe)
            self.assertEqual(document, {"schema": 1, "ok": False,
                                        "failure": "duration_unreadable"})
            self.assertNotIn(f"prep/{base.REQUEST_ID}/ready.mp3", storage.objects)


def _stopped_job(phase: str, root: str) -> None:
    """Run one prepare job in this process that hangs in ``phase`` until signalled."""
    folder = Path(root)

    class Recorded(base.FakeStorage):
        def create(self, bucket, name, data, content_type):
            with (folder / "created").open("a") as log:
                log.write(name + "\n")
            super().create(bucket, name, data, content_type)

    class Hangs:
        def transcribe_windows(self, windows):
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
            disposition = signal.getsignal(signal.SIGTERM) == signal.SIG_DFL
            (folder / "ready.tmp").write_text(f"{child.pid} {int(disposition)}")
            os.replace(folder / "ready.tmp", folder / "ready")
            child.wait()

    worker = folder / "worker.py"
    worker.write_text(
        "import os, subprocess, sys, time\n"
        f"child = {_SLEEPER}\n"
        f"open({str(folder / 'ready.tmp')!r}, 'w').write(f'{{child.pid}} 1')\n"
        f"os.replace({str(folder / 'ready.tmp')!r}, {str(folder / 'ready')!r})\n"
        "time.sleep(60)\n", encoding="utf-8")
    real_run_child = prepare_render._run_child
    for context in base.render_patches():
        context.start()
    patch.object(prepare_render, "_run_child", real_run_child).start()
    patch.object(prepare_render, "WORKER_PATH", worker).start()
    if phase == "render":
        patch.object(prepare_job.ffmpeg, "iter_pcm_windows",
                     lambda path, media_type: iter([(0, base._pcm(2.0))])).start()
    engine = Hangs() if phase == "transcribe" else base.FakeEngine()
    raise SystemExit(prepare_job.main(
        ["prepare", base.REQUEST_ID], base._env(TMPDIR=root),
        transport=Recorded({base.REQUEST: base._request(audio_seconds=2.0)}),
        fetcher=base.FakeDownload(), engine_factory=lambda _path: engine))


class StopTests(unittest.TestCase):
    def _gone(self, pid: int) -> None:
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and base._is_running(pid):
            time.sleep(0.05)
        alive = base._is_running(pid)
        if alive:
            os.kill(pid, signal.SIGKILL)
        self.assertFalse(alive, "a child process outlived the job")

    def test_a_stop_signal_ends_the_children_and_writes_no_result(self) -> None:
        for phase in ("transcribe", "render"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as temporary:
                folder = Path(temporary)
                job = subprocess.Popen(
                    [sys.executable, "-B", "-c",
                     "import sys; from Server.tests.test_prepare_lifecycle import _stopped_job;"
                     "_stopped_job(sys.argv[1], sys.argv[2])", phase, temporary],
                    cwd=_REPOSITORY, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    deadline = time.monotonic() + 30.0
                    while not (folder / "ready").exists() and time.monotonic() < deadline:
                        self.assertIsNone(job.poll(), "the job ended before it was signalled")
                        time.sleep(0.05)
                    pid, default = (folder / "ready").read_text().split()
                    job.send_signal(signal.SIGTERM)
                    self.assertEqual(job.wait(timeout=20), 143)
                finally:
                    if job.poll() is None:
                        job.kill()
                        job.wait()
                self._gone(int(pid))
                self.assertEqual(default, "1", "the fork kept the parent's stop handler")
                self.assertNotIn(base.RESULT, (folder / "created").read_text().split())

    def test_a_worker_that_exits_leaves_no_process_behind(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            script = root / "worker.py"
            script.write_text(
                f"import subprocess, sys\nchild = {_SLEEPER}\n"
                f"open({str(root / 'pid')!r}, 'w').write(str(child.pid))\n", encoding="utf-8")
            with patch.object(prepare_render, "WORKER_PATH", script):
                code, _data = prepare_render._run_child(
                    {}, {"PATH": "/usr/bin:/bin"}, 10.0, root / "work")
            self.assertEqual(code, 0)
            self._gone(int((root / "pid").read_text()))


if __name__ == "__main__":
    unittest.main(verbosity=2)
