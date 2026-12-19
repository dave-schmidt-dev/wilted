"""CPU-only streaming Parakeet inference with aligned token timestamps."""

from __future__ import annotations

import math
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterable

from Server import ffmpeg
from Server.audio import MAX_AUDIO_SECONDS
from Server.cues import TimedToken, build_cues
from Server.runtime import RuntimeRejected, require_linux_amd64, verify_model


SAMPLE_RATE = 16_000
MAX_TRANSCRIPT_BYTES = 8 * 1024 * 1024


@dataclass(frozen=True, slots=True)
class SpeechTranscript:
    duration: float
    tokens: tuple[TimedToken, ...]
    cues: tuple
    text: str
    model_hashes: dict[str, str]


class OfflineSpeechEngine:
    """One long-lived CPU recognizer; each audio window is decoded once."""

    def __init__(self, model_dir: Path) -> None:
        require_linux_amd64()
        self._model_dir = model_dir
        self._model_hashes = verify_model(model_dir)
        try:
            import numpy as np
            import sherpa_onnx
        except ImportError as error:
            raise RuntimeRejected("pinned_speech_runtime_missing") from error
        if sherpa_onnx.__version__ != "2.0.4" or np.__version__ != "2.5.5":
            raise RuntimeRejected("pinned_speech_runtime_mismatch")
        self._numpy = np
        self._sherpa = sherpa_onnx
        self._recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=str(model_dir / "encoder.int8.onnx"),
            decoder=str(model_dir / "decoder.int8.onnx"),
            joiner=str(model_dir / "joiner.int8.onnx"),
            tokens=str(model_dir / "tokens.txt"),
            num_threads=2, provider="cpu", model_type="nemo_transducer")
        self._lock = threading.Lock()

    @property
    def model_hashes(self) -> dict[str, str]:
        """Return a defensive copy of the four verified model asset hashes."""
        return dict(self._model_hashes)

    def transcribe(self, source: Path, *, media_type: str,
                   progress: Callable[[int, int, str], None] | None = None) -> SpeechTranscript:
        """Decode bounded PCM windows and preserve real recognizer timestamps."""
        windows = ffmpeg.iter_pcm_windows(
            source, media_type=media_type,
            progress=lambda count: progress(count, 0, "decoding") if progress else None)
        return self.transcribe_windows(windows, progress=progress)

    def transcribe_windows(self, windows: Iterable[tuple[int, bytes]], *,
                           progress: Callable[[int, int, str], None] | None = None) -> SpeechTranscript:
        """Recognize ``(offset_samples, s16le 16 kHz mono PCM)`` windows in order.

        Each window is decoded once and never retained, so a caller can stream
        an input of any length without a full local copy.
        """
        tokens: list[TimedToken] = []
        elapsed_samples = 0
        with self._lock:
            for offset_samples, pcm in windows:
                if len(pcm) % 2:
                    raise RuntimeRejected("invalid_pcm_alignment")
                samples = self._numpy.frombuffer(pcm, dtype="<i2").astype(self._numpy.float32) / 32768
                stream = self._recognizer.create_stream()
                stream.accept_waveform(SAMPLE_RATE, samples)
                self._recognizer.decode_stream(stream)
                result = stream.result
                local_duration = len(samples) / SAMPLE_RATE
                chunk_tokens = _aligned_words(result.tokens, result.timestamps, local_duration)
                base = offset_samples / SAMPLE_RATE
                tokens.extend(TimedToken(token.text, token.start + base, token.end + base)
                              for token in chunk_tokens)
                elapsed_samples = max(elapsed_samples, offset_samples + len(samples))
                if progress is not None:
                    progress(elapsed_samples, 0, "recognizing")
        duration = elapsed_samples / SAMPLE_RATE
        if not tokens or not math.isfinite(duration) or duration <= 0 or duration >= MAX_AUDIO_SECONDS:
            raise RuntimeRejected("speech_alignment_unavailable")
        cues = build_cues(tokens, duration)
        text = " ".join(cue.text for cue in cues)
        if len(text.encode("utf-8")) > MAX_TRANSCRIPT_BYTES:
            raise RuntimeRejected("transcript_size_limit")
        return SpeechTranscript(duration, tuple(tokens), tuple(cues), text, dict(self._model_hashes))


def _aligned_words(pieces: list[str], timestamps: list[float], duration: float) -> list[TimedToken]:
    """Join SentencePiece tokens while deriving bounded word-end times."""
    if (len(pieces) != len(timestamps)
            or any(not isinstance(piece, str) for piece in pieces)):
        raise RuntimeRejected("speech_alignment_unavailable")
    if not pieces:
        return []
    starts: list[tuple[str, float]] = []
    for piece, raw_time in zip(pieces, timestamps):
        try:
            when = float(raw_time)
        except (TypeError, ValueError) as error:
            raise RuntimeRejected("speech_alignment_invalid") from error
        if not math.isfinite(when) or when < 0 or when > duration or (starts and when < starts[-1][1]):
            raise RuntimeRejected("speech_alignment_invalid")
        starts.append((piece, when))
    words: list[tuple[str, float, float]] = []
    text = ""
    start = 0.0

    def flush(end: float) -> None:
        nonlocal text
        value = text.strip()
        if value:
            words.append((value, start, max(start + 0.01, end)))
        text = ""

    for index, (piece, when) in enumerate(starts):
        boundary = piece.startswith("▁") or piece.startswith(" ")
        value = piece.lstrip("▁ ")
        if not value:
            continue
        # A number spoken after a word can arrive without a space marker
        # ("the" + "2028", "a" + "50"). Digits continue a number, but a digit
        # after a purely alphabetic word always starts a new word.
        if not boundary and value[0].isdigit() and text.isalpha():
            boundary = True
        next_time = starts[index + 1][1] if index + 1 < len(starts) else duration
        if boundary and text:
            flush(when)
        if not text:
            start = when
        if value in {".", ",", "?", "!", ";", ":"} and text:
            text += value
        else:
            text += value
        if value.endswith((".", "?", "!")):
            flush(min(duration, max(when + 0.01, next_time)))
    flush(duration)
    result = [TimedToken(word, start, min(duration, end)) for word, start, end in words]
    if (not result or any(item.end <= item.start or item.start < 0 or item.end > duration
                          for item in result)):
        raise RuntimeRejected("speech_alignment_invalid")
    return result
