"""Explicit offline label adapters; no live provider can be selected here."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Callable, Protocol

from Server.cues import Cue, cue_digest
from Server.label_prompt import PROMPT_VERSION, build_prompt


class ProviderDisabled(ValueError):
    """No authorized label transport is present in the isolated server slice."""


@dataclass(frozen=True, slots=True)
class ProviderReply:
    status: str
    response: dict[str, object] | None
    reason: str | None = None
    retry_after_seconds: float | None = None


class LabelProvider(Protocol):
    """One whole-episode label adapter, bound to a fixed provider identity."""

    provider_id: str
    model_id: str

    def label(self, *, show_title: str, cues: list[Cue]) -> ProviderReply: ...


class DisabledLabelProvider:
    """The production default: keep original audio without sending text."""

    provider_id = "disabled"
    model_id = "none"

    def label(self, *, show_title: str, cues: list[Cue]) -> ProviderReply:
        del show_title, cues
        return ProviderReply("not_sent", None, "provider-disabled")


class DeterministicFixtureProvider:
    """Explicit local test adapter that never opens a network connection."""

    provider_id = "fixture"
    model_id = "synthetic-label-v1"
    synthetic_fixture = True

    def __init__(self, reply_factory: Callable[[list[Cue]], str]) -> None:
        self._reply_factory = reply_factory
        self.request_count = 0
        self.last_prompt: str | None = None

    def label(self, *, show_title: str, cues: list[Cue]) -> ProviderReply:
        self.request_count += 1
        prompt = build_prompt(show_title, cues)
        self.last_prompt = prompt
        return ProviderReply("replied", {
            "promptVersion": PROMPT_VERSION,
            "cueDigest": cue_digest(cues),
            "reply": self._reply_factory(cues),
        })


def configured_provider(name: str | None = None) -> LabelProvider:
    """Select only the disabled adapter; test adapters require direct injection."""
    if name in {None, "disabled"}:
        return DisabledLabelProvider()
    raise ProviderDisabled("provider_not_enabled_in_offline_server")
