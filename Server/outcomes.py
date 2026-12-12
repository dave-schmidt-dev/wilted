"""Closed result vocabulary for skipped, uncertain, and completed label work."""

from __future__ import annotations

from dataclasses import asdict, dataclass


@dataclass(frozen=True, slots=True)
class PreparationOutcome:
    """Sanitized outcome with a fixed reason code and no source text."""

    status: str
    reason: str | None
    breaks_proposed: int
    breaks_accepted: int
    breaks_rejected: tuple[dict[str, object], ...]
    labels: tuple[dict[str, object], ...]
    breaks_cut: int
    original_kept: bool
    warnings: tuple[str, ...] = ()

    def as_dict(self) -> dict[str, object]:
        return asdict(self)


_REASONS = frozenset({
    "ad-removal-off", "ad-free", "switch-off", "no-key", "not-confirmed", "feed-not-approved",
    "ad-removal-off", "ad-free", "feed-not-approved", "daily-cap", "provider-disabled",
    "provider-key-rejected", "provider-unavailable", "provider-rate-limited",
    "provider-usage-limit", "unusable-answer", "prompt-version-mismatch", "cue-digest-mismatch",
    "key-rejected", "model-unavailable", "command-line-tool-unavailable", "provider-paused",
    "daily-request-cap", "wait-limit", "ad-share-ceiling", "too-many-breaks", "no-programme-audio",
    "unrepresentable-keep-span", "ambiguous-label-delivery", "unsupported-audio-type",
})


def validate_outcome(value: object) -> dict[str, object]:
    """Enforce a small, stable, source-free outcome before publication."""
    if not isinstance(value, PreparationOutcome):
        raise ValueError("invalid_preparation_outcome")
    if (type(value.status) is not str
            or value.status not in {"complete", "disabled", "not_sent", "indeterminate", "retrying", "failed"}
            or value.reason is not None and (type(value.reason) is not str or value.reason not in _REASONS)
            or any(type(count) is not int or count < 0 for count in (
                value.breaks_proposed, value.breaks_accepted, value.breaks_cut))
            or value.breaks_accepted + len(value.breaks_rejected) != value.breaks_proposed
            or value.breaks_accepted != len(value.labels)
            or value.breaks_cut > value.breaks_accepted
            or type(value.original_kept) is not bool
            or any(not isinstance(item, dict) for item in value.breaks_rejected)
            or any(type(item) is not str or item not in _REASONS for item in value.warnings)):
        raise ValueError("invalid_preparation_outcome")
    return value.as_dict()
