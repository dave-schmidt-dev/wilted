"""Published-ready manifest shape and provenance rejection coverage."""

from __future__ import annotations

import copy
import hashlib
import json
import unittest

from Server.identity import derive_podcast_revision
from Server.manifest import PINNED_FFMPEG_VERSION, canonical_manifest, validate_manifest
from Server.runtime import ENGINE_VERSION, MODEL_ID, MODEL_REVISION, MODEL_SHA256
from Server.label_prompt import PROMPT_VERSION


class ManifestValidationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = {"sha256": "sha256:" + "1" * 64, "byteCount": 100, "etag": "source-etag"}
        self.audio_hash = "2" * 64
        self.audio = {"sha256": self.audio_hash, "byteCount": 200, "mediaType": "audio/mpeg",
                      "durationSeconds": 91.0}
        runtime = {
            "engineVersion": ENGINE_VERSION, "architecture": "x86_64", "pythonVersion": "3.12.5",
            "sherpaOnnxVersion": "2.0.4", "numpyVersion": "2.5.5",
            "ffmpegVersion": PINNED_FFMPEG_VERSION, "modelID": MODEL_ID,
            "modelRevision": MODEL_REVISION, "modelSHA256": MODEL_SHA256,
            "promptVersion": PROMPT_VERSION,
        }
        self.value = {
            "manifestVersion": 1, "episodeID": "episode-1",
            "revisionID": derive_podcast_revision("episode-1", "sha256:" + self.audio_hash),
            "policyVersion": "policy-v1", "testFixture": False,
            "source": copy.deepcopy(self.source), "audio": copy.deepcopy(self.audio),
            "durationSeconds": 91.0,
            "transcript": [{"startSeconds": 1.0, "endSeconds": 5.0, "text": "Blue Mountain Coffee."}],
            "chapters": [{"startSeconds": 1.0, "title": "Opening", "chapterID": "chapter-1"}],
            "timeline": {"durationSeconds": 91.0, "outcome": "complete", "reason": None,
                         "cuts": [], "keeps": [{"startSeconds": 0.0, "endSeconds": 91.0,
                                                   "outputStartSeconds": 0.0}],
                         "removedSeconds": 0.0, "renderedDurationSeconds": 91.0},
            "outcome": {"status": "complete", "reason": None, "breaks_proposed": 0,
                        "breaks_accepted": 0, "breaks_rejected": [], "labels": [],
                        "breaks_cut": 0, "original_kept": True, "warnings": []},
            "provenance": {"runtime": runtime,
                           "runtimeFingerprint": "sha256:" + hashlib.sha256(
                               json.dumps(runtime, sort_keys=True, separators=(",", ":"),
                                          ensure_ascii=False, allow_nan=False).encode("utf-8")).hexdigest(),
                           "policyVersion": "policy-v1", "labelProvider": "disabled", "labelModel": "none"},
        }

    def assert_rejected(self, value: object, *, allow_fixture: bool = False,
                        expected_audio: dict | None = None) -> None:
        with self.assertRaises(ValueError):
            validate_manifest(value, episode_id="episode-1", policy_version="policy-v1",
                              expected_source=self.source,
                              expected_audio=expected_audio or self.audio,
                              allow_synthetic_fixture=allow_fixture,
                              allow_fixture_provider=True)

    def cut_value(self) -> dict:
        value = copy.deepcopy(self.value)
        value["audio"]["durationSeconds"] = 81.0
        value["timeline"].update(
            cuts=[[10.0, 20.0]],
            keeps=[{"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0},
                   {"startSeconds": 20.0, "endSeconds": 91.0, "outputStartSeconds": 10.0}],
            removedSeconds=10.0, renderedDurationSeconds=81.0,
        )
        value["outcome"].update(
            breaks_proposed=1, breaks_accepted=1,
            labels=[{"startSegment": 0, "endSegment": 1, "startSeconds": 10.0, "endSeconds": 20.0,
                     "kind": "sponsor", "label": "must-cut", "disposition": "cut", "reason": None}],
            breaks_cut=1, original_kept=False,
        )
        value["provenance"]["labelProvider"] = "fixture"
        value["provenance"]["labelModel"] = "synthetic-label-v1"
        value["testFixture"] = False
        return value

    def test_valid_positive_control_is_canonical(self) -> None:
        encoded, digest = validate_manifest(self.value, episode_id="episode-1", policy_version="policy-v1",
                                            expected_source=self.source, expected_audio=self.audio)
        self.assertEqual(encoded, canonical_manifest(self.value))
        self.assertEqual(digest, hashlib.sha256(encoded).hexdigest())

    def test_valid_linux_render_with_explicit_fixture_labels(self) -> None:
        value = self.cut_value()
        encoded, digest = validate_manifest(
            value, episode_id="episode-1", policy_version="policy-v1",
            expected_source=self.source, expected_audio=value["audio"],
            allow_fixture_provider=True,
        )
        self.assertEqual(digest, hashlib.sha256(encoded).hexdigest())

    def test_sample_exact_uncut_and_tail_cut_endpoints_remain_strict(self) -> None:
        duration = (2_852_160 + 15) / 16_000
        uncut = copy.deepcopy(self.value)
        uncut["durationSeconds"] = duration
        uncut["audio"]["durationSeconds"] = duration
        uncut["timeline"].update(durationSeconds=duration, renderedDurationSeconds=duration)
        uncut["timeline"]["keeps"][0]["endSeconds"] = duration
        validate_manifest(uncut, episode_id="episode-1", policy_version="policy-v1",
                          expected_source=self.source, expected_audio=uncut["audio"])

        rounded_uncut = copy.deepcopy(uncut)
        rounded_uncut["timeline"]["keeps"][0]["endSeconds"] = round(duration, 3)
        self.assert_rejected(rounded_uncut, expected_audio=rounded_uncut["audio"])

        tail_cut = self.cut_value()
        tail_cut["durationSeconds"] = duration
        tail_cut["audio"]["durationSeconds"] = 170.0
        tail_cut["timeline"].update(
            durationSeconds=duration, cuts=[[170.0, duration]],
            keeps=[{"startSeconds": 0.0, "endSeconds": 170.0, "outputStartSeconds": 0.0}],
            removedSeconds=duration - 170.0, renderedDurationSeconds=170.0,
        )
        tail_cut["outcome"]["labels"][0].update(startSeconds=170.0, endSeconds=duration)
        validate_manifest(tail_cut, episode_id="episode-1", policy_version="policy-v1",
                          expected_source=self.source, expected_audio=tail_cut["audio"],
                          allow_fixture_provider=True)

        rounded_cut = copy.deepcopy(tail_cut)
        rounded_cut["timeline"]["cuts"][0][1] = round(duration, 3)
        self.assert_rejected(rounded_cut, expected_audio=rounded_cut["audio"])

    def test_rejected_neighboring_rows_preserve_safe_noncanonical_ids(self) -> None:
        for rejection in (
            {"startSegment": -3, "endSegment": -4, "reason": "inverted range"},
            {"startSegment": None, "endSegment": 1_000_000, "reason": "unknown cue ID"},
        ):
            value = self.cut_value()
            value["outcome"]["breaks_proposed"] = 2
            value["outcome"]["breaks_rejected"] = [rejection]
            encoded, _digest = validate_manifest(
                value, episode_id="episode-1", policy_version="policy-v1",
                expected_source=self.source, expected_audio=value["audio"],
                allow_fixture_provider=True,
            )
            self.assertTrue(encoded)

    def test_requires_transcript_and_exact_artifact_claims(self) -> None:
        value = copy.deepcopy(self.value)
        value["transcript"] = []
        self.assert_rejected(value)
        value = copy.deepcopy(self.value)
        value["source"]["byteCount"] += 1
        self.assert_rejected(value)
        value = copy.deepcopy(self.value)
        value["audio"]["byteCount"] += 1
        self.assert_rejected(value)
        value = copy.deepcopy(self.value)
        value["transcript"][0]["text"] = " \t\n"
        self.assert_rejected(value)
        value = copy.deepcopy(self.value)
        value["chapters"][0]["title"] = "  "
        self.assert_rejected(value)

    def test_malformed_outcome_and_unbounded_values_fail_closed(self) -> None:
        for path, replacement in (("breaks_rejected", None), ("reason", ["bad"]),
                                  ("warnings", [""])):
            value = copy.deepcopy(self.value)
            value["outcome"][path] = replacement
            self.assert_rejected(value)
        value = copy.deepcopy(self.value)
        value["durationSeconds"] = 10 ** 501
        self.assert_rejected(value)

    def test_disabled_or_indeterminate_timeline_cannot_publish_cut_audio(self) -> None:
        value = self.cut_value()
        value["timeline"].update(
            outcome="disabled", reason="ad-removal-off", cuts=[[10.0, 20.0]],
            keeps=[{"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0},
                   {"startSeconds": 20.0, "endSeconds": 91.0, "outputStartSeconds": 10.0}],
            removedSeconds=10.0, renderedDurationSeconds=81.0,
        )
        self.assert_rejected(value, allow_fixture=True, expected_audio=value["audio"])

    def test_cut_proof_caps_share_and_rejects_contradictory_skip_reasons(self) -> None:
        value = self.cut_value()
        value["timeline"]["reason"] = "ad-free"
        value["outcome"]["reason"] = "ad-free"
        self.assert_rejected(value, allow_fixture=True, expected_audio=value["audio"])

        value = self.cut_value()
        value["timeline"]["reason"] = "provider-disabled"
        value["outcome"]["reason"] = "provider-disabled"
        self.assert_rejected(value, allow_fixture=True, expected_audio=value["audio"])

        value = self.cut_value()
        value["timeline"]["cuts"] = [[10.0, 70.0]]
        value["timeline"]["keeps"] = [
            {"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0},
            {"startSeconds": 70.0, "endSeconds": 91.0, "outputStartSeconds": 10.0},
        ]
        value["timeline"]["removedSeconds"] = 60.0
        value["timeline"]["renderedDurationSeconds"] = 31.0
        value["timeline"]["cuts"] = [[10.0, 70.1]]
        value["timeline"]["keeps"][1].update(startSeconds=70.1, outputStartSeconds=10.0)
        value["timeline"]["removedSeconds"] = 60.1
        value["timeline"]["renderedDurationSeconds"] = 30.9
        value["audio"]["durationSeconds"] = 30.9
        value["outcome"]["labels"][0].update(endSeconds=70.1, reason=None)
        self.assert_rejected(value, allow_fixture=True, expected_audio=value["audio"])

    def test_ad_share_warning_cannot_coexist_with_a_cut(self) -> None:
        value = self.cut_value()
        value["timeline"]["cuts"] = [[10.0, 30.0]]
        value["timeline"]["keeps"] = [
            {"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0},
            {"startSeconds": 30.0, "endSeconds": 91.0, "outputStartSeconds": 10.0},
        ]
        value["timeline"]["removedSeconds"] = 20.0
        value["timeline"]["renderedDurationSeconds"] = 71.0
        value["audio"]["durationSeconds"] = 71.0
        value["outcome"]["labels"][0].update(endSeconds=30.0)
        value["outcome"]["warnings"] = ["ad-share-ceiling"]
        self.assert_rejected(value, allow_fixture=True, expected_audio=value["audio"])

    def test_accepted_breaks_are_bounded(self) -> None:
        value = self.cut_value()
        value["durationSeconds"] = 1200.0
        value["timeline"]["durationSeconds"] = 1200.0
        value["timeline"]["cuts"] = [[10.0, 611.0]]
        value["timeline"]["keeps"] = [
            {"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0},
            {"startSeconds": 611.0, "endSeconds": 1200.0, "outputStartSeconds": 10.0},
        ]
        value["timeline"]["removedSeconds"] = 601.0
        value["timeline"]["renderedDurationSeconds"] = 599.0
        value["audio"]["durationSeconds"] = 599.0
        value["outcome"]["labels"][0].update(endSeconds=611.0)
        self.assert_rejected(value, allow_fixture=True, expected_audio=value["audio"])

    def test_provenance_requires_exact_runtime_versions(self) -> None:
        for key, bad_value in (("pythonVersion", "3.12.other"),
                               ("ffmpegVersion", "n9.unapproved")):
            value = copy.deepcopy(self.value)
            runtime = value["provenance"]["runtime"]
            runtime[key] = bad_value
            value["provenance"]["runtimeFingerprint"] = "sha256:" + hashlib.sha256(
                json.dumps(runtime, sort_keys=True, separators=(",", ":"),
                           ensure_ascii=False, allow_nan=False).encode("utf-8")).hexdigest()
            self.assert_rejected(value)


if __name__ == "__main__":
    unittest.main(verbosity=2)
