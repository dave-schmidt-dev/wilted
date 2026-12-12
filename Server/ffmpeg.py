"""Bounded FFmpeg pipe helpers with explicit media formats and no shell."""

from __future__ import annotations

import os
import math
import subprocess
import threading
from pathlib import Path
from typing import Callable, Iterator

from Server.audio import MAX_AUDIO_SECONDS, source_demuxer
from Server.timeline import MAX_KEEP_INTERVALS


CHUNK_BYTES = 64 * 1024
MAX_OUTPUT_BYTES = 250 * 1024 * 1024
PCM_RATE = 16_000
PCM_BYTES_PER_SAMPLE = 2
_MAX_INPUT_SECONDS = MAX_AUDIO_SECONDS
_EXPECTED_BINARY_SHA256 = "0d709a0bed1a43f24cd2c420878c63afea4580671b6949ad19ed124572f3bc3d"


class FFmpegRejected(ValueError):
    """FFmpeg is missing, unbounded, or refused a supported local stream."""


def executable() -> Path:
    """Return only the hash-pinned Linux binary from the locked wheel."""
    try:
        import hashlib
        import importlib.metadata
        import imageio_ffmpeg
        if importlib.metadata.version("imageio-ffmpeg") != "0.8.2":
            raise FFmpegRejected("pinned_ffmpeg_version_mismatch")
        path = Path(imageio_ffmpeg.__file__).resolve().parent / "binaries" / "ffmpeg-linux-x86_64-v9.0.2"
    except (ImportError, OSError, RuntimeError) as error:
        raise FFmpegRejected("pinned_ffmpeg_missing") from error
    if path.is_symlink() or not path.is_file():
        raise FFmpegRejected("pinned_ffmpeg_missing")
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(CHUNK_BYTES):
            digest.update(chunk)
    if digest.hexdigest() != _EXPECTED_BINARY_SHA256:
        raise FFmpegRejected("pinned_ffmpeg_digest_mismatch")
    return path


def version() -> str:
    """Return a bounded one-line version identifier for provenance."""
    result = subprocess.run([str(executable()), "-version"], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=5, check=False, text=True)
    first = result.stdout.splitlines()[0] if result.returncode == 0 and result.stdout else ""
    if not first.startswith("ffmpeg version ") or len(first) > 256:
        raise FFmpegRejected("pinned_ffmpeg_unusable")
    return first.removeprefix("ffmpeg version ").split(" ", 1)[0]


def iter_pcm_windows(source: Path, *, media_type: str,
                     progress: Callable[[int], None] | None = None,
                     window_seconds: int = 35) -> Iterator[tuple[int, bytes]]:
    """Decode an input pipe into bounded raw PCM windows; never buffer a show."""
    demuxer = source_demuxer(media_type, source)
    command = [str(executable()), "-nostdin", "-hide_banner", "-loglevel", "error",
               "-protocol_whitelist", "pipe", "-max_alloc", str(64 * 1024 * 1024),
               "-probesize", "32768", "-analyzeduration", "2000000", "-t",
               str(_MAX_INPUT_SECONDS), "-f", demuxer, "-i", "pipe:0",
               "-vn", "-sn", "-dn", "-threads", "1", "-ac", "1", "-ar", str(PCM_RATE),
               "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"]
    yield from _pcm_process(command, source, progress=progress, window_seconds=window_seconds)


def transcode_mp3(source: Path, *, media_type: str, destination: Path,
                  keep_intervals: tuple[tuple[float, float], ...] | None = None,
                  progress: Callable[[int], None] | None = None) -> tuple[str, int]:
    """Encode source bytes to a private MP3 file through a pipe."""
    demuxer = source_demuxer(media_type, source)
    args = [str(executable()), "-nostdin", "-hide_banner", "-loglevel", "error",
            "-protocol_whitelist", "pipe", "-max_alloc", str(64 * 1024 * 1024),
            "-probesize", "32768", "-analyzeduration", "2000000", "-t",
            str(_MAX_INPUT_SECONDS), "-f", demuxer, "-i", "pipe:0",
            "-vn", "-sn", "-dn", "-threads", "1"]
    if keep_intervals is not None:
        _validate_keep_intervals(keep_intervals)
        pieces = []
        labels = []
        for index, (start, end) in enumerate(keep_intervals):
            label = f"a{index}"
            pieces.append(f"[0:a]atrim=start={start:.3f}:end={end:.3f},asetpts=PTS-STARTPTS[{label}]")
            labels.append(f"[{label}]")
        pieces.append("".join(labels) + f"concat=n={len(labels)}:v=0:a=1[outa]")
        args += ["-filter_complex", ";".join(pieces), "-map", "[outa]"]
    else:
        args += ["-map", "0:a:0"]
    args += ["-codec:a", "libmp3lame", "-b:a", "64k", "-f", "mp3", "pipe:1"]
    digest, count = _pipe_to_file(args, source, destination, progress=progress,
                                  allow_early_input_close=keep_intervals is not None)
    return digest, count


def _validate_keep_intervals(keep_intervals: tuple[tuple[float, float], ...]) -> None:
    if not keep_intervals or len(keep_intervals) > MAX_KEEP_INTERVALS:
        raise FFmpegRejected("invalid_keep_map")
    previous_end = -1.0
    for start, end in keep_intervals:
        if (type(start) not in (int, float) or type(end) not in (int, float)
                or not math.isfinite(start) or not math.isfinite(end)
                or start < 0 or start >= end or start < previous_end):
            raise FFmpegRejected("invalid_keep_map")
        previous_end = end


def copy_audio(source: Path, destination: Path, *,
               progress: Callable[[int], None] | None = None) -> tuple[str, int]:
    """Copy an uncut original MP3 without a lossy second encode."""
    source_demuxer("audio/mpeg", source)
    import hashlib
    digest = hashlib.sha256()
    total = 0
    with source.open("rb") as reader, destination.open("xb") as writer:
        while chunk := reader.read(CHUNK_BYTES):
            writer.write(chunk)
            digest.update(chunk)
            total += len(chunk)
            if progress is not None:
                progress(total)
        writer.flush()
        os.fsync(writer.fileno())
    return digest.hexdigest(), total


def decode_duration(source: Path, *, media_type: str) -> float:
    """Measure duration by counting decoded samples without loading the file."""
    total = sum(len(chunk) for _offset, chunk in iter_pcm_windows(source, media_type=media_type))
    if total <= 0 or total % PCM_BYTES_PER_SAMPLE:
        raise FFmpegRejected("decoded_audio_empty")
    return total / (PCM_RATE * PCM_BYTES_PER_SAMPLE)


def _pcm_process(command: list[str], source: Path, *, progress: Callable[[int], None] | None,
                 window_seconds: int) -> Iterator[tuple[int, bytes]]:
    if not 1 <= window_seconds <= 35:
        raise FFmpegRejected("invalid_pcm_window")
    process = _start(command)
    writer_error: list[BaseException] = []

    def pump() -> None:
        try:
            with source.open("rb") as reader:
                while chunk := reader.read(CHUNK_BYTES):
                    _write_all(process.stdin, chunk)
        except (BrokenPipeError, OSError) as error:
            writer_error.append(error)
        finally:
            try:
                process.stdin.close()
            except OSError:
                pass

    thread = threading.Thread(target=pump, name="wilted-ffmpeg-input", daemon=True)
    thread.start()
    data = bytearray()
    offset = total = 0
    target = window_seconds * PCM_RATE * PCM_BYTES_PER_SAMPLE
    max_buffer = target + CHUNK_BYTES
    try:
        while True:
            while len(data) < target:
                chunk = process.stdout.read(min(CHUNK_BYTES, max_buffer - len(data)))
                if not chunk:
                    break
                data.extend(chunk)
            if len(data) == target:
                data.extend(process.stdout.read(min(CHUNK_BYTES, max_buffer - len(data))))
            if not data:
                break
            take = min(len(data), target)
            if len(data) > target:
                take = _quiet_boundary(data, target)
            take -= take % PCM_BYTES_PER_SAMPLE
            if take <= 0:
                raise FFmpegRejected("invalid_pcm_alignment")
            segment = bytes(data[:take])
            del data[:take]
            yield offset, segment
            samples = take // PCM_BYTES_PER_SAMPLE
            offset += samples
            total += samples
            if progress is not None:
                progress(total)
        thread.join(timeout=30)
        if thread.is_alive():
            raise FFmpegRejected("ffmpeg_input_stalled")
        if process.wait(timeout=30) != 0 or writer_error:
            raise FFmpegRejected("ffmpeg_decode_failed")
    except BaseException:
        _terminate(process)
        thread.join(timeout=2)
        raise
    finally:
        if process.poll() is None:
            _terminate(process)


def _quiet_boundary(data: bytearray, target_bytes: int) -> int:
    """Choose the lowest-energy 200 ms boundary between 25 and 35 seconds."""
    try:
        import numpy as np
        samples = np.frombuffer(data[:target_bytes], dtype="<i2").astype(np.float32)
        frame = 320
        begin, end = 25 * PCM_RATE, min(35 * PCM_RATE, len(samples))
        usable = samples[begin:end]
        usable = usable[:len(usable) // frame * frame]
        if len(usable) < frame * 10:
            return target_bytes
        energy = (usable.reshape(-1, frame) ** 2).mean(axis=1)
        scores = np.convolve(energy, np.ones(10, dtype=np.float32), "valid")
        center = int(scores.argmin()) + 5
        return min(target_bytes, (begin + center * frame) * PCM_BYTES_PER_SAMPLE)
    except (ImportError, ValueError):
        return target_bytes


def _pipe_to_file(command: list[str], source: Path, destination: Path,
                  *, progress: Callable[[int], None] | None,
                  allow_early_input_close: bool = False) -> tuple[str, int]:
    process = _start(command)
    writer_error: list[BaseException] = []

    def pump() -> None:
        try:
            with source.open("rb") as reader:
                while chunk := reader.read(CHUNK_BYTES):
                    _write_all(process.stdin, chunk)
        except (BrokenPipeError, OSError) as error:
            writer_error.append(error)
        finally:
            try:
                process.stdin.close()
            except OSError:
                pass

    thread = threading.Thread(target=pump, name="wilted-ffmpeg-input", daemon=True)
    thread.start()
    import hashlib
    digest = hashlib.sha256()
    total = 0
    created = False
    try:
        with destination.open("xb") as output:
            created = True
            while chunk := process.stdout.read(CHUNK_BYTES):
                if total + len(chunk) > MAX_OUTPUT_BYTES:
                    raise FFmpegRejected("rendered_audio_too_large")
                output.write(chunk)
                digest.update(chunk)
                total += len(chunk)
                if progress is not None:
                    progress(total)
            output.flush()
            os.fsync(output.fileno())
        thread.join(timeout=30)
        return_code = process.wait(timeout=30)
        broken_pipe_only = bool(writer_error) and all(isinstance(error, BrokenPipeError) for error in writer_error)
        if (thread.is_alive() or return_code != 0
                or (writer_error and not (allow_early_input_close and broken_pipe_only)) or total <= 0):
            raise FFmpegRejected("ffmpeg_encode_failed")
    except BaseException:
        _terminate(process)
        thread.join(timeout=2)
        if created:
            destination.unlink(missing_ok=True)
        raise
    finally:
        if process.poll() is None:
            _terminate(process)
    return digest.hexdigest(), total


def _write_all(writer, payload: bytes) -> None:
    """Handle short writes from unbuffered subprocess pipes."""
    remaining = memoryview(payload)
    while remaining:
        written = writer.write(remaining)
        if written is None or written <= 0:
            raise OSError("short subprocess pipe write")
        remaining = remaining[written:]


def _start(command: list[str]) -> subprocess.Popen:
    try:
        return subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, shell=False, bufsize=0,
                                env={"PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"})
    except OSError as error:
        raise FFmpegRejected("pinned_ffmpeg_unavailable") from error


def _terminate(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=2)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=2)
