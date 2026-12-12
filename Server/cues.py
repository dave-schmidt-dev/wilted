"""Canonical timed cue projection shared with the Swift labeller contract."""

from __future__ import annotations

import hashlib
import json
import math
from dataclasses import asdict, dataclass
from typing import Iterable


MAX_CUES = 100_000


@dataclass(frozen=True, slots=True)
class TimedToken:
    """One recognizer token on the original audio clock."""

    text: str
    start: float
    end: float


@dataclass(frozen=True, slots=True)
class Cue:
    """One prompt line, with its canonical zero-based identity."""

    id: int
    start: float
    end: float
    text: str

    def as_dict(self) -> dict[str, object]:
        return asdict(self)


def build_cues(tokens: Iterable[TimedToken], duration: float) -> list[Cue]:
    """Group aligned words into sentence-like cues without changing timing."""
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError("invalid_audio_duration")
    rows = list(tokens)
    if not rows or len(rows) > MAX_CUES * 32:
        raise ValueError("invalid_aligned_transcript")
    cues: list[Cue] = []
    words: list[str] = []
    start = previous_end = 0.0
    final_endpoint_tolerance = 2 * math.ulp(duration)

    def flush(*, final_cue: bool = False) -> None:
        nonlocal words
        text = " ".join(words).strip()
        if text:
            cue_end = round(previous_end, 3)
            if final_cue:
                end_delta = previous_end - duration
                if abs(end_delta) <= final_endpoint_tolerance:
                    cue_end = duration
                elif end_delta > 0:
                    cue_end = previous_end
            cues.append(Cue(len(cues), round(start, 3), cue_end, text))
        words = []

    for index, token in enumerate(rows):
        text = token.text.strip()
        if (not text or not math.isfinite(token.start) or not math.isfinite(token.end)
                or token.start < previous_end - 0.25 or token.end <= token.start
                or token.start < 0 or token.end > duration + 0.2):
            raise ValueError("invalid_aligned_transcript")
        if words and (token.start - previous_end > 1.4 or previous_end - start >= 15):
            flush()
        if not words:
            start = token.start
        # SentencePiece word markers are removed by the speech adapter. Keep
        # punctuation attached so the exact spoken text survives in the cue.
        if text in {".", ",", "?", "!", ";", ":"} and words:
            words[-1] += text
        else:
            words.append(text)
        previous_end = token.end
        if text.endswith((".", "?", "!")):
            flush(final_cue=index == len(rows) - 1)
    flush(final_cue=True)
    if not cues or len(cues) > MAX_CUES:
        raise ValueError("invalid_aligned_transcript")
    return cues


def canonical_cue_bytes(cues: Iterable[Cue | dict[str, object]]) -> bytes:
    """Serialize the prompt cue list exactly as the existing worker does."""
    values = [cue.as_dict() if isinstance(cue, Cue) else dict(cue) for cue in cues]
    return json.dumps(values, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False, allow_nan=False).encode("utf-8")


def cue_digest(cues: Iterable[Cue | dict[str, object]]) -> str:
    """Return the SHA-256 of the canonical cue JSON bytes."""
    return hashlib.sha256(canonical_cue_bytes(cues)).hexdigest()
