#!/usr/bin/env python3
"""Prepare one downloaded podcast episode: transcript, labelled ad cut, silence trim.

This is the bridge to Wilted's project-owned Python runtime: the process
boundary the native app talks to.

Protocol, deliberately narrow:

  stdin   one JSON request object, then EOF
  stderr  newline-delimited JSON progress records, one per line
  stdout  one JSON response object

The worker performs no network access. The caller fetches the published
transcript and passes it in as text. The Swift caller enforces HTTPS, size
caps and redirect rules.

Run it with the generated project-local environment and source tree:

    PYTHONPATH=Producer/Runtime/src Producer/Runtime/.venv/bin/python wilted_pipeline.py
"""

from __future__ import annotations

import contextlib
import difflib
import errno
import fcntl
import faulthandler
import html
import json
import logging
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import unicodedata
from collections.abc import Sequence
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path

from wilted_worker import constants as _worker_constants
from wilted_worker import cloud_transcript as _worker_cloud_transcript
from wilted_worker import cohere_timing as _worker_cohere_timing
from wilted_worker import cue_timing as _worker_cue_timing
from wilted_worker import cut_support as _worker_cut_support
from wilted_worker import glossary as _worker_glossary
from wilted_worker import labelled_outcome as _worker_labelled_outcome
from wilted_worker import loudness as _worker_loudness
from wilted_worker import labeller_cues as _worker_labeller_cues
from wilted_worker import reporting as _worker_reporting
from wilted_worker import silence_trim as _worker_silence_trim
from wilted_worker import transcript_sources as _worker_transcript_sources
from wilted_worker.constants import (
    ALIGNED_STT_CACHE_MAXIMUM_ENTRIES,
    ALIGNED_STT_CLOUD_MODEL,
    ALIGNED_STT_COHERE_MODEL,
    ALIGNED_STT_COHERE_REVISION,
    ALIGNED_STT_INT8_MODEL,
    ALIGNED_STT_MODEL,
    ALIGNED_STT_MODELS,
    ALIGNED_STT_PREVIOUS_MODEL,
    CUT_TOOLS,
    PROTOCOL_VERSION,
    TIMED_MEDIA_TYPES,
)
from wilted_worker.cue_timing import (
    build_effective_cut_map,
    build_keep_map,
    cues_to_text,
    effective_removed_intervals,
    in_time_order,
    probe_duration,
    remap_cues,
    segments_to_cues,
    serialize_keep_map,
    validate_aligned_segments,
)
from wilted_worker.cut_support import preflight_cut_tools
from wilted_worker.glossary import polish_with_notes
from wilted_worker.reporting import (
    ForwardedWarnings,
    WorkerError,
    progress,
)
from wilted_worker.transcript_sources import (
    _aligned_cache_directory,
    _aligned_cache_path,
    _load_cached_aligned_segments,
    _store_cached_aligned_segments,
    parse_published_transcript,
    published_transcript_matches_audio,
)

# time.monotonic() when this worker process started its job; main() records it before any
# stage runs. The speech wait deadline counts from here, not from when speech-to-text starts.
_worker_started_at: float | None = None
_PIPELINE_TIMEOUT_DEFAULT_S = 7200.0
_WORKER_DEADLINE_RESERVE_S = 120.0


def _worker_deadline() -> float:
    """Absolute monotonic time by which the worker must finish its own recovery work.

    Swift kills the worker at ``WILTED_PIPELINE_TIMEOUT_S`` (7200 s if absent); the
    reserve leaves room to return a typed failure first.

    The 7200 s default matches the Swift default (``Configuration.timeout`` in
    SubprocessPodcastPipelineRunner.swift). Swift enforces its configured timeout,
    not the environment, so a non-default Swift timeout is only honoured here once
    the runner exports it as ``WILTED_PIPELINE_TIMEOUT_S``; that export is a later
    Swift task.
    """
    try:
        total = float(os.environ.get("WILTED_PIPELINE_TIMEOUT_S") or _PIPELINE_TIMEOUT_DEFAULT_S)
    except ValueError:
        total = _PIPELINE_TIMEOUT_DEFAULT_S
    if total <= 0:
        total = _PIPELINE_TIMEOUT_DEFAULT_S
    started = _worker_started_at if _worker_started_at is not None else time.monotonic()
    return started + max(0.0, total - _WORKER_DEADLINE_RESERVE_S)


def run(request: dict) -> dict:
    if request.get("operation") == "summary":
        from wilted_worker.transcript_summary import run_summary, summary_request_id
        with _worker_reporting.summary_scope(summary_request_id(request)):
            return run_summary(request)
    if request.get("operation") == "correctTranscript":
        from wilted_worker.transcript_correction import correction_request_id, run_correction
        with _worker_reporting.correction_scope(correction_request_id(request)):
            return run_correction(request)
    audio_path = Path(request["audioPath"])
    if not audio_path.exists():
        raise WorkerError("audio-missing", f"no audio at {audio_path}")
    requested_version = request.get("protocolVersion")
    if requested_version is not None and requested_version != PROTOCOL_VERSION:
        raise WorkerError("protocol-version-unsupported", f"expected protocolVersion {PROTOCOL_VERSION}")

    transcript_policy = request.get("transcriptPolicy")
    if transcript_policy is None:
        # Protocol-v1 callers predate explicit snapshots. Preserve their
        # published-first ordering and their existing STT switch exactly.
        allow_published_transcript = True
        allow_speech_to_text = request.get("allowSpeechToText", True)
    elif transcript_policy == "bestAvailable":
        allow_published_transcript = True
        allow_speech_to_text = True
    elif transcript_policy == "alwaysTranscribe":
        allow_published_transcript = False
        allow_speech_to_text = True
    elif transcript_policy == "noLocalSTT":
        allow_published_transcript = True
        allow_speech_to_text = False
    else:
        raise WorkerError("invalid-request", f"unknown transcriptPolicy: {transcript_policy}")

    ad_stage = request.get("adStage")
    if ad_stage is not None and ad_stage not in ("transcript", "cut"):
        raise WorkerError("invalid-request", f"unknown adStage: {ad_stage}")
    remove_ads = True if ad_stage == "cut" else request.get("removeAds", True)
    if ad_stage == "transcript":
        remove_ads = False
    if remove_ads and ad_stage not in ("transcript", "cut"):
        raise WorkerError("invalid-request", "local ad finding was removed")
    need_aligned = remove_ads or ad_stage == "transcript"
    if need_aligned and requested_version != PROTOCOL_VERSION:
        raise WorkerError("protocol-version-required", f"ad removal requires protocolVersion {PROTOCOL_VERSION}")
    if need_aligned and transcript_policy == "noLocalSTT":
        raise WorkerError("aligned-stt-required", "ad removal requires audio-aligned Parakeet timing; noLocalSTT forbids it")
    if ad_stage == "cut":
        if not isinstance(request.get("labelledBreaks"), list):
            raise WorkerError("invalid-request", "cut stage requires labelledBreaks")
        if not isinstance(request.get("labellerCuesDigest"), str) or not request["labellerCuesDigest"]:
            raise WorkerError("invalid-request", "cut stage requires labellerCuesDigest")
    if remove_ads:
        if "outputPath" not in request:
            raise WorkerError("cut-output-missing", "ad removal requires a distinct outputPath")
        if Path(request["outputPath"]).resolve() == audio_path.resolve():
            raise WorkerError("cut-output-alias", "prepared output must not alias the downloaded audio")
        _worker_cut_support.preflight_cut_tools()
    if need_aligned:
        requested_model = request.get("alignedTranscriptModel", ALIGNED_STT_MODEL)
        if requested_model == ALIGNED_STT_PREVIOUS_MODEL:
            _worker_reporting.progress("transcript.stt.model.substituted", f"{requested_model} -> {ALIGNED_STT_MODEL}")
        elif requested_model not in ALIGNED_STT_MODELS:
            raise WorkerError(
                "aligned-stt-model-required",
                "audio-aligned transcription requires "
                f"{ALIGNED_STT_MODEL}, {ALIGNED_STT_INT8_MODEL}, {ALIGNED_STT_COHERE_MODEL} or {ALIGNED_STT_CLOUD_MODEL}",
            )
        elif requested_model == ALIGNED_STT_INT8_MODEL:
            _worker_reporting.progress("transcript.stt.model.int8", ALIGNED_STT_INT8_MODEL)
        elif requested_model == ALIGNED_STT_COHERE_MODEL:
            _worker_reporting.progress(
                "transcript.stt.model.cohere",
                f"{ALIGNED_STT_COHERE_MODEL}@{ALIGNED_STT_COHERE_REVISION}",
            )
        elif requested_model == ALIGNED_STT_CLOUD_MODEL:
            _worker_reporting.progress("transcript.stt.model.cloud", ALIGNED_STT_CLOUD_MODEL)

    # Every Cohere call, in every stage, must name the revision the job was admitted
    # under and it must be the pinned one; a stale or missing revision is never served.
    if request.get("alignedTranscriptModel") == ALIGNED_STT_COHERE_MODEL:
        requested_revision = request.get("alignedTranscriptModelRevision")
        if requested_revision != ALIGNED_STT_COHERE_REVISION:
            raise WorkerError(
                "cohere-revision-mismatch",
                "Cohere 2B Q4 was updated after this episode was queued "
                f"(request revision {requested_revision!r}, installed pin {ALIGNED_STT_COHERE_REVISION}). "
                "Use Prepare Again to transcribe it with the current model.",
            )

    cues: list[dict] = []
    segments = None
    timing = "none"
    text: str | None = None
    language = request.get("language")

    # A removal request must be timed from this exact downloaded audio. Do not
    # fetch or parse publisher cues which are guaranteed not to drive it.
    published = request.get("publishedTranscript") if allow_published_transcript and not need_aligned else None
    if published:
        _worker_reporting.progress("transcript.published.parse", published.get("mediaType", ""))
        # Sorted for the same reason speech-to-text is: a feed's own file is no
        # more guaranteed to be in time order, and the detector reads it by
        # position either way.
        segments = in_time_order(parse_published_transcript(
            published.get("body", ""), published.get("mediaType", ""), published.get("url", "")
        ))
        if segments and not published_transcript_matches_audio(segments, audio_path):
            # Dropped rather than kept with a warning: these segments are what
            # the detector cuts from, so keeping them would aim the cut at the
            # wrong seconds of a file they do not describe. Speech-to-text
            # below reads the audio that was actually downloaded.
            segments = None
        if segments:
            cues = segments_to_cues(segments)
            timing = "published"
            language = published.get("languageCode") or language
            _worker_reporting.progress("transcript.published.accepted", f"{len(cues)} cues")

    audio_duration = None
    cloud_report = None
    if (need_aligned or not cues) and allow_speech_to_text:
        # Honor the admitted snapshot for aligned runs too. Substituting the
        # 16-bit identity here would silently use the other precision, and its
        # cache entry would hide the mismatch on every later run. The one
        # exception is the retired 1.1b identity: an older installed app still
        # names it, and its removal requests are served with 16-bit as before.
        aligned_model = request.get("alignedTranscriptModel") or ALIGNED_STT_MODEL
        if need_aligned and aligned_model == ALIGNED_STT_PREVIOUS_MODEL:
            aligned_model = ALIGNED_STT_MODEL
        source_hash = request.get("sourceHash")
        try:
            is_cohere = aligned_model == ALIGNED_STT_COHERE_MODEL
            is_cloud = aligned_model == ALIGNED_STT_CLOUD_MODEL
            # Cohere needs the duration on the transcript-only route too: its cue timing is checked
            # against the file before anything is cached or published.
            audio_duration = _worker_cue_timing.probe_duration(audio_path) if (need_aligned or is_cohere or is_cloud) else None
            cacheable = bool(isinstance(source_hash, str) and source_hash
                             and isinstance(aligned_model, str) and aligned_model)
            if cacheable:
                segments = _load_cached_aligned_segments(request, source_hash, aligned_model)
            fresh = segments is None
            if is_cloud:
                # Every route reads the saved cloud transcript; only the first stage may run the job.
                # The cut stage never does, and no cloud request ever reaches local speech-to-text.
                segments, cloud_report = _worker_cloud_transcript.cloud_segments(
                    request, audio_path, source_hash, audio_duration, read_only=ad_stage == "cut")
                fresh = False
            elif fresh:
                segments = _worker_transcript_sources.transcribe_with_daemon(
                    audio_path, aligned_model, worker_deadline=_worker_deadline())
            if is_cohere:
                # The one gate for a Cohere reply, cached or fresh, on every route: a cue Swift cannot
                # store, or timing outside the file, fails here and nothing from the reply is cached.
                _worker_cohere_timing.require_cohere_segments_storable(segments, audio_duration)
            if fresh and cacheable:
                _store_cached_aligned_segments(request, source_hash, aligned_model, segments)
            if need_aligned:
                segments = validate_aligned_segments(segments, audio_duration)
            cues = segments_to_cues(segments)
            timing = "aligned"
        except Exception as error:  # noqa: BLE001 - a failed tier falls through
            segments = None
            _worker_reporting.progress("transcript.stt.failed", f"{type(error).__name__}: {error}")
            if aligned_model == ALIGNED_STT_CLOUD_MODEL:
                # No fallback between modes: the episode fails with the cloud reason and stays queued.
                if isinstance(error, WorkerError):
                    raise
                raise WorkerError(
                    "cloud-job-failed", f"cloud transcription failed: {type(error).__name__}: {error}") from error
            if isinstance(error, WorkerError) and (
                need_aligned
                or aligned_model == ALIGNED_STT_COHERE_MODEL
                or error.code in ("speech-episode-fault", "speech-service-waiting")
            ):
                raise
            if need_aligned:
                raise WorkerError("aligned-stt-unavailable", f"ad removal requires aligned speech-to-text: {type(error).__name__}: {error}") from error
            if aligned_model == ALIGNED_STT_COHERE_MODEL:
                raise WorkerError("cohere-stt-failed", f"Cohere 2B Q4 transcription failed: {error}") from error
    if not cues:
        _worker_reporting.progress("transcript.absent", "no published or aligned transcript")

    if ad_stage == "transcript":
        if not segments or timing != "aligned":
            raise WorkerError("aligned-stt-required", "transcript stage requires valid audio-aligned speech-to-text")
        labeller_cues_path, labeller_cues_digest = _worker_labeller_cues.write_labeller_cues(
            _worker_labeller_cues.build_labeller_cues(segments),
            Path(request.get("workDir") or tempfile.gettempdir()) / "wilted-pipeline",
        )
        return {
            "ok": True,
            "protocolVersion": PROTOCOL_VERSION,
            "adStage": "transcript",
            "timing": timing,
            "durationSeconds": audio_duration,
            "labellerCuesPath": str(labeller_cues_path),
            "labellerCuesDigest": labeller_cues_digest,
            **({"cloud": cloud_report} if cloud_report else {}),
        }

    output_path, ad_spans, keeps, raw_nominations, ad_audit = audio_path, [], [], [], None
    if remove_ads:
        if not segments or timing != "aligned":
            raise WorkerError("aligned-stt-required", "ad removal requires valid audio-aligned speech-to-text")
        output_path, ad_spans, keeps, raw_nominations, ad_audit = _worker_labelled_outcome.cut_from_labelled_breaks(
            request, audio_path, cues, segments
        )
        if ad_audit and (ad_audit.get("warning") or ad_audit.get("incompleteError") or ad_audit.get("unresolvedIds")):
            if output_path.resolve() != audio_path.resolve() or ad_spans or keeps:
                raise WorkerError("ads-uncertain-output-invalid", "uncertain ad removal must retain the whole original audio")
        if (ad_audit is not None and not keeps and ad_audit.get("warning") is None
                and ad_audit.get("incompleteError") is None and not ad_audit.get("unresolvedIds")):
            # A clean no-ads result still has its long pauses trimmed. An
            # uncertain one keeps the whole original, as W-INV-013 requires.
            output_path, keeps = _worker_silence_trim.trim_unedited(
                audio_path, Path(request["outputPath"]) if request.get("outputPath") else None, audio_duration
            )
        if keeps:
            before = len(cues)
            cues = remap_cues(cues, keeps)
            _worker_reporting.progress("transcript.remap", f"{before} cues to {len(cues)} on the cut timeline")

    if cues:
        # The show-notes glossary rewrites words toward the notes' spellings. Cohere's own words are
        # published as the daemon returned them; a published feed transcript is still polished.
        if not (timing == "aligned" and request.get("alignedTranscriptModel") == ALIGNED_STT_COHERE_MODEL):
            cues = polish_with_notes(request, cues)
        text = cues_to_text(cues)

    # Measure the delivered file rather than subtracting what was removed: the
    # encoder decides the final frame boundaries, and a duration that disagrees
    # with the audio would desynchronise the very cues this pipeline exists to
    # align. A probe failure is not fatal -- the caller keeps its own value.
    try:
        duration = _worker_cue_timing.probe_duration(output_path)
    except Exception as error:  # noqa: BLE001 - the caller has a fallback
        duration = None
        _worker_reporting.progress("audio.probe.failed", f"{type(error).__name__}: {error}")

    uncertain_warning = None
    if not remove_ads:
        outcome = "disabled"
    elif ad_audit and (
        ad_audit.get("warning") is not None
        or ad_audit.get("incompleteError") is not None
        or bool(ad_audit.get("unresolvedIds"))
    ):
        outcome = "uncertain"
        reason = ad_audit.get("incompleteError")
        if not reason and ad_audit.get("unresolvedIds"):
            reason = "unresolved spans"
        uncertain_warning = ad_audit.get("warning") or f"Some ads may remain: {reason}"
        output_path = audio_path
        ad_spans = []
        keeps = []
    elif ad_spans:
        outcome = "cut"
    else:
        outcome = "noAds"

    loudness = None
    loudness_skipped = None
    if request.get("evenOutVoiceLoudness") is True and outcome != "uncertain":
        # Run after ad and silence edits so the measured programme matches what
        # will play. The renderer uses a separate atomic output even when this
        # is the only audio change.
        if audio_duration is None:
            audio_duration = _worker_cue_timing.probe_duration(audio_path)
        destination = Path(request["outputPath"])
        # output_path identifies the audio this run actually produced. The
        # destination may still contain a render from a previous attempt.
        loudness, loudness_skipped = _worker_loudness.normalize(output_path, destination)
        if loudness_skipped is not None:
            _worker_reporting.progress("audio.loudness.skipped", loudness_skipped)
        else:
            output_path = destination
        if output_path != audio_path and not keeps and audio_duration > 0:
            # Leveling changes bytes, not the timeline. An identity keep map
            # carries saved playback positions without shifting cues.
            keeps = _worker_cue_timing.build_keep_map([(0.0, audio_duration)])

    if remove_ads and (duration is None or not duration > 0 or not duration < float("inf")):
        raise WorkerError("output-duration-invalid", "ad removal output has no finite measured duration")
    if remove_ads and ad_audit is None:
        raise WorkerError("ads-audit-missing", "ad removal produced no auditable detector evidence")
    result = {
        "ok": True,
        "protocolVersion": PROTOCOL_VERSION,
        "durationSeconds": duration,
        "timing": timing if cues else "none",
        "cues": cues,
        "text": text,
        "languageCode": language,
        "audioPath": str(output_path),
        "audioChanged": str(output_path) != str(audio_path),
        "adSegments": ad_spans,
        # The exact original-to-output time map, so the caller can move a
        # listener's saved position onto the cut audio instead of losing it.
        # Empty means nothing was cut and every timestamp still matches.
        "keepIntervals": serialize_keep_map(keeps),
        "removedSeconds": round(sum(a["endSeconds"] - a["startSeconds"] for a in ad_spans), 3) if ad_spans else 0.0,
        # The pauses the map shortens. They are not ads: `adSegments` and
        # `removedSeconds` never include them, and the outcome follows the ads.
        "silenceTrims": _worker_silence_trim.silence_trim_spans(serialize_keep_map(keeps), ad_spans, audio_duration),
        # Nominations and detector evidence stay here, out of `adSegments`:
        # what was cut is the keep map's complement, and what was merely
        # proposed is review material, not a claim about the delivered audio.
        "report": {
            "outcome": outcome,
            "rawNominations": raw_nominations,
            "audit": ad_audit,
        },
    }
    if loudness is not None:
        result["audioLoudness"] = loudness
    if loudness_skipped is not None:
        result["audioLoudnessSkippedReason"] = loudness_skipped
    if ad_stage == "cut":
        result["adStage"] = "cut"
    if cloud_report is not None:
        result["cloud"] = cloud_report
    if uncertain_warning is not None:
        result["warning"] = uncertain_warning
        result["report"]["warning"] = uncertain_warning
    return result

TRACEBACK_TAIL_CHARS = 700


def _terminate(signum: int, frame: object) -> None:
    raise SystemExit(143)


def _parse_cloud_render_bounds(argv: Sequence[str]) -> _worker_cue_timing.CloudRenderBounds | None:
    """Parse private cloud render bounds passed only in server child argv."""
    if not argv:
        return None
    if len(argv) != 4 or argv[0] != "--cloud-render-deadline" or argv[2] != "--cloud-render-budget":
        raise WorkerError("bad-request", "unexpected worker arguments")
    try:
        deadline, budget = float(argv[1]), float(argv[3])
    except ValueError:
        raise WorkerError("bad-request", "invalid render bounds") from None
    if not math.isfinite(deadline) or not math.isfinite(budget) or budget <= 0.0:
        raise WorkerError("bad-request", "render bounds require a finite deadline and positive budget")
    return _worker_cue_timing.CloudRenderBounds(hard_deadline=deadline, hard_duration_s=budget)


def main(argv: Sequence[str] = ()) -> int:
    global _worker_started_at
    _worker_started_at = time.monotonic()
    try:
        try:
            bounds = _parse_cloud_render_bounds(argv)
        except WorkerError as error:
            json.dump({"ok": False, "code": error.code, "message": str(error)}, sys.stdout)
            return 2
        with _worker_cue_timing.cloud_render_bounds(bounds):
            return _main()
    finally:
        _worker_started_at = None


def _main() -> int:
    signal.signal(signal.SIGTERM, _terminate)
    try:
        os.setpgid(0, 0)
    except OSError:
        pass

    try:
        faulthandler.enable()
    except Exception:
        if getattr(sys, "__stderr__", None) is not None:
            with contextlib.suppress(Exception):
                faulthandler.enable(file=sys.__stderr__)

    try:
        request = json.loads(sys.stdin.read() or "{}")
    except json.JSONDecodeError as error:
        json.dump({"ok": False, "code": "bad-request", "message": str(error)}, sys.stdout)
        return 2
    if not isinstance(request, dict):
        json.dump({"ok": False, "code": "bad-request", "message": "request must be an object"}, sys.stdout)
        return 2

    if request.get("operation") == "speech-probe":
        # The app's recurring check: one one-second probe, no episode, no model load.
        from wilted import transcribe
        model = request.get("model")
        available = transcribe.probe_speech_service(model if isinstance(model, str) and model else None)
        json.dump({"ok": True, "operation": "speech-probe", "protocolVersion": PROTOCOL_VERSION,
                   "speech": "ok" if available else "unavailable"}, sys.stdout)
        return 0

    if request.get("operation") == "cloud-reconcile":
        # The app's questions about a Cloud job it cannot see: find an execution, reuse a paid result.
        from wilted_worker.cloud_find_execution import cloud_reconcile
        try:
            json.dump(cloud_reconcile(request), sys.stdout)
            return 0
        except WorkerError as error:
            json.dump({"ok": False, "operation": "cloud-reconcile", "protocolVersion": PROTOCOL_VERSION,
                       "code": error.code, "message": str(error)}, sys.stdout)
            return 1

    if request.get("operation") in ("cloud-start", "cloud-check", "cloud-collect", "cloud-discard"):
        # One structured answer for the prepare job's start, check, collect and discard operations.
        from wilted_worker.cloud_prepare import cloud_prepare
        try:
            answer = cloud_prepare(request)
            json.dump(answer, sys.stdout, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
            return 0 if answer.get("ok") is True else 1
        except WorkerError as error:
            answer = {"ok": False, "operation": request["operation"],
                      "protocolVersion": PROTOCOL_VERSION, "code": error.code,
                      "message": "The cloud operation failed."}
            if request["operation"] == "cloud-start":
                answer["submitted"] = False
            if request["operation"] == "cloud-collect":
                answer["bytesTransferred"] = 0
            json.dump(answer, sys.stdout, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False)
            return 1

    if request.get("operation") in ("summary", "correctTranscript"):
        if request["operation"] == "summary":
            from wilted_worker.transcript_summary import summary_request_id
            request_id, scope = summary_request_id(request), _worker_reporting.summary_scope
            owner_id, failed_code, label = "wilted-native-summary", "summary-failed", "summary"
        else:
            from wilted_worker.transcript_correction import correction_request_id
            request_id, scope = correction_request_id(request), _worker_reporting.correction_scope
            owner_id, failed_code, label = "wilted-native-correction", "correction-failed", "correction"
        with scope(request_id):
            warnings = ForwardedWarnings()
            logging.getLogger().addHandler(warnings)
            try:
                data_dir = Path(request.get("workDir") or tempfile.gettempdir()) / "wilted-pipeline"
                data_dir.mkdir(parents=True, exist_ok=True)
                from wilted.execution_capability import execution_capability_scope
                with execution_capability_scope(owner_id=owner_id, data_dir=data_dir):
                    result = run(request)
            except WorkerError as error:
                warnings.summarize()
                if request["operation"] == "correctTranscript":
                    from wilted_worker.transcript_correction import _CorrectionError
                    if isinstance(error, _CorrectionError):
                        code, message = error.code, str(error)
                    else:
                        code, message = "correction-failed", "Local transcript correction failed."
                else:
                    code, message = error.code, str(error)
                json.dump({"ok": False, "operation": request["operation"], "protocolVersion": PROTOCOL_VERSION,
                           "requestID": request_id, "code": code, "message": message}, sys.stdout)
                return 1
            except Exception as error:
                warnings.summarize()
                message = (
                    "Local transcript correction failed."
                    if request["operation"] == "correctTranscript"
                    else f"Local transcript summary failed ({type(error).__name__})."
                )
                json.dump({"ok": False, "operation": request["operation"], "protocolVersion": PROTOCOL_VERSION,
                           "requestID": request_id, "code": failed_code, "message": message}, sys.stdout)
                return 1
            finally:
                logging.getLogger().removeHandler(warnings)
            warnings.summarize()
            json.dump(result, sys.stdout)
            return 0
    data_dir = Path(request.get("workDir") or tempfile.gettempdir()) / "wilted-pipeline"
    data_dir.mkdir(parents=True, exist_ok=True)
    warnings = ForwardedWarnings()
    # The root logger, not `wilted`: the speech daemon client and the
    # transcript parsers log under their own names.
    logging.getLogger().addHandler(warnings)
    try:
        # The previous project gates model construction behind an explicit
        # capability so nothing loads a multi-gigabyte model by accident. This
        # process exists to do exactly that, so it claims the capability once
        # around the whole run.
        from wilted.execution_capability import execution_capability_scope

        with execution_capability_scope(owner_id="wilted-native-pipeline", data_dir=data_dir):
            result = run(request)
    except WorkerError as error:
        warnings.summarize()
        json.dump({"ok": False, "code": error.code, "message": str(error)}, sys.stdout)
        return 1
    except Exception as error:  # noqa: BLE001 - structured failure reporting
        warnings.summarize()
        # The app journals the first 1,024 characters of this message, so the
        # traceback is cut to its innermost frames, where the failure is.
        frames = " ".join(traceback.format_exc().split())
        if len(frames) > TRACEBACK_TAIL_CHARS:
            frames = "…" + frames[-TRACEBACK_TAIL_CHARS:]
        message = f"{type(error).__name__}: {error} | {frames}"
        json.dump({"ok": False, "code": "worker-failed",
                   "message": message}, sys.stdout)
        return 1
    finally:
        logging.getLogger().removeHandler(warnings)
    warnings.summarize()
    json.dump(result, sys.stdout)
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
