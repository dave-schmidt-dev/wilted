"""The Cohere main-pass timing rule, as one pure function.

Cohere 2B Q4 timestamps whole sentences reliably but its per-word timestamps are not
trustworthy, so a Cohere job never uses them: no gap refill splices crops by token time
and no later stage reads a token. Everything downstream (cue building, the aligned cache,
ad detection and the cut) needs only each segment's ``text``, ``start_s`` and ``end_s``.
This module turns the adapter's segment list into exactly that, or fails.
"""
from __future__ import annotations

import math
from dataclasses import dataclass

from .constants import (
    ALIGNED_TIMING_TAIL_ALLOWANCE_S,
    SWIFT_CUE_TEXT_MAX_UTF8_BYTES,
    SWIFT_TRANSCRIPT_CUES_MAX_ENCODED_BYTES,
    SWIFT_TRANSCRIPT_MAX_CUE_COUNT,
    SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES,
)
from .reporting import WorkerError

#: A zero-duration segment is folded into a neighbouring cue only when the instant it
#: names lies this close to that cue (the model clamps a closing one-word sentence to the
#: end of the audio). Farther than this the text has no timed home and the job fails.
FOLD_TOLERANCE_S = 2.0


@dataclass(frozen=True)
class CohereCue:
    """A timed cue: the same attributes the detector, cache and cue builder already read."""

    start_s: float
    end_s: float
    text: str


def untimed_error() -> WorkerError:
    """The failure for text that cannot be placed in a timed cue."""
    return WorkerError(
        "cohere-untimed-transcript",
        "Cohere 2B Q4 returned speech with no usable timing, so the transcript would lose words. "
        "Retry the episode, or switch Transcription model to Parakeet 0.6B in Settings → Library & Sync → Tools & Models.",
    )


def cohere_timed_cues(segments) -> list[CohereCue]:
    """Return the adapter's Cohere segments as timed cues, or raise.

    Contract:
    * Input: the adapter's segments, in order; only ``text``, ``start_s`` and ``end_s``
      are read. Tokens are never read and never returned.
    * Segments are folded in the daemon's reply order; nothing is sorted first. Timed segments must
      start at or after the previous cue's start; if reply order and time order disagree so that the
      order cannot be preserved, the call raises.
    * Every segment with text ends up in a cue with finite ``start_s < end_s``. A cue's
      text is the segment text, whitespace-trimmed.
    * A zero-duration (or reversed) segment is folded, text kept and order kept, into the
      previous timed cue (text appended), or when none precedes it the next timed cue (text
      prepended). The cue grows only to include the folded instant. Each segment is folded
      once and appears once.
    * Blank segments are ignored. Nothing is invented: a non-finite time, or a
      zero-duration segment farther than ``FOLD_TOLERANCE_S`` from any timed cue, raises
      ``WorkerError("cohere-untimed-transcript")``, as does a reply with no text at all.
    """
    cues: list[CohereCue] = []
    carried: list[tuple[float, str]] = []  # zero-duration text before the first timed cue

    for segment in segments:
        text = str(getattr(segment, "text", "") or "").strip()
        if not text:
            continue
        try:
            start, end = float(segment.start_s), float(segment.end_s)
        except (AttributeError, TypeError, ValueError, OverflowError):
            raise untimed_error() from None
        if not (math.isfinite(start) and math.isfinite(end)):
            raise untimed_error()
        start = max(0.0, start)
        end = max(0.0, end)
        if start < end:
            if carried:
                text = " ".join([*(item for _, item in carried), text])
                if any(abs(at - start) > FOLD_TOLERANCE_S for at, _ in carried):
                    raise untimed_error()
                start = min(start, *(at for at, _ in carried))
                carried = []
            if cues and start < cues[-1].start_s:
                raise untimed_error()  # reply order and time order disagree: order cannot be kept
            cues.append(CohereCue(start, end, text))
            continue
        # Zero duration: beside the previous timed cue when close enough, else it waits for the
        # next one. Once something waits, later text waits too, so order is kept.
        previous = cues[-1] if cues else None
        if not carried and previous is not None and previous.start_s <= start <= previous.end_s + FOLD_TOLERANCE_S:
            cues[-1] = CohereCue(previous.start_s, max(previous.end_s, start), f"{previous.text} {text}")
        else:
            carried.append((start, text))

    if carried or not cues:
        raise untimed_error()
    return cues


def require_cohere_segments_storable(segments, audio_duration) -> None:
    """Fail with ``cohere-untimed-transcript`` unless Swift can store every cue and the timing fits.

    Run on the adapter's segments, on both routes (labelled and transcript-only) and before the
    result is cached or published. Swift drops a cue it cannot store (text over its byte limit)
    yet keeps that text in the plain transcript, so such a job would publish a transcript with a
    hole; and a cue that starts after the audio ends, or ends more than the tail allowance past
    it, describes another file. Each is a failure, never a repair.
    """
    cues = cohere_timed_cues(segments)
    if len(cues) > SWIFT_TRANSCRIPT_MAX_CUE_COUNT:
        raise untimed_error()
    encoded = 2  # the enclosing brackets
    text_bytes = 0
    for cue in cues:
        size = len(cue.text.encode("utf-8"))
        if size > SWIFT_CUE_TEXT_MAX_UTF8_BYTES:
            raise untimed_error()
        text_bytes += size + 1
        # An upper estimate of Swift's JSON for one cue: escaped slashes and quotes, fixed keys, numbers.
        encoded += size + cue.text.count("/") + cue.text.count('"') + 70
    if text_bytes > SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES or encoded > SWIFT_TRANSCRIPT_CUES_MAX_ENCODED_BYTES:
        raise untimed_error()
    try:
        total = float(audio_duration)
    except (TypeError, ValueError):
        raise untimed_error() from None
    if not (math.isfinite(total) and total > 0):
        raise untimed_error()
    for cue in cues:
        if cue.start_s >= total or cue.end_s > total + ALIGNED_TIMING_TAIL_ALLOWANCE_S:
            raise untimed_error()
