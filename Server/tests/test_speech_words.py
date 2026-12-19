"""Word joining in `_aligned_words` that needs no speech model."""

from __future__ import annotations

import unittest

from Server.speech import _aligned_words


def _texts(pieces: list[str]) -> list[str]:
    times = [0.1 * (index + 1) for index in range(len(pieces))]
    return [word.text for word in _aligned_words(pieces, times, 5.0)]


class NumberJoiningTests(unittest.TestCase):
    def test_number_after_a_spaceless_piece_starts_a_new_word(self) -> None:
        self.assertEqual(_texts(["▁the", "2", "0", "2", "8"]), ["the", "2028"])
        self.assertEqual(_texts(["▁a", "5", "0"]), ["a", "50"])

    def test_number_after_a_lone_boundary_piece_starts_a_new_word(self) -> None:
        self.assertEqual(_texts(["▁the", "▁", "2", "0", "2", "8"]), ["the", "2028"])

    def test_marked_numbers_are_unchanged(self) -> None:
        self.assertEqual(_texts(["▁the", "▁2", "0", "2", "8"]), ["the", "2028"])
        self.assertEqual(_texts(["▁in", "▁2028", "."]), ["in", "2028."])

    def test_digits_stay_together_inside_a_number(self) -> None:
        self.assertEqual(_texts(["▁1", "0", "0", "0"]), ["1000"])
        self.assertEqual(_texts(["▁of", "▁1", ",", "0", "0", "0"]), ["of", "1,000"])

    def test_letters_after_digits_and_after_punctuation_still_join(self) -> None:
        self.assertEqual(_texts(["▁the", "▁1", "s", "t"]), ["the", "1st"])
        self.assertEqual(_texts(["▁in", ",", "2"]), ["in,2"])

    def test_pieces_without_numbers_join_as_before(self) -> None:
        self.assertEqual(_texts(["▁Blue", "▁Moun", "tain"]), ["Blue", "Mountain"])

    def test_split_keeps_word_times_ordered_and_bounded(self) -> None:
        words = _aligned_words(["▁the", "2", "0"], [0.2, 0.5, 0.7], 1.0)
        self.assertEqual([(word.text, word.start, word.end) for word in words],
                         [("the", 0.2, 0.5), ("20", 0.5, 1.0)])


if __name__ == "__main__":
    unittest.main()
