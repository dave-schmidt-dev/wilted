"""Transcript ingestion — local transcription via the resident speech-stack daemon (parakeet).

Transcription dispatches to ``speech_stack.client.stt_path``, which routes the
request to the daemon's resident parakeet model over its persistent GPU worker.
"""

from __future__ import annotations

import json
import logging
import os
import stat
from dataclasses import dataclass
from pathlib import Path

# Hard dependency: wilted's launch venv installs speech-stack as an editable
# dependency. ``client`` is the ONLY tier-3 STT route; ``isolated`` supplies the
# identical typed error classes that the daemon transport reconstructs and raises.
# Tests patch ``wilted.transcribe.client.stt_path``.
from speech_stack import client, isolated

logger = logging.getLogger(__name__)


class TranscriptionError(RuntimeError):
    """Raised when all transcript sourcing tiers fail."""


class CohereUntimedTranscript(TranscriptionError):
    """A Cohere reply whose timed segments do not account for all of its text."""


class TranscriptionTimeout(TranscriptionError):
    """Tier-3 worker exceeded its wall-clock timeout (``isolated.Timeout``)."""


class TranscriptionAborted(TranscriptionError):
    """Tier-3 worker died via a hard GPU crash — SIGABRT (Metal fault) or SIGSEGV.

    Maps both ``isolated.GpuAborted`` and ``isolated.GpuSegfault``.
    """


class TranscriptionWorkerError(TranscriptionError):
    """Tier-3 worker raised a caught exception / produced no result (``isolated.WorkerError``)."""


@dataclass
class TranscriptToken:
    """One aligned transcript token with second-resolution timing."""

    text: str
    start_s: float
    end_s: float


@dataclass
class TranscriptSegment:
    """A segment of transcript with timestamps and optional aligned tokens."""

    start_s: float
    end_s: float
    text: str
    tokens: tuple[TranscriptToken, ...] | None = None


# ---------------------------------------------------------------------------
# Tier 3: Local transcription via the resident speech daemon
# ---------------------------------------------------------------------------


# The logical identity Wilted, the installed app, the aligned-transcript cache
# and replay records all agree on. It names a model, not the weight files, so
# changing it would invalidate every saved transcript and old app request.
PARAKEET_TDT_0_6B_V3_MODEL = "mlx-community/parakeet-tdt-0.6b-v3"

# The 8-bit choice's logical identity. It names the same pinned snapshot as the
# 16-bit choice, but asks the daemon to load it with the int8 kernel. The
# aligned cache and replay records keep this name distinct on purpose.
PARAKEET_TDT_0_6B_V3_INT8_MODEL = "wilted/parakeet-tdt-0.6b-v3-int8"

# Speech-stack-managed Cohere Transcribe 2.0 4-bit Q4 model and pinned revision.
COHERE_TRANSCRIBE_2_0_Q4_MODEL = "cohere-transcribe-2.0-q4"
COHERE_TRANSCRIBE_2_0_Q4_REVISION = "46ce3bb1af85663f7e4fdb051325b734f49a3a26"

_COHERE_DAEMON_ERRORS: tuple[tuple[str, str], ...] = (
    (
        "cohere_runtime_missing:",
        "Cohere 2B Q4 runtime is not ready in the speech service. "
        "Quit and reopen Wilted to update the speech service, or switch Transcription model to Parakeet 0.6B "
        "in Settings → Library & Sync → Tools & Models.",
    ),
    (
        "cohere_assets_missing:",
        "Cohere 2B Q4 model files are not installed. "
        "Install them with: ~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4 "
        "or switch Transcription model to Parakeet 0.6B.",
    ),
    (
        "cohere_assets_invalid:",
        "Cohere 2B Q4 model files are incomplete or damaged. "
        "Repair them with: ~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4",
    ),
    (
        "cohere_unknown_model:",
        "The speech service does not recognise Cohere 2B Q4. "
        "Quit and reopen Wilted to update the speech service, or switch Transcription model to Parakeet 0.6B "
        "in Settings → Library & Sync → Tools & Models.",
    ),
    (
        "cohere_worker_failed:",
        "Cohere 2B Q4 failed in the speech service. "
        "Retry the episode, or inspect Cohere 2B Q4 in Settings → Library & Sync → Tools & Models.",
    ),
)

# The only physical weights Wilted may load for those identities: the verified
# packaged MLX bfloat16 conversion. The daemon resolves artifacts and provenance
# from this repository, so requesting the logical ID would load float32 bytes.
PARAKEET_TDT_0_6B_V3_WEIGHTS = (
    "rahulsharmavishwakarma/vesper-parakeet-tdt-0.6b-v3-mlx-bf16"
)

_BF16_REVISION = "5668bb2ddf29647ad38cecda5f09371a306381e5"

# Appended to the local snapshot directory only for the explicit 8-bit request.
# The speech daemon owns the suffix and quantizes the same pinned weights; this
# runtime never claims a different repository, revision or on-disk size.
_DAEMON_INT8_SUFFIX = "#linear-int8-g64"


def _daemon_model(model_name: str) -> str:
    """Give the local daemon the exact BF16 snapshot verified against Wilted’s model.

    The 8-bit logical identity resolves to that same pinned directory with
    ``#linear-int8-g64`` appended, which the daemon handles as its int8 load.
    Every other model name — including ``cohere-transcribe-2.0-q4``, which
    speech-stack owns directly, and explicit test or recovery models — is
    requested unchanged with no Parakeet snapshot or Hugging Face lookup.
    """
    if model_name not in (
        PARAKEET_TDT_0_6B_V3_MODEL,
        PARAKEET_TDT_0_6B_V3_INT8_MODEL,
        PARAKEET_TDT_0_6B_V3_WEIGHTS,
    ):
        return model_name

    directory = _pinned_snapshot()
    if model_name == PARAKEET_TDT_0_6B_V3_INT8_MODEL:
        return str(directory) + _DAEMON_INT8_SUFFIX
    return str(directory)


def _pinned_snapshot() -> Path:
    """Prefer the verified Settings install, then check the existing shared cache offline."""
    from huggingface_hub import hf_hub_download
    from huggingface_hub.errors import LocalEntryNotFoundError

    support = Path.home() / "Library" / "Application Support"
    directory = support / "Wilted" / "Models" / "parakeet-tdt-0.6b-v3-bf16" / _BF16_REVISION
    files = {
        "config.json": (244_093, "f320f1292511f34ec47f513755fe20fd01dbfc09a925d42730e66059a6e1ef4c"),
        "model.safetensors": (1_254_184_375, "77f8ac63bc6df3cf31cff8c6a1ea045c8c964de5ccee257fd54152cd9eaa091b"),
    }
    if _managed_snapshot_ready(directory, support, files):
        return directory

    try:
        for name in files:
            path = hf_hub_download(
                PARAKEET_TDT_0_6B_V3_WEIGHTS, name, revision=_BF16_REVISION, token=False, local_files_only=True
            )
    except LocalEntryNotFoundError as exc:
        detail = "Download the transcription model in Settings → Library & Sync → Tools & Models."
        raise TranscriptionError(detail) from exc
    return Path(path).parent


def _managed_snapshot_ready(directory: Path, support: Path, files: dict[str, tuple[int, str]]) -> bool:
    """Recognize the completed Settings install. The downloader hashes the weights before publication."""
    receipt = directory / "wilted-manifest.json"
    try:
        if directory.resolve() != support.resolve() / directory.relative_to(support):
            return False
        stamp = receipt.lstat()
        if not stat.S_ISREG(stamp.st_mode) or stamp.st_size > 8192:
            return False
        manifest = json.loads(receipt.read_bytes())
        if not isinstance(manifest, dict) or (
            manifest.get("schemaVersion") != 1
            or manifest.get("bundleIdentifier") != "com.zerodelta.wilted.mac"
            or manifest.get("assetID") != "parakeet-transcription"
            or manifest.get("revision") != _BF16_REVISION
            or manifest.get("installedAt") is None
            or not isinstance(manifest.get("files"), list)
        ):
            return False
        entries = manifest["files"]
        if len(entries) != len(files) or not all(isinstance(item, dict) for item in entries):
            return False
        if any(files.get(item.get("name")) != (item.get("byteCount"), item.get("sha256")) for item in entries):
            return False
        if {entry.get("name") for entry in entries} != set(files):
            return False
        for name, (size, _) in files.items():
            info = (directory / name).lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_size != size:
                return False
    except (OSError, ValueError, TypeError, RuntimeError):
        return False
    return True


# Wall-clock ceiling for one STT transcription run. Matches speech-stack's
# default (1800s); env-overridable via WILTED_TRANSCRIBE_TIMEOUT_S.
_TRANSCRIBE_TIMEOUT_S = 1800.0


def _run_stt_via_daemon(request: dict, timeout: float) -> dict:
    """Transcribe ``request`` via the resident speech daemon.

    Routes the request params through ``speech_stack.client.stt_path``; the
    daemon's result dict is byte-identical to what the pre-cutover isolated
    spawn-per-call path returned (Phase 2 parity), so :func:`transcribe_audio`'s
    segment construction is unchanged.

    The daemon is the ONLY tier-3 STT route (M2 daemon cutover) — there is no
    isolated-spawn fallback. Every typed error (``DaemonUnavailable`` / ``Timeout``
    / ``GpuAborted`` / ``GpuSegfault`` / ``WorkerError`` — all the SAME classes
    ``speech_stack.client`` re-exports from ``isolated``) propagates unchanged to
    :func:`transcribe_audio`'s existing ``except`` ladder and surfaces as the
    matching ``TranscriptionError`` subclass. A genuine GPU crash or a down daemon
    is therefore NEVER masked by a silent spawn retry (INV-6).
    """
    # Everything except the positional audio_path rides as **params, exactly
    # mirroring the dict the pre-cutover isolated path forwarded to stt.transcribe
    # (model binds to stt_path's keyword; the rest — chunk/overlap/sentence_split/
    # budget/decoding/… — pass through). Extra keys the model ignores are
    # swallowed by stt.transcribe(**_).
    params = {k: v for k, v in request.items() if k != "audio_path"}
    # Resolve only at the live daemon boundary. Wilted keeps the logical
    # identity in its request records, aligned-STT cache and replay data.
    params["model"] = _daemon_model(params.get("model") or PARAKEET_TDT_0_6B_V3_MODEL)
    return client.stt_path(request["audio_path"], timeout=timeout, **params)


def _env_float(name: str, default: float) -> float:
    """Return env ``name`` parsed as a positive float, else ``default`` (never crashes)."""
    raw = os.environ.get(name)
    if not raw:
        return default
    try:
        value = float(raw)
    except (TypeError, ValueError):
        logger.warning("Ignoring invalid %s=%r; using default %g", name, raw, default)
        return default
    if value <= 0:
        logger.warning("Ignoring non-positive %s=%r; using default %g", name, raw, default)
        return default
    return value


def _env_int_or_none(name: str) -> int | None:
    """Return env ``name`` parsed as a positive int, else None (never crashes)."""
    raw = os.environ.get(name)
    if not raw:
        return None
    try:
        value = int(raw)
    except (TypeError, ValueError):
        logger.warning("Ignoring invalid %s=%r; leaving memory cap unset", name, raw)
        return None
    if value <= 0:
        logger.warning("Ignoring non-positive %s=%r; leaving memory cap unset", name, raw)
        return None
    return value


def transcribe_audio(
    audio_path: str | Path,
    model_name: str = PARAKEET_TDT_0_6B_V3_MODEL,
    chunk_duration: float = 120.0,
    overlap_duration: float = 15.0,
) -> list[TranscriptSegment]:
    """Transcribe an audio file via the resident speech-stack daemon.

    Rather than importing parakeet in-process, it dispatches to
    ``speech_stack.client.stt_path(...)``, which routes the request to the
    daemon's resident model over its persistent GPU worker. A Metal fault
    (SIGABRT) or segfault in the model kills only the daemon's worker — this
    process survives and gets a typed error instead of dying.

    The daemon is the ONLY tier-3 STT route (M2 daemon cutover) — there is no
    isolated-spawn fallback. A down daemon surfaces as a typed
    ``TranscriptionError`` (see Raises below) rather than being silently retried
    via a spawned child process.

    Transcription is chunked: passing a bounded ``chunk_duration`` makes parakeet
    stream fixed GPU windows with ``overlap_duration`` context between them,
    keeping GPU memory bounded regardless of episode length (the primary BUG-4
    crash mitigation, enforced inside ``speech_stack.stt``). Sentence-level
    splitting (``sentence_split=True``) reproduces wilted's former in-process
    segmentation.

    Timeout defaults to ``_TRANSCRIBE_TIMEOUT_S`` (1800s), overridable via
    ``WILTED_TRANSCRIBE_TIMEOUT_S``. An optional GPU memory cap can be set via
    ``WILTED_TRANSCRIBE_MEM_LIMIT`` (int bytes); default None, since chunking is
    the primary crash mitigation.

    Args:
        audio_path: Path to the audio file (mp3, m4a, etc.). Accepts ``str`` or
            ``Path``; callers pass either, so it is coerced to ``Path`` on entry.
        model_name: Logical model identity (default
            ``mlx-community/parakeet-tdt-0.6b-v3``). The live daemon request
            resolves it to the verified packaged bfloat16 weights repository.
            ``wilted/parakeet-tdt-0.6b-v3-int8`` resolves to that same pinned
            directory plus the daemon's ``#linear-int8-g64`` suffix; an explicit
            alternate model is requested unchanged.
        chunk_duration: Seconds of audio decoded per GPU chunk (default 120s).
        overlap_duration: Seconds of overlap between adjacent chunks (default 15s).

    Returns:
        List of TranscriptSegment from model output.

    Raises:
        TranscriptionTimeout: The worker exceeded its wall-clock timeout.
        TranscriptionAborted: The worker died via a hard GPU crash (SIGABRT/SIGSEGV).
        TranscriptionWorkerError: The worker raised a caught exception / no result.
        TranscriptionError: The daemon or its transport is unavailable
            (``DaemonUnavailable`` — for example, a down/rolled-back daemon), another
            isolation error occurred, or transcription produced no segments.
        ExecutionCapabilityError: When called without PipelineRunner authority.
    """
    from wilted.execution_capability import require_execution_capability

    require_execution_capability()

    # Accept str or Path from any caller (native pipeline, tests). Coerce once
    # so the request payload and the completion log agree on the type.
    audio_path = Path(audio_path)

    timeout = _env_float("WILTED_TRANSCRIBE_TIMEOUT_S", _TRANSCRIBE_TIMEOUT_S)
    memory_limit_bytes = _env_int_or_none("WILTED_TRANSCRIBE_MEM_LIMIT")

    request = {
        "audio_path": str(audio_path),
        "model": model_name,
        "chunk_duration": chunk_duration,
        "overlap_duration": overlap_duration,
        "sentence_split": True,
        "budget_bytes": None,
        "memory_limit_bytes": memory_limit_bytes,
        "decoding": "greedy",
        "beam_size": 5,
        "debug": False,
    }

    # The daemon is the ONLY tier-3 STT route (M2 daemon cutover). The typed-error
    # mapping below matches the pre-cutover isolated-spawn contract exactly:
    # speech_stack.client re-exports the SAME isolated error classes, so a real GPU
    # crash or a down daemon surfaces the same TranscriptionError subclass it always
    # did (INV-6).
    try:
        result = _run_stt_via_daemon(request, timeout)
    except isolated.Timeout as e:
        raise TranscriptionTimeout(f"Transcription timed out: {e}") from e
    except (isolated.GpuAborted, isolated.GpuSegfault) as e:
        raise TranscriptionAborted(f"Transcription crashed on GPU: {e}") from e
    except (isolated.WorkerError, client.ConnectionLost) as e:
        if model_name == COHERE_TRANSCRIBE_2_0_Q4_MODEL and isinstance(e, isolated.WorkerError):
            mapped = _map_cohere_worker_error(str(e))
            if mapped is not None:
                raise TranscriptionWorkerError(mapped) from e
        raise TranscriptionWorkerError(f"Transcription worker failed: {e}") from e
    except isolated.IsolatedError as e:
        raise TranscriptionError(f"Transcription failed: {e}") from e

    if model_name == COHERE_TRANSCRIBE_2_0_Q4_MODEL:
        _verify_cohere_provenance(result)

    # speech_stack.stt already returns sentence-split, text-stripped segments as
    # list[{"start_s", "end_s", "text"}] with empties dropped. Cohere's per-word timings are
    # never decoded: Wilted uses its sentence cues only, so malformed token data cannot fail a job.
    is_cohere = model_name == COHERE_TRANSCRIBE_2_0_Q4_MODEL
    segments = [
        TranscriptSegment(
            start_s=float(seg["start_s"]),
            end_s=float(seg["end_s"]),
            text=str(seg["text"]),
            tokens=None if is_cohere else _parse_aligned_tokens(seg.get("tokens")),
        )
        for seg in result.get("segments", [])
    ]

    if not segments:
        if is_cohere:
            # A reply with text but no timed segment is the same loss as a partial one: the typed
            # error carries the timing guidance, not the generic one.
            raise CohereUntimedTranscript("Transcription produced no segments, so Cohere 2B Q4 timed none of its text")
        raise TranscriptionError("Transcription produced no segments")

    if is_cohere:
        _require_segments_account_for_reply_text(result, segments)

    logger.info("Transcribed %d segments from %s", len(segments), audio_path.name)
    return segments


def _words(text: str) -> list[str]:
    """Whitespace-normalized word sequence."""
    return text.split()


def _require_segments_account_for_reply_text(result: dict, segments: list) -> None:
    """Fail unless the segments carry exactly the words of the reply's full ``text``.

    The daemon's formatter can omit a segment that has no word timings while the full text still
    holds it. Publishing the segments alone would silently shorten the transcript.
    """
    full = result.get("text")
    if not isinstance(full, str):
        raise CohereUntimedTranscript("Cohere 2B Q4 reply carries no full text to check the segments against")
    if _words(full) != _words(" ".join(segment.text for segment in segments)):
        raise CohereUntimedTranscript(
            "Cohere 2B Q4 reply text and its timed segments disagree, so words would be lost"
        )


def _map_cohere_worker_error(raw_message: str) -> str | None:
    """Translate ``cohere_*`` daemon error codes into user-facing recovery guidance."""
    normalized = raw_message.strip()
    for prefix, guidance in _COHERE_DAEMON_ERRORS:
        if normalized.startswith(prefix):
            code = prefix[:-1]
            return f"{guidance} ({code})"
    return None


def _verify_cohere_provenance(result: dict) -> None:
    """Require exact model and revision provenance on every Cohere daemon reply."""
    returned_model = result.get("model")
    returned_revision = result.get("model_revision")
    if returned_model != COHERE_TRANSCRIBE_2_0_Q4_MODEL or returned_revision != COHERE_TRANSCRIBE_2_0_Q4_REVISION:
        raise TranscriptionError(
            "Cohere 2B Q4 returned unexpected model provenance "
            f"(model={returned_model!r}, revision={returned_revision!r}); "
            f"expected {COHERE_TRANSCRIBE_2_0_Q4_MODEL} at {COHERE_TRANSCRIBE_2_0_Q4_REVISION}. "
            "Update the speech service or reinstall Cohere 2B Q4 with: "
            "~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4"
        )


def _parse_aligned_tokens(raw_tokens: object) -> tuple[TranscriptToken, ...] | None:
    """Decode optional aligned tokens from a daemon result."""
    if raw_tokens is None:
        return None
    if not isinstance(raw_tokens, list):
        raise TypeError("transcript tokens must be a list")
    return tuple(
        TranscriptToken(
            text=str(token["text"]),
            start_s=float(token["start_s"]),
            end_s=float(token["end_s"]),
        )
        for token in raw_tokens
    )
