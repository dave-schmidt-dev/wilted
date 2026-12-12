"""Strict single-range request and response metadata helpers."""

from __future__ import annotations

from dataclasses import dataclass

from Server.proof import MAX_RANGE_BYTES, ProofRejected, canonical_range


@dataclass(frozen=True, slots=True)
class ByteRange:
    start: int
    end: int

    @property
    def length(self) -> int:
        return self.end - self.start + 1


def parse_range(value: str | None, *, total_bytes: int | None = None) -> ByteRange:
    """Parse one bounded inclusive byte range and optionally check its object size."""
    normalized = canonical_range(value)
    if normalized == "-":
        raise ProofRejected("range_required")
    start_text, end_text = normalized[6:].split("-", 1)
    start, end = int(start_text), int(end_text)
    if total_bytes is not None and (total_bytes <= 0 or start >= total_bytes or end >= total_bytes):
        raise ProofRejected("range_unsatisfiable")
    if end - start + 1 > MAX_RANGE_BYTES:
        raise ProofRejected("invalid_range")
    return ByteRange(start, end)
