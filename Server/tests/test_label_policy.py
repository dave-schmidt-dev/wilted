"""Offline request consent ordering and retry timing regressions."""

from __future__ import annotations

import unittest
from datetime import datetime, timedelta, timezone

from Server.label_policy import MAX_DEFERRED_DELAYS, LabelPolicy, NotSentReason, resolve_signed_label_policy
from Server.render import _retry


class LabelPolicyTests(unittest.TestCase):
    def test_policy_gate_precedence_is_stable(self) -> None:
        signed = {"removeAds": True, "adFree": False, "cloudLabellingApproved": True,
                  "cloudLabelProvider": "fixture"}
        cases = (
            (LabelPolicy(False, False, True, False, False, False, True), NotSentReason.AD_REMOVAL_OFF),
            (LabelPolicy(True, False, False, False, False, False, True), NotSentReason.SWITCH_OFF),
            (LabelPolicy(True, False, False, True, False, False, True), NotSentReason.NO_KEY),
            (LabelPolicy(True, False, False, True, True, False, True), NotSentReason.NOT_CONFIRMED),
            (LabelPolicy(True, False, False, True, True, True, True), NotSentReason.DAILY_CAP),
        )
        for trusted, expected in cases:
            with self.subTest(expected=expected):
                self.assertEqual(resolve_signed_label_policy(signed, trusted, provider_id="fixture")[2],
                                 expected)

    def test_mac_backoff_windows_fit_under_two_hour_deadline(self) -> None:
        now = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)
        policy = {"deferralCount": 0, "firstDeferredAtMilliseconds": None}
        expected = (2, 5, 15, 30, 60)
        for minutes in expected:
            result = _retry(failure="temporary", policy=policy, clock=lambda: now,
                            retry_after_seconds=None)
            self.assertEqual(result.wait_until, now + timedelta(minutes=minutes))
            if policy["firstDeferredAtMilliseconds"] is None:
                policy["firstDeferredAtMilliseconds"] = int(now.timestamp() * 1000)
            now = result.wait_until
            policy["deferralCount"] += 1
        exhausted = _retry(failure="temporary", policy=policy, clock=lambda: now,
                           retry_after_seconds=None)
        self.assertIsNone(exhausted.wait_until)
        self.assertEqual(exhausted.reason, "wait-limit")
        self.assertLessEqual(policy["deferralCount"], MAX_DEFERRED_DELAYS)

    def test_rate_limit_overflow_stops_and_invalid_retry_after_uses_backoff(self) -> None:
        now = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)
        policy = {"deferralCount": 0}
        for value in (10**99, 1e99):
            result = _retry(failure="rate-limited", policy=policy, clock=lambda: now,
                            retry_after_seconds=value)
            self.assertIsNone(result.wait_until)
            self.assertEqual(result.reason, "wait-limit")
        for value in (None, -1.0, 0.0, float("inf"), float("nan")):
            result = _retry(failure="rate-limited", policy=policy, clock=lambda: now,
                            retry_after_seconds=value)
            self.assertEqual(result.wait_until, now + timedelta(minutes=2))

    def test_pause_time_is_independent_of_first_deferred_time(self) -> None:
        now = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)
        paused = int((now - timedelta(hours=1)).timestamp() * 1000)
        policy = {"deferralCount": 0,
                  "firstDeferredAtMilliseconds": int(now.timestamp() * 1000),
                  "providerPausedSinceMilliseconds": paused}
        result = _retry(failure="temporary", policy=policy, clock=lambda: now,
                        retry_after_seconds=None)
        self.assertIsNone(result.wait_until)
        self.assertEqual(result.reason, "provider-paused")


if __name__ == "__main__":
    unittest.main()
