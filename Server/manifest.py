"""Canonical, immutable ready-revision document and timeline contract."""

from __future__ import annotations

import hashlib
import json
import math
import re
from typing import Any

from Server.identity import derive_podcast_revision
from Server.outcomes import PreparationOutcome, validate_outcome
from Server.runtime import ENGINE_VERSION, MODEL_ID, MODEL_REVISION, MODEL_SHA256
from Server.label_prompt import PROMPT_VERSION
from Server.timeline import MAX_CUTS, MAX_KEEP_INTERVALS


MANIFEST_VERSION = 1
MAX_MANIFEST_BYTES = 8 * 1024 * 1024
MAX_TRANSCRIPT_ROWS = 100_000
MAX_CHAPTERS = 10_000
MAX_CUE_ID = 100_000
MAX_AUDIO_SECONDS = 12 * 60 * 60
PINNED_FFMPEG_VERSION = "n9.0.2-17-g2a571b6068-20260930"
_PYTHON_VERSION = re.compile(r"3\.12\.\d+\Z")
_HEX = re.compile(r"[0-9a-f]{64}\Z")
_HASH = re.compile(r"sha256:[0-9a-f]{64}\Z")
_SAFE_REASONS = frozenset({
    "ad-removal-off", "ad-free", "switch-off", "no-key", "not-confirmed", "daily-cap",
    "provider-disabled", "provider-key-rejected", "provider-unavailable", "provider-rate-limited",
    "provider-usage-limit", "unusable-answer", "prompt-version-mismatch", "cue-digest-mismatch",
    "key-rejected", "model-unavailable", "command-line-tool-unavailable", "provider-paused",
    "daily-request-cap", "wait-limit", "ad-share-ceiling", "too-many-breaks", "no-programme-audio",
    "unrepresentable-keep-span", "ambiguous-label-delivery", "unsupported-audio-type",
})


def canonical_manifest(value: dict[str, Any]) -> bytes:
    """Serialize one safe manifest without non-finite or duplicate state."""
    try:
        return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False,
                          allow_nan=False).encode("utf-8")
    except (TypeError, ValueError, UnicodeEncodeError, RecursionError) as error:
        raise ValueError("invalid_ready_manifest") from error


def validate_manifest(value: object, *, episode_id: str, policy_version: str,
                      expected_source: dict[str, object],
                      expected_audio: dict[str, object],
                      allow_synthetic_fixture: bool = False,
                      allow_fixture_provider: bool = False) -> tuple[bytes, str]:
    """Bind every field to real pinned bytes, policy and Linux provenance."""
    if not isinstance(value, dict) or set(value) != {
        "manifestVersion", "episodeID", "revisionID", "policyVersion", "testFixture", "source", "audio",
        "durationSeconds", "transcript", "chapters", "timeline", "outcome", "provenance",
    }:
        raise ValueError("invalid_ready_manifest")
    if (type(value["manifestVersion"]) is not int or value["manifestVersion"] != MANIFEST_VERSION
            or type(value["testFixture"]) is not bool or value["episodeID"] != episode_id
            or value["policyVersion"] != policy_version):
        raise ValueError("manifest_identity_mismatch")
    if value["testFixture"] and not allow_synthetic_fixture:
        raise ValueError("synthetic_manifest_not_publishable")
    source = _exact_object(value["source"], {"sha256", "byteCount", "etag"})
    audio = _exact_object(value["audio"], {"sha256", "byteCount", "mediaType", "durationSeconds"})
    if source != expected_source or audio != expected_audio:
        raise ValueError("manifest_artifact_binding_mismatch")
    if (not isinstance(source["sha256"], str) or _HASH.fullmatch(source["sha256"]) is None
            or type(source["byteCount"]) is not int or not 0 < source["byteCount"] <= 250 * 1024 * 1024
            or not _valid_etag(source["etag"])):
        raise ValueError("invalid_manifest_source")
    if (not isinstance(audio["sha256"], str) or _HEX.fullmatch(audio["sha256"]) is None
            or type(audio["byteCount"]) is not int or not 0 < audio["byteCount"] <= 250 * 1024 * 1024
            or audio["mediaType"] != "audio/mpeg"):
        raise ValueError("invalid_manifest_audio")
    audio_duration = _finite_number(audio["durationSeconds"])
    source_duration = _finite_number(value["durationSeconds"])
    if (audio_duration <= 0 or source_duration <= 0
            or audio_duration >= MAX_AUDIO_SECONDS or source_duration >= MAX_AUDIO_SECONDS):
        raise ValueError("invalid_manifest_duration")
    expected_revision = derive_podcast_revision(episode_id, "sha256:" + audio["sha256"])
    if value["revisionID"] != expected_revision:
        raise ValueError("manifest_revision_mismatch")
    transcript = value["transcript"]
    chapters = value["chapters"]
    if (not isinstance(transcript, list) or not transcript or len(transcript) > MAX_TRANSCRIPT_ROWS
            or not isinstance(chapters, list) or len(chapters) > MAX_CHAPTERS):
        raise ValueError("invalid_manifest_timing")
    _validate_transcript(transcript, audio_duration)
    _validate_chapters(chapters, audio_duration)
    timeline = _exact_object(value["timeline"], {
        "durationSeconds", "outcome", "reason", "cuts", "keeps", "removedSeconds", "renderedDurationSeconds",
    })
    if (type(timeline["outcome"]) is not str
            or _finite_number(timeline["durationSeconds"]) != source_duration
            or timeline["outcome"] not in {"complete", "disabled", "indeterminate"}
            or (timeline["reason"] is not None
                and (type(timeline["reason"]) is not str or timeline["reason"] not in _SAFE_REASONS))):
        raise ValueError("invalid_manifest_timeline")
    cuts = _validate_cuts(timeline["cuts"], source_duration)
    keeps = _validate_keeps(timeline["keeps"], source_duration)
    removed = sum(end - start for start, end in cuts)
    rendered = sum(end - start for start, end in keeps)
    if (not keeps or abs(_finite_number(timeline["removedSeconds"]) - removed) > 0.002
            or abs(_finite_number(timeline["renderedDurationSeconds"]) - rendered) > 0.002
            or abs(rendered - audio_duration) > 0.2):
        raise ValueError("manifest_timeline_duration_mismatch")
    if timeline["outcome"] != "complete" and cuts:
        raise ValueError("noncomplete_manifest_has_cuts")
    _validate_complement(cuts, keeps, source_duration)
    outcome = _validate_outcome_value(value["outcome"])
    if (outcome["reason"] != timeline["reason"]
            or outcome["status"] != ("complete" if timeline["outcome"] == "complete"
                                     else "disabled" if timeline["outcome"] == "disabled"
                                     else "indeterminate")
            or outcome["original_kept"] != (not cuts)):
        raise ValueError("manifest_outcome_timeline_mismatch")
    if timeline["outcome"] == "complete" and timeline["reason"] is not None:
        raise ValueError("complete_manifest_has_skip_reason")
    removed_share = sum(end - start for start, end in cuts) / source_duration
    if removed_share > 0.60:
        raise ValueError("manifest_ad_share_exceeded")
    _validate_labels(outcome, source_duration, cuts)
    if outcome["status"] == "disabled" and (outcome["labels"] or outcome["breaks_rejected"]):
        raise ValueError("disabled_manifest_has_labels")
    provenance = _exact_object(value["provenance"], {
        "runtime", "runtimeFingerprint", "policyVersion", "labelProvider", "labelModel",
    })
    if (provenance["policyVersion"] != policy_version
            or type(provenance["labelProvider"]) is not str
            or provenance["labelProvider"] not in {"disabled", "fixture"}):
        raise ValueError("manifest_provenance_mismatch")
    if provenance["labelProvider"] == "fixture" and not allow_fixture_provider:
        raise ValueError("fixture_provider_provenance_mismatch")
    expected_model = "none" if provenance["labelProvider"] == "disabled" else "synthetic-label-v1"
    if provenance["labelModel"] != expected_model:
        raise ValueError("manifest_provider_mismatch")
    _validate_runtime(provenance["runtime"], provenance["runtimeFingerprint"], fixture=value["testFixture"])
    if provenance["labelProvider"] == "disabled" and cuts:
        raise ValueError("disabled_provider_manifest_has_cuts")
    encoded = canonical_manifest(value)
    if len(encoded) > MAX_MANIFEST_BYTES:
        raise ValueError("manifest_size_limit")
    return encoded, hashlib.sha256(encoded).hexdigest()


def _validate_runtime(runtime_value: object, fingerprint: object, *, fixture: bool) -> None:
    runtime = _exact_object(runtime_value, {
        "engineVersion", "architecture", "pythonVersion", "sherpaOnnxVersion", "numpyVersion",
        "ffmpegVersion", "modelID", "modelRevision", "modelSHA256", "promptVersion",
    })
    if fixture:
        if runtime["engineVersion"] != "synthetic-renderer-fixture-v1":
            raise ValueError("invalid_fixture_provenance")
        if runtime["modelSHA256"] != {}:
            raise ValueError("invalid_fixture_provenance")
    else:
        if (runtime["engineVersion"] != ENGINE_VERSION or runtime["architecture"] != "x86_64"
                or not isinstance(runtime["pythonVersion"], str)
                or _PYTHON_VERSION.fullmatch(runtime["pythonVersion"]) is None
                or runtime["sherpaOnnxVersion"] != "2.0.4" or runtime["numpyVersion"] != "2.5.5"
                or runtime["modelID"] != MODEL_ID or runtime["modelRevision"] != MODEL_REVISION
                or runtime["modelSHA256"] != MODEL_SHA256 or runtime["promptVersion"] != PROMPT_VERSION
                or runtime["ffmpegVersion"] != PINNED_FFMPEG_VERSION):
            raise ValueError("invalid_linux_runtime_provenance")
    encoded = json.dumps(runtime, sort_keys=True, separators=(",", ":"),
                         ensure_ascii=False, allow_nan=False).encode("utf-8")
    actual = "sha256:" + hashlib.sha256(encoded).hexdigest()
    if fingerprint != actual:
        raise ValueError("runtime_fingerprint_mismatch")


def _validate_transcript(rows: list, duration: float) -> None:
    try:
        size = sum(len(json.dumps(row, ensure_ascii=False, allow_nan=False)) for row in rows)
    except (TypeError, ValueError, RecursionError):
        raise ValueError("invalid_transcript_row") from None
    if size > MAX_MANIFEST_BYTES:
        raise ValueError("transcript_size_limit")
    previous = -1.0
    for row in rows:
        if not isinstance(row, dict) or set(row) - {"startSeconds", "endSeconds", "text", "speaker"}:
            raise ValueError("invalid_transcript_row")
        start, end = _finite_number(row.get("startSeconds")), _finite_number(row.get("endSeconds"))
        try:
            text_size = len(row["text"].encode("utf-8")) if isinstance(row.get("text"), str) else 0
        except UnicodeEncodeError:
            raise ValueError("invalid_transcript_row") from None
        if (not isinstance(row.get("text"), str) or not row["text"].strip() or text_size > 16_384
                or start < 0 or start >= end or end > duration + 0.2 or start < previous):
            raise ValueError("invalid_transcript_row")
        if "speaker" in row and (not isinstance(row["speaker"], str) or len(row["speaker"]) > 256):
            raise ValueError("invalid_transcript_row")
        previous = start


def _validate_chapters(rows: list, duration: float) -> None:
    previous = -1.0
    for row in rows:
        if not isinstance(row, dict) or set(row) - {"startSeconds", "title", "chapterID"}:
            raise ValueError("invalid_chapter_row")
        start = _finite_number(row.get("startSeconds"))
        try:
            title_size = len(row["title"].encode("utf-8")) if isinstance(row.get("title"), str) else 0
        except UnicodeEncodeError:
            raise ValueError("invalid_chapter_row") from None
        if (start < 0 or start >= duration or start < previous
                or not isinstance(row.get("title"), str) or not row["title"].strip()
                or title_size > 4096):
            raise ValueError("invalid_chapter_row")
        if "chapterID" in row and (not isinstance(row["chapterID"], str) or len(row["chapterID"]) > 256):
            raise ValueError("invalid_chapter_row")
        previous = start


def _validate_cuts(value: object, duration: float) -> list[tuple[float, float]]:
    if not isinstance(value, list) or len(value) > MAX_CUTS:
        raise ValueError("invalid_cut_map")
    result: list[tuple[float, float]] = []
    previous = 0.0
    for raw in value:
        if not isinstance(raw, list) or len(raw) != 2:
            raise ValueError("invalid_cut_map")
        start, end = _finite_number(raw[0]), _finite_number(raw[1])
        if start < previous or start < 0 or start >= end or end > duration:
            raise ValueError("invalid_cut_map")
        result.append((start, end))
        previous = end
    return result


def _validate_keeps(value: object, duration: float) -> list[tuple[float, float]]:
    if not isinstance(value, list) or not 1 <= len(value) <= MAX_KEEP_INTERVALS:
        raise ValueError("invalid_keep_map")
    result: list[tuple[float, float]] = []
    previous_source = 0.0
    expected_output = 0.0
    for raw in value:
        row = _exact_object(raw, {"startSeconds", "endSeconds", "outputStartSeconds"})
        start, end = _finite_number(row["startSeconds"]), _finite_number(row["endSeconds"])
        output = _finite_number(row["outputStartSeconds"])
        if (start < previous_source or start < 0 or start >= end or end > duration
                or output < 0 or abs(output - round(expected_output, 3)) > 0.001):
            raise ValueError("invalid_keep_map")
        result.append((start, end))
        previous_source = end
        expected_output += end - start
    return result


def _validate_complement(cuts: list[tuple[float, float]], keeps: list[tuple[float, float]],
                         duration: float) -> None:
    cursor = 0.0
    expected: list[tuple[float, float]] = []
    for start, end in cuts:
        if start > cursor:
            expected.append((cursor, start))
        cursor = end
    if cursor < duration:
        expected.append((cursor, duration))
    if len(expected) != len(keeps) or any(
            abs(start_a - start_b) > 0.002 or abs(end_a - end_b) > 0.002
            for (start_a, end_a), (start_b, end_b) in zip(expected, keeps)):
        raise ValueError("cut_keep_complement_mismatch")


def _validate_outcome_value(value: object) -> dict[str, Any]:
    if not isinstance(value, dict) or set(value) != {
        "status", "reason", "breaks_proposed", "breaks_accepted", "breaks_rejected", "labels",
        "breaks_cut", "original_kept", "warnings",
    }:
        raise ValueError("invalid_manifest_outcome")
    if (type(value["status"]) is not str or value["status"] not in {"complete", "disabled", "indeterminate"}
            or (value["reason"] is not None and type(value["reason"]) is not str)
            or any(type(value[name]) is not int or value[name] < 0 for name in (
                "breaks_proposed", "breaks_accepted", "breaks_cut"))
            or any(value[name] > MAX_TRANSCRIPT_ROWS for name in (
                "breaks_proposed", "breaks_accepted", "breaks_cut"))
            or type(value["original_kept"]) is not bool
            or not isinstance(value["breaks_rejected"], (list, tuple))
            or not isinstance(value["labels"], (list, tuple))
            or not isinstance(value["warnings"], (list, tuple))
            or any(type(item) is not str or not item for item in value["warnings"])
            or len(value["breaks_rejected"]) > MAX_TRANSCRIPT_ROWS
            or len(value["labels"]) > MAX_TRANSCRIPT_ROWS
            or len(value["warnings"]) > 128):
        raise ValueError("invalid_manifest_outcome")
    # Reuse the single outcome validator rather than maintaining two policies.
    outcome = PreparationOutcome(
        value["status"], value["reason"], value["breaks_proposed"], value["breaks_accepted"],
        tuple(value["breaks_rejected"]), tuple(value["labels"]), value["breaks_cut"],
        value["original_kept"], tuple(value["warnings"]))
    validate_outcome(outcome)
    return {**value, "breaks_rejected": list(value["breaks_rejected"]),
            "labels": list(value["labels"]), "warnings": list(value["warnings"])}


def _validate_labels(outcome: dict[str, Any], duration: float,
                     cuts: list[tuple[float, float]]) -> None:
    labels = outcome["labels"]
    if not isinstance(labels, list) or len(labels) != outcome["breaks_accepted"]:
        raise ValueError("invalid_manifest_labels")
    cut_labels = 0
    for label in labels:
        if not isinstance(label, dict) or set(label) != {
            "startSegment", "endSegment", "startSeconds", "endSeconds", "kind", "label", "disposition", "reason",
        }:
            raise ValueError("invalid_manifest_labels")
        start, end = _finite_number(label["startSeconds"]), _finite_number(label["endSeconds"])
        if (type(label["startSegment"]) is not int or type(label["endSegment"]) is not int
                or label["startSegment"] < 0 or label["endSegment"] < label["startSegment"]
                or label["endSegment"] > MAX_CUE_ID
                or start < 0 or start >= end or end > duration or end - start > 600.0
                or type(label["kind"]) is not str or type(label["label"]) is not str
                or type(label["disposition"]) is not str
                or label["kind"] not in {"sponsor", "network-promo", "house-promo"}
                or label["label"] not in {"must-cut", "acceptable-cut"}
                or label["disposition"] not in {"cut", "kept"}
                or (label["reason"] is not None
                    and (type(label["reason"]) is not str or label["reason"] not in _SAFE_REASONS))):
            raise ValueError("invalid_manifest_labels")
        if label["disposition"] == "cut":
            cut_labels += 1
            if label["label"] != "must-cut" or label["reason"] is not None:
                raise ValueError("acceptable_break_was_cut")
    rejected = outcome["breaks_rejected"]
    if not isinstance(rejected, list):
        raise ValueError("invalid_manifest_rejections")
    for row in rejected:
        if not isinstance(row, dict) or set(row) != {"startSegment", "endSegment", "reason"}:
            raise ValueError("invalid_manifest_rejections")
        valid_index = lambda index: index is None or (
            type(index) is int and -(2**63) <= index < 2**63)
        if (not valid_index(row["startSegment"]) or not valid_index(row["endSegment"])
                or type(row["reason"]) is not str
                or row["reason"] not in {"unknown cue ID", "inverted range", "longer than 600 s",
                                          "outside the episode", "unknown kind or label"}):
            raise ValueError("invalid_manifest_rejections")
        if row["reason"] == "inverted range":
            if (type(row["startSegment"]) is not int or type(row["endSegment"]) is not int
                    or row["endSegment"] >= row["startSegment"]):
                raise ValueError("invalid_manifest_rejections")
        elif row["reason"] != "unknown cue ID" and (
                row["startSegment"] is None or row["endSegment"] is None
                or row["startSegment"] < 0 or row["endSegment"] > MAX_CUE_ID):
            raise ValueError("invalid_manifest_rejections")
    if cut_labels != outcome["breaks_cut"]:
        raise ValueError("manifest_cut_count_mismatch")
    if cuts and "ad-share-ceiling" in outcome["warnings"]:
        raise ValueError("cut_manifest_has_ad_share_warning")
    expected = _merge_intervals([(row["startSeconds"], row["endSeconds"])
                                 for row in labels if row["disposition"] == "cut"], duration)
    if len(expected) != len(cuts) or any(
            abs(left_a - left_b) > 0.002 or abs(right_a - right_b) > 0.002
            for (left_a, right_a), (left_b, right_b) in zip(expected, cuts)):
        raise ValueError("manifest_label_cut_mismatch")


def _merge_intervals(values: list[tuple[float, float]], duration: float) -> list[tuple[float, float]]:
    result: list[tuple[float, float]] = []
    for start, end in sorted(values):
        if result and start - result[-1][1] < 0.01:
            result[-1] = result[-1][0], max(result[-1][1], end)
        else:
            result.append((start, end))
    if result and 0 < result[0][0] < 0.01:
        result[0] = 0.0, result[0][1]
    if result and 0 < duration - result[-1][1] < 0.01:
        result[-1] = result[-1][0], duration
    return result


def _exact_object(value: object, keys: set[str]) -> dict[str, Any]:
    if not isinstance(value, dict) or set(value) != keys:
        raise ValueError("invalid_manifest_object")
    return value


def _finite_number(value: object) -> float:
    if type(value) is int:
        if value.bit_length() > 52 or abs(value) > 1_000_000_000_000_000:
            raise ValueError("invalid_manifest_number")
        return float(value)
    if type(value) is not float or not math.isfinite(value):
        raise ValueError("invalid_manifest_number")
    return value


def _valid_etag(value: object) -> bool:
    return value is None or (isinstance(value, str) and len(value) <= 256
                             and all(ord(character) >= 0x20 and ord(character) != 0x7f for character in value))
