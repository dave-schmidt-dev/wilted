"""Match one ad-feedback report to the exact original it was pressed against.

Read-only and offline: it reads the preparation journal, optionally hashes a local original
and reads aligned-STT segments. It never writes feedback or markers and never calls a network.
The result is derived evidence only; ``originalSeconds`` (an identity field) is never replaced.
"""

from __future__ import annotations

import hashlib
import math
import sqlite3
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from ad_corpus_recorded import record_source_hash, successful_record

TIMING_TOLERANCE_SECONDS = 0.05
SPEECH_GAP_TOLERANCE_SECONDS = 1.0
MAX_SEGMENT_TEXT = 400
MATCH_FIELDS = ("matchStatus", "matchEvidence", "originalSecondsRecomputed")


@dataclass(frozen=True)
class MatchSources:
    """Read-only inputs for matching; any of them may be absent."""

    library: Path | None = None
    cache: Path | None = None
    store: Path | None = None
    originals: Path | None = None  # directory holding ``<itemID>.<ext>`` original audio


def default_sources() -> MatchSources:
    """The app's real library and aligned-STT locations; no local originals directory."""
    import ad_corpus
    return MatchSources(
        library=ad_corpus.DEFAULT_LIBRARY, cache=ad_corpus.DEFAULT_ALIGNED_CACHE,
        store=ad_corpus.DEFAULT_AD_CORPUS_INPUTS,
    )


def _number(value: object) -> bool:
    return type(value) in (int, float) and math.isfinite(value)


def original_position(timeline: object, prepared: object) -> tuple[float, bool] | None:
    """Invert ``kept`` like ``PreparationTimeline.originalPosition(forPrepared:)``.

    Intervals are half-open, so a playhead on a seam lands at the start of the audio after the
    cut. Past the last kept audio the end is returned with ``clamped=True``. ``None`` when the
    timeline or position is unusable.
    """
    kept = timeline.get("kept") if isinstance(timeline, dict) else None
    if not _number(prepared) or not isinstance(kept, list) or not kept:
        return None
    intervals = []
    for item in kept:
        keys = ("originalStartSeconds", "originalEndSeconds", "outputStartSeconds")
        if not isinstance(item, dict) or not all(_number(item.get(key)) for key in keys):
            return None
        intervals.append(tuple(float(item[key]) for key in keys))
    position = max(0.0, float(prepared))
    for start, end, output in intervals:
        if output <= position < output + (end - start):
            return start + (position - output), False
    if position < intervals[0][2]:
        return intervals[0][0], True
    return intervals[-1][1], True


def _digest(value: str) -> str:
    return value.removeprefix("sha256:").lower()


def _hash_file(path: Path) -> str | None:
    hasher = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            while chunk := stream.read(1 << 20):
                hasher.update(chunk)
    except OSError:
        return None
    return hasher.hexdigest()


def _local_originals(item_id: str, directory: Path | None) -> list[Path]:
    if directory is None or not directory.is_dir():
        return []
    return sorted(path for path in directory.iterdir() if path.is_file() and path.stem == item_id)


def _speech(source_hash: str, seconds: float, sources: MatchSources) -> dict[str, Any]:
    """Find the aligned speech segment at ``seconds``; informational, never decides the match."""
    import ad_corpus
    case = {"sourceHash": source_hash}
    segments = None
    if sources.store is not None:
        segments = ad_corpus.pinned_segments(case, store=sources.store)
    if segments is None and sources.cache is not None:
        segments = ad_corpus.cached_segments(case, cache=sources.cache)
    if not isinstance(segments, list) or not segments:
        return {"status": "absent"}
    last_end = 0.0
    for segment in segments:
        if not isinstance(segment, dict) or not _number(segment.get("start_s")) or not _number(segment.get("end_s")):
            continue
        last_end = max(last_end, float(segment["end_s"]))
        if segment["start_s"] <= seconds < segment["end_s"]:
            text = segment.get("text")
            return {"status": "aligned", "startSeconds": float(segment["start_s"]),
                    "endSeconds": float(segment["end_s"]),
                    "text": text[:MAX_SEGMENT_TEXT] if isinstance(text, str) else None}
    if seconds >= last_end + SPEECH_GAP_TOLERANCE_SECONDS:
        return {"status": "disagrees", "transcriptEndSeconds": last_end}
    return {"status": "gap"}


def _result(status: str, evidence: dict[str, Any], recomputed: float | None) -> dict[str, Any]:
    return {"matchStatus": status, "matchEvidence": evidence, "originalSecondsRecomputed": recomputed}


def match_entry(entry: dict[str, Any], sources: MatchSources) -> dict[str, Any]:
    """Classify one feedback row as ``matched``, ``resolved`` or ``unresolved`` with evidence."""
    item_id, revision_id = entry.get("itemID"), entry.get("revisionID")
    evidence: dict[str, Any] = {}
    if not (isinstance(item_id, str) and item_id and isinstance(revision_id, str) and revision_id):
        return _result("unresolved", {"reason": "feedback lacks itemID or revisionID"}, None)
    if sources.library is None or not sources.library.is_file():
        return _result("unresolved", {"reason": "library-missing"}, None)
    try:
        status = successful_record(item_id, revision_id, library=sources.library)
    except sqlite3.Error:
        status = None
    if status is None:
        return _result("unresolved", {"reason": "no-successful-record-for-revision"}, None)
    source_hash = record_source_hash(status)
    if source_hash is None:
        return _result("unresolved", {"reason": "journal-lacks-sourceHash"}, None)
    evidence["sourceHash"] = source_hash

    position = original_position(status.get("timeline"), entry.get("playedSeconds"))
    if position is None:
        evidence["reason"] = "timeline-missing-or-unusable"
        return _result("unresolved", evidence, None)
    seconds, clamped = position
    evidence["timing"] = "clamped" if clamped else "recomputed"
    recomputed = round(seconds, 6)
    if clamped:
        evidence["reason"] = "playhead-past-kept-audio"
        return _result("unresolved", evidence, recomputed)
    recorded = entry.get("originalSeconds")
    if _number(recorded) and abs(float(recorded) - seconds) > TIMING_TOLERANCE_SECONDS:
        evidence.update(reason="recorded-original-disagrees", recordedOriginalSeconds=float(recorded))
        return _result("unresolved", evidence, recomputed)
    evidence["speech"] = _speech(source_hash, seconds, sources)

    candidates = _local_originals(item_id, sources.originals)
    if not candidates:
        evidence["localOriginal"] = "absent"
        return _result("resolved", evidence, recomputed)
    digests = {path.name: _hash_file(path) for path in candidates}
    if any(value is not None and value == _digest(source_hash) for value in digests.values()):
        evidence["localOriginal"] = "hash-matches"
        return _result("matched", evidence, recomputed)
    evidence.update(localOriginal="hash-differs", reason="local-original-bytes-changed")
    return _result("unresolved", evidence, recomputed)


def match_entries(entries: list[dict[str, Any]], sources: MatchSources | None) -> dict[str, dict[str, Any]]:
    """Match every row by feedback ID; ``None`` sources means nothing can be verified."""
    resolved = sources or MatchSources()
    return {entry["id"]: match_entry(entry, resolved) for entry in entries}
