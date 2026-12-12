"""Small aligned-word contract checks that need no speech model."""

from __future__ import annotations

import json
import unittest

from Server.cues import TimedToken, build_cues
from Server.labels import parse_reply
from Server.speech import _aligned_words
from Server.runtime import RuntimeRejected


class SpeechAlignmentTests(unittest.TestCase):
    def test_silent_window_has_no_words_but_is_not_an_alignment_error(self) -> None:
        self.assertEqual(_aligned_words([], [], 35.0), [])

    def test_mismatched_empty_alignment_is_rejected(self) -> None:
        with self.assertRaisesRegex(RuntimeRejected, "speech_alignment_unavailable"):
            _aligned_words([], [0.0], 35.0)

    def test_aligned_words_keep_timestamps(self) -> None:
        words = _aligned_words(["▁Blue", "▁Mountain"], [0.2, 0.8], 1.0)
        self.assertEqual([(word.text, word.start, word.end) for word in words],
                         [("Blue", 0.2, 0.8), ("Mountain", 0.8, 1.0)])

    def test_window_offsets_preserve_final_sample_without_accepting_late_audio(self) -> None:
        reply = json.dumps({"breaks": [{"startSegment": 0, "endSegment": 0,
                                        "kind": "sponsor", "label": "must-cut"}]})
        window_offsets = range(144 * 16_000, 155 * 16_000, 320)
        for sample_count in range(2_852_160, 2_852_176):
            duration = sample_count / 16_000
            for offset_samples in window_offsets:
                with self.subTest(sample_count=sample_count, offset_samples=offset_samples):
                    offset_seconds = offset_samples / 16_000
                    local_end = (sample_count - offset_samples) / 16_000
                    token_end = local_end + offset_seconds
                    cues = build_cues([TimedToken("Closing.", token_end - 0.5, token_end)], duration)
                    self.assertEqual(cues[-1].end, duration)
                    parsed = parse_reply(reply, cues, duration)
                    self.assertEqual(parsed.breaks[0].end, duration)
                    self.assertFalse(parsed.rejected)

                    late_end = token_end + 2 / 16_000
                    late_cues = build_cues(
                        [TimedToken("Late.", late_end - 0.5, late_end)], duration,
                    )
                    self.assertEqual(late_cues[-1].end, late_end)
                    parsed_late = parse_reply(reply, late_cues, duration)
                    self.assertFalse(parsed_late.breaks)
                    self.assertEqual([item.reason for item in parsed_late.rejected],
                                     ["outside the episode"])

        duration = 2_852_171 / 16_000
        nonfinal_end = duration - 0.0006
        nonfinal = build_cues([
            TimedToken("Earlier.", duration - 0.5, nonfinal_end),
            TimedToken("Final.", duration - 0.0005, duration + 0.01),
        ], duration)
        self.assertEqual(nonfinal[0].end, round(nonfinal_end, 3))


if __name__ == "__main__":
    unittest.main(verbosity=2)
