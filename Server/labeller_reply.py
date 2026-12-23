"""Python port of the Swift labeller reply parser in ``EpisodeLabeller``.

The model's reply is untrusted text. One malformed entry rejects the whole
reply because Swift decodes the envelope array as a unit; individual valid
entries with bad references or ranges are rejected and the rest kept.
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass
from typing import Mapping, Sequence

from Server.cues import Cue


MAX_BREAK_SECONDS = 600.0
KINDS = frozenset({"sponsor", "network-promo", "house-promo"})
LABELS = frozenset({"must-cut", "acceptable-cut"})
REASONS = (
    "unknown cue ID",
    "inverted range",
    "longer than 600 s",
    "outside the episode",
    "unknown kind or label",
)


class LabellerReplyRejected(ValueError):
    """The whole reply cannot be decoded as a breaks envelope."""

    def __init__(self, code: str = "unusable-answer") -> None:
        super().__init__(code)
        self.code = code


@dataclass(frozen=True, slots=True)
class LabelledBreak:
    kind: str
    label: str
    advertisers: tuple[str, ...]
    start_cue: int
    end_cue: int
    start_seconds: float
    end_seconds: float

    def as_dict(self) -> dict[str, object]:
        return {
            "kind": self.kind,
            "label": self.label,
            "advertisers": list(self.advertisers),
            "startCue": self.start_cue,
            "endCue": self.end_cue,
            "startSeconds": self.start_seconds,
            "endSeconds": self.end_seconds,
        }


@dataclass(frozen=True, slots=True)
class RejectedBreak:
    start_segment: int
    end_segment: int
    kind: str
    label: str
    advertisers: tuple[str, ...]
    reason: str

    def as_dict(self) -> dict[str, object]:
        return {
            "startSegment": self.start_segment,
            "endSegment": self.end_segment,
            "kind": self.kind,
            "label": self.label,
            "advertisers": list(self.advertisers),
            "reason": self.reason,
        }


@dataclass(frozen=True, slots=True)
class LabellerReply:
    breaks: tuple[LabelledBreak, ...]
    rejected: tuple[RejectedBreak, ...]


@dataclass(frozen=True, slots=True)
class _RawBreak:
    start_segment: int
    end_segment: int
    kind: str
    label: str
    advertisers: tuple[str, ...]


def _reject_constant(_value: str) -> object:
    raise ValueError("invalid constant")


def _unfenced(reply: str) -> str:
    """Trim whitespace and remove one outer Markdown fence, as Swift does."""
    trimmed = reply.strip()
    if not (trimmed.startswith("```") and trimmed.endswith("```") and len(trimmed) >= 6):
        return trimmed
    body = trimmed[3:-3]
    if body[:4].lower() == "json":
        body = body[4:]
    return body.strip()


def _integer(value: object) -> int | None:
    """Match Swift JSONDecoder's Int: booleans fail, integral numbers pass."""
    if type(value) is bool:
        return None
    if type(value) is int:
        result = value
    elif type(value) is float and math.isfinite(value) and value.is_integer():
        result = int(value)
    else:
        return None
    if not -(2**63) <= result < 2**63:
        return None
    return result


def _raw_break(entry: object) -> _RawBreak:
    if not isinstance(entry, dict):
        raise LabellerReplyRejected()
    if not all(key in entry for key in ("startSegment", "endSegment", "kind", "label")):
        raise LabellerReplyRejected()
    start = _integer(entry["startSegment"])
    end = _integer(entry["endSegment"])
    kind = entry["kind"]
    label = entry["label"]
    if start is None or end is None or not isinstance(kind, str) or not isinstance(label, str):
        raise LabellerReplyRejected()
    advertisers_value = entry.get("advertisers")
    if advertisers_value is None:
        advertisers: tuple[str, ...] = ()
    elif (isinstance(advertisers_value, list)
          and all(isinstance(item, str) for item in advertisers_value)):
        advertisers = tuple(advertisers_value)
    else:
        raise LabellerReplyRejected()
    return _RawBreak(start, end, kind, label, advertisers)


def _decode_envelope(reply: str) -> list[_RawBreak]:
    if not isinstance(reply, str):
        raise LabellerReplyRejected()
    try:
        reply.encode("utf-8", errors="strict")
        document = json.loads(
            _unfenced(reply),
            parse_constant=_reject_constant,
        )
    except (UnicodeEncodeError, ValueError, TypeError, RecursionError):
        raise LabellerReplyRejected() from None
    if not isinstance(document, dict) or not isinstance(document.get("breaks"), list):
        raise LabellerReplyRejected()
    return [_raw_break(entry) for entry in document["breaks"]]


def _cue_row(cue: object) -> tuple[int, float, float]:
    if isinstance(cue, Cue):
        return cue.id, float(cue.start), float(cue.end)
    if isinstance(cue, Mapping):
        return int(cue["id"]), float(cue["start"]), float(cue["end"])
    return int(cue.id), float(cue.start), float(cue.end)  # type: ignore[attr-defined]


def parse_reply(reply: str, cues: Sequence[Cue | Mapping[str, object] | object],
                duration: float) -> LabellerReply:
    """Parse and validate a labeller reply exactly like ``EpisodeLabeller``."""
    raw_breaks = _decode_envelope(reply)
    rows = [_cue_row(cue) for cue in cues]
    index: dict[int, int] = {}
    for position, (cue_id, _start, _end) in enumerate(rows):
        if cue_id not in index:
            index[cue_id] = position
    accepted: list[LabelledBreak] = []
    rejected: list[RejectedBreak] = []
    for raw in raw_breaks:
        reason: str | None = None
        start_position = index.get(raw.start_segment)
        end_position = index.get(raw.end_segment)
        if start_position is None or end_position is None:
            reason = "unknown cue ID"
        elif end_position < start_position:
            reason = "inverted range"
        else:
            start = rows[start_position][1]
            end = rows[end_position][2]
            if end - start > MAX_BREAK_SECONDS:
                reason = "longer than 600 s"
            elif start < 0 or end > duration:
                reason = "outside the episode"
            elif raw.kind not in KINDS or raw.label not in LABELS:
                reason = "unknown kind or label"
            else:
                accepted.append(LabelledBreak(
                    kind=raw.kind, label=raw.label, advertisers=raw.advertisers,
                    start_cue=raw.start_segment, end_cue=raw.end_segment,
                    start_seconds=start, end_seconds=end))
                continue
        rejected.append(RejectedBreak(
            start_segment=raw.start_segment, end_segment=raw.end_segment,
            kind=raw.kind, label=raw.label, advertisers=raw.advertisers,
            reason=reason))
    return LabellerReply(tuple(accepted), tuple(rejected))
