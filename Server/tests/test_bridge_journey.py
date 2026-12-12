"""Contract checks for the pinned one-render Linux consumer journey."""

from __future__ import annotations

import json
import unittest
from dataclasses import dataclass

from Server.bridge_journey import sponsor_label


@dataclass(frozen=True)
class Cue:
    id: int
    text: str


class BridgeJourneyLabelTests(unittest.TestCase):
    def test_both_pinned_sponsor_copy_variants_are_cut_from_anchor_through_offer(self) -> None:
        for copy in ("free sample", "free shipping"):
            with self.subTest(copy=copy):
                cues = [
                    Cue(0, "This is a coastal weather report"),
                    Cue(1, "Blue Mountain"),
                    Cue(2, "Coffee supports the station"),
                    Cue(3, "Sign up today for a"),
                    Cue(4, copy),
                    Cue(5, "Now back to the show"),
                ]
                reply, variant = sponsor_label(cues)
                cut, = json.loads(reply)["breaks"]
                self.assertEqual((cut["startSegment"], cut["endSegment"]), (1, 4))
                self.assertEqual(variant, copy)

    def test_missing_pinned_copy_variant_fails_closed(self) -> None:
        with self.assertRaisesRegex(ValueError, "copy variant"):
            sponsor_label([Cue(1, "Blue Mountain Coffee"), Cue(2, "Now back to the show")])


if __name__ == "__main__":
    unittest.main(verbosity=2)
