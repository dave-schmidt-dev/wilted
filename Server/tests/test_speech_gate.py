"""Source-only checks for the fixed synthetic speech fixture boundary."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from Server.speech_gate import SpeechGateRejected, _verified_sample


ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "model.lock"


class SyntheticSpeechFixtureTests(unittest.TestCase):
    def test_model_lock_contains_only_the_two_reviewed_synthetic_pcm_variants(self) -> None:
        fixture = json.loads(LOCK.read_text(encoding="utf-8"))["fixture"]
        self.assertEqual(fixture["recipe"], "coastal-weather-blue-mountain-coffee-v1")
        self.assertEqual(fixture["voice"], "Samantha")
        self.assertEqual(fixture["variants"], [
            {"byteCount": 672034, "sha256": "37969569516728ea508ff24a37c1c1caa9c2745be50fccdda6a4cff03e24b11c"},
            {"byteCount": 528988, "sha256": "7655b4fe56da04d1a70459a33f2013a8b48214ed84c0335f49aa5874f8010f55"},
        ])

    def test_arbitrary_pcm_and_sidecar_cannot_replace_a_reviewed_fixture(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-speech-synthetic-") as temporary:
            sample = Path(temporary) / "sample.raw"
            sample.write_bytes(b"\x00\x00" * 64)
            sample.with_name("sample.json").write_text(
                '{"sha256":"untrusted sidecar"}\n', encoding="utf-8"
            )
            with self.assertRaisesRegex(SpeechGateRejected, "pinned_speech_fixture_mismatch"):
                _verified_sample(sample, lock_path=LOCK)

    def test_gate_requires_the_fixed_sample_path_to_be_a_regular_file(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-speech-synthetic-") as temporary:
            root = Path(temporary)
            target = root / "target.raw"
            target.write_bytes(b"\x00\x00" * 64)
            sample = root / "sample.raw"
            sample.symlink_to(target)
            with self.assertRaisesRegex(SpeechGateRejected, "pinned_speech_fixture_missing"):
                _verified_sample(sample, lock_path=LOCK)


if __name__ == "__main__":
    unittest.main()
