"""Bounded feed rules, capacity planning and injected local-time windows."""

from __future__ import annotations

import hashlib
import json
import time
from dataclasses import dataclass
from datetime import datetime
from typing import Callable, Iterable
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError


MAX_PATTERN_LENGTH = 512
MAX_NOTES_BYTES = 16 * 1024
RULE_BUDGET_SECONDS = 0.05
MAX_RULE_STEPS = 1_000_000
MAX_RULE_COUNT = 256


class PolicyRejected(ValueError):
    """A feed rule or timing policy is invalid or cannot be evaluated safely."""


@dataclass(frozen=True, slots=True)
class MatchRule:
    """One ordered title/notes rule; unsupported regex syntax fails closed."""

    rule_id: str
    field: str
    include_pattern: str
    exclude_pattern: str | None
    action: str
    enabled: bool = True


def policy_digest(policy: dict) -> str:
    """Return a stable policy key for one immutable work attempt."""
    encoded = json.dumps(policy, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return "sha256:" + hashlib.sha256(encoded).hexdigest()


def _compile_safe_pattern(pattern: str) -> tuple[tuple[str, str, str], ...]:
    if not isinstance(pattern, str) or len(pattern) > MAX_PATTERN_LENGTH:
        raise PolicyRejected("pattern_too_long")
    if not pattern:
        raise PolicyRejected("invalid_pattern")
    tokens: list[tuple[str, str, str]] = []
    index = 0
    while index < len(pattern):
        character = pattern[index]
        if character == "\\":
            index += 1
            if index >= len(pattern) or pattern[index] not in r"\\.*+?^$()[]{}|":
                raise PolicyRejected("unsupported_pattern")
            literal = pattern[index].casefold()
            if len(literal) != 1:
                raise PolicyRejected("unsupported_casefold")
            kind = "literal"
        elif character == ".":
            kind, literal = "any", ""
        elif character in "^$":
            if (character == "^" and index != 0) or (character == "$" and index != len(pattern) - 1):
                raise PolicyRejected("unsupported_pattern")
            tokens.append(("anchor", character, ""))
            index += 1
            continue
        elif character in "*+?":
            raise PolicyRejected("unsupported_pattern")
        elif character in "()[]{}|":
            raise PolicyRejected("unsupported_pattern")
        else:
            literal = character.casefold()
            if len(literal) != 1:
                raise PolicyRejected("unsupported_casefold")
            kind = "literal"
        index += 1
        quantifier = ""
        if index < len(pattern) and pattern[index] in "*+?":
            quantifier = pattern[index]
            index += 1
        tokens.append((kind, literal, quantifier))
    return tuple(tokens)


def _matches(tokens: tuple[tuple[str, str, str], ...], text: str, *, deadline: float,
             clock: Callable[[], float]) -> bool:
    anchored_start = bool(tokens and tokens[0][0] == "anchor" and tokens[0][1] == "^")
    anchored_end = bool(tokens and tokens[-1][0] == "anchor" and tokens[-1][1] == "$")
    core = tokens[1:] if anchored_start else tokens
    core = core[:-1] if anchored_end else core
    if len(core) * max(1, len(text)) > MAX_RULE_STEPS:
        raise PolicyRejected("rule_timeout")
    # Active positions are an NFA. The syntax is a small regular subset, so
    # evaluation is linear in bounded input times pattern length.
    active: set[int] = set()
    steps = 0

    def closure(states: set[int]) -> set[int]:
        result = set(states)
        pending = list(states)
        while pending:
            position = pending.pop()
            if position < len(core) and core[position][2] in {"*", "?"}:
                next_position = position + 1
                if next_position not in result:
                    result.add(next_position)
                    pending.append(next_position)
        return result

    active = closure({0})
    final_line_start = len(text)
    if text.endswith("\r\n"):
        final_line_start -= 2
    elif text.endswith(("\n", "\r", "\u0085", "\u2028", "\u2029")):
        final_line_start -= 1
    for offset, source_character in enumerate(text):
        character = source_character.casefold()
        if len(character) != 1:
            raise PolicyRejected("unsupported_casefold")
        if clock() > deadline:
            raise PolicyRejected("rule_timeout")
        if not anchored_start or offset == 0:
            active.add(0)
        active = closure(active)
        next_states: set[int] = set()
        for position in active:
            if position == len(core):
                if not anchored_end or offset == len(text) or offset == final_line_start:
                    return True
                continue
            kind, literal, quantifier = core[position]
            steps += 1
            if steps > MAX_RULE_STEPS or (steps & 0x0FFF) == 0 and clock() > deadline:
                raise PolicyRejected("rule_timeout")
            is_line_break = source_character in "\n\r\u0085\u2028\u2029"
            if (kind == "any" and not is_line_break) or (kind == "literal" and character == literal):
                if quantifier in {"*", "+"}:
                    next_states.add(position)
                next_states.add(position + 1)
        active = closure(next_states)
        if len(core) in active and not anchored_end:
            return True
    if not anchored_start:
        active |= {0}
    active = closure(active)
    return len(core) in active


def _match_one(pattern: str, text: str, *, deadline: float, clock: Callable[[], float]) -> bool:
    return _matches(_compile_safe_pattern(pattern), text, deadline=deadline, clock=clock)


def evaluate_rules(rules: Iterable[MatchRule], *, title: str, notes: str,
                   clock: Callable[[], float] = time.monotonic) -> tuple[str, str | None]:
    """Return first matching Keep/Skip action; invalid or stalled rules hold."""
    rules = validate_rules(rules)
    if len(notes.encode("utf-8")) > MAX_NOTES_BYTES:
        raise PolicyRejected("notes_limit")
    deadline = clock() + RULE_BUDGET_SECONDS
    for rule in rules:
        if clock() > deadline:
            raise PolicyRejected("rule_timeout")
        if not isinstance(rule, MatchRule) or type(rule.enabled) is not bool:
            raise PolicyRejected("invalid_rule")
        if not rule.enabled:
            continue
        if rule.field not in {"title", "notes", "both"} or rule.action not in {"keep", "skip"}:
            raise PolicyRejected("invalid_rule")
        fields = (title,) if rule.field == "title" else (notes,) if rule.field == "notes" else (title, notes)
        included = any(_match_one(rule.include_pattern, text, deadline=deadline, clock=clock) for text in fields)
        if clock() > deadline:
            raise PolicyRejected("rule_timeout")
        if not included:
            continue
        if rule.exclude_pattern is not None:
            excluded = any(_match_one(rule.exclude_pattern, text, deadline=deadline, clock=clock) for text in fields)
            if clock() > deadline:
                raise PolicyRejected("rule_timeout")
            if excluded:
                continue
        if clock() > deadline:
            raise PolicyRejected("rule_timeout")
        return rule.action, rule.rule_id
    if clock() > deadline:
        raise PolicyRejected("rule_timeout")
    return "undecided", None


def validate_rules(rules: Iterable[MatchRule]) -> tuple[MatchRule, ...]:
    """Validate the full ordered policy before it can be persisted."""
    values = tuple(rules)
    if len(values) > MAX_RULE_COUNT:
        raise PolicyRejected("rule_count_limit")
    total = 0
    for rule in values:
        if (not isinstance(rule, MatchRule) or not isinstance(rule.rule_id, str) or not rule.rule_id
                or len(rule.rule_id) > 128 or type(rule.enabled) is not bool
                or rule.field not in {"title", "notes", "both"} or rule.action not in {"keep", "skip"}):
            raise PolicyRejected("invalid_rule")
        _compile_safe_pattern(rule.include_pattern)
        total += len(rule.include_pattern.encode("utf-8"))
        if rule.exclude_pattern is not None:
            _compile_safe_pattern(rule.exclude_pattern)
            total += len(rule.exclude_pattern.encode("utf-8"))
    if total > MAX_RULE_COUNT * MAX_PATTERN_LENGTH * 4:
        raise PolicyRejected("rule_size_limit")
    return values


def in_nightly_window(now: datetime, *, timezone_name: str,
                      start_minute: int | None, end_minute: int | None) -> bool:
    """Check an injected aware UTC instant against a feed's local window."""
    if now.tzinfo is None or now.utcoffset() is None:
        raise PolicyRejected("naive_clock")
    if (start_minute is None) != (end_minute is None):
        raise PolicyRejected("invalid_window")
    if start_minute is None:
        return False
    if (type(start_minute) is not int or type(end_minute) is not int
            or not 0 <= start_minute < 1440 or not 0 <= end_minute < 1440):
        raise PolicyRejected("invalid_window")
    try:
        local = now.astimezone(ZoneInfo(timezone_name))
    except (ZoneInfoNotFoundError, ValueError, TypeError) as error:
        raise PolicyRejected("invalid_timezone") from error
    minute = local.hour * 60 + local.minute
    if start_minute < end_minute:
        return start_minute <= minute < end_minute
    if start_minute > end_minute:
        return minute >= start_minute or minute < end_minute
    return False


def admission_order(items: Iterable[dict]) -> list[dict]:
    """Sort waiting feed episodes oldest first with a stable ID tie break."""
    return sorted(items, key=lambda item: (
        item.get("publishedAtMilliseconds") if item.get("publishedAtMilliseconds") is not None else 2**63 - 1,
        item["episodeID"],
    ))
