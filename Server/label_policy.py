"""Trusted label-request decision and bounded retry schedule."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any
from datetime import datetime, time, timedelta, timezone
from enum import Enum
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError


BACKOFF_MINUTES = (2, 5, 15, 30)
REPEATING_BACKOFF_MINUTES = 60
MAX_DEFERRED_DELAYS = 16
_MAX_DATE = datetime.max.replace(tzinfo=timezone.utc)
_MAX_RETRY_AFTER_SECONDS = _MAX_DATE.timestamp() - datetime(1970, 1, 1, tzinfo=timezone.utc).timestamp()


class NotSentReason(str, Enum):
    AD_REMOVAL_OFF = "ad-removal-off"
    SWITCH_OFF = "switch-off"
    NO_KEY = "no-key"
    NOT_CONFIRMED = "not-confirmed"
    DAILY_CAP = "daily-cap"
    PROVIDER_DISABLED = "provider-disabled"


@dataclass(frozen=True, slots=True)
class LabelPolicy:
    """Trusted snapshot policy and explicit local label-service readiness."""

    remove_ads: bool
    remove_self_promotion: bool
    ad_free: bool = False
    switch_on: bool = False
    has_key: bool = False
    approved_feed: bool = False
    daily_cap_reached: bool = False


def request_decision(policy: LabelPolicy, *, provider_enabled: bool) -> NotSentReason | None:
    """Match the Mac's consent and readiness precedence before any send."""
    if not policy.remove_ads or policy.ad_free:
        return NotSentReason.AD_REMOVAL_OFF
    if not policy.switch_on:
        return NotSentReason.SWITCH_OFF
    if not policy.has_key:
        return NotSentReason.NO_KEY
    if not policy.approved_feed:
        return NotSentReason.NOT_CONFIRMED
    if policy.daily_cap_reached:
        return NotSentReason.DAILY_CAP
    if not provider_enabled:
        return NotSentReason.PROVIDER_DISABLED
    return None


def resolve_signed_label_policy(signed: dict[str, Any], trusted: LabelPolicy,
                                *, provider_id: str) -> tuple[LabelPolicy, bool, NotSentReason | None]:
    """Combine feed consent with independent server readiness and resolve send eligibility."""
    removal_enabled = signed.get("removeAds") is True
    ad_free = signed.get("adFree") is True or trusted.ad_free
    fixture_approved = (
        removal_enabled
        and signed.get("adFree") is False
        and signed.get("cloudLabellingApproved") is True
        and signed.get("cloudLabelProvider") == "fixture"
    )
    provider_enabled = fixture_approved and provider_id == "fixture"
    effective = LabelPolicy(
        remove_ads=removal_enabled and trusted.remove_ads,
        remove_self_promotion=(
            removal_enabled and not ad_free
            and signed.get("removeSelfPromotion") is True
            and trusted.remove_self_promotion
        ),
        ad_free=ad_free,
        switch_on=trusted.switch_on,
        has_key=trusted.has_key,
        approved_feed=fixture_approved and trusted.approved_feed,
        daily_cap_reached=trusted.daily_cap_reached,
    )
    return effective, provider_enabled, request_decision(effective, provider_enabled=provider_enabled)


@dataclass(frozen=True, slots=True)
class RetryResult:
    wait_until: datetime | None
    reason: str


def retry_decision(*, failure: str, now: datetime, deferral_count: int,
                   first_deferred_at: datetime | None, wait_limit_seconds: int,
                   retry_after_seconds: float | None = None,
                   paused_since: datetime | None = None,
                   timezone_name: str = "UTC") -> RetryResult:
    """Mirror the Mac's bounded waits and local-midnight cap rule."""
    if (now.tzinfo is None or now.utcoffset() is None or deferral_count < 0
            or wait_limit_seconds < 0):
        raise ValueError("invalid_retry_input")
    immediate = {
        "key-rejected": "key-rejected", "model-unavailable": "model-unavailable",
        "unusable-answer": "unusable-answer", "command-line-tool-unavailable": "command-line-tool-unavailable",
    }
    if failure in immediate:
        return RetryResult(None, immediate[failure])
    now_utc = now.astimezone(timezone.utc)
    origin_utc = (first_deferred_at or now).astimezone(timezone.utc)
    try:
        deadline = origin_utc + timedelta(seconds=wait_limit_seconds)
    except OverflowError:
        deadline = _MAX_DATE
    if failure == "daily-cap":
        try:
            zone = ZoneInfo(timezone_name)
        except (ZoneInfoNotFoundError, ValueError):
            return RetryResult(None, "daily-cap")
        local_now = now.astimezone(zone)
        next_date = local_now.date() + timedelta(days=1)
        midnight = datetime.combine(next_date, time.min, tzinfo=zone).astimezone(timezone.utc)
        return RetryResult(midnight, "daily-request-cap") if midnight <= deadline else RetryResult(None, "daily-cap")
    if failure not in {"temporary", "rate-limited", "usage-limit"}:
        raise ValueError("unknown_retry_failure")
    if failure == "temporary" and paused_since is not None:
        return RetryResult(None, "provider-paused")
    valid_retry_after = (failure == "rate-limited" and retry_after_seconds is not None
                         and retry_after_seconds > 0 and retry_after_seconds < float("inf"))
    if valid_retry_after and retry_after_seconds > _MAX_RETRY_AFTER_SECONDS:
        return RetryResult(None, "wait-limit")
    if valid_retry_after:
        try:
            proposed = now_utc + timedelta(seconds=retry_after_seconds)
        except OverflowError:
            proposed = _MAX_DATE
    else:
        minutes = (BACKOFF_MINUTES[deferral_count]
                   if deferral_count < len(BACKOFF_MINUTES) else REPEATING_BACKOFF_MINUTES)
        proposed = now_utc + timedelta(minutes=minutes)
    reason = {"temporary": "provider-unavailable", "rate-limited": "provider-rate-limited",
              "usage-limit": "provider-usage-limit"}[failure]
    return RetryResult(proposed, reason) if proposed <= deadline else RetryResult(None, "wait-limit")
