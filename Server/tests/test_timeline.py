"""Cut and keep-map limits stay aligned with the audio encoder."""

from __future__ import annotations

import unittest

from Server import ffmpeg
from Server.labels import AcceptedBreak
from Server.manifest import _validate_complement, _validate_cuts, _validate_keeps
from Server.render import _timeline_dict
from Server.timeline import (MAX_CUTS, MAX_KEEP_INTERVALS, build_timeline,
                             build_timeline_from_cuts, serialize_keep_map)


class TimelineBoundaryTests(unittest.TestCase):
    def test_serialized_maps_preserve_sample_exact_episode_end(self) -> None:
        cases = ("uncut", "interior", "tail_cut", "near_end_keep", "near_end_cut")
        for sample_offset in range(16):
            duration = (2_852_160 + sample_offset) / 16_000
            cuts_by_case = {
                "uncut": [],
                "interior": [(92.72, 98.24)],
                "tail_cut": [(170.0, duration)],
                "near_end_keep": [(170.0, duration - 0.011)],
                "near_end_cut": [(170.0, duration - 0.009)],
            }
            for name in cases:
                with self.subTest(sample_offset=sample_offset, case=name):
                    timeline = build_timeline_from_cuts(cuts_by_case[name], duration)
                    keeps = serialize_keep_map(timeline.keeps)
                    serialized = _timeline_dict(timeline, keeps)
                    cuts = _validate_cuts(serialized["cuts"], duration)
                    keep_pairs = _validate_keeps(serialized["keeps"], duration)
                    _validate_complement(cuts, keep_pairs, duration)
                    self.assertIn(duration, [end for _start, end in cuts + keep_pairs])

    def test_maximum_interior_cuts_produce_encoder_supported_keep_count(self) -> None:
        breaks = tuple(
            AcceptedBreak(index * 2, index * 2 + 1, 5.0 + index * 10.0,
                          6.0 + index * 10.0, "sponsor", "must-cut", ())
            for index in range(MAX_CUTS)
        )
        timeline = build_timeline(breaks, 1300.0, remove_ads=True, remove_self_promotion=False)
        self.assertEqual(len(timeline.cuts), MAX_CUTS)
        self.assertEqual(len(timeline.keeps), MAX_KEEP_INTERVALS)
        keep_pairs = tuple((item.start, item.end) for item in timeline.keeps)
        ffmpeg._validate_keep_intervals(keep_pairs)
        with self.assertRaisesRegex(ffmpeg.FFmpegRejected, "invalid_keep_map"):
            ffmpeg._validate_keep_intervals(keep_pairs + ((1301.0, 1302.0),))


if __name__ == "__main__":
    unittest.main(verbosity=2)
