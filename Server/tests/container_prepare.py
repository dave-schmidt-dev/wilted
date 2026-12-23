"""Container-only checks for the job image: Mac parity and one very large episode.

``tests/test-cloud-server.sh`` runs these with ``Server/tests`` mounted, because
they need the pinned ffmpeg and the unmodified worker. Unit discovery skips them.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from unittest.mock import patch

from Server import ffmpeg, labeller_reply, media_shims, prepare_job, prepare_render
from Server.cues import Cue, cue_digest
from Server.speech import SAMPLE_RATE, SpeechTranscript
from Server.tests import test_prepare_job as base


ZERO = prepare_render.ZERO_IMAGE_DIGEST


_LOUDNESS_KEYS = frozenset({
    "inputIntegratedLufs", "inputTruePeakDbtp", "outputIntegratedLufs",
    "outputTruePeakDbtp", "targetIntegratedLufs", "truePeakCeilingDbtp",
})
def _compare_answers(expected, actual, path=""):
    if isinstance(expected, dict):
        if not isinstance(actual, dict) or set(actual) != set(expected):
            raise AssertionError(f"{path}: object keys differ: {sorted(set(actual or {}))}")
        for key in sorted(expected):
            _compare_answers(expected[key], actual[key], f"{path}.{key}" if path else key)
        return
    if isinstance(expected, list):
        if not isinstance(actual, list) or len(actual) != len(expected):
            raise AssertionError(f"{path}: list length differs")
        for index, (left, right) in enumerate(zip(expected, actual)):
            _compare_answers(left, right, f"{path}[{index}]")
        return
    if isinstance(expected, bool) or expected is None or isinstance(expected, str):
        if actual != expected or type(actual) is not type(expected):
            raise AssertionError(f"{path}: {actual!r} != {expected!r}")
        return
    if isinstance(expected, (int, float)):
        if not isinstance(actual, (int, float)) or isinstance(actual, bool):
            raise AssertionError(f"{path}: {actual!r} is not numeric")
        key = path.replace("]", "").split(".")[-1].split("[")[0]
        tolerance = 0.0
        if key.endswith("Seconds") or key in {"start", "end"}:
            tolerance = 0.05
        elif key in _LOUDNESS_KEYS:
            tolerance = 0.2
        if abs(float(actual) - float(expected)) > tolerance:
            raise AssertionError(
                f"{path}: {actual} differs from {expected} by more than {tolerance}")
        return
    if actual != expected:
        raise AssertionError(f"{path}: {actual!r} != {expected!r}")
def container_compare(manifest_path: Path, answers_dir: Path, fixture: Path) -> int:
    """Run the rendering path in the job image and compare to Mac worker answers."""
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    with tempfile.TemporaryDirectory(prefix="wilted-compare-", dir=os.environ["TMPDIR"]) as temp:
        root = Path(temp)
        source = root / "source.mp3"
        shutil.copyfile(fixture, source)
        transcript = prepare_render.labeller_transcript(
            manifest["segments"], float(manifest["audioSeconds"]))
        # The unit tests inject fake cue functions; only here are the worker's own present.
        odd = prepare_render.labeller_transcript(
            [{"start": 0.0, "end": 1.2345, "text": " caf\u00e9 \"\u65e5\u672c\" \u2028 "}], 2.0)
        for each in (transcript, odd):
            if each.digest != cue_digest(each.cues):
                print("error: the worker and Server cue digests differ", flush=True)
                return 1
        for case in manifest["cases"]:
            name = case["name"]
            try:
                prepare_job.parse_prepare_request(json.dumps({
                    "schema": 1, "enclosureAddress": base.ADDRESS,
                    "audioSeconds": manifest["audioSeconds"], "tokenBudget": 8192,
                    "options": case["options"],
                }).encode("utf-8"))
                rendered = prepare_render.render_worker(
                    source=source, source_sha256=manifest["sourceSha256"],
                    source_byte_count=manifest["sourceByteCount"],
                    audio_seconds=float(manifest["audioSeconds"]),
                    options=case["options"], ads=case["ads"], transcript=transcript,
                    execution="container-compare", image_digest=manifest["imageDigest"],
                    env=os.environ, work_root=root / name, timeout_seconds=900.0)
                expected = json.loads((answers_dir / f"{name}.json").read_text(encoding="utf-8"))
                _compare_answers(prepare_render._scrub_paths(expected), rendered.worker, name)
            except Exception as error:
                print(f"error: compare {name}: {error}", flush=True)
                return 1
    print(f"cloud-prepare.compare.passed cases={len(manifest['cases'])}", flush=True)
    return container_post_roll()


def container_post_roll() -> int:
    """A closing ad on an MP3 whose piped decode reads longer than the file is still cut."""
    root = Path(os.environ["TMPDIR"])
    episode = root / "post-roll.mp3"
    subprocess.run(
        [str(ffmpeg.executable()), "-y", "-v", "error", "-f", "lavfi",
         "-i", "sine=frequency=440:sample_rate=44100:duration=10.003", "-ac", "2",
         "-c:a", "libmp3lame", str(episode)], check=True, timeout=60)
    body = episode.read_bytes()
    piped = max(offset + len(pcm) // 2 for offset, pcm in
                ffmpeg.iter_pcm_windows(episode, media_type="audio/mpeg")) / SAMPLE_RATE
    probed = media_shims.measure_duration(episode)
    episode.unlink()
    # The fixture must show the difference, or the check below proves nothing.
    if round(piped, 3) <= probed:
        print(f"error: post-roll fixture decodes {piped} against {probed}", flush=True)
        return 1

    class Engine:
        def transcribe_windows(self, windows, *, progress=None):
            end = max(offset + len(pcm) // 2 for offset, pcm in windows) / SAMPLE_RATE
            cues = (Cue(0, 0.0, 5.0, "the programme."), Cue(1, 5.0, end, "our sponsor."))
            return SpeechTranscript(end, (), cues, "", {"model": "synthetic"})

    def label(model, cues, duration, token_budget, **_options):
        reply = labeller_reply.parse_reply(json.dumps({"breaks": [{
            "startSegment": 1, "endSegment": 1, "kind": "sponsor", "label": "must-cut",
        }]}), cues, duration)
        breaks = [{"startCue": 1, "endCue": 1, "startSeconds": row.start_seconds,
                   "endSeconds": row.end_seconds, "kind": "sponsor", "label": "must-cut",
                   "advertisers": []} for row in reply.breaks]
        return {"ads": {"outcome": "checked", "failure": None, "breaks": breaks,
                        "rejected": []},
                "spelling": {"requested": False, "replies": [], "failures": []}}

    class NoModel:
        requested, usage, unanswered_requests = False, [], 0

        def check_access(self):
            return None

    request = json.dumps({
        "schema": 1, "enclosureAddress": base.ADDRESS, "audioSeconds": 11.0,
        "tokenBudget": 8192, "options": {
            "adPromptHeader": "AD PROMPT\nTRANSCRIPT:\n", "labellerPromptVersion": "v1"},
    }).encode("utf-8")
    storage = base.FakeStorage({base.REQUEST: request})
    with patch.object(prepare_job.gemini, "analyze_episode", label):
        status = prepare_job.main(
            ["prepare", base.REQUEST_ID], base._env(TMPDIR=str(root)), transport=storage,
            fetcher=base.FakeDownload(body), engine_factory=lambda _path: Engine(),
            gemini_client=NoModel())
    document = json.loads(storage.objects.get(base.RESULT, b"{}"))
    worker = document.get("worker") or {}
    removed = float(worker.get("removedSeconds") or 0.0)
    if (status != 0 or (worker.get("report") or {}).get("outcome") != "cut"
            or abs(removed - (probed - 5.0)) > 0.05):
        print(f"error: closing ad not cut: status={status} failure={document.get('failure')} "
              f"removed={removed}", flush=True)
        return 1
    print(f"cloud-prepare.postroll.passed removed={removed:.3f}", flush=True)
    return 0
def _peak_memory() -> tuple[int, int]:
    import resource
    self_peak = int(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
    self_peak = self_peak if sys.platform == "darwin" else self_peak * 1024
    cgroup = 0
    for name in ("/sys/fs/cgroup/memory.peak", "/sys/fs/cgroup/memory.max_usage_in_bytes"):
        try:
            cgroup = int(Path(name).read_text(encoding="utf-8").strip())
            break
        except (OSError, ValueError):
            continue
    return self_peak, cgroup
def container_large(fixture: Path, seconds: float) -> int:
    """Run one very long, over 200 MB, cut and leveling episode in the 4 GiB job image."""
    from Server.enclosure_fetch import FetchedEnclosure
    from Server.transcribe_job import ObjectExists, TransportError

    ready_name = f"prep/{base.REQUEST_ID}/ready.mp3"

    class SinkStorage:
        def __init__(self, objects):
            self.objects = dict(objects)
            self.ready: tuple[int, str] | None = None

        def stat(self, bucket, name):
            if name == ready_name:
                if self.ready is None:
                    raise TransportError("http_404")
                return self.ready[0], "1"
            if name not in self.objects:
                raise TransportError("http_404")
            return len(self.objects[name]), "1"

        def read_range(self, bucket, name, generation, start, length):
            if name not in self.objects:
                raise TransportError("http_404")
            return self.objects[name][start:start + length]

        def stream_read(self, bucket, name, generation, length, sink):
            sink.write(self.objects[name])

        def write(self, bucket, name, data, content_type):
            self.objects[name] = bytes(data)

        def create(self, bucket, name, data, content_type):
            if name in self.objects:
                raise ObjectExists("object_exists")
            self.objects[name] = bytes(data)

        def delete(self, bucket, name):
            return self.objects.pop(name, None) is not None

        def stream_create(self, bucket, name, source, length, content_type):
            if name == ready_name and self.ready is not None:
                raise ObjectExists("object_exists")
            total = 0
            while chunk := source.read(1024 * 1024):
                total += len(chunk)
            if total != length:
                raise TransportError("gcs_read_short")
            if name == ready_name:
                self.ready = (total, content_type)
            else:
                self.objects[name] = b"x" * total

    class LargeFetcher:
        def __init__(self, path: Path) -> None:
            self.path = path

        def fetch(self, address, destination):
            digest, size = hashlib.sha256(), 0
            with self.path.open("rb") as reader, destination.open("wb") as writer:
                while chunk := reader.read(1024 * 1024):
                    writer.write(chunk)
                    digest.update(chunk)
                    size += len(chunk)
                writer.flush()
                os.fsync(writer.fileno())
            return FetchedEnclosure(digest.hexdigest(), size, "audio/mpeg")

    class LargeEngine:
        def transcribe_windows(self, windows, *, progress=None):
            end = 0
            for offset, pcm in windows:
                end = max(end, offset + len(pcm) // 2)
            duration = end / SAMPLE_RATE
            cues = []
            start = 0.0
            while start + 1.0 < duration:
                end_at = min(start + 55.0, duration - 0.01)
                if end_at - start >= 0.5:
                    cues.append(Cue(len(cues), round(start, 3), round(end_at, 3),
                                    f"synthetic speech line {len(cues)}."))
                start += 60.0
            text = " ".join(cue.text for cue in cues)
            return SpeechTranscript(duration, (), tuple(cues), text, {"model": "synthetic"})

    class LargeGemini:
        requested = False
        usage: list = []
        unanswered_requests = 0

        def check_access(self):
            return None

        def pause_budget(self):
            return None
    def fake_analyze(model, cues, duration, token_budget, *, ad_header=None,
                     spelling_header=None, stage=None):
        if stage is not None:
            stage("finding-ads")
        start = min(300.0, max(1.0, duration * 0.1))
        end = min(start + 60.0, duration - 1.0)
        return {
            "ads": {
                "outcome": "checked", "failure": None, "rejected": [],
                "breaks": [{
                    "startCue": 0, "endCue": 0, "kind": "sponsor", "label": "must-cut",
                    "advertisers": ["Synthetic Sponsor"],
                    "startSeconds": start, "endSeconds": end,
                }],
            },
            "spelling": {"requested": False, "replies": [], "failures": []},
        }

    request = json.dumps({
        "schema": 1, "enclosureAddress": "https://media.example.org/large.mp3",
        "audioSeconds": seconds + 2.0, "tokenBudget": 8192,
        "options": {
            "adPromptHeader": "AD PROMPT\nTRANSCRIPT:\n",
            "labellerPromptVersion": "v1", "episodeTitle": "Large Episode",
            "episodeNotes": "Host: Leo Laporte\nWe use NASA systems.",
            "evenOutVoiceLoudness": True,
        },
    }).encode("utf-8")
    storage = SinkStorage({base.REQUEST: request})
    environment = {
        "WILTED_TRANSCRIBE_BUCKET": base.BUCKET,
        "WILTED_IMAGE_DIGEST": ZERO,
        "CLOUD_RUN_EXECUTION": "wilted-prepare-large",
        "TMPDIR": os.environ["TMPDIR"],
        "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
        "PYTHONPATH": os.environ.get("PYTHONPATH", "/worker/runtime:/worker:/deps:/"),
        "LANG": os.environ.get("LANG", "C.UTF-8"),
    }
    stop = threading.Event()
    started = time.monotonic()
    def heartbeat() -> None:
        while not stop.wait(25.0):
            self_peak, cgroup = _peak_memory()
            print(f"cloud-prepare.large.progress elapsed={time.monotonic() - started:.0f}s "
                  f"self_peak_bytes={self_peak} cgroup_peak_bytes={cgroup}", flush=True)

    thread = threading.Thread(target=heartbeat, name="wilted-large-progress", daemon=True)
    original = prepare_job.gemini.analyze_episode
    prepare_job.gemini.analyze_episode = fake_analyze
    thread.start()
    try:
        status = prepare_job.main(
            ["prepare", base.REQUEST_ID], environment, transport=storage,
            fetcher=LargeFetcher(fixture), engine_factory=lambda _path: LargeEngine(),
            gemini_client=LargeGemini())
    finally:
        stop.set()
        thread.join(timeout=5)
        prepare_job.gemini.analyze_episode = original
    elapsed = time.monotonic() - started
    self_peak, cgroup = _peak_memory()
    try:
        document = json.loads(storage.objects[base.RESULT])
    except (KeyError, ValueError):
        print(f"error: large prepare wrote no result (status={status})", flush=True)
        return 1
    worker = document.get("worker") or {}
    output = document.get("output") or {}
    problems = []
    if status != 0 or document.get("ok") is not True:
        problems.append(f"status={status} failure={document.get('failure')}")
    if storage.ready is None or storage.ready[0] != output.get("byteCount"):
        problems.append("ready.mp3 was not uploaded with the recorded size")
    if output.get("changed") is not True:
        problems.append("cut and leveling did not change the audio")
    if (worker.get("report") or {}).get("outcome") != "cut":
        problems.append("worker did not report a cut")
    if not worker.get("audioLoudness"):
        problems.append("worker did not level the audio")
    keeps = len(worker.get("keepIntervals") or ())
    if keeps <= 200:
        problems.append(f"only {keeps} keep intervals; pauses were not trimmed")
    if document.get("audioSeconds") is None or abs(
            float(document["audioSeconds"]) - seconds) > 5.0:
        problems.append(f"audioSeconds {document.get('audioSeconds')} != {seconds}")
    print(f"cloud-prepare.large.peak_memory process_bytes={self_peak} "
          f"cgroup_bytes={cgroup}", flush=True)
    if problems:
        print("error: large prepare " + "; ".join(problems), flush=True)
        return 1
    print(f"cloud-prepare.large.passed bytes={output['byteCount']} seconds={seconds:.0f} "
          f"keeps={keeps} elapsed_seconds={elapsed:.0f} "
          f"peak_memory_bytes={max(self_peak, cgroup)}", flush=True)
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--container-compare":
        raise SystemExit(container_compare(Path(sys.argv[2]), Path(sys.argv[3]),
                                           Path(sys.argv[4])))
    if len(sys.argv) == 4 and sys.argv[1] == "--container-large":
        raise SystemExit(container_large(Path(sys.argv[2]), float(sys.argv[3])))
    raise SystemExit(64)
