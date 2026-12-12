"""Per-episode duplicate holds that never merge podcast identity or history."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Iterable
from hashlib import sha256

from Server.identity import normalize_episode_title


@dataclass(frozen=True, slots=True)
class EpisodeEvidence:
    """Minimal consented evidence used only for same-feed lookalike checks."""

    feed_id: str
    episode_id: str
    title: str
    published_at_ms: int | None
    duration_ms: int | None
    byte_count: int | None


def is_lookalike(left: EpisodeEvidence, right: EpisodeEvidence) -> bool:
    """Apply Wilted's same-feed title/time/duration duplicate boundary."""
    if left.feed_id != right.feed_id or left.episode_id == right.episode_id:
        return False
    left_title = normalize_episode_title(left.title)
    right_title = normalize_episode_title(right.title)
    if not left_title or left_title != right_title:
        return False
    if left.published_at_ms is None or right.published_at_ms is None:
        return False
    if abs(left.published_at_ms - right.published_at_ms) > 60_000:
        return False
    if left.duration_ms is not None and right.duration_ms is not None:
        return abs(left.duration_ms - right.duration_ms) <= 5_000
    if left.duration_ms is None and right.duration_ms is None:
        return left.byte_count is not None and left.byte_count == right.byte_count
    return False


def matches_fingerprint(candidate: EpisodeEvidence, *, feed_id: str, fingerprint: str,
                        published_at_ms: int | None, duration_ms: int | None,
                        byte_count: int | None) -> bool:
    """Compare a newcomer with a handover row that carries no title text."""
    if candidate.feed_id != feed_id or not candidate.title:
        return False
    normalized = normalize_episode_title(candidate.title)
    candidate_fingerprint = "sha256:" + sha256(normalized.encode("utf-8")).hexdigest()
    if candidate_fingerprint != fingerprint or candidate.published_at_ms is None or published_at_ms is None:
        return False
    if abs(candidate.published_at_ms - published_at_ms) > 60_000:
        return False
    if candidate.duration_ms is not None and duration_ms is not None:
        return abs(candidate.duration_ms - duration_ms) <= 5_000
    if candidate.duration_ms is None and duration_ms is None:
        return candidate.byte_count is not None and candidate.byte_count == byte_count
    return False


def matches_fingerprint_evidence(candidate: EpisodeEvidence, candidate_fingerprint: str,
                                 earlier: EpisodeEvidence, earlier_fingerprint: str) -> bool:
    """Apply duplicate timing rules after a trusted identity fingerprint match."""
    if (not candidate.title or candidate.feed_id != earlier.feed_id or candidate.episode_id == earlier.episode_id
            or candidate_fingerprint != earlier_fingerprint
            or candidate.published_at_ms is None or earlier.published_at_ms is None
            or abs(candidate.published_at_ms - earlier.published_at_ms) > 60_000):
        return False
    if candidate.duration_ms is not None and earlier.duration_ms is not None:
        return abs(candidate.duration_ms - earlier.duration_ms) <= 5_000
    if candidate.duration_ms is None and earlier.duration_ms is None:
        return candidate.byte_count is not None and candidate.byte_count == earlier.byte_count
    return False


def matching_ids(candidate: EpisodeEvidence, earlier: Iterable[EpisodeEvidence]) -> tuple[str, ...]:
    """Return all matching earlier IDs in stable order, preserving chains."""
    matches = {item.episode_id for item in earlier if is_lookalike(candidate, item)}
    return tuple(sorted(matches))


def automatic_allowed(duplicate_state: str, duplicate_members: list[str] | tuple[str, ...]) -> bool:
    """Only a resolved Different choice releases this row for automation."""
    return duplicate_state in {"none", "different"} and not (
        duplicate_state == "held" or (duplicate_state == "same" and bool(duplicate_members))
    )
