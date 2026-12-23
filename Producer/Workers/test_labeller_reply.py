"""Shared fixture checks for the Python labeller reply parser and prompt builders.

Runs on the Mac without the runtime venv:
    Producer/Runtime/.venv/bin/python -m unittest discover -s Producer/Workers -p 'test_labeller_reply.py'
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from Server import labeller_reply  # noqa: E402
from Server.gemini import build_ad_prompt, build_spelling_prompt  # noqa: E402


FIXTURE_PATH = (REPO_ROOT / "Producer" / "Tests" / "WiltedProducerTests"
                / "Fixtures" / "labeller-fixtures.json")


def _fixture() -> dict:
    return json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))


def _ad_header(prompt: str) -> str:
    marker = "TRANSCRIPT:\n"
    return prompt[:prompt.index(marker) + len(marker)]


class LabellerFixtureTests(unittest.TestCase):
    def test_every_fixture_prompt_matches_the_prompt_builders(self) -> None:
        fixture = _fixture()
        self.assertGreaterEqual(len(fixture["pairs"]), 8)
        for name, pair in fixture["pairs"].items():
            with self.subTest(pair=name):
                self.assertEqual(
                    build_ad_prompt(_ad_header(pair["prompt"]), pair["cues"]),
                    pair["prompt"])
        self.assertGreaterEqual(len(fixture["spelling_pairs"]), 2)
        for name, pair in fixture["spelling_pairs"].items():
            with self.subTest(spelling=name):
                self.assertEqual(
                    build_spelling_prompt(pair["header"], pair["cues"]), pair["prompt"])
                self.assertTrue(pair["prompt"].startswith(pair["header"]))
        self.assertIn("with_notes", fixture["spelling_pairs"])
        self.assertIsNone(fixture["spelling_pairs"]["without_notes"]["show_notes"])
        self.assertIsNotNone(fixture["spelling_pairs"]["with_notes"]["show_notes"])

    def test_every_fixture_reply_matches_the_python_parser(self) -> None:
        fixture = _fixture()
        for name, pair in fixture["pairs"].items():
            with self.subTest(pair=name):
                parsed = labeller_reply.parse_reply(
                    pair["reply"], pair["cues"], pair["duration_seconds"])
                breaks = [{
                    "startSegment": item.start_cue,
                    "endSegment": item.end_cue,
                    "kind": item.kind,
                    "label": item.label,
                    "advertisers": list(item.advertisers),
                } for item in parsed.breaks]
                rejected = [{
                    "break": {
                        "startSegment": item.start_segment,
                        "endSegment": item.end_segment,
                        "kind": item.kind,
                        "label": item.label,
                        "advertisers": list(item.advertisers),
                    },
                    "reason": item.reason,
                } for item in parsed.rejected]
                self.assertEqual(breaks, pair["expected"]["breaks"])
                self.assertEqual(rejected, pair["expected"]["rejected"])

    def test_unusable_fixture_replies_are_rejected_whole(self) -> None:
        fixture = _fixture()
        self.assertIn("malformed_entry", fixture["unusable_replies"])
        for name, item in fixture["unusable_replies"].items():
            with self.subTest(case=name), self.assertRaises(labeller_reply.LabellerReplyRejected):
                labeller_reply.parse_reply(item["reply"], item["cues"], item["duration_seconds"])

    def test_rejection_reasons_cover_every_swift_reason(self) -> None:
        fixture = _fixture()
        reasons = {
            entry["reason"]
            for entry in fixture["pairs"]["rejection_reasons"]["expected"]["rejected"]
        }
        self.assertEqual(reasons, set(labeller_reply.REASONS))
        self.assertEqual(len(fixture["pairs"]["rejection_reasons"]["expected"]["rejected"]), 6)

    def test_boolean_and_fractional_ids_and_bad_shapes_are_unusable(self) -> None:
        cues = [{"id": 0, "start": 0.0, "end": 10.0, "text": "Text."}]
        bad_replies = [
            '{"breaks":[{"startSegment":true,"endSegment":0,"kind":"sponsor","label":"must-cut"}]}',
            '{"breaks":[{"startSegment":1.5,"endSegment":0,"kind":"sponsor","label":"must-cut"}]}',
            '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"sponsor","label":"must-cut","advertisers":"x"}]}',
            '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"sponsor"}]}',
            '{"breaks":{}}',
            '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"sponsor","label":"must-cut"}]} trailing',
            "",
        ]
        for reply in bad_replies:
            with self.subTest(reply=reply), self.assertRaises(labeller_reply.LabellerReplyRejected):
                labeller_reply.parse_reply(reply, cues, 10.0)

    def test_integral_numbers_and_unknown_fields_are_accepted(self) -> None:
        cues = [{"id": 3, "start": 0.0, "end": 10.0, "text": "Text."}]
        reply = (
            '{"unused":true,"breaks":[{"startSegment":3.0,"endSegment":3.0,'
            '"kind":"sponsor","label":"must-cut","extra":1}]}'
        )
        parsed = labeller_reply.parse_reply(reply, cues, 10.0)
        self.assertEqual(len(parsed.breaks), 1)
        self.assertEqual(parsed.breaks[0].start_cue, 3)
        self.assertEqual(parsed.breaks[0].advertisers, ())
        self.assertEqual(parsed.rejected, ())


if __name__ == "__main__":
    unittest.main(verbosity=2)
