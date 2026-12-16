"""Measured two-pass local transcript name and spelling correction."""
from __future__ import annotations

import contextvars
import hashlib
import json
import os
import re
import stat
import threading
import unicodedata
from pathlib import Path
from uuid import UUID

from . import gpu_admission, reporting
from .constants import (
    PROTOCOL_VERSION, SWIFT_CUE_TEXT_MAX_UTF8_BYTES, SWIFT_TRANSCRIPT_MAX_CUE_COUNT, SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES,
)
from .reporting import WorkerError


class _CorrectionError(WorkerError):
    """A local correction failure with a fixed, safe code and message."""


GEMMA_4_E4B_RELATIVE_PATH = Path("gemma-4-repaired") / "gemma-4-E4B_q4_0-it-2026-07-15-repaired.gguf"
CONTEXT_TOKENS, OUTPUT_RESERVE_TOKENS, TEMPERATURE = 32768, 2048, 0.1
PASS_SEEDS = (11, 29)
MAX_MODEL_BYTES = 16 * 1024 * 1024 * 1024
MAX_INSTRUCTION_UTF8_BYTES, MAX_EPISODE_TITLE_UTF8_BYTES = 32_768, 4_096
MAX_SHOW_NOTES_CHARS, MAX_SHOW_NOTES_UTF8_BYTES = 4_000, 16_384
MAX_CHUNK_PROPOSALS, MAX_SCHEMA_UNSURE, MAX_PARSED_UNSURE = 32, 6, 6
MAX_LOGICAL_REPLY_REPLACEMENTS, MAX_LOGICAL_UNSURE = 128, 128
MAX_OPERAND_CHARS, MAX_WHY_CHARS, MAX_UNSURE_TEXT_CHARS = 128, 120, 120
MAX_RAW_REPLY_UTF8_BYTES = 131_072
MAX_SERIALIZED_RESPONSE_UTF8_BYTES = 1_048_576
ALLOWED_RULES = ("a", "b", "c", "d", "e")
_HEX_DIGEST_RE = re.compile(r"^[0-9a-f]{64}$")


def response_format() -> dict:
    """Return a fresh copy of the llama_cpp json_object schema grammar."""
    operand = {"type": "string", "minLength": 1, "maxLength": MAX_OPERAND_CHARS}
    short_text = {"type": "string", "maxLength": MAX_WHY_CHARS}
    replace_item = {
        "type": "object",
        "properties": {"from": dict(operand), "to": dict(operand),
                       "rule": {"type": "string", "enum": list(ALLOWED_RULES)}, "why": dict(short_text)},
        "required": ["from", "to", "rule", "why"],
        "additionalProperties": False,
    }
    unsure_item = {
        "type": "object",
        "properties": {"name": dict(operand), "line": {"type": "integer", "minimum": 0},
                       "context": dict(short_text), "query": dict(short_text)},
        "required": ["name", "line", "context", "query"],
        "additionalProperties": False,
    }
    return {
        "type": "json_object",
        "schema": {
            "type": "object",
            "properties": {"replace": {"type": "array", "maxItems": MAX_CHUNK_PROPOSALS, "items": replace_item},
                           "unsure": {"type": "array", "maxItems": MAX_SCHEMA_UNSURE, "items": unsure_item}},
            "required": ["replace", "unsure"],
            "additionalProperties": False,
        },
    }

def compute_input_digest(instruction: str, episode_title: str, show_notes: str | None, cues: list[str]) -> str:
    digest = hashlib.sha256(b"wilted-local-correction-v1\n")
    for field in (instruction, episode_title):
        raw = field.encode("utf-8")
        digest.update(f"{len(raw)}:".encode("ascii") + raw + b"\n")
    if show_notes is None:
        digest.update(b"0:\n")
    else:
        raw = show_notes.encode("utf-8")
        digest.update(f"1:{len(raw)}:".encode("ascii") + raw + b"\n")
    digest.update(f"{len(cues)}\n".encode("ascii"))
    for cue in cues:
        raw = cue.encode("utf-8")
        digest.update(f"{len(raw)}:".encode("ascii") + raw + b"\n")
    return digest.hexdigest()

def expected_model_path() -> Path:
    configured = os.environ.get("LOCAL_MODELS_DIR")
    base = Path(os.path.expanduser(configured)) if configured else (Path.home() / "models")
    return (base / GEMMA_4_E4B_RELATIVE_PATH).resolve()

def correction_request_id(request: dict) -> str | None:
    value = request.get("requestID")
    if not isinstance(value, str):
        return None
    try:
        return value if str(UUID(value)) == value else None
    except ValueError:
        return None

def _encode_utf8(value: str, label: str) -> bytes:
    try:
        return value.encode("utf-8")
    except UnicodeEncodeError as error:
        raise _CorrectionError("correction-invalid-request", f"{label} must be valid Unicode.") from error

def _stat_identity(status: os.stat_result) -> tuple[int, int, int, int, int]:
    return (status.st_dev, status.st_ino, status.st_size, status.st_mtime_ns, status.st_ctime_ns)


def _model_identity(path: str) -> tuple[str, tuple[int, int, int, int, int]]:
    """Stat-fenced SHA-256 over the local GGUF before GPU admission."""
    try:
        before_status = os.lstat(path)
    except OSError as error:
        raise _CorrectionError("correction-model-unavailable", "The local Gemma 4 E4B model is unavailable.") from error
    if not stat.S_ISREG(before_status.st_mode) or before_status.st_size <= 0:
        raise _CorrectionError("correction-model-unavailable", "The local Gemma 4 E4B model is unavailable.")
    if before_status.st_size > MAX_MODEL_BYTES:
        raise _CorrectionError("correction-model-too-large", "The local Gemma 4 E4B model exceeds the size limit.")
    before = _stat_identity(before_status)
    digest = hashlib.sha256()
    try:
        with open(path, "rb") as stream:
            first_status = os.fstat(stream.fileno())
            if not stat.S_ISREG(first_status.st_mode) or _stat_identity(first_status) != before:
                raise ValueError("changed selected model")
            while chunk := stream.read(1024 * 1024):
                digest.update(chunk)
            if _stat_identity(os.fstat(stream.fileno())) != before:
                raise ValueError("changed selected model")
        after_status = os.lstat(path)
        if not stat.S_ISREG(after_status.st_mode) or _stat_identity(after_status) != before:
            raise ValueError("changed selected model")
        return digest.hexdigest(), before
    except Exception as error:
        raise _CorrectionError("correction-model-changed", "The local Gemma 4 E4B model changed or became unavailable.") from error


def _unchanged_model(path: str, identity: tuple[int, int, int, int, int]) -> None:
    try:
        current = os.lstat(path)
        if stat.S_ISREG(current.st_mode) and _stat_identity(current) == identity:
            return
    except OSError:
        pass
    raise _CorrectionError("correction-model-changed", "The local Gemma 4 E4B model changed or became unavailable.")


def _validated(request: dict) -> tuple[str, str, str, str | None, list[str], str, str | None]:
    request_id = correction_request_id(request)
    if (type(request.get("protocolVersion")) is not int or request["protocolVersion"] != PROTOCOL_VERSION
            or request.get("operation") != "correctTranscript" or request_id is None):
        raise _CorrectionError("correction-invalid-request", "A version 2 transcript correction request needs a valid UUID.")
    instruction = request.get("instruction")
    if not isinstance(instruction, str) or not instruction.strip() or "\x00" in instruction:
        raise _CorrectionError("correction-invalid-request", "Transcript correction requires a non-empty instruction.")
    if len(_encode_utf8(instruction, "Instruction")) > MAX_INSTRUCTION_UTF8_BYTES:
        raise _CorrectionError("correction-input-too-large", "Transcript correction instruction exceeds the size limit.")
    episode_title = request.get("episodeTitle")
    if not isinstance(episode_title, str) or "\x00" in episode_title:
        raise _CorrectionError("correction-invalid-request", "Transcript correction requires an episode title string.")
    if len(_encode_utf8(episode_title, "Episode title")) > MAX_EPISODE_TITLE_UTF8_BYTES:
        raise _CorrectionError("correction-input-too-large", "Episode title exceeds the local correction limit.")

    raw_notes, show_notes = request.get("showNotes"), None
    if raw_notes is not None:
        if not isinstance(raw_notes, str) or "\x00" in raw_notes:
            raise _CorrectionError("correction-invalid-request", "Show notes must be plain text when provided.")
        if len(_encode_utf8(raw_notes, "Show notes")) > MAX_SHOW_NOTES_UTF8_BYTES:
            raise _CorrectionError("correction-input-too-large", "Show notes exceed the local correction limit.")
        trimmed_notes = raw_notes.strip()
        if len(trimmed_notes) > MAX_SHOW_NOTES_CHARS:
            raise _CorrectionError("correction-input-too-large", "Show notes exceed the local correction limit.")
        show_notes = trimmed_notes or None

    raw_cues = request.get("cues")
    if not isinstance(raw_cues, list) or not raw_cues:
        raise _CorrectionError("correction-invalid-request", "Transcript correction requires at least one cue.")
    if len(raw_cues) > SWIFT_TRANSCRIPT_MAX_CUE_COUNT:
        raise _CorrectionError("correction-input-too-large", "Transcript cue count exceeds the local correction limit.")
    cues: list[str] = []
    total_cue_bytes, has_non_empty_cue = 0, False
    for raw_cue in raw_cues:
        if not isinstance(raw_cue, str) or "\x00" in raw_cue:
            raise _CorrectionError("correction-invalid-request", "Every transcript cue must be a text string.")
        if len(_encode_utf8(raw_cue, "Transcript cue")) > SWIFT_CUE_TEXT_MAX_UTF8_BYTES:
            raise _CorrectionError("correction-input-too-large", "A transcript cue exceeds the UTF-8 byte limit.")
        cleaned = raw_cue.strip()
        cue_bytes = len(_encode_utf8(cleaned, "Transcript cue"))
        if cue_bytes > SWIFT_CUE_TEXT_MAX_UTF8_BYTES:
            raise _CorrectionError("correction-input-too-large", "A transcript cue exceeds the UTF-8 byte limit.")
        total_cue_bytes += cue_bytes
        if total_cue_bytes > SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES:
            raise _CorrectionError("correction-input-too-large", "Transcript text exceeds the UTF-8 byte limit.")
        has_non_empty_cue = has_non_empty_cue or bool(cleaned)
        cues.append(cleaned)
    if not has_non_empty_cue:
        raise _CorrectionError("correction-invalid-request", "Transcript correction requires non-empty cue text.")

    expected_identity = request.get("expectedModelIdentity")
    if expected_identity is not None and (not isinstance(expected_identity, str) or not _HEX_DIGEST_RE.match(expected_identity)):
        raise _CorrectionError("correction-invalid-request", "Expected model identity must be a SHA-256 hex digest.")

    model = request.get("llmModel")
    if not isinstance(model, str) or not model or model.startswith(("hf:", "http:", "https:")):
        raise _CorrectionError("correction-model-unavailable", "Select the local repaired Gemma 4 E4B GGUF model.")
    raw_path = Path(model)
    if (not raw_path.is_absolute() or raw_path.suffix.lower() != ".gguf"
            or raw_path.name != GEMMA_4_E4B_RELATIVE_PATH.name
            or raw_path.parent.name != GEMMA_4_E4B_RELATIVE_PATH.parent.name):
        raise _CorrectionError("correction-model-unavailable", "Only the local repaired Gemma 4 E4B model is supported.")
    resolved = raw_path.resolve()
    if resolved != expected_model_path() or not resolved.is_file() or not os.access(resolved, os.R_OK):
        raise _CorrectionError("correction-model-unavailable", "The local Gemma 4 E4B model is unavailable.")
    return request_id, instruction, episode_title, show_notes, cues, str(resolved), expected_identity


def _heartbeat(operation, stage: str, detail: str):
    reporting.progress(stage, detail)
    stopped = threading.Event()
    context = contextvars.copy_context()

    def pulse():
        while not stopped.wait(1.0):
            reporting.progress(stage, detail)

    thread = threading.Thread(target=lambda: context.run(pulse), daemon=True, name="correction-progress")
    thread.start()
    try:
        return operation()
    finally:
        stopped.set()
        thread.join(timeout=2.0)


def _format_user_content(episode_title: str, show_notes: str | None, cues: list[str], start: int, end: int) -> str:
    lines = ["TITLE: " + episode_title]
    if show_notes is not None:
        lines.extend(("SHOW NOTES:", show_notes))
    lines.append("TRANSCRIPT:")
    lines.extend(f"{index + 1}. {cues[index]}" for index in range(start, end))
    return "\n".join(lines) + "\n"

def _is_budget_overflow(error: ValueError, budget_error_type) -> bool:
    if budget_error_type is not None and isinstance(error, budget_error_type):
        return True
    # The isolated fake backend uses the same bounded-context wording without importing the runtime.
    message = str(error)
    return "exceed context window" in message or ("Prompt needs " in message and "model context is" in message)

def _require_backend_state(backend, expected_seed: int) -> None:
    actual_seed = getattr(backend, "seed", None)
    if type(actual_seed) is not int or actual_seed != expected_seed:
        raise _CorrectionError("correction-seed-mismatch", "The local model seed changed during a measured pass.")
    if getattr(backend, "temperature", None) != TEMPERATURE:
        raise _CorrectionError("correction-config-mismatch", "The local model temperature changed during a measured pass.")


def _try_measure(backend, instruction: str, content: str, expected_seed: int, fmt: dict, budget_error, pass_index: int):
    """Measure one candidate chunk; return PreparedPrompt, or None on context-budget overflow."""
    _require_backend_state(backend, expected_seed)
    try:
        prepared = _heartbeat(
            lambda: backend.measure_prompt(instruction, content, response_format=fmt),
            f"correction.pass.{pass_index}",
            f"Checking names and spellings locally (pass {pass_index} of 2)",
        )
    except ValueError as error:
        if _is_budget_overflow(error, budget_error):
            return None
        raise _CorrectionError("correction-model-unfit", "The local model cannot measure the correction prompt.") from None
    except Exception:
        raise _CorrectionError("correction-model-unfit", "The local model could not prepare the correction prompt.") from None
    _require_backend_state(backend, expected_seed)
    values = (prepared.token_count, prepared.context_size, prepared.output_reserve)
    if any(type(value) is not int or value <= 0 for value in values):
        raise _CorrectionError("correction-model-unfit", "The local model reported an invalid context budget.")
    if prepared.token_count + prepared.output_reserve > prepared.context_size:
        return None
    captured = getattr(prepared, "_generation_config", None)
    if captured is not None and captured != (TEMPERATURE, expected_seed):
        raise _CorrectionError("correction-seed-mismatch", "The measured prompt did not bind the active pass seed.")
    return prepared


def _generate_chunk(
    backend, instruction: str, content: str, fmt: dict, prepared, expected_seed: int, pass_index: int
) -> tuple[str, int]:
    from wilted import gguf_summary
    truncated_error = gguf_summary.SummaryOutputTruncated

    _require_backend_state(backend, expected_seed)
    captured = getattr(prepared, "_generation_config", None)
    if captured is not None and captured != (TEMPERATURE, expected_seed):
        raise _CorrectionError("correction-seed-mismatch", "The local model seed changed between measurement and generation.")
    try:
        raw_text, tokens = _heartbeat(
            lambda: (_require_backend_state(backend, expected_seed),
                     backend.generate(instruction, content, response_format=fmt, prepared_prompt=prepared))[1],
            f"correction.pass.{pass_index}",
            f"Checking names and spellings locally (pass {pass_index} of 2)",
        )
    except _CorrectionError:
        raise
    except truncated_error as error:
        raise _CorrectionError("correction-incomplete-output", "The local model truncated a correction reply.") from error
    except ValueError as error:
        if "generation request" in str(error) or "seed" in str(error).lower():
            raise _CorrectionError("correction-seed-mismatch", "The local model seed changed between measurement and generation.") from error
        raise _CorrectionError("correction-generation-failed", "The local model failed to complete a correction reply.") from error
    except Exception as error:
        raise _CorrectionError("correction-generation-failed", "The local model failed to generate corrections.") from error
    _require_backend_state(backend, expected_seed)
    if (not isinstance(raw_text, str) or not raw_text.strip()
            or len(_encode_utf8(raw_text, "Model reply")) > MAX_RAW_REPLY_UTF8_BYTES
            or type(tokens) is not int or tokens <= 0 or tokens > prepared.output_reserve):
        raise _CorrectionError("correction-incomplete-output", "The local model returned an invalid or incomplete reply.")
    return raw_text, tokens


def _parse_chunk_reply(raw_text: str) -> tuple[list[dict], list[str]]:
    try:
        parsed = json.loads(raw_text)
    except Exception as error:
        raise _CorrectionError("correction-invalid-output", "The local model returned malformed JSON.") from error
    if not isinstance(parsed, dict) or set(parsed) != {"replace", "unsure"}:
        raise _CorrectionError("correction-invalid-output", "The local model reply had an invalid top-level object.")

    raw_replace = parsed["replace"]
    if not isinstance(raw_replace, list) or len(raw_replace) > MAX_CHUNK_PROPOSALS:
        raise _CorrectionError("correction-output-overflow", "A local correction batch exceeded the 32-proposal limit.")
    proposals: list[dict] = []
    for item in raw_replace:
        if not isinstance(item, dict) or set(item) != {"from", "to", "rule", "why"}:
            raise _CorrectionError("correction-invalid-output", "A proposed replacement had an invalid object shape.")
        src, dst, rule, why = item["from"], item["to"], item["rule"], item["why"]
        if not all(isinstance(val, str) for val in (src, dst, rule, why)):
            raise _CorrectionError("correction-invalid-output", "Replacement fields must all be strings.")
        src_clean, dst_clean = src.strip(), dst.strip()
        if (not src_clean or not dst_clean or len(src) > MAX_OPERAND_CHARS or len(dst) > MAX_OPERAND_CHARS
                or rule not in ALLOWED_RULES or len(why) > MAX_WHY_CHARS
                or any(_has_control_char(value) for value in (src, dst, why))):
            raise _CorrectionError("correction-invalid-output", "A proposed replacement violated operand or reason limits.")
        proposals.append({"from": src_clean, "to": dst_clean, "rule": rule, "why": why})

    raw_unsure = parsed["unsure"]
    if not isinstance(raw_unsure, list) or len(raw_unsure) > MAX_PARSED_UNSURE:
        raise _CorrectionError("correction-invalid-output", "The local model returned an invalid unsure array.")
    unsure_names: list[str] = []
    for entry in raw_unsure:
        if not isinstance(entry, dict) or set(entry) != {"name", "line", "context", "query"}:
            raise _CorrectionError("correction-invalid-output", "An unsure entry had an invalid object shape.")
        name, line = entry["name"], entry["line"]
        context, query = entry["context"], entry["query"]
        if (not isinstance(name, str) or not name.strip() or len(name) > MAX_OPERAND_CHARS
                or type(line) is not int or line < 0
                or not isinstance(context, str) or len(context) > MAX_UNSURE_TEXT_CHARS
                or not isinstance(query, str) or len(query) > MAX_UNSURE_TEXT_CHARS
                or any(_has_control_char(value) for value in (name, context, query))):
            raise _CorrectionError("correction-invalid-output", "An unsure entry violated field type or length limits.")
        unsure_names.append(name.strip())
    return proposals, unsure_names


def _has_control_char(text: str) -> bool:
    # Match Foundation's controlCharacters, including invisible formatting controls.
    return any(unicodedata.category(char) in {"Cc", "Cf"} for char in text)


def _alnum_key(text: str) -> str:
    decomposed = unicodedata.normalize("NFD", text.casefold())
    return "".join(char for char in decomposed if unicodedata.category(char)[0] in "LN")


def _words(text: str) -> tuple[str, ...]:
    words: list[str] = []
    current: list[str] = []
    for char in unicodedata.normalize("NFD", text):
        if unicodedata.category(char)[0] in "LMN":
            current.append(char)
        elif current:
            words.append("".join(current).casefold())
            current.clear()
    if current:
        words.append("".join(current).casefold())
    return tuple(words)


def _shares_word(left: str, right: str) -> bool:
    left_words = {_alnum_key(word) for word in _words(left)} - {""}
    right_words = {_alnum_key(word) for word in _words(right)} - {""}
    return bool(left_words & right_words)

def _is_word_subsequence(shorter: tuple[str, ...], longer: tuple[str, ...]) -> bool:
    if not shorter or len(shorter) > len(longer):
        return False
    span = len(shorter)
    return any(longer[idx : idx + span] == shorter for idx in range(len(longer) - span + 1))

def _same_source(left: str, right: str) -> bool:
    if left.strip().casefold() == right.strip().casefold():
        return True
    key_left, key_right = _alnum_key(left), _alnum_key(right)
    return bool(key_left and key_left == key_right)

def _sources_match(left: str, right: str) -> bool:
    if _same_source(left, right):
        return True
    words_left, words_right = _words(left), _words(right)
    return _is_word_subsequence(words_left, words_right) or _is_word_subsequence(words_right, words_left)

def _proposals_conflict(left: dict, right: dict) -> bool:
    left_from, left_to, right_from, right_to = left["from"], left["to"], right["from"], right["to"]
    if _same_source(left_from, right_from):
        return not (left_from == right_from and left_to == right_to)
    words_left, words_right = _words(left_from), _words(right_from)
    if _is_word_subsequence(words_left, words_right) or _is_word_subsequence(words_right, words_left):
        to_left, to_right = _alnum_key(left_to), _alnum_key(right_to)
        return (left_to != right_to) if (not to_left or not to_right) else not (to_left in to_right or to_right in to_left)
    return False


def _merge_passes(pass_batches: list[list[tuple[list[dict], list[str]]]]) -> tuple[list[dict], list[dict]]:
    unsure_names: list[str] = []
    conflicted_sources: set[str] = set()
    for batches in pass_batches:
        flat_proposals: list[dict] = []
        for proposals, batch_unsure in batches:
            flat_proposals.extend(proposals)
            unsure_names.extend(batch_unsure)
        for idx, left in enumerate(flat_proposals):
            for right in flat_proposals[idx + 1 :]:
                if _proposals_conflict(left, right):
                    conflicted_sources.update((left["from"], right["from"]))

    merged_replies: list[list[dict]] = []
    for batches in pass_batches:
        deduped: list[dict] = []
        seen_pairs: set[tuple[str, str]] = set()
        for proposals, _ in batches:
            for item in proposals:
                src, dst = item["from"], item["to"]
                if any(_sources_match(src, bad) for bad in conflicted_sources):
                    continue
                if any(_shares_word(src, name) or _shares_word(dst, name) for name in unsure_names):
                    continue
                if (src, dst) not in seen_pairs:
                    seen_pairs.add((src, dst))
                    deduped.append(item)
        if len(deduped) > MAX_LOGICAL_REPLY_REPLACEMENTS:
            raise _CorrectionError("correction-output-overflow", "A merged correction reply exceeded 128 replacements.")
        merged_replies.append(deduped)
    return merged_replies[0], merged_replies[1]


def _run_single_pass(
    backend, instruction: str, episode_title: str, show_notes: str | None,
    cues: list[str], pass_index: int, seed: int,
) -> tuple[list[tuple[list[dict], list[str]]], list[list[int]], int]:
    from wilted import gguf_summary
    budget_error = getattr(gguf_summary, "PromptBudgetExceeded", None)

    backend.seed = seed
    _require_backend_state(backend, seed)
    batches: list[tuple[list[dict], list[str]]] = []
    ranges: list[list[int]] = []
    token_total, start, total_cues = 0, 0, len(cues)
    proposal_count = unsure_count = 0

    while start < total_cues:
        fmt = response_format()
        full_content = _format_user_content(episode_title, show_notes, cues, start, total_cues)
        prepared = _try_measure(backend, instruction, full_content, seed, fmt, budget_error, pass_index)
        best = (total_cues, full_content, fmt, prepared) if prepared is not None else None
        if best is None:
            low, high = start + 1, total_cues - 1
            while low <= high:
                mid = (low + high) // 2
                sub_fmt = response_format()
                sub_content = _format_user_content(episode_title, show_notes, cues, start, mid)
                sub_prepared = _try_measure(backend, instruction, sub_content, seed, sub_fmt, budget_error, pass_index)
                if sub_prepared is None:
                    high = mid - 1
                else:
                    best = (mid, sub_content, sub_fmt, sub_prepared)
                    low = mid + 1
        if best is None:
            raise _CorrectionError("correction-context-unavailable", "The local model context cannot fit a transcript cue.")
        end, content, chosen_fmt, chosen_prepared = best
        raw_text, tokens = _generate_chunk(backend, instruction, content, chosen_fmt, chosen_prepared, seed, pass_index)
        parsed_batch = _parse_chunk_reply(raw_text)
        proposal_count += len(parsed_batch[0])
        unsure_count += len(parsed_batch[1])
        if proposal_count > MAX_LOGICAL_REPLY_REPLACEMENTS or unsure_count > MAX_LOGICAL_UNSURE:
            raise _CorrectionError("correction-output-overflow", "A local correction pass exceeded its response limits.")
        batches.append(parsed_batch)
        ranges.append([start, end])
        token_total += tokens
        start = end
        reporting.progress(
            f"correction.pass.{pass_index}",
            f"Checking names and spellings locally (pass {pass_index} of 2)",
            ((pass_index - 1) + (start / total_cues)) / 2.0,
        )

    if not ranges or ranges[0][0] != 0 or ranges[-1][1] != total_cues or any(
        left[1] != right[0] or left[0] >= left[1] for left, right in zip(ranges, ranges[1:])
    ) or any(r[0] >= r[1] for r in ranges):
        raise _CorrectionError("correction-incomplete-coverage", "Local transcript correction did not cover every cue.")
    return batches, ranges, token_total


def run_correction(request: dict) -> dict:
    request_id, instruction, episode_title, show_notes, cues, model, expected_identity = _validated(request)
    model_digest, model_stat = _heartbeat(
        lambda: _model_identity(model), "correction.model.verify", "Verifying local Gemma 4 E4B model"
    )
    if expected_identity is not None and model_digest != expected_identity:
        raise _CorrectionError("correction-model-changed", "The local Gemma 4 E4B model changed before GPU admission.")

    reporting.progress("correction.wait", "Waiting for exclusive local model admission")
    backend = None
    try:
        with gpu_admission.prepare_ad_model_lock(model, aligned_stt=False):
            _unchanged_model(model, model_stat)
            from wilted import llm
            try:
                try:
                    backend = llm.create_backend(
                        "gguf", model=model, max_tokens=OUTPUT_RESERVE_TOKENS, temperature=TEMPERATURE, n_ctx=CONTEXT_TOKENS
                    )
                    _heartbeat(backend.load, "correction.load", "Loading local Gemma 4 E4B model")
                except Exception:
                    raise _CorrectionError(
                        "correction-load-failed", "The local correction model could not be loaded."
                    ) from None
                p1_batches, p1_ranges, p1_tokens = _run_single_pass(
                    backend, instruction, episode_title, show_notes, cues, 1, PASS_SEEDS[0]
                )
                p2_batches, p2_ranges, p2_tokens = _run_single_pass(
                    backend, instruction, episode_title, show_notes, cues, 2, PASS_SEEDS[1]
                )
                first_reply, second_reply = _merge_passes([p1_batches, p2_batches])
                _unchanged_model(model, model_stat)
                result = {
                    "ok": True, "protocolVersion": PROTOCOL_VERSION, "operation": "correctTranscript",
                    "requestID": request_id,
                    "inputDigest": compute_input_digest(instruction, episode_title, show_notes, cues),
                    "modelIdentity": model_digest,
                    "coverage": "whole", "inputCueCount": len(cues), "seeds": [PASS_SEEDS[0], PASS_SEEDS[1]],
                    "passCueRanges": [p1_ranges, p2_ranges], "completionTokens": [p1_tokens, p2_tokens],
                    "replies": [first_reply, second_reply],
                }
            finally:
                if backend is not None:
                    try:
                        backend.close()
                    except Exception as error:
                        raise _CorrectionError(
                            "correction-cleanup-failed", "The local correction model could not release GPU memory."
                        ) from error
    except _CorrectionError:
        raise
    except WorkerError:
        raise _CorrectionError("correction-admission-failed", "Exclusive local model admission failed.") from None
    except Exception:
        raise _CorrectionError("correction-failed", "Local transcript correction failed.") from None

    _unchanged_model(model, model_stat)
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_SERIALIZED_RESPONSE_UTF8_BYTES:
        raise _CorrectionError("correction-output-overflow", "The local correction response exceeded its size limit.")
    reporting.progress("correction.complete", "Local transcript correction ready", 1.0)
    return result
