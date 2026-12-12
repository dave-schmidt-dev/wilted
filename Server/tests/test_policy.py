"""Focused identity, duplicate, safe-rule, and local-window checks."""

from __future__ import annotations

import itertools
import unittest
from datetime import datetime, timezone

from Server.duplicates import EpisodeEvidence, is_lookalike, matches_fingerprint
from Server.feed_policy import MatchRule, PolicyRejected, admission_order, evaluate_rules, in_nightly_window
from Server.identity import episode_fingerprint, normalize_episode_title


class FeedPolicyTests(unittest.TestCase):
    def test_title_identity_normalizes_case_nfc_and_only_supported_space_graphemes(self) -> None:
        self.assertEqual(normalize_episode_title("  Cafe\u0301  /  2 "), "café / 2")
        self.assertEqual(normalize_episode_title("X \u200dy"), "x y")
        self.assertEqual(normalize_episode_title("x\u2028\ufe0fy"), "x \ufe0fy")
        self.assertEqual(normalize_episode_title("\u13a0"), "\uab70")
        self.assertEqual(normalize_episode_title("\u1c80"), "\u1c80")
        self.assertEqual(episode_fingerprint("Title"), episode_fingerprint(" title "))
        for title in ("x \u102by", "x\u200e y", "x\u0d4e y", "x\x1cy", "x\ud800"):
            with self.subTest(title=title), self.assertRaises(ValueError):
                normalize_episode_title(title)

    def test_same_feed_duplicate_evidence_requires_consistent_time_and_duration(self) -> None:
        base = EpisodeEvidence("feed-a", "older", "Café / 2", 1_000_000, 60_000, 100)
        same = EpisodeEvidence("feed-a", "newer", " cafe\u0301 / 2 ", 1_060_000, 65_000, 120)
        self.assertTrue(is_lookalike(base, same))
        self.assertFalse(is_lookalike(base, EpisodeEvidence("feed-b", "other", same.title, same.published_at_ms,
                                                            same.duration_ms, same.byte_count)))
        self.assertFalse(is_lookalike(base, EpisodeEvidence("feed-a", "late", same.title, 1_060_001,
                                                            same.duration_ms, same.byte_count)))
        self.assertFalse(is_lookalike(base, EpisodeEvidence("feed-a", "mixed", same.title, same.published_at_ms,
                                                            None, same.byte_count)))
        left = EpisodeEvidence("feed-a", "left", "Same", 10_000, None, 44)
        right = EpisodeEvidence("feed-a", "right", "same", 10_000, None, 44)
        self.assertTrue(is_lookalike(left, right))
        self.assertTrue(matches_fingerprint(right, feed_id="feed-a", fingerprint=episode_fingerprint("SAME"),
                                            published_at_ms=10_000, duration_ms=None, byte_count=44))
        with self.assertRaises(ValueError):
            is_lookalike(EpisodeEvidence("feed-a", "bad", "x \u102by", 1, 1, 1), right)

    def test_supported_rules_handle_blank_notes_line_breaks_and_casefold_safely(self) -> None:
        self.assertEqual(evaluate_rules([MatchRule("empty-line", "notes", "^$", None, "skip")],
                                        title="Title", notes=""), ("skip", "empty-line"))
        self.assertEqual(evaluate_rules([MatchRule("suffix", "notes", "b$", None, "keep")],
                                        title="", notes="ab\n"), ("keep", "suffix"))
        self.assertEqual(evaluate_rules([MatchRule("dot", "notes", "a.b", None, "keep")],
                                        title="", notes="a\nb"), ("undecided", None))
        for pattern in ("", "s"):
            with self.subTest(pattern=pattern), self.assertRaises(PolicyRejected):
                evaluate_rules([MatchRule("invalid", "title", pattern, None, "skip")],
                               title="ß", notes="")
        self.assertEqual(evaluate_rules([MatchRule("exclude", "both", "ad", "paid", "skip")],
                                        title="ad break", notes="paid sponsorship"), ("undecided", None))
        with self.assertRaises(PolicyRejected):
            evaluate_rules([MatchRule("truncated", "notes", "x", None, "skip")],
                           title="", notes="x" * (16 * 1024 + 1))

    def test_rule_timer_is_checked_even_for_a_short_rule(self) -> None:
        values = itertools.count(0.0, 0.02)
        with self.assertRaisesRegex(PolicyRejected, "rule_timeout"):
            evaluate_rules([MatchRule("short", "title", "^$", None, "keep")],
                           title="", notes="", clock=lambda: next(values))

    def test_nightly_window_uses_local_fold_and_cross_midnight(self) -> None:
        first_fold = datetime(2026, 11, 1, 5, 30, tzinfo=timezone.utc)
        second_fold = datetime(2026, 11, 1, 6, 30, tzinfo=timezone.utc)
        self.assertTrue(in_nightly_window(first_fold, timezone_name="America/New_York",
                                          start_minute=90, end_minute=120))
        self.assertTrue(in_nightly_window(second_fold, timezone_name="America/New_York",
                                          start_minute=90, end_minute=120))
        spring_forward = datetime(2026, 3, 8, 7, 30, tzinfo=timezone.utc)
        self.assertFalse(in_nightly_window(spring_forward, timezone_name="America/New_York",
                                           start_minute=120, end_minute=150))
        cross_midnight = datetime(2026, 12, 12, 4, 30, tzinfo=timezone.utc)
        self.assertTrue(in_nightly_window(cross_midnight, timezone_name="America/New_York",
                                          start_minute=22 * 60, end_minute=6 * 60))
        self.assertEqual([item["episodeID"] for item in admission_order([
            {"episodeID": "b", "publishedAtMilliseconds": 5},
            {"episodeID": "a", "publishedAtMilliseconds": 5},
        ])], ["a", "b"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
