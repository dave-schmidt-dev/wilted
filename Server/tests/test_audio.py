"""Pipe-write and private output collision regressions."""

from __future__ import annotations

import hashlib
import io
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from Server.ffmpeg import FFmpegRejected, _pipe_to_file, _write_all


class ShortWriter:
    def __init__(self) -> None:
        self.value = bytearray()

    def write(self, payload: memoryview) -> int:
        self.value.extend(payload[:2])
        return min(2, len(payload))


class BrokenWriter:
    def write(self, _payload: memoryview) -> int:
        raise BrokenPipeError("closed input")

    def close(self) -> None:
        return None


class FakeProcess:
    def __init__(self, output: bytes, stdin) -> None:
        self.stdout = io.BytesIO(output)
        self.stdin = stdin

    def wait(self, timeout: float) -> int:
        del timeout
        return 0

    def poll(self) -> int:
        return 0


class AudioPipeTests(unittest.TestCase):
    def test_unbuffered_pipe_short_writes_are_completed(self) -> None:
        writer = ShortWriter()
        _write_all(writer, b"all bytes survive")
        self.assertEqual(writer.value, b"all bytes survive")

    def test_early_pipe_close_is_allowed_only_for_a_trimmed_render(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.wav"
            source.write_bytes(b"synthetic input")
            rendered = root / "trim.mp3"
            with patch("Server.ffmpeg._start", return_value=FakeProcess(b"mp3 data", BrokenWriter())):
                digest, count = _pipe_to_file([], source, rendered, progress=None,
                                              allow_early_input_close=True)
            self.assertEqual((digest, count), (hashlib.sha256(b"mp3 data").hexdigest(), 8))
            self.assertEqual(rendered.read_bytes(), b"mp3 data")

    def test_preexisting_destination_survives_collision(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.wav"
            source.write_bytes(b"synthetic input")
            destination = root / "existing.mp3"
            destination.write_bytes(b"keep this object")
            process = FakeProcess(b"new output", BrokenWriter())
            with patch("Server.ffmpeg._start", return_value=process):
                with self.assertRaises(FileExistsError):
                    _pipe_to_file([], source, destination, progress=None,
                                  allow_early_input_close=True)
            self.assertEqual(destination.read_bytes(), b"keep this object")

    def test_unexpected_early_pipe_close_fails_and_removes_only_new_output(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.wav"
            source.write_bytes(b"synthetic input")
            destination = root / "failed.mp3"
            with patch("Server.ffmpeg._start", return_value=FakeProcess(b"bad", BrokenWriter())):
                with self.assertRaisesRegex(FFmpegRejected, "ffmpeg_encode_failed"):
                    _pipe_to_file([], source, destination, progress=None)
            self.assertFalse(destination.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
