"""Worker module split from wilted_pipeline.py."""
from __future__ import annotations
import contextlib
import difflib
import errno
import fcntl
import html
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from . import cue_timing as _worker_cue_timing
from . import reporting as _worker_reporting
from .constants import (
    ALIGNED_STT_CACHE_MAXIMUM_ENTRIES,
    ALIGNED_STT_CACHE_SCHEMA_VERSION,
    ALIGNED_STT_CLOUD_MODEL,
    ALIGNED_STT_COHERE_MODEL,
    ALIGNED_STT_COHERE_REVISION,
    ALIGNED_STT_MODEL,
    PUBLISHED_TRANSCRIPT_GAP_FLOOR_S,
    PUBLISHED_TRANSCRIPT_GAP_FRACTION,
    TIMED_MEDIA_TYPES,
)
from .cohere_timing import cohere_timed_cues, untimed_error
from .cue_timing import CachedAlignedSegment, in_time_order, join_split_words
from .microgap_refill import MICROGAP_ALIGNMENT_FRAME_S, refill_intercue_microgaps
from .reporting import WorkerError
from .stt_refill import refill_holes, refill_short_opening_gaps

CUE_MARKUP_PATTERN = re.compile(r"<[^>]*>")

CUE_VOICE_PATTERN = re.compile(r"^\s*<v(?:\.[^\s>]+)*\s+([^>]+)>")

MAXIMUM_SPEAKER_BYTES = 128

@dataclass(frozen=True)
class CueSegment:
    """A published-transcript segment with the speaker kept alongside the text.

    The archived parsers return their own segment type, which has nowhere to
    put a name.  This mirrors the attribute names the rest of the pipeline
    reads (`text`, `start_s`, `end_s`) so it can stand in for one, and adds the
    field the cue contract gained at transcript schema version three.
    """

    text: str
    start_s: float
    end_s: float
    speaker: str | None = None

def extract_cue_speaker(text: str) -> str | None:
    """Return the voice-span name opening this cue, if it has one."""
    match = CUE_VOICE_PATTERN.match(text)
    if not match:
        return None
    # The name is markup-free by construction but not entity-free: a publisher
    # writes "Ben &amp; Jerry" the same way inside a voice span as anywhere else.
    name = html.unescape(match.group(1)).strip()
    if not name or len(name.encode("utf-8")) > MAXIMUM_SPEAKER_BYTES:
        return None
    return name

def strip_cue_markup(segments):
    """Return segments whose text is the spoken words alone, speaker preserved.

    Cues that hold nothing but markup are dropped rather than emitted empty:
    the Swift cue contract rejects empty text, and a blank cue would stall the
    reader on a line with nothing to read.  A cue that was only a voice tag
    loses its name with it -- there is no text for the name to belong to.
    """
    cleaned = []
    for segment in segments:
        # The name has to come out before the markup does, for the obvious
        # reason: stripping is what destroys it.
        speaker = extract_cue_speaker(segment.text)
        # Order matters here too.  A literal "<" inside a cue payload has to be
        # written "&lt;", so unescaping first would manufacture markup out of
        # words somebody actually said and then strip them.
        text = CUE_MARKUP_PATTERN.sub("", segment.text)
        text = html.unescape(text)
        text = re.sub(r"\s+", " ", text).strip()
        if not text:
            continue
        cleaned.append(CueSegment(
            text=text,
            start_s=float(segment.start_s),
            end_s=float(segment.end_s),
            speaker=speaker,
        ))
    return cleaned

def parse_published_transcript(body: str, media_type: str, url: str):
    """Parse a transcript the feed published, or return None if unusable."""
    from wilted import transcribe

    parsers = {
        "vtt": transcribe.parse_vtt,
        "srt": transcribe.parse_srt,
        "podcast-json": transcribe.parse_podcast_json,
    }
    kind = TIMED_MEDIA_TYPES.get(media_type.strip().lower())
    if kind is None:
        # The type attribute is advisory and publishers get it wrong. Falling
        # back to the extension recovers a real transcript that would
        # otherwise be thrown away for a typo.
        lowered = url.lower()
        for extension, guess in ((".vtt", "vtt"), (".srt", "srt"), (".json", "podcast-json")):
            if lowered.endswith(extension):
                kind = guess
                break
    if kind is None:
        return None
    try:
        segments = parsers[kind](body) or None
    except Exception as error:  # noqa: BLE001 - a bad transcript is not a failed episode
        _worker_reporting.progress("transcript.published.unparseable", f"{kind}: {error}")
        return None
    if segments and kind in ("vtt", "srt"):
        # Only the timed-text formats carry cue markup.  A Podcasting 2.0 JSON
        # transcript's body is plain text, where "<" is a character somebody
        # typed and stripping it would delete their words.
        marked = sum(1 for segment in segments if "<" in segment.text or "&" in segment.text)
        segments = strip_cue_markup(segments) or None
        if marked:
            _worker_reporting.progress("transcript.published.markup-stripped", f"{kind}: {marked} cues")
    return segments

def published_transcript_matches_audio(segments, audio_path: Path) -> bool:
    """Return whether a published transcript's timing describes this audio.

    The measurement is emitted either way. A single accepted episode says
    nothing about where the threshold belongs, so every preparation records
    what it saw and the journal becomes the evidence a later adjustment needs.
    """
    try:
        audio_seconds = _worker_cue_timing.probe_duration(audio_path)
    except Exception as error:  # noqa: BLE001 - the guard checks the transcript, not the episode
        # A transcript that cannot be checked is still the best timing there
        # is. Failing the episode because ffprobe was unavailable would trade
        # a possible misalignment for a certain loss.
        _worker_reporting.progress("transcript.published.unverified", f"{type(error).__name__}: {error}")
        return True
    transcript_seconds = max((float(segment.end_s) for segment in segments), default=0.0)
    gap = audio_seconds - transcript_seconds
    tolerance = max(PUBLISHED_TRANSCRIPT_GAP_FLOOR_S, PUBLISHED_TRANSCRIPT_GAP_FRACTION * audio_seconds)
    detail = (f"audio {audio_seconds:.1f}s, transcript ends {transcript_seconds:.1f}s, "
              f"gap {gap:.1f}s, tolerance {tolerance:.1f}s")
    if gap > tolerance:
        _worker_reporting.progress("transcript.published.misaligned", detail)
        return False
    _worker_reporting.progress("transcript.published.aligned", detail)
    return True

def _aligned_cache_directory(request: dict) -> Path | None:
    """Return this request's private aligned-STT cache directory, when keyed."""
    if request.get("alignedTranscriptModel") == ALIGNED_STT_CLOUD_MODEL:
        return None  # a cloud transcript lives only in cloud_transcript's durable store
    source_hash = request.get("sourceHash")
    model = request.get("alignedTranscriptModel")
    if not isinstance(source_hash, str) or not source_hash or not isinstance(model, str) or not model:
        return None
    return Path(request.get("workDir") or tempfile.gettempdir()) / "wilted-pipeline" / "aligned-stt-cache"

def _expected_model_revision(model: str) -> str | None:
    """Return the pinned cache revision required for a revision-bound model."""
    if model == ALIGNED_STT_COHERE_MODEL:
        return ALIGNED_STT_COHERE_REVISION
    return None

def _aligned_cache_path(
    cache_directory: Path,
    source_hash: str,
    model: str,
    *,
    model_revision: str | None = None,
) -> Path:
    """Give one opaque, filesystem-safe path to a source hash/model(/revision) tuple."""
    revision = model_revision if model_revision is not None else _expected_model_revision(model)
    if revision is not None:
        key = f"{ALIGNED_STT_CACHE_SCHEMA_VERSION}\0{source_hash}\0{model}\0{revision}"
    else:
        key = f"{ALIGNED_STT_CACHE_SCHEMA_VERSION}\0{source_hash}\0{model}"
    digest = sha256(key.encode()).hexdigest()
    return cache_directory / f"{digest}.json"

def _discard_aligned_cache_entry(path: Path) -> None:
    """Best-effort cleanup for one cache artifact, including an interrupted directory."""
    try:
        if path.is_dir():
            shutil.rmtree(path)
        else:
            path.unlink(missing_ok=True)
    except OSError:
        pass

def _decode_cached_aligned_segments(payload: object, *, source_hash: str | None = None,
                                    model: str | None = None) -> list[CachedAlignedSegment]:
    """Validate a cache record and rebuild precisely the attributes ads needs."""
    if not isinstance(payload, dict) or payload.get("schemaVersion") != ALIGNED_STT_CACHE_SCHEMA_VERSION:
        raise ValueError("unsupported cache schema")
    if not isinstance(payload.get("sourceHash"), str) or not payload["sourceHash"]:
        raise ValueError("missing source hash")
    if not isinstance(payload.get("model"), str) or not payload["model"]:
        raise ValueError("missing model")
    if source_hash is not None and payload["sourceHash"] != source_hash:
        raise ValueError("source hash does not match cache key")
    if model is not None and payload["model"] != model:
        raise ValueError("model does not match cache key")
    expected_revision = _expected_model_revision(model if model is not None else payload["model"])
    if expected_revision is not None:
        if payload["model"] != ALIGNED_STT_COHERE_MODEL:
            raise ValueError("legacy or non-Cohere record cannot satisfy Cohere request")
        if payload.get("modelRevision") != expected_revision:
            raise ValueError("missing or mismatched Cohere model revision")
    elif "modelRevision" in payload and not isinstance(payload["modelRevision"], str):
        raise ValueError("invalid model revision")
    raw_segments = payload.get("segments")
    if not isinstance(raw_segments, list):
        raise ValueError("missing segments")
    segments: list[CachedAlignedSegment] = []
    previous_start = -1.0
    for raw in raw_segments:
        if not isinstance(raw, dict) or not isinstance(raw.get("text"), str) or not raw["text"].strip():
            raise ValueError("invalid cached segment text")
        start, end = raw.get("start_s"), raw.get("end_s")
        if type(start) not in (int, float) or type(end) not in (int, float):
            raise ValueError("invalid cached segment timing")
        start, end = float(start), float(end)
        if not start >= 0 or not start < end or not start < float("inf") or not end < float("inf"):
            raise ValueError("invalid cached segment timing")
        if start < previous_start:
            raise ValueError("out-of-order cached segments")
        segments.append(CachedAlignedSegment(text=raw["text"], start_s=start, end_s=end))
        previous_start = start
    return segments

def _cache_record(segments, source_hash: str, model: str) -> dict:
    """Serialize only the stable detector contract, never parser/model internals."""
    record_segments = []
    for segment in segments:
        text = getattr(segment, "text", None)
        start, end = getattr(segment, "start_s", None), getattr(segment, "end_s", None)
        if not isinstance(text, str) or not text.strip() or type(start) not in (int, float) or type(end) not in (int, float):
            raise ValueError("invalid aligned STT segment")
        start, end = float(start), float(end)
        if not start >= 0 or not start < end or not start < float("inf") or not end < float("inf"):
            raise ValueError("invalid aligned STT segment")
        if record_segments and start < record_segments[-1]["start_s"]:
            raise ValueError("out-of-order aligned STT segments")
        record_segments.append({"text": text, "start_s": start, "end_s": end})
    record = {
        "schemaVersion": ALIGNED_STT_CACHE_SCHEMA_VERSION,
        "sourceHash": source_hash,
        "model": model,
        "segments": record_segments,
    }
    expected_revision = _expected_model_revision(model)
    if expected_revision is not None:
        record["modelRevision"] = expected_revision
    return record

def _prune_aligned_stt_cache(cache_directory: Path) -> None:
    """Remove temporary/corrupt entries and retain the 32 most-recent valid ones."""
    try:
        entries = list(cache_directory.iterdir())
    except OSError:
        return
    valid: list[Path] = []
    for entry in entries:
        if not entry.is_file() or entry.suffix != ".json":
            _discard_aligned_cache_entry(entry)
            continue
        try:
            payload = json.loads(entry.read_text(encoding="utf-8"))
            _decode_cached_aligned_segments(payload)
            if entry != _aligned_cache_path(
                cache_directory,
                payload["sourceHash"],
                payload["model"],
                model_revision=payload.get("modelRevision"),
            ):
                raise ValueError("cache file does not match its key")
        except (OSError, ValueError, TypeError, json.JSONDecodeError):
            _discard_aligned_cache_entry(entry)
            continue
        valid.append(entry)
    valid.sort(key=lambda entry: entry.stat().st_mtime_ns, reverse=True)
    for entry in valid[ALIGNED_STT_CACHE_MAXIMUM_ENTRIES:]:
        _discard_aligned_cache_entry(entry)

def _load_cached_aligned_segments(request: dict, source_hash: str, model: str) -> list[CachedAlignedSegment] | None:
    """Load a matching cache entry, deleting it before a fresh STT retry if bad."""
    if model == ALIGNED_STT_CLOUD_MODEL:
        return None
    cache_directory = _aligned_cache_directory(request)
    if cache_directory is None:
        return None
    path = _aligned_cache_path(cache_directory, source_hash, model)
    try:
        segments = _decode_cached_aligned_segments(
            json.loads(path.read_text(encoding="utf-8")), source_hash=source_hash, model=model
        )
    except FileNotFoundError:
        return None
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        _discard_aligned_cache_entry(path)
        _prune_aligned_stt_cache(cache_directory)
        _worker_reporting.progress("transcript.stt.cache.invalid", "discarded malformed aligned transcript")
        return None
    try:
        os.utime(path, None)
    except OSError:
        _discard_aligned_cache_entry(path)
        _prune_aligned_stt_cache(cache_directory)
        _worker_reporting.progress("transcript.stt.cache.invalid", "could not refresh aligned transcript recency")
        return None
    _prune_aligned_stt_cache(cache_directory)
    _worker_reporting.progress("transcript.stt.cache.hit", f"{len(segments)} segments")
    return segments

def _store_cached_aligned_segments(request: dict, source_hash: str, model: str, segments) -> None:
    """Atomically persist a completed detector transcript before ad detection."""
    if model == ALIGNED_STT_CLOUD_MODEL:
        return
    cache_directory = _aligned_cache_directory(request)
    if cache_directory is None:
        return
    temporary_path: Path | None = None
    try:
        record = _cache_record(segments, source_hash, model)
        cache_directory.mkdir(parents=True, exist_ok=True)
        destination = _aligned_cache_path(cache_directory, source_hash, model)
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=cache_directory,
                                         prefix=".aligned-stt-", suffix=".tmp", delete=False) as temporary:
            json.dump(record, temporary, separators=(",", ":"), allow_nan=False)
            temporary.flush()
            os.fsync(temporary.fileno())
            temporary_path = Path(temporary.name)
        os.replace(temporary_path, destination)
        with contextlib.suppress(OSError):
            directory_fd = os.open(cache_directory, os.O_RDONLY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        _prune_aligned_stt_cache(cache_directory)
        _worker_reporting.progress("transcript.stt.cache.saved", f"{len(record['segments'])} segments")
    except (OSError, ValueError, TypeError) as error:
        # A cache is an optimization. It must never turn a completed STT pass
        # into a failed episode, and an interrupted temporary is never retained.
        if temporary_path is not None:
            _discard_aligned_cache_entry(temporary_path)
        _prune_aligned_stt_cache(cache_directory)
        _worker_reporting.progress("transcript.stt.cache.failed", f"{type(error).__name__}: {error}")

_COHERE_ERROR_GUIDANCE: tuple[tuple[str, str, str], ...] = (
    (
        "cohere_runtime_missing",
        "cohere-runtime-missing",
        "Cohere 2B Q4 runtime is not ready in the speech service. "
        "Quit and reopen Wilted to update the speech service, or switch Transcription model to Parakeet 0.6B "
        "in Settings → Library & Sync → Tools & Models.",
    ),
    (
        "cohere_assets_missing",
        "cohere-assets-missing",
        "Cohere 2B Q4 model files are not installed. "
        "Install them with: ~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4 "
        "or switch Transcription model to Parakeet 0.6B.",
    ),
    (
        "cohere_assets_invalid",
        "cohere-assets-invalid",
        "Cohere 2B Q4 model files are incomplete or damaged. "
        "Repair them with: ~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4",
    ),
    (
        "cohere_unknown_model",
        "cohere-unknown-model",
        "The speech service does not recognise Cohere 2B Q4. "
        "Quit and reopen Wilted to update the speech service, or switch Transcription model to Parakeet 0.6B "
        "in Settings → Library & Sync → Tools & Models.",
    ),
    (
        "cohere_worker_failed",
        "cohere-worker-failed",
        "Cohere 2B Q4 failed in the speech service. "
        "Retry the episode, or inspect Cohere 2B Q4 in Settings → Library & Sync → Tools & Models.",
    ),
)

def _map_cohere_error(error: BaseException) -> WorkerError | None:
    """Map a Cohere daemon or provenance failure to a clean user-facing WorkerError."""
    if isinstance(error, WorkerError):
        return error
    text = str(error).strip()
    for daemon_code, worker_code, guidance in _COHERE_ERROR_GUIDANCE:
        if text.startswith(f"{daemon_code}:") or f"({daemon_code})" in text or f": {daemon_code}:" in text:
            return WorkerError(worker_code, guidance)
    if "unexpected model provenance" in text:
        return WorkerError("cohere-provenance-mismatch", text)
    return None

def _cohere_unmapped_failure(error: BaseException) -> WorkerError:
    """A Cohere decode failure without a recognised daemon code, still fatal."""
    return WorkerError(
        "cohere-stt-failed",
        "Cohere 2B Q4 transcription failed in the speech service "
        f"({type(error).__name__}: {error}). Retry the episode, or switch Transcription model to Parakeet 0.6B "
        "in Settings → Library & Sync → Tools & Models.",
    )

def transcribe_with_daemon(audio_path: Path, model: str = ALIGNED_STT_MODEL, *, worker_deadline: float | None = None):
    """Tier three: our own speech-to-text, aligned against this exact audio.

    ``model`` is the logical identity used by the cache and replay records.
    ``wilted.transcribe`` resolves Parakeet identities to the verified packaged
    BF16 weights only for the live daemon call, and passes Cohere through
    unchanged without any cross-model fallback.

    ``worker_deadline`` is the absolute ``time.monotonic()`` value by which the speech wait
    must end, counted from the worker's start. Only the primary pass receives it.
    """
    if model == ALIGNED_STT_CLOUD_MODEL:
        # The cloud transcript comes only from cloud_transcript; this path never runs local speech.
        raise WorkerError("cloud-transcript-missing", "a cloud transcription is never run by the local speech service")
    from wilted import transcribe

    def _invoke(target_path: Path, *, primary: bool = False):
        try:
            if primary:
                return transcribe.transcribe_audio(
                    target_path,
                    model_name=model,
                    on_progress=_worker_reporting.progress,
                    wait_for_service=True,
                    worker_deadline=worker_deadline,
                )
            return transcribe.transcribe_audio(
                target_path,
                model_name=model,
                wait_for_service=False,
            )
        except Exception as exc:  # noqa: BLE001
            if isinstance(exc, getattr(transcribe, "TranscriptionEpisodeFault", ())):
                raise WorkerError(
                    "speech-episode-fault",
                    "The speech model fails on this episode's audio",
                ) from exc
            if isinstance(exc, getattr(transcribe, "TranscriptionServiceUnavailable", ())):
                raise WorkerError(
                    "speech-service-unavailable",
                    "The speech service did not recover within 30 minutes",
                ) from exc
            if model != ALIGNED_STT_COHERE_MODEL:
                raise
            if isinstance(exc, getattr(transcribe, "CohereUntimedTranscript", ())):
                raise untimed_error() from exc
            # Cohere has no fallback and no best-effort tier: a decode failure is fatal.
            raise (_map_cohere_error(exc) or _cohere_unmapped_failure(exc)) from exc

    # The model label rides with the event so the journal says which precision
    # produced this pass; it is also what keeps a reader from assuming 16-bit.
    _worker_reporting.progress("transcript.stt.start", f"{audio_path.name} · {model}")
    replied = _invoke(audio_path, primary=True)
    if model == ALIGNED_STT_COHERE_MODEL:
        # The one decision point: a Cohere job runs no gap refill. Refill splices crops by
        # per-token timestamps, which Cohere does not reliably give, so no crop is ever sent
        # to the daemon. The main pass must place every word in a timed cue, or the job fails.
        # Reply order is kept: nothing is sorted before the fold.
        segments = cohere_timed_cues(replied)
        _worker_reporting.progress("transcript.stt.complete", f"{len(segments)} segments")
        return segments
    segments = in_time_order(replied)
    if segments:
        duration = None
        # Without a duration only the trailing hole goes unchecked.
        with contextlib.suppress(_worker_cue_timing.WorkerError, subprocess.CalledProcessError, OSError, ValueError):
            duration = _worker_cue_timing.probe_duration(audio_path)
        if duration is None or duration <= 0:
            duration = max(
                (float(tok.end_s) for seg in segments for tok in (getattr(seg, "tokens", None) or (seg,))),
                default=0.0,
            )
        segments = refill_holes(
            audio_path,
            segments,
            duration,
            _invoke,
        )
        # Rejoin only the transcript already present before each exact short
        # crop; the crop is an independent text island and must stay separate.
        segments = in_time_order(join_split_words(segments))
        segments = refill_short_opening_gaps(
            audio_path,
            segments,
            duration,
            _invoke,
        )
        # The alignment-frame tolerance was measured on the 16-bit model. The
        # 8-bit snapshot gets no tolerance rather than borrowing that evidence;
        # this is a separate refill policy, not a shared one.
        segments = refill_intercue_microgaps(
            audio_path,
            segments,
            duration,
            _invoke,
            frame_tolerance_s=MICROGAP_ALIGNMENT_FRAME_S if model == ALIGNED_STT_MODEL else 0.0,
        )
        segments = in_time_order(segments)
    segments = _drop_untimed_segments(segments)
    _worker_reporting.progress("transcript.stt.complete", f"{len(segments)} segments")
    return segments

def _drop_untimed_segments(segments) -> list:
    """Drop segments with no duration or no text before anything keeps them.

    parakeet-tdt-0.6b-v3 occasionally closes a sentence on a token whose start
    and end agree (Rogan #2565: 2616.48-2616.48 "are."). Nothing can place a
    cue that spans no time, and the aligned cache refuses the whole pass for
    one, so the word is lost rather than the episode's transcript.
    """
    kept = [
        segment for segment in segments
        if str(getattr(segment, "text", "") or "").strip()
        and getattr(segment, "start_s", 0.0) < getattr(segment, "end_s", 0.0)
    ]
    if len(kept) != len(segments):
        _worker_reporting.progress("transcript.stt.untimed.dropped", f"{len(segments) - len(kept)} segments")
    return kept
