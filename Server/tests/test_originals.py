"""Only MP3/WAV MIME aliases and bounded URL inference enter Linux decoding."""

from __future__ import annotations

import unittest

from Server.originals import _canonical_audio_type


class OriginalMediaTypeTests(unittest.TestCase):
    def test_normalizes_existing_mp3_and_wav_aliases(self) -> None:
        for value in ("audio/mpeg", "audio/mp3; charset=binary"):
            self.assertEqual(_canonical_audio_type(value, "https://cdn.example.org/show"), "audio/mpeg")
        for value in ("audio/wav", "audio/x-wav", "audio/vnd.wave"):
            self.assertEqual(_canonical_audio_type(value, "https://cdn.example.org/show"), "audio/wav")

    def test_octet_stream_infers_only_trusted_mp3_and_wav_suffixes(self) -> None:
        self.assertEqual(_canonical_audio_type(
            "application/octet-stream", "https://cdn.example.org/episode.MP3?token=synthetic"), "audio/mpeg")
        self.assertEqual(_canonical_audio_type(
            "application/octet-stream", "https://cdn.example.org/episode.wave"), "audio/wav")
        for url in ("https://cdn.example.org/episode.m4a", "https://cdn.example.org/episode.bin"):
            with self.assertRaisesRegex(ValueError, "unsupported_audio_type"):
                _canonical_audio_type("application/octet-stream", url)

    def test_unsupported_container_types_do_not_reach_the_linux_decoder(self) -> None:
        for value in ("audio/x-m4a", "audio/mp4", "audio/aac", "audio/ogg", "audio/flac"):
            with self.assertRaisesRegex(ValueError, "unsupported_audio_type"):
                _canonical_audio_type(value, "https://cdn.example.org/episode.mp3")


if __name__ == "__main__":
    unittest.main(verbosity=2)
