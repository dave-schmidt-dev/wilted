"""Generate private Wilted article audio with the local speech daemon."""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable, Iterable


# Wilted voice ID -> (speech daemon voice, daemon lang_code). Keep in step with the Swift
# `ApprovedReadingVoiceID` and the iPhone bulletin allowlist (see ApprovedVoiceParityTests).
_APPROVED_VOICES: dict[str, tuple[str, str]] = {
    "kokoro-af-heart": ("af_heart", "a"),
    "kokoro-af-bella": ("af_bella", "a"),
    "kokoro-af-nicole": ("af_nicole", "a"),
    "kokoro-af-aoede": ("af_aoede", "a"),
    "kokoro-af-kore": ("af_kore", "a"),
    "kokoro-af-sarah": ("af_sarah", "a"),
    "kokoro-am-michael": ("am_michael", "a"),
    "kokoro-am-fenrir": ("am_fenrir", "a"),
    "kokoro-am-puck": ("am_puck", "a"),
    "kokoro-bf-emma": ("bf_emma", "b"),
    "kokoro-bf-isabella": ("bf_isabella", "b"),
    "kokoro-bm-george": ("bm_george", "b"),
    "kokoro-bm-fable": ("bm_fable", "b"),
}
_SAMPLE_RATE = 24_000
_MAX_TEXT_BYTES = 2 * 1024 * 1024
_MAX_OUTPUT_BYTES = 250 * 1024 * 1024
_active_encoder: subprocess.Popen[bytes] | None = None


class ArticleVoiceError(Exception):
    """A safe, user-facing narration failure code."""

    def __init__(self, code: str, detail: str | None = None):
        super().__init__(code)
        self.code = code
        self.detail = detail


_DETAIL_LIMIT = 64


def _safe_detail(value: str | None) -> str | None:
    """Reduce a cause to a short identifier: never message text, paths, or article words."""
    if not value:
        return None
    cleaned = "".join(ch for ch in value if ch.isascii() and (ch.isalnum() or ch in "_.-"))
    return cleaned[:_DETAIL_LIMIT] or None


def _failure_detail(error: ArticleVoiceError) -> str | None:
    """The safe cause of a failure: an explicit detail, else the chained exception's class name."""
    if error.detail:
        return _safe_detail(error.detail)
    cause = error.__cause__
    return _safe_detail(type(cause).__name__) if cause is not None else None


def voice_availability(voice_id: str) -> bool:
    """Return whether the requested local narration voice is supported and wired."""
    if voice_id not in _APPROVED_VOICES:
        raise ArticleVoiceError("unsupported_voice")
    try:
        from speech_stack import client  # noqa: F401
    except ImportError as error:
        raise ArticleVoiceError("missing_runtime") from error
    return True


def _spoken_text(text: str) -> str:
    """Give Kokoro speech-only cues for compact times and broadcast uses of 'live'."""

    def clock_time(match: re.Match[str]) -> str:
        hour, minutes, period, stop = match.groups()
        if minutes and minutes != "00":
            hour += " " + re.sub("^0", "oh ", minutes)
        # A bare AM can sound like "am". Keep the sentence pause outside the initials.
        return f"{hour} {period.upper()}.M" + (" ." if stop else "")

    times = re.sub(r"(?i)(?<![\w:])(0?[1-9]|1[0-2])(?::([0-5][0-9]))? ?([ap])m\b(\.?)", clock_time, text)
    times = re.sub(r"(?<=\d [AP]\.M) ?[-–—] ?(?=\d{1,2}(?: (?:oh )?\d{1,2})? [AP]\.M\b)", " to ", times)
    # Misaki's /lˈIv/ rhymes with "five". Leave verbs such as "we live here" alone.
    broadcast = re.compile(
        r"(\b(?:watch(?: it)?|stream|news|results|updates) )live\b"
        r"|\blive(?= (?:updates?|coverage|news|blog|stream|broadcast|video)\b)"
        r"|(?<=[:|–—-] )live(?=$|[.!?:)])"
        r"|(?:^|(?<=\()|(?<=[.!?,:] ))live(?=:| [|–—-]| (?:from|now|at (?:\d+|noon|midnight)|on (?:TV|air))\b)",
        re.IGNORECASE,
    )

    def protect_label(match: re.Match[str]) -> str:
        # Misaki would apply the hint to all of "[Watch live]", swallowing "Watch".
        label, end = match.groups()
        if not broadcast.search(label):
            return match[0]
        return "(" + label.replace("[", "(") + (")" if end else "")

    # Keep link destinations silent and protect even an unclosed headline bracket.
    labels = re.sub(r"\[([^]]*)(\](?:\([^()]*\))?|$)", protect_label, times)
    spoken = broadcast.sub(r"\1[live](/lˈIv/)", labels)
    return spoken if len(spoken.encode("utf-8")) <= _MAX_TEXT_BYTES else text


def _stream_pcm(text: str, voice: str, lang_code: str) -> Iterable[bytes]:
    """Stream raw 24 kHz little-endian float32 mono PCM blobs from the speech daemon."""
    try:
        from speech_stack import client
    except ImportError as error:
        raise ArticleVoiceError("missing_runtime") from error

    try:
        yield from client.tts_stream(text, voice=voice, lang_code=lang_code)
    except ArticleVoiceError:
        raise
    except client.DaemonUnavailable as error:
        raise ArticleVoiceError("missing_runtime") from error
    except Exception as error:
        raise ArticleVoiceError("synthesis_failed") from error


def _write_m4a_stream(
    output_path: Path,
    chunks: Iterable[bytes],
    progress: Callable[[str, float | None], None],
) -> tuple[int, int]:
    """Encode a stream of 24 kHz float32le mono PCM byte blobs into AAC/M4A."""
    global _active_encoder
    import numpy as np

    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise ArticleVoiceError("missing_encoder")
    iterator = iter(chunks)
    try:
        first_chunk = next(iterator)
    except StopIteration as error:
        raise ArticleVoiceError("invalid_audio") from error
    process = subprocess.Popen(
        [
            ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-f", "f32le", "-ar", str(_SAMPLE_RATE),
            "-ac", "1", "-i", "pipe:0", "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart",
            "-f", "ipod", str(output_path),
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    frames = 0
    _active_encoder = process
    try:
        if process.stdin is None:
            raise ArticleVoiceError("missing_encoder")
        frames += _write_chunk(first_chunk, process, output_path, np)
        progress("synthesizing", None)
        for chunk in iterator:
            frames += _write_chunk(chunk, process, output_path, np)
            progress("synthesizing", None)
        process.stdin.close()
        if process.wait() != 0:
            raise ArticleVoiceError("synthesis_failed")
        size = output_path.stat().st_size
        if frames == 0 or size <= 0:
            raise ArticleVoiceError("invalid_audio")
        if size > _MAX_OUTPUT_BYTES:
            raise ArticleVoiceError("audio_too_large")
        return _SAMPLE_RATE, round(frames / _SAMPLE_RATE * 1_000)
    except BaseException:
        if process.poll() is None:
            # A failed encode has no output to finalize. FFmpeg can keep reading
            # its open input after SIGTERM, leaving both processes waiting.
            process.kill()
        process.wait()
        raise
    finally:
        _active_encoder = None
        if process.stdin is not None and not process.stdin.closed:
            process.stdin.close()


def _write_chunk(chunk: bytes, process: subprocess.Popen[bytes], output_path: Path, np: Any) -> int:
    if process.stdin is None or process.poll() is not None:
        raise ArticleVoiceError("synthesis_failed")
    if not isinstance(chunk, (bytes, bytearray, memoryview)) or len(chunk) == 0 or len(chunk) % 4 != 0:
        raise ArticleVoiceError("invalid_audio")
    samples = np.frombuffer(chunk, dtype="<f4")
    if samples.size == 0 or not np.isfinite(samples).all():
        raise ArticleVoiceError("invalid_audio")
    block = np.clip(samples, -1.0, 1.0).astype("<f4", copy=False).tobytes()
    try:
        process.stdin.write(block)
        process.stdin.flush()
    except (BrokenPipeError, OSError) as error:
        raise ArticleVoiceError("synthesis_failed") from error
    frames = len(block) // 4
    del samples, block
    if output_path.exists() and output_path.stat().st_size > _MAX_OUTPUT_BYTES:
        raise ArticleVoiceError("audio_too_large")
    return frames


def synthesize(
    text: str,
    voice_id: str,
    output_path: Path,
    *,
    pcm_stream: Callable[[str, str, str], Iterable[bytes]] = _stream_pcm,
    audio_writer: Callable[
        [Path, Iterable[bytes], Callable[[str, float | None], None]], tuple[int, int]
    ] = _write_m4a_stream,
    normalize_loudness: bool = False,
    loudness_normalizer: Callable[[Path, Path], tuple[dict[str, float] | None, str | None]] | None = None,
    progress: Callable[[str, float | None], None] = lambda _stage, _fraction: None,
) -> tuple[int, int]:
    """Synthesize without printing article text and atomically publish AAC/M4A audio."""
    normalized = " ".join(text.split())
    if not normalized or len(normalized.encode("utf-8")) > _MAX_TEXT_BYTES:
        raise ArticleVoiceError("invalid_article_text")
    approved = _APPROVED_VOICES.get(voice_id)
    if approved is None:
        raise ArticleVoiceError("unsupported_voice")
    daemon_voice, lang_code = approved
    if output_path.is_symlink():
        raise ArticleVoiceError("invalid_output")
    # macOS hands callers its temporary directories through system-owned aliases.
    # Normalize just those prefixes so symlinks beneath them are still rejected.
    output_path = output_path.absolute()
    if sys.platform == "darwin" and output_path.parts[1:2] in (("var",), ("tmp",)):
        output_path = Path("/private").joinpath(*output_path.parts[1:])
    if output_path.parent.resolve() != output_path.parent:
        raise ArticleVoiceError("invalid_output")
    output_path.parent.mkdir(parents=True, exist_ok=True)

    temporary_path: Path | None = None
    try:
        progress("loading", 0.05)
        progress("synthesizing", 0.1)
        chunks = pcm_stream(_spoken_text(normalized), daemon_voice, lang_code)
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=f".{output_path.name}.", suffix=".m4a", dir=output_path.parent
        )
        os.fchmod(descriptor, 0o600)
        os.close(descriptor)
        temporary_path = Path(temporary_name)
        sample_rate, duration_ms = audio_writer(temporary_path, chunks, progress)
        if normalize_loudness:
            normalizer = loudness_normalizer or _normalize_loudness
            descriptor, normalized_name = tempfile.mkstemp(
                prefix=f".{output_path.name}.levelled.", suffix=".m4a", dir=output_path.parent
            )
            os.fchmod(descriptor, 0o600)
            os.close(descriptor)
            normalized_path = Path(normalized_name)
            normalized_path.unlink()
            try:
                metrics, reason = normalizer(temporary_path, normalized_path)
            except BaseException:
                normalized_path.unlink(missing_ok=True)
                raise
            if metrics is None or not normalized_path.is_file():
                normalized_path.unlink(missing_ok=True)
                raise ArticleVoiceError("loudness_normalization_failed", detail=reason)
            os.chmod(normalized_path, 0o600)
            temporary_path.unlink()
            temporary_path = normalized_path
        progress("saving", 0.95)
        size = temporary_path.stat().st_size
        if size <= 44 or size > _MAX_OUTPUT_BYTES:
            raise ArticleVoiceError("invalid_audio")
        os.replace(temporary_path, output_path)
        temporary_path = None
        progress("ready", 1.0)
        return sample_rate, duration_ms
    except ArticleVoiceError:
        raise
    except (OSError, ValueError, RuntimeError, ImportError) as error:
        raise ArticleVoiceError("synthesis_failed") from error
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


def _normalize_loudness(audio_path: Path, output_path: Path) -> tuple[dict[str, float] | None, str | None]:
    """Use the podcast worker's measured loudness target and peak protection."""
    from wilted_worker.loudness import normalize_short

    return normalize_short(audio_path, output_path)


def _read_text(path: Path) -> str:
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as source:
            status = os.fstat(source.fileno())
            if not stat.S_ISREG(status.st_mode) or status.st_size > _MAX_TEXT_BYTES:
                raise ArticleVoiceError("invalid_article_text")
            data = source.read(_MAX_TEXT_BYTES + 1)
            if len(data) > _MAX_TEXT_BYTES:
                raise ArticleVoiceError("invalid_article_text")
            return data.decode("utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise ArticleVoiceError("invalid_article_text") from error


def _emit(event: str, **values: object) -> None:
    print(json.dumps({"event": event, **values}, separators=(",", ":")), flush=True)


def _terminate(signum: int, _frame: Any) -> None:
    active = _active_encoder
    if active is not None and active.poll() is None:
        active.terminate()
        active.wait()
    raise SystemExit(128 + signum)


def main(argv: Iterable[str] | None = None) -> int:
    """CLI entrypoint for checking voice availability and synthesizing private M4A audio."""
    parser = argparse.ArgumentParser(prog="wilted-article-voice")
    subcommands = parser.add_subparsers(dest="command", required=True)
    availability = subcommands.add_parser("availability")
    availability.add_argument("--voice-id", required=True)
    command = subcommands.add_parser("synthesize")
    command.add_argument("--voice-id", required=True)
    command.add_argument("--text-file", type=Path, required=True)
    command.add_argument("--output", type=Path, required=True)
    command.add_argument("--normalize-loudness", action="store_true")
    args = parser.parse_args(argv)
    signal.signal(signal.SIGTERM, _terminate)
    try:
        if args.command == "availability":
            voice_availability(args.voice_id)
            _emit("availability", ready=True)
            return 0
        text = _read_text(args.text_file)
        sample_rate, duration_ms = synthesize(
            text,
            args.voice_id,
            args.output,
            progress=lambda stage, fraction: _emit("progress", stage=stage, fraction=fraction),
            normalize_loudness=args.normalize_loudness,
        )
        _emit("complete", sampleRate=sample_rate, durationMilliseconds=duration_ms)
        return 0
    except ArticleVoiceError as error:
        detail = _failure_detail(error)
        _emit("error", code=error.code, **({"detail": detail} if detail else {}))
        return 3
    except Exception as error:
        # An unplanned failure still reports a code and its class name instead of a bare traceback.
        _emit("error", code="unexpected", detail=_safe_detail(type(error).__name__))
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
