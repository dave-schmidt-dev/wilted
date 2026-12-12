"""Strict Python port of the established whole-episode reply parser."""

from __future__ import annotations

import json
import math
from dataclasses import dataclass

from Server.cues import Cue, cue_digest
from Server.label_prompt import PROMPT_VERSION


MAX_REPLY_BYTES = 1_000_000
MAX_JSON_DEPTH = 32
MAX_BREAK_SECONDS = 600.0
_KINDS = {"sponsor", "network-promo", "house-promo"}
_LABELS = {"must-cut", "acceptable-cut"}


@dataclass(frozen=True, slots=True)
class AcceptedBreak:
    start_segment: int
    end_segment: int
    start: float
    end: float
    kind: str
    label: str
    advertisers: tuple[str, ...]


@dataclass(frozen=True, slots=True)
class RejectedBreak:
    start_segment: int
    end_segment: int
    kind: str
    label: str
    advertisers: tuple[str, ...]
    reason: str


@dataclass(frozen=True, slots=True)
class ParsedLabels:
    breaks: tuple[AcceptedBreak, ...]
    rejected: tuple[RejectedBreak, ...]


class LabelReplyRejected(ValueError):
    """Whole response cannot be trusted or parsed."""


def parse_reply(reply: str, cues: list[Cue], duration: float) -> ParsedLabels:
    """Parse the Mac parser's ``breaks`` envelope; reject bad rows separately."""
    try:
        encoded = reply.encode("utf-8", errors="strict") if isinstance(reply, str) else b""
    except UnicodeEncodeError:
        raise LabelReplyRejected("unusable_answer") from None
    if (not isinstance(reply, str) or len(encoded) > MAX_REPLY_BYTES
            or not math.isfinite(duration) or duration <= 0):
        raise LabelReplyRejected("unusable_answer")
    value = reply.strip()
    if value.startswith("\ufeff"):
        value = value[1:]
    if value.startswith("```") and value.endswith("```") and len(value) >= 6:
        value = value[3:-3]
        if value.lower().startswith("json"):
            value = value[4:]
        value = value.strip()
    try:
        envelope = json.loads(value, object_pairs_hook=_unique_object,
                              parse_constant=lambda _: (_ for _ in ()).throw(ValueError()))
        _validate_json_tree(envelope)
    except (ValueError, json.JSONDecodeError, RecursionError, UnicodeEncodeError):
        raise LabelReplyRejected("unusable_answer") from None
    if not isinstance(envelope, dict) or not isinstance(envelope.get("breaks"), list):
        raise LabelReplyRejected("unusable_answer")
    index: dict[int, int] = {}
    for position, cue in enumerate(cues):
        if cue.id not in index:
            index[cue.id] = position
    accepted: list[AcceptedBreak] = []
    rejected: list[RejectedBreak] = []
    for raw in envelope["breaks"]:
        start_id = _integer_id(raw.get("startSegment")) if isinstance(raw, dict) else None
        end_id = _integer_id(raw.get("endSegment")) if isinstance(raw, dict) else None
        if (not isinstance(raw, dict) or start_id is None or end_id is None
                or not isinstance(raw.get("kind"), str)
                or not isinstance(raw.get("label"), str)
                or (raw.get("advertisers") is not None and
                    (not isinstance(raw.get("advertisers"), list)
                     or any(not isinstance(item, str) for item in raw["advertisers"])) )):
            raise LabelReplyRejected("unusable_answer")
        kind, label = raw["kind"], raw["label"]
        advertisers = tuple(raw.get("advertisers") or ())
        reason = None
        if start_id not in index or end_id not in index:
            reason = "unknown cue ID"
        elif index[end_id] < index[start_id]:
            reason = "inverted range"
        else:
            start, end = cues[index[start_id]].start, cues[index[end_id]].end
            if end - start > MAX_BREAK_SECONDS:
                reason = "longer than 600 s"
            elif start < 0 or end > duration:
                reason = "outside the episode"
            elif kind not in _KINDS or label not in _LABELS:
                reason = "unknown kind or label"
        if reason:
            rejected.append(RejectedBreak(start_id, end_id, kind, label, advertisers, reason))
        else:
            accepted.append(AcceptedBreak(start_id, end_id, start, end, kind, label, advertisers))
    return ParsedLabels(tuple(accepted), tuple(rejected))


def validate_response(response: object, cues: list[Cue], duration: float) -> ParsedLabels:
    """Validate version and the digest before parsing a provider response."""
    if not isinstance(response, dict) or set(response) != {"promptVersion", "cueDigest", "reply"}:
        raise LabelReplyRejected("invalid_response_envelope")
    if response["promptVersion"] != PROMPT_VERSION:
        raise LabelReplyRejected("prompt_version_mismatch")
    if response["cueDigest"] != cue_digest(cues):
        raise LabelReplyRejected("cue_digest_mismatch")
    return parse_reply(response["reply"], cues, duration)


def _unique_object(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result: dict[str, object] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate_json_key")
        result[key] = value
    return result


def _validate_json_tree(value: object) -> None:
    """Bound nested JSON and reject invalid Unicode before any cut decision."""
    pending = [(value, 0)]
    while pending:
        item, depth = pending.pop()
        if depth > MAX_JSON_DEPTH:
            raise ValueError("json_depth_limit")
        if isinstance(item, str):
            item.encode("utf-8", errors="strict")
        elif isinstance(item, dict):
            pending.extend((key, depth + 1) for key in item)
            pending.extend((child, depth + 1) for child in item.values())
        elif isinstance(item, list):
            pending.extend((child, depth + 1) for child in item)


def _integer_id(value: object) -> int | None:
    """Match Swift Int decoding while excluding booleans and fractions."""
    if type(value) is int:
        result = value
    elif type(value) is float and math.isfinite(value) and value.is_integer():
        result = int(value)
    else:
        return None
    return result if -(2**63) <= result < 2**63 else None
