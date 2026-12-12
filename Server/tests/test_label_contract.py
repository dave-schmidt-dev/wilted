"""Shared synthetic label vectors for the Linux and Producer parsers."""

from __future__ import annotations

import json
import unittest
from pathlib import Path

from Server.cues import Cue
from Server.label_prompt import PROMPT_VERSION
from Server.labels import LabelReplyRejected, validate_response


def _fixture() -> dict:
    """Load the authoritative fixture or its read-only container mount."""
    mounted = Path("/contracts/fixtures/cloud-parity.json")
    local = Path(__file__).resolve().parents[2] / "contracts/fixtures/cloud-parity.json"
    path = mounted if mounted.is_file() else local
    return json.loads(path.read_text(encoding="utf-8"))


class SharedLabelContractTests(unittest.TestCase):
    def test_shared_vectors_match_the_python_parser(self) -> None:
        fixture = _fixture()
        vectors = fixture["input"]["labelVectors"]
        self.assertEqual(fixture["input"]["labelPromptVersion"], PROMPT_VERSION)
        self.assertGreater(len(vectors), 0)
        for vector in vectors:
            with self.subTest(vector=vector["name"]):
                cues = [Cue(item["id"], item["start"], item["end"], item["text"])
                        for item in vector["cues"]]
                expected = vector["expected"]
                response = {
                    "promptVersion": fixture["input"]["labelPromptVersion"],
                    "cueDigest": vector["cueDigest"], "reply": vector["reply"],
                }
                if expected.get("unusable") is True:
                    with self.assertRaises(LabelReplyRejected):
                        validate_response(response, cues, vector["durationSeconds"])
                    continue
                parsed = validate_response(response, cues, vector["durationSeconds"])
                accepted = [{
                    "startSegment": item.start_segment, "endSegment": item.end_segment,
                    "kind": item.kind, "label": item.label,
                    "advertisers": list(item.advertisers),
                    "startSeconds": item.start, "endSeconds": item.end,
                } for item in parsed.breaks]
                rejected = [{
                    "startSegment": item.start_segment, "endSegment": item.end_segment,
                    "kind": item.kind, "label": item.label,
                    "advertisers": list(item.advertisers), "reason": item.reason,
                } for item in parsed.rejected]
                self.assertEqual(accepted, expected["accepted"])
                self.assertEqual(rejected, expected["rejected"])

    def test_shared_vector_rejects_prompt_and_cue_drift(self) -> None:
        vector = _fixture()["input"]["labelVectors"][0]
        cues = [Cue(item["id"], item["start"], item["end"], item["text"])
                for item in vector["cues"]]
        for response in (
            {"promptVersion": "changed-prompt", "cueDigest": vector["cueDigest"],
             "reply": vector["reply"]},
            {"promptVersion": PROMPT_VERSION, "cueDigest": "0" * 64,
             "reply": vector["reply"]},
        ):
            with self.subTest(response=response["promptVersion"]):
                with self.assertRaises(LabelReplyRejected):
                    validate_response(response, cues, vector["durationSeconds"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
