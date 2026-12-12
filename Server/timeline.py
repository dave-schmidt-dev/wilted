"""Validated original-to-output time maps for the labelled audio path."""

from __future__ import annotations

import math
from dataclasses import dataclass

from Server.labels import AcceptedBreak


MINIMUM_KEEP_SECONDS = 0.01
MAX_AD_SHARE = 0.60
MAX_CUTS = 128
MAX_KEEP_INTERVALS = MAX_CUTS + 1


@dataclass(frozen=True, slots=True)
class KeepInterval:
    start: float
    end: float
    output_start: float


@dataclass(frozen=True, slots=True)
class Timeline:
    duration: float
    cuts: tuple[tuple[float, float], ...]
    keeps: tuple[KeepInterval, ...]
    outcome: str
    reason: str | None

    @property
    def rendered_duration(self) -> float:
        return sum(interval.end - interval.start for interval in self.keeps)


def build_timeline(breaks: tuple[AcceptedBreak, ...], duration: float, *,
                   remove_ads: bool, remove_self_promotion: bool,
                   uncertainty: str | None = None) -> Timeline:
    """Cut only proven sponsor/network reads; acceptable cuts stay audible."""
    _require_duration(duration)
    if not remove_ads:
        return _whole(duration, "disabled", "ad-removal-off")
    if uncertainty:
        return _whole(duration, "indeterminate", uncertainty)
    nominations: list[tuple[float, float]] = []
    for item in breaks:
        if item.label != "must-cut":
            continue
        if item.kind == "house-promo" and not remove_self_promotion:
            continue
        if item.kind not in {"sponsor", "network-promo", "house-promo"}:
            continue
        nominations.append((item.start, item.end))
    if not nominations:
        return _whole(duration, "complete", None)
    if len(nominations) > MAX_CUTS:
        return _whole(duration, "indeterminate", "too-many-breaks")
    cuts = _normalize_cuts(nominations, duration)
    removed = sum(end - start for start, end in cuts)
    if removed / duration > MAX_AD_SHARE:
        return _whole(duration, "indeterminate", "ad-share-ceiling")
    keeps = _complement(cuts, duration)
    if not keeps or any(end - start < MINIMUM_KEEP_SECONDS for start, end in keeps):
        return _whole(duration, "indeterminate", "unrepresentable-keep-span")
    return _make_timeline(duration, cuts, keeps, "complete", None)


def build_timeline_from_cuts(cuts: list[tuple[float, float]], duration: float) -> Timeline:
    """Build a canonical map from explicit intervals for rendering tests."""
    _require_duration(duration)
    if len(cuts) > MAX_CUTS:
        return _whole(duration, "indeterminate", "too-many-breaks")
    normalized = _normalize_cuts(cuts, duration)
    keeps = _complement(normalized, duration)
    if not keeps or any(end - start < MINIMUM_KEEP_SECONDS for start, end in keeps):
        return _whole(duration, "indeterminate", "unrepresentable-keep-span")
    return _make_timeline(duration, normalized, keeps, "complete", None)


def remap_timed_rows(rows: list[dict], keeps: tuple[KeepInterval, ...]) -> list[dict]:
    """Map transcript cues and chapter marks onto rendered audio time."""
    mapped: list[dict] = []
    for row in rows:
        start, end = row.get("startSeconds"), row.get("endSeconds")
        if (type(start) not in (int, float) or type(end) not in (int, float)
                or not math.isfinite(start) or not math.isfinite(end) or start >= end):
            raise ValueError("invalid_timed_row")
        covered = [keep for keep in keeps if keep.end > start and keep.start < end]
        if not covered:
            continue
        first, last = covered[0], covered[-1]
        mapped_start = first.output_start + max(0.0, start - first.start)
        mapped_end = last.output_start + min(last.end - last.start, max(0.0, end - last.start))
        item = {"startSeconds": round(mapped_start, 3), "endSeconds": round(max(mapped_start, mapped_end), 3)}
        for key in ("text", "speaker", "chapterID", "title"):
            if key in row:
                item[key] = row[key]
        mapped.append(item)
    mapped.sort(key=lambda row: row["startSeconds"])
    return mapped


def serialize_keep_map(keeps: tuple[KeepInterval, ...]) -> list[dict[str, float]]:
    """Mirror Mac rounding while preserving the source's final sample."""
    serialized: list[dict[str, float]] = []
    output = 0.0
    for index, keep in enumerate(keeps):
        start = round(keep.start, 3)
        end = keep.end if index == len(keeps) - 1 else round(keep.end, 3)
        serialized.append({"startSeconds": start, "endSeconds": end,
                           "outputStartSeconds": round(output, 3)})
        output += end - start
    return serialized


def _normalize_cuts(values: list[tuple[float, float]], duration: float) -> list[tuple[float, float]]:
    ordered = sorted(values)
    merged: list[tuple[float, float]] = []
    for start, end in ordered:
        if (not math.isfinite(start) or not math.isfinite(end) or start < 0
                or start >= end or end > duration):
            raise ValueError("invalid_cut_proof")
        if merged and start - merged[-1][1] < MINIMUM_KEEP_SECONDS:
            merged[-1] = merged[-1][0], max(merged[-1][1], end)
        else:
            merged.append((start, end))
    if merged and 0 < merged[0][0] < MINIMUM_KEEP_SECONDS:
        merged[0] = 0.0, merged[0][1]
    if merged and 0 < duration - merged[-1][1] < MINIMUM_KEEP_SECONDS:
        merged[-1] = merged[-1][0], duration
    return merged


def _complement(cuts: list[tuple[float, float]], duration: float) -> list[tuple[float, float]]:
    keeps: list[tuple[float, float]] = []
    cursor = 0.0
    for start, end in cuts:
        if start > cursor:
            keeps.append((cursor, start))
        cursor = end
    if cursor < duration:
        keeps.append((cursor, duration))
    return keeps


def _make_timeline(duration: float, cuts: list[tuple[float, float]],
                   keeps: list[tuple[float, float]], outcome: str,
                   reason: str | None) -> Timeline:
    intervals: list[KeepInterval] = []
    output = 0.0
    for start, end in keeps:
        intervals.append(KeepInterval(start, end, output))
        output += end - start
    return Timeline(duration, tuple(cuts), tuple(intervals), outcome, reason)


def _whole(duration: float, outcome: str, reason: str | None) -> Timeline:
    return _make_timeline(duration, [], [(0.0, duration)], outcome, reason)


def _require_duration(duration: float) -> None:
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError("invalid_audio_duration")
