"""Tests for the restricted worker ffmpeg/ffprobe shims.

Argument and path refusals need no binary and run in the unit-test container.
The real duration check runs inside the job image with ``--container-run``.
"""

from __future__ import annotations

import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

from Server import media_shims
from Server.media_shims import ShimRejected


DURATION_ARGS = ["-v", "error", "-show_entries", "format=duration",
                 "-of", "default=noprint_wrappers=1:nokey=1"]
RATE_ARGS = ["-v", "error", "-select_streams", "a:0",
             "-show_entries", "stream=sample_rate",
             "-of", "default=noprint_wrappers=1:nokey=1"]
HEADER = b"ID3\x04\x00\x00\x00\x00\x00\x00"
GRAPH = ("[0:a]asegment=timestamps=1.500000[s0][s1];[s0]asetpts=PTS-STARTPTS[k0];"
         "[s1]anullsink;[k0]concat=n=1:v=0:a=1[outc];[outc]aresample[outa]")
VOICE_FILTER = ("dynaudnorm=f=500:g=3:p=0.95:m=30:r=0.1,"
                "alimiter=limit=0.5:attack=5:release=50:level=0")


class ShimValidationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="wilted-shim-test-")
        self.root = Path(self.temporary.name)
        self.mp3 = self.root / "source.mp3"
        self.mp3.write_bytes(HEADER + b"audio")
        self.output = self.root / "out.mp3"

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def assert_rejected(self, argv, *, mode="ffmpeg", message=media_shims.MESSAGE):
        called = []
        def getter():
            called.append(1)
            return Path("/nonexistent")
        code = media_shims.main([mode, *argv], executable_getter=getter,
                                execv=lambda *_a: called.append(2))
        self.assertNotEqual(code, 0)
        self.assertEqual(called, [], "rejected arguments started a binary")
        if mode == "ffmpeg":
            with self.assertRaises(ShimRejected):
                media_shims.validate_ffmpeg(argv)
        else:
            with self.assertRaises(ShimRejected):
                media_shims._parse_ffprobe(argv)
        return message

    def test_accepts_every_worker_argument_shape(self) -> None:
        render = ["-y", "-v", "error", "-i", str(self.mp3), "-filter_complex", GRAPH,
                  "-map", "[outa]", "-c:a", "libmp3lame", str(self.output)]
        measurement = ["-hide_banner", "-nostats", "-v", "info", "-i", str(self.mp3),
                       "-map", "0:a:0", "-af",
                       "loudnorm=I=-16.0:TP=-1.5:LRA=11:print_format=json",
                       "-f", "null", "-"]
        pair = ["-hide_banner", "-nostats", "-v", "info", "-i", str(self.mp3),
                "-map", "0:a:0", "-af", f"{VOICE_FILTER},loudnorm=I=-16.0:TP=-1.5:LRA=11:print_format=json",
                "-f", "null", "-"]
        silence = ["-hide_banner", "-nostats", "-v", "info", "-i", str(self.mp3),
                   "-map", "0:a:0", "-af", "silencedetect=noise=-50dB:d=0.25",
                   "-f", "null", "-"]
        level = ["-y", "-v", "error", "-i", str(self.mp3), "-map", "0:a:0",
                 "-af", f"{VOICE_FILTER},volume=1.234567dB", "-c:a", "libmp3lame",
                 str(self.output)]
        short = ["-y", "-v", "error", "-i", str(self.mp3), "-map", "0:a:0",
                 "-af", "aresample=176400,volume=1.000000dB,alimiter=limit=0.794328:level=0:"
                        "attack=5:release=50:latency=1,aresample=44100,atrim=duration=1.000000,"
                        "asetpts=PTS-STARTPTS", "-ar", "44100", "-c:a", "libmp3lame",
                 "-b:a", "128k", str(self.output)]
        for argv in (render, measurement, pair, silence, level, short):
            with self.subTest(argv=argv[:3]):
                rewritten = media_shims.validate_ffmpeg(argv)
                prefix = rewritten[:len(rewritten) - len(argv)]
                self.assertEqual(prefix, media_shims._preamble())
                self.assertEqual(rewritten[len(prefix):], argv)
                self.assertLess(rewritten.index("-f"), rewritten.index("-i"))
                self.assertLess(rewritten.index("-t"), rewritten.index("-i"))
                self.assertEqual(media_shims._parse_ffprobe([*DURATION_ARGS, str(self.mp3)])[0],
                                 "duration")
                self.assertEqual(media_shims._parse_ffprobe([*RATE_ARGS, str(self.mp3)])[0],
                                 "sample_rate")

    def test_refuses_a_playlist_file(self) -> None:
        playlist = self.root / "list.mp3"
        playlist.write_bytes(b"#EXTM3U\nhttps://example.test/episode.mp3\n")
        argv = ["-hide_banner", "-nostats", "-v", "info", "-i", str(playlist),
                "-map", "0:a:0", "-af", "silencedetect=noise=-50dB:d=0.25",
                "-f", "null", "-"]
        self.assert_rejected(argv)

    def test_refuses_network_inputs_and_files_outside_tmpdir(self) -> None:
        for value in ("http://example.test/a.mp3", "https://example.test/a.mp3",
                      "file:/etc/passwd", "pipe:0"):
            with self.subTest(value=value):
                argv = ["-hide_banner", "-nostats", "-v", "info", "-i", value,
                        "-map", "0:a:0", "-af", "volume=1dB", "-f", "null", "-"]
                self.assert_rejected(argv)
        inner = self.root / "inner"
        inner.mkdir()
        with patch.dict(os.environ, {"TMPDIR": str(inner)}):
            # A real MP3, refused only because it lies outside TMPDIR.
            with self.assertRaises(ShimRejected):
                media_shims._input_path(str(self.mp3))

    def test_refuses_unknown_queries_and_extra_probe_flags(self) -> None:
        for argv in (["-v", "error", "-show_entries", "stream=codec_name",
                      "-of", "default=noprint_wrappers=1:nokey=1", str(self.mp3)],
                     ["-v", "error", "-show_entries", "format=duration",
                      "-of", "default=noprint_wrappers=1:nokey=1", "--", str(self.mp3)],
                     ["-v", "error", "-show_entries", "format=duration",
                      "-of", "default=noprint_wrappers=1:nokey=1"]):
            with self.subTest(argv=argv):
                self.assert_rejected(argv, mode="ffprobe")

    def test_refuses_unknown_options_filters_and_outputs(self) -> None:
        base = ["-hide_banner", "-nostats", "-v", "info", "-i", str(self.mp3),
                "-map", "0:a:0", "-af", "volume=1dB", "-f", "null", "-"]
        media_shims.validate_ffmpeg(base)
        cases = (
            [*base[:-1], "/tmp/out.mp3"],
            [*base, "extra"],
            [base[0], *base[2:]],
            [*base[:8], "amovie=/etc/passwd", *base[9:]],
            [*base[:4], "-y", *base[4:]],
            ["-y", "-v", "error", "-i", str(self.mp3), "-filter_complex",
             "movie=/etc/passwd", "-map", "[outa]", "-c:a", "libmp3lame", str(self.output)],
            ["-y", "-v", "error", "-i", str(self.mp3), "-filter_complex",
             "sendcmd=f=/tmp/x", "-map", "[outa]", "-c:a", "libmp3lame", str(self.output)],
            ["-y", "-v", "error", "-i", str(self.mp3), "-filter_complex", GRAPH,
             "-map", "[outa]", "-c:a", "libmp3lame", str(self.root / "out.wav")],
            ["-y", "-v", "error", "-i", str(self.mp3), "-map", "0:a:0",
             "-af", "volume=1dB", "-c:a", "libmp3lame", str(self.mp3)],
        )
        for argv in cases:
            with self.subTest(argv=argv):
                self.assert_rejected(argv)
        for text in ("volume='1dB'", "volume=1dB\\,amovie", "loudnorm=stats_file=x",
                     # loudnorm's twelfth positional argument is stats_file.
                     "loudnorm=-16:11:-1.5:-20:7:-2:-30:0:1:0:1:out.txt",
                     "loudnorm=I=-16.0:TP=-1.5:LRA=11:print_format=json:out.txt",
                     "volume=1dB:eval=frame", "volume=1", "volume=1dB\n", "aresample=osr=1",
                     "silencedetect=-50dB:0.25", "anullsink=x", "asetpts=N",
                     "dynaudnorm=500", "atrim=1", "concat=2:0:1"):
            with self.subTest(filter=text):
                self.assert_rejected([*base[:9], text, *base[10:]])
        link = self.root / "link.mp3"
        link.symlink_to(self.mp3)
        with self.assertRaises(ShimRejected):
            media_shims._input_path(str(link))

    def test_refuses_input_over_the_size_cap(self) -> None:
        big = self.root / "big.mp3"
        with big.open("wb") as stream:
            stream.write(HEADER)
            stream.truncate(media_shims.MAX_INPUT_BYTES + 1)
        with self.assertRaises(ShimRejected):
            media_shims._input_path(str(big))

    def test_ffmpeg_replaces_itself_with_the_hash_checked_binary(self) -> None:
        argv = ["-y", "-v", "error", "-i", str(self.mp3), "-filter_complex", GRAPH,
                "-map", "[outa]", "-c:a", "libmp3lame", str(self.output)]
        captured = []
        def execv(path, arguments):
            captured.append((path, arguments))
        code = media_shims.main(
            ["ffmpeg", *argv], executable_getter=lambda: Path("/pinned/ffmpeg"),
            execv=execv)
        self.assertEqual(code, 0)
        self.assertEqual(len(captured), 1)
        path, arguments = captured[0]
        self.assertEqual(path, "/pinned/ffmpeg")
        self.assertEqual(arguments, ["/pinned/ffmpeg", *media_shims._preamble(), *argv])

    def test_accepts_the_worker_graph_at_its_interval_cap(self) -> None:
        # The shape and size of 500 keeps over four hours; the image check uses the real builder.
        points = [f"{(index + 1) * 14.4:.6f}" for index in range(1000)]
        graph = ";".join([
            "[0:a]asegment=timestamps=" + "|".join(points)
            + "".join(f"[s{index}]" for index in range(1001)),
            *(f"[s{index}]asetpts=PTS-STARTPTS[k{index}]" if index % 2 else f"[s{index}]anullsink"
              for index in range(1001)),
            "".join(f"[k{index}]" for index in range(1, 1001, 2)) + "concat=n=500:v=0:a=1[outc]",
            "[outc]aresample[outa]"])
        self.assertGreater(len(graph), 45_000)
        media_shims.validate_ffmpeg(
            ["-y", "-v", "error", "-i", str(self.mp3), "-filter_complex", graph,
             "-map", "[outa]", "-c:a", "libmp3lame", str(self.output)])

    def _fake_ffmpeg(self, body: str) -> Path:
        fake = self.root / "fake-ffmpeg"
        fake.write_text(f"#!{sys.executable}\nimport struct, sys, time\n{body}", encoding="utf-8")
        fake.chmod(0o700)
        return fake

    def test_sample_rate_comes_from_the_decoded_header_not_the_log(self) -> None:
        fake = self._fake_ffmpeg(
            "sys.stderr.write('    Stream #0:0: Audio: mp3, 8000 Hz: x\\n')\n"
            "sys.stdout.buffer.write(b'RIFF' + b'\\xff' * 4 + b'WAVEfmt '\n"
            "    + struct.pack('<IHHIIHH', 16, 1, 1, 44100, 88200, 2, 16)\n"
            "    + b'data' + b'\\xff' * 4 + bytes(4))\n")
        self.assertEqual(media_shims._probe_sample_rate(self.mp3, lambda: fake), "44100")

    def test_a_duration_probe_that_hangs_is_stopped(self) -> None:
        fake = self._fake_ffmpeg("time.sleep(30)\n")
        started = time.monotonic()
        with self.assertRaises(ShimRejected):
            media_shims.measure_duration(self.mp3, lambda: fake, timeout=0.5)
        self.assertLess(time.monotonic() - started, 10.0)

    def test_a_missing_binary_prints_only_the_fixed_message(self) -> None:
        def missing():
            raise media_shims.ffmpeg.FFmpegRejected("pinned_ffmpeg_missing")
        stderr = io.StringIO()
        with redirect_stderr(stderr):
            code = media_shims.main(["ffprobe", *DURATION_ARGS, str(self.mp3)],
                                    executable_getter=missing)
        self.assertEqual((code, stderr.getvalue()), (2, media_shims.MESSAGE + "\n"))

    def test_fixed_rejection_message_is_printed(self) -> None:
        completed = subprocess.run(
            [sys.executable, "-B", "-m", "Server.media_shims", "ffprobe",
             "-v", "error", "-show_entries", "stream=codec_name",
             "-of", "default=noprint_wrappers=1:nokey=1", str(self.mp3)],
            capture_output=True, text=True, env=os.environ, check=False)
        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(completed.stdout, "")
        self.assertEqual(completed.stderr.strip(), media_shims.MESSAGE)


def _reference_duration(path: Path, binary: Path) -> float:
    process = subprocess.Popen(
        [str(binary), "-nostdin", "-v", "error", "-i", str(path), "-map", "0:a:0",
         "-ac", "1", "-ar", "16000", "-f", "s16le", "-"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert process.stdout is not None
    total = 0
    while chunk := process.stdout.read(65536):
        total += len(chunk)
    stderr = process.stderr.read() if process.stderr is not None else b""
    if process.wait() != 0:
        raise AssertionError(stderr.decode("utf-8", "replace"))
    return total / 2 / 16000


def _check_tags_and_graph(root: Path, binary: Path, source: Path, ffprobe: str,
                          reference: float) -> str | None:
    """Tags must not reach the probes, and the worker's largest graph must pass."""
    from types import SimpleNamespace
    sys.path.insert(0, "/worker")
    from wilted_worker.constants import SILENCE_MAX_KEEP_INTERVALS
    from wilted_worker.render_graph import keep_segment_graph
    step = 4 * 3600 / SILENCE_MAX_KEEP_INTERVALS
    graph = keep_segment_graph(
        [SimpleNamespace(start_s=index * step + 1.0, end_s=(index + 1) * step)
         for index in range(SILENCE_MAX_KEEP_INTERVALS)])
    try:
        media_shims.validate_ffmpeg(
            ["-y", "-v", "error", "-i", str(source), "-filter_complex", graph,
             "-map", "[outa]", "-c:a", "libmp3lame", str(root / "cut.mp3")])
    except ShimRejected:
        return f"the {len(graph)}-character graph was refused"
    metadata = root / "tags.txt"
    metadata.write_text(";FFMETADATA1\ncomment=" + "x" * 40_000 + "\n", encoding="utf-8")
    large, spoofed = root / "large-tag.mp3", root / "spoofed-tag.mp3"
    for extra, output in ((["-i", str(metadata), "-map_metadata", "1"], large),
                          (["-metadata", "Stream #0:0: Audio: mp3, 8000 Hz=x"], spoofed)):
        subprocess.run([str(binary), "-y", "-v", "error", "-i", str(source), *extra,
                        "-c", "copy", str(output)], check=True, timeout=60)
    completed = subprocess.run([ffprobe, *DURATION_ARGS, str(large)], capture_output=True,
                               text=True, timeout=60, check=False)
    if completed.returncode != 0 or abs(float(completed.stdout) - reference) > 0.05:
        return "a tag over 32 KiB broke the duration query"
    completed = subprocess.run([ffprobe, *RATE_ARGS, str(spoofed)], capture_output=True,
                               text=True, timeout=60, check=False)
    if completed.stdout.strip() != "44100":
        return f"a tag key stood in for the sample rate: {completed.stdout.strip()!r}"
    return None


def container_run() -> int:
    """Run the real binary checks inside the job image."""
    from Server import ffmpeg
    binary = ffmpeg.executable()
    ffprobe = shutil.which("ffprobe")
    ffmpeg_shim = shutil.which("ffmpeg")
    tmp = Path(os.environ["TMPDIR"])
    if not ffprobe or not ffmpeg_shim:
        print("error: media shims are not installed on PATH", flush=True)
        return 1
    with tempfile.TemporaryDirectory(prefix="wilted-shims-real-", dir=tmp) as temporary:
        root = Path(temporary)
        vbr = root / "vbr-no-header.mp3"
        subprocess.run(
            [str(binary), "-y", "-hide_banner", "-loglevel", "error",
             "-f", "lavfi", "-i", "sine=frequency=440:duration=12",
             "-c:a", "libmp3lame", "-q:a", "4", "-write_xing", "0", str(vbr)],
            check=True, timeout=120)
        # The length header sits in the first frame, after any ID3 tag.
        header = vbr.read_bytes()[:4096]
        if b"Xing" in header or b"Info" in header:
            print("error: VBR fixture still carries a length header", flush=True)
            return 1
        reference = _reference_duration(vbr, binary)
        completed = subprocess.run(
            [ffprobe, *DURATION_ARGS, str(vbr)], capture_output=True, text=True,
            timeout=60, check=False)
        if completed.returncode != 0:
            print(f"error: ffprobe shim failed: {completed.stderr.strip()}", flush=True)
            return 1
        measured = float(completed.stdout.strip())
        if abs(measured - reference) > 0.05:
            print(f"error: duration {measured:.3f}s differs from decoded {reference:.3f}s",
                  flush=True)
            return 1
        rate = subprocess.run(
            [ffprobe, *RATE_ARGS, str(vbr)], capture_output=True, text=True,
            timeout=60, check=False)
        if rate.returncode != 0 or rate.stdout.strip() != "44100":
            print(f"error: sample rate query failed: {rate.stdout!r} {rate.stderr!r}",
                  flush=True)
            return 1
        problem = _check_tags_and_graph(root, binary, vbr, ffprobe, reference)
        if problem:
            print(f"error: {problem}", flush=True)
            return 1
        playlist = root / "playlist.mp3"
        playlist.write_bytes(b"#EXTM3U\nhttps://example.test/a.mp3\n")
        refusals = (
            [ffmpeg_shim, "-hide_banner", "-nostats", "-v", "info", "-i", str(playlist),
             "-map", "0:a:0", "-af", "volume=1", "-f", "null", "-"],
            [ffmpeg_shim, "-hide_banner", "-nostats", "-v", "info", "-i",
             "https://example.test/a.mp3", "-map", "0:a:0", "-af", "volume=1",
             "-f", "null", "-"],
            [ffprobe, "-v", "error", "-show_entries", "stream=codec_name",
             "-of", "default=noprint_wrappers=1:nokey=1", str(vbr)],
        )
        for command in refusals:
            result = subprocess.run(command, capture_output=True, text=True, timeout=30,
                                    check=False)
            if result.returncode == 0 or result.stderr.strip() != media_shims.MESSAGE:
                print(f"error: shim accepted bad arguments: {command}", flush=True)
                return 1
    print(f"cloud-media-shims.passed duration={measured:.3f} decoded={reference:.3f}",
          flush=True)
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--container-run":
        raise SystemExit(container_run())
    unittest.main(verbosity=2)
