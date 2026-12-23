"""Restricted ffmpeg/ffprobe shims installed on the worker's PATH.

The worker only needs local MP3 inputs, the filter set its own modules build,
null analyses, MP3 renders, and two ffprobe queries. Anything else is refused
before a binary starts. The image carries no ffprobe, so duration is measured
by decoding the whole file and counting samples.
"""

from __future__ import annotations

import os
import re
import stat
import struct
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from typing import Callable, Sequence

from Server import ffmpeg

MESSAGE = "media-shim: rejected arguments"
MAX_ALLOC_BYTES = 64 * 1024 * 1024
MAX_INPUT_BYTES = 250 * 1024 * 1024 * 5 // 4 + 1024 * 1024
MAX_INPUT_SECONDS = 4 * 60 * 60
# 500 keep intervals (the worker's cap) over four hours is about 46,000 characters.
_MAX_FILTER_CHARS = 65_536
DURATION_PROBE_TIMEOUT_S = 60.0
# Keeps the file's tags out of the WAV header: a large tag does not fit the pipe's
# buffer, and ffmpeg then cannot go back to write the header's sizes.
_NO_METADATA = ("-map_metadata", "-1", "-map_chapters", "-1")
_NUMBER = r"-?[0-9]+(?:\.[0-9]+)?"
_SECONDS = r"[0-9]+\.[0-9]{6}"
_RATE = r"[1-9][0-9]{0,6}"
# Each filter exactly as render_graph.py, loudness.py and silence_trim.py write it.
# An allowed name is not enough: loudnorm, for one, can write a file through a
# positional argument.
_FILTERS = tuple(re.compile(pattern) for pattern in (
    rf"asegment=timestamps={_SECONDS}(?:\|{_SECONDS})*",
    r"asetpts=PTS-STARTPTS",
    r"anullsink",
    r"concat=n=[0-9]+:v=0:a=1",
    rf"aresample(?:={_RATE})?",
    rf"atrim=duration={_SECONDS}",
    rf"volume={_NUMBER}dB",
    rf"dynaudnorm=f={_NUMBER}:g={_NUMBER}:p={_NUMBER}:m={_NUMBER}:r={_NUMBER}",
    rf"alimiter=limit={_NUMBER}:attack={_NUMBER}:release={_NUMBER}:level=0",
    rf"alimiter=limit={_NUMBER}:level=0:attack={_NUMBER}:release={_NUMBER}:latency=1",
    rf"loudnorm=I={_NUMBER}:TP={_NUMBER}:LRA={_NUMBER}:print_format=json",
    rf"silencedetect=noise={_NUMBER}dB:d={_NUMBER}",
))
_FFPROBE_DURATION = (
    "-v", "error", "-show_entries", "format=duration",
    "-of", "default=noprint_wrappers=1:nokey=1",
)
_FFPROBE_SAMPLE_RATE = (
    "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=sample_rate",
    "-of", "default=noprint_wrappers=1:nokey=1",
)
_OPTION_VALUES = frozenset({
    "-v", "-i", "-filter_complex", "-map", "-af", "-c:a", "-ar", "-b:a", "-f",
})
_FLAGS = frozenset({"-y", "-hide_banner", "-nostats"})
_LABELS = re.compile(r"(?:\[[0-9A-Za-z_:]+\])+")
_LEADING_LABELS = re.compile(r"^(?:\[[0-9A-Za-z_:]+\])+")
_TRAILING_LABELS = re.compile(r"(?:\[[0-9A-Za-z_:]+\])+\Z")


class ShimRejected(ValueError):
    """The arguments are not one of the worker's exact calls."""


def _tmp_root() -> Path:
    return Path(os.environ.get("TMPDIR") or tempfile.gettempdir()).resolve()


def _inside_tmpdir(path: Path) -> bool:
    try:
        return path.resolve().is_relative_to(_tmp_root())
    except (OSError, ValueError):
        return False


def _input_path(value: str) -> Path:
    if (not isinstance(value, str) or not value or value.startswith("-")
            or not os.path.isabs(value)):
        raise ShimRejected("input")
    path = Path(value)
    if path.is_symlink() or not _inside_tmpdir(path):
        raise ShimRejected("input")
    try:
        descriptor = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError:
        raise ShimRejected("input") from None
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= MAX_INPUT_BYTES:
            raise ShimRejected("input")
        header = os.read(descriptor, 4)
    finally:
        os.close(descriptor)
    if (header[:3] == b"ID3"
            or (len(header) >= 2 and header[0] == 0xFF and (header[1] & 0xE0) == 0xE0)):
        return path
    raise ShimRejected("input")


def _output_path(value: str) -> Path:
    if (not isinstance(value, str) or not value or value.startswith("-")
            or not os.path.isabs(value) or not value.lower().endswith(".mp3")):
        raise ShimRejected("output")
    path = Path(value)
    if path.is_symlink() or not _inside_tmpdir(path):
        raise ShimRejected("output")
    parent = path.parent
    if parent.is_symlink() or not parent.is_dir():
        raise ShimRejected("output")
    return path


def _valid_filter_text(text: object) -> bool:
    if not isinstance(text, str) or not text or len(text) > _MAX_FILTER_CHARS:
        return False
    for chain in text.split(";"):
        chain = _LEADING_LABELS.sub("", chain, count=1)
        chain = _TRAILING_LABELS.sub("", chain, count=1)
        if not all(any(pattern.fullmatch(item) for pattern in _FILTERS)
                   for item in chain.split(",")):
            return False
    return True


def _parse_ffmpeg(argv: Sequence[str]) -> None:
    """Validate one worker ffmpeg call; reject anything outside its shapes."""
    if not argv:
        raise ShimRejected("empty")
    options: dict[str, str] = {}
    flags: set[str] = set()
    positional: list[str] = []
    index = 0
    while index < len(argv):
        token = argv[index]
        if token in _FLAGS:
            if token in flags:
                raise ShimRejected("duplicate")
            flags.add(token)
            index += 1
        elif token in _OPTION_VALUES:
            if token in options or index + 1 >= len(argv):
                raise ShimRejected("option")
            options[token] = argv[index + 1]
            index += 2
        elif token == "-":
            if positional:
                raise ShimRejected("output")
            positional.append(token)
            index += 1
        elif token.startswith("-"):
            raise ShimRejected("unknown")
        else:
            if positional:
                raise ShimRejected("output")
            positional.append(token)
            index += 1
    if len(positional) != 1 or "-i" not in options or "-map" not in options:
        raise ShimRejected("shape")
    source = _input_path(options["-i"])
    output = positional[0]
    verbosity = options.get("-v")
    if verbosity not in {"error", "info"}:
        raise ShimRejected("verbosity")
    map_value = options["-map"]
    if "-filter_complex" in options:
        if (verbosity != "error" or "-y" not in flags or flags & {"-hide_banner", "-nostats"}
                or map_value != "[outa]" or options.get("-c:a") != "libmp3lame"
                or any(key in options for key in ("-af", "-ar", "-b:a", "-f"))):
            raise ShimRejected("render")
        if not _valid_filter_text(options["-filter_complex"]):
            raise ShimRejected("filter")
        target = _output_path(output)
    elif output == "-":
        if (options.get("-f") != "null" or map_value != "0:a:0"
                or verbosity != "info" or "-y" in flags or "-hide_banner" not in flags
                or "-nostats" not in flags or options.get("-c:a") is not None
                or options.get("-ar") is not None or options.get("-b:a") is not None
                or "-af" not in options or not _valid_filter_text(options["-af"])):
            raise ShimRejected("analysis")
        target = None
    else:
        if (verbosity != "error" or "-y" not in flags or flags & {"-hide_banner", "-nostats"}
                or map_value != "0:a:0" or options.get("-c:a") != "libmp3lame"
                or "-filter_complex" in options or "-af" not in options
                or "-f" in options or not _valid_filter_text(options["-af"])):
            raise ShimRejected("level")
        if ("-ar" in options) != ("-b:a" in options):
            raise ShimRejected("level")
        if "-ar" in options:
            if (not options["-ar"].isdigit() or not 1 <= int(options["-ar"]) <= 192_000
                    or options["-b:a"] != "128k"):
                raise ShimRejected("level")
        target = _output_path(output)
    if target is not None and target.resolve() == source.resolve():
        raise ShimRejected("alias")


def _parse_ffprobe(argv: Sequence[str]) -> tuple[str, Path]:
    if len(argv) < 2:
        raise ShimRejected("probe")
    prefix, value = tuple(argv[:-1]), argv[-1]
    if prefix == _FFPROBE_DURATION:
        query = "duration"
    elif prefix == _FFPROBE_SAMPLE_RATE:
        query = "sample_rate"
    else:
        raise ShimRejected("probe")
    return query, _input_path(value)


def _preamble() -> list[str]:
    return [
        "-nostdin", "-protocol_whitelist", "file,pipe", "-f", "mp3",
        "-max_alloc", str(MAX_ALLOC_BYTES), "-t", str(MAX_INPUT_SECONDS),
    ]


class _WavCounter:
    """Read one decoded mono 16-bit WAV stream and count its sample bytes."""

    def __init__(self) -> None:
        self.buffer = bytearray()
        self.rate = 0
        self.block_align = 0
        self.data_bytes = 0
        self.in_data = False
        self.data_remaining: int | None = None
        self.done = False

    def feed(self, chunk: bytes) -> None:
        if self.done:
            return
        if self.in_data:
            self._count(chunk)
            return
        self.buffer.extend(chunk)
        self._parse()

    def _count(self, chunk: bytes) -> None:
        if self.data_remaining is None:
            self.data_bytes += len(chunk)
            return
        take = min(len(chunk), self.data_remaining)
        self.data_bytes += take
        self.data_remaining -= take
        if self.data_remaining == 0:
            self.in_data = False
            self.done = True

    def _parse(self) -> None:
        data = self.buffer
        if len(data) < 12:
            return
        if data[:4] != b"RIFF" or data[8:12] != b"WAVE":
            raise ShimRejected("wav")
        position = 12
        while True:
            if len(data) < position + 8:
                return
            identifier = bytes(data[position:position + 4])
            size = int.from_bytes(data[position + 4:position + 8], "little")
            if identifier == b"fmt ":
                if len(data) < position + 8 + size:
                    return
                if size < 16:
                    raise ShimRejected("wav")
                audio_format, channels, rate, _byte_rate, align, bits = struct.unpack(
                    "<HHIIHH", bytes(data[position + 8:position + 24]))
                if (audio_format != 1 or channels != 1 or rate <= 0
                        or bits != 16 or align != 2):
                    raise ShimRejected("wav")
                self.rate, self.block_align = rate, align
                position += 8 + size + (size & 1)
            elif identifier == b"data":
                if not self.rate:
                    raise ShimRejected("wav")
                self.in_data = True
                self.data_remaining = None if size in (0, 0xFFFFFFFF) else size
                leftover = bytes(data[position + 8:])
                self.buffer.clear()
                if leftover:
                    self._count(leftover)
                return
            else:
                if size == 0xFFFFFFFF or len(data) < position + 8 + size:
                    if size == 0xFFFFFFFF:
                        raise ShimRejected("wav")
                    return
                position += 8 + size + (size & 1)

    def duration(self) -> float:
        if not self.rate or not self.block_align or self.data_bytes <= 0:
            raise ShimRejected("duration")
        return self.data_bytes / self.block_align / self.rate


def _kill_child(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    try:
        process.kill()
    except OSError:
        pass
    try:
        process.wait(timeout=5)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _decode(path: Path, executable: Callable[[], Path] | None, seconds: float,
            timeout: float) -> _WavCounter:
    """Decode up to ``seconds`` of ``path`` to mono WAV and count what arrives."""
    binary = (executable or ffmpeg.executable)()
    command = [
        str(binary), "-nostdin", "-hide_banner", "-loglevel", "error",
        "-protocol_whitelist", "file,pipe", "-f", "mp3",
        "-max_alloc", str(MAX_ALLOC_BYTES), "-t", str(seconds),
        "-i", str(path), "-map", "0:a:0", "-vn", *_NO_METADATA, "-ac", "1",
        "-c:a", "pcm_s16le", "-f", "wav", "-",
    ]
    try:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL)
    except OSError:
        raise ShimRejected("binary") from None
    counter = _WavCounter()
    deadline = threading.Timer(timeout, process.kill)
    deadline.daemon = True
    deadline.start()
    try:
        assert process.stdout is not None
        while True:
            chunk = process.stdout.read(65536)
            if not chunk:
                break
            counter.feed(chunk)
        if process.wait() != 0:
            raise ShimRejected("decode")
    except BaseException:
        _kill_child(process)
        raise
    finally:
        deadline.cancel()
    return counter


def measure_duration(path: Path, executable: Callable[[], Path] | None = None,
                     timeout: float = DURATION_PROBE_TIMEOUT_S) -> float:
    """The length the worker's ffprobe call reports for ``path``, at its precision."""
    return float(f"{_decode(path, executable, MAX_INPUT_SECONDS, timeout).duration():.6f}")


def _probe_sample_rate(path: Path, executable: Callable[[], Path] | None) -> str:
    # From the decoded header: ffmpeg's log prints the file's own tags, keys included.
    counter = _decode(path, executable, 0.02, DURATION_PROBE_TIMEOUT_S)
    if not counter.rate:
        raise ShimRejected("sample_rate")
    return str(counter.rate)


def validate_ffmpeg(argv: Sequence[str]) -> list[str]:
    """Return the rewritten argument list for ffmpeg, or raise."""
    _parse_ffmpeg(argv)
    return [*_preamble(), *argv]


def main(argv: Sequence[str] | None = None, *,
         executable_getter: Callable[[], Path] | None = None,
         execv: Callable[[str, list[str]], object] = os.execv) -> int:
    arguments = list(sys.argv[1:] if argv is None else argv)
    try:
        if len(arguments) < 2 or arguments[0] not in {"ffmpeg", "ffprobe"}:
            raise ShimRejected("mode")
        mode, rest = arguments[0], arguments[1:]
        if mode == "ffmpeg":
            command = validate_ffmpeg(rest)
            binary = (executable_getter or ffmpeg.executable)()
            execv(str(binary), [str(binary), *command])
            return 0
        query, path = _parse_ffprobe(rest)
        if query == "duration":
            value = f"{measure_duration(path, executable_getter):.6f}"
        else:
            value = _probe_sample_rate(path, executable_getter)
        sys.stdout.write(value + "\n")
        sys.stdout.flush()
        return 0
    except (ShimRejected, ffmpeg.FFmpegRejected, OSError):
        sys.stderr.write(MESSAGE + "\n")
        sys.stderr.flush()
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
