"""Worker module split from wilted_pipeline.py."""
from __future__ import annotations
import contextlib
import contextvars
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
from dataclasses import dataclass, is_dataclass, replace
from hashlib import sha256
from pathlib import Path
from . import reporting as _worker_reporting
from .constants import ALIGNED_TIMING_TAIL_ALLOWANCE_S, FFPROBE_TIMEOUT_S, NOMINATED_SECONDS_FLOOR, NOMINATED_SHARE_FLOOR, RENDER_DURATION_TOLERANCE_S, RENDER_PROGRESS_INTERVAL_S, RENDER_TIMEOUT_S, SILENCE_MIN_KEEP_S, SPLIT_WORD_CONTIGUITY_TOLERANCE_S
from .render_graph import keep_segment_graph
from .reporting import WorkerError


@dataclass(frozen=True)
class CloudRenderBounds:
    """Private monotonic time bounds passed by the cloud prepare server."""

    hard_deadline: float
    hard_duration_s: float

    @property
    def cleanup_reserve_s(self) -> float:
        return min(20.0, self.hard_duration_s / 3.0)

    @property
    def optional_deadline(self) -> float:
        return self.hard_deadline - self.cleanup_reserve_s

    @property
    def silence_detect_limit_s(self) -> float:
        return self.hard_duration_s / 5.0

    @property
    def trim_render_limit_s(self) -> float:
        return self.hard_duration_s / 2.0


@dataclass(frozen=True)
class _StageLimit:
    deadline: float
    timeout_code: str | None = None


_CLOUD_BOUNDS: contextvars.ContextVar[CloudRenderBounds | None] = contextvars.ContextVar(
    "wilted_cloud_render_bounds", default=None
)
_STAGE_DEADLINE: contextvars.ContextVar[_StageLimit | None] = contextvars.ContextVar(
    "wilted_stage_deadline", default=None
)


@contextlib.contextmanager
def cloud_render_bounds(bounds: CloudRenderBounds | None):
    """Scope private cloud render bounds to one worker invocation."""
    bounds_token = _CLOUD_BOUNDS.set(bounds)
    stage_token = _STAGE_DEADLINE.set(None)
    try:
        yield bounds
    finally:
        _STAGE_DEADLINE.reset(stage_token)
        _CLOUD_BOUNDS.reset(bounds_token)


def active_cloud_bounds() -> CloudRenderBounds | None:
    """Return the active cloud render bounds, or ``None`` for local runs."""
    return _CLOUD_BOUNDS.get()


def active_deadline() -> tuple[float | None, str | None]:
    """Return the tightest active ``(monotonic_deadline, timeout_code)``."""
    stage = _STAGE_DEADLINE.get()
    bounds = _CLOUD_BOUNDS.get()
    if bounds is not None and (stage is None or bounds.hard_deadline < stage.deadline):
        return bounds.hard_deadline, "cut-render-timeout"
    if stage is None:
        return None, None
    return stage.deadline, stage.timeout_code


@contextlib.contextmanager
def stage_deadline(deadline: float | None, *, timeout_code: str | None = None):
    """Tighten the active deadline for one stage and restore it on exit."""
    if deadline is None:
        yield
        return
    current_deadline, current_code = active_deadline()
    if current_deadline is not None and current_deadline < deadline:
        chosen_deadline = current_deadline
        chosen_code = current_code
    else:
        chosen_deadline = deadline
        chosen_code = timeout_code if timeout_code is not None else current_code
    token = _STAGE_DEADLINE.set(_StageLimit(chosen_deadline, chosen_code))
    try:
        yield
    finally:
        _STAGE_DEADLINE.reset(token)


def check_stage_deadline(default_code: str = "cut-render-timeout") -> None:
    """Fail immediately when the active cloud or stage deadline has already passed."""
    deadline, stage_code = active_deadline()
    if deadline is not None and time.monotonic() >= deadline:
        code = stage_code or default_code
        raise WorkerError(code, f"cloud render deadline exceeded ({code})")


def cleanup_graces(term_s: float = 2.0, kill_s: float = 2.0) -> tuple[float, float]:
    """Return TERM and KILL wait bounds, staying inside any cloud hard deadline."""
    bounds = _CLOUD_BOUNDS.get()
    if bounds is None:
        return term_s, kill_s
    remaining = bounds.hard_deadline - time.monotonic()
    if remaining <= 0.1:
        return 0.0, min(kill_s, 0.1)
    return min(term_s, remaining * 0.4), min(kill_s, remaining * 0.4)


def _resolve_timeout(normal_timeout_s: float, default_code: str, *, now: float) -> tuple[float, float, str]:
    """Return ``(effective_s, deadline, timeout_code)`` using a single ``now`` reading."""
    normal = float(normal_timeout_s)
    deadline, stage_code = active_deadline()
    if deadline is None:
        return normal, now + normal, default_code
    remaining = deadline - now
    if remaining <= 0.0:
        code = stage_code or default_code
        raise WorkerError(code, f"cloud render deadline exceeded ({code})")
    if remaining <= normal:
        return remaining, deadline, stage_code or default_code
    return normal, now + normal, default_code

@dataclass(frozen=True)
class KeepInterval:
    """One span of the original audio that survives the cut."""

    start_s: float
    end_s: float
    output_start_s: float

    @property
    def duration_s(self) -> float:
        return self.end_s - self.start_s

@dataclass(frozen=True)
class CachedAlignedSegment:
    """The detector-compatible shape reconstructed from an aligned STT cache."""

    text: str
    start_s: float
    end_s: float

def build_keep_map(keep_segments: list[tuple[float, float]]) -> list[KeepInterval]:
    """Turn ffmpeg's keep spans into a map from original time to output time."""
    intervals: list[KeepInterval] = []
    output = 0.0
    for start, end in keep_segments:
        if end <= start:
            continue
        intervals.append(KeepInterval(start_s=start, end_s=end, output_start_s=output))
        output += end - start
    return intervals

def serialize_keep_map(keeps: list[KeepInterval]) -> list[dict]:
    """Round one self-consistent original-to-output map for the Swift contract."""
    serialized: list[dict] = []
    output = 0.0
    for keep in keeps:
        start, end = round(keep.start_s, 3), round(keep.end_s, 3)
        serialized.append({
            "startSeconds": start,
            "endSeconds": end,
            "outputStartSeconds": round(output, 3),
        })
        output += end - start
    return serialized

def effective_removed_intervals(keeps: list[KeepInterval], total_seconds: float) -> list[tuple[float, float]]:
    """Return the exact complement of the rendered keep map."""
    removed: list[tuple[float, float]] = []
    cursor = 0.0
    for keep in keeps:
        if keep.start_s > cursor:
            removed.append((cursor, keep.start_s))
        cursor = keep.end_s
    if cursor < total_seconds:
        removed.append((cursor, total_seconds))
    return removed

def build_effective_cut_map(detections, total_seconds: float) -> tuple[list[tuple[float, float]], list[KeepInterval]]:
    """Validate and union the exact nominated cuts, then return their complement.

    The archive helper pads every nomination by half a second on each side and
    then merges across whatever is left between two of them, so a short
    programme interstitial that both neighbours were correctly nominated
    *around* disappears with them. A v2 render owns its whole map instead:
    overlapping nominations are unioned, every programme gap of at least
    ``SILENCE_MIN_KEEP_S`` survives at its true length, and the only slack
    allowed is the small tail overrun an aligned transcript legitimately
    reports past the encoder's last frame.

    A shorter gap is not programme. Two cuts that meet at a speech-segment
    boundary often differ by a rounding error, and the kept sliver between
    them cannot be reported: it rounds to nothing, or pause trimming drops it
    and leaves two advertisements touching, which the app refuses. Such a
    sliver joins the cut beside it, at the start, between cuts and at the end.
    """
    if not (total_seconds > 0 and total_seconds < float("inf")):
        raise WorkerError("cut-unsafe", "source duration is not finite and positive")
    cuts: list[tuple[float, float]] = []
    for ad in detections:
        try:
            start, end = float(ad.start_s), float(ad.end_s)
        except (AttributeError, TypeError, ValueError) as error:
            raise WorkerError("cut-unsafe", "ad analysis returned malformed timing") from error
        if not (start >= 0 and start < end and start < float("inf") and end < float("inf")):
            raise WorkerError("cut-unsafe", "ad analysis returned non-finite or invalid timing")
        if start >= total_seconds or end > total_seconds + ALIGNED_TIMING_TAIL_ALLOWANCE_S:
            raise WorkerError("cut-unsafe", "ad analysis returned timing outside the source audio")
        cuts.append((start, min(end, total_seconds)))
    cuts.sort()
    merged: list[tuple[float, float]] = []
    slivers = 0
    for start, end in cuts:
        if merged and start - merged[-1][1] < SILENCE_MIN_KEEP_S:
            slivers += start > merged[-1][1]
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    if merged and 0 < merged[0][0] < SILENCE_MIN_KEEP_S:
        slivers += 1
        merged[0] = (0.0, merged[0][1])
    if merged and 0 < total_seconds - merged[-1][1] < SILENCE_MIN_KEEP_S:
        slivers += 1
        merged[-1] = (merged[-1][0], total_seconds)
    if slivers:
        _worker_reporting.progress(
            "ads.cut.slivers", f"{slivers} kept slivers under {SILENCE_MIN_KEEP_S * 1000:g} ms joined to the cut beside them"
        )
    keeps: list[tuple[float, float]] = []
    cursor = 0.0
    for start, end in merged:
        if start > cursor:
            keeps.append((cursor, start))
        cursor = max(cursor, end)
    if cursor < total_seconds:
        keeps.append((cursor, total_seconds))
    return merged, build_keep_map(keeps)


def validate_aligned_segments(segments, total_seconds: float) -> list:
    """Fail closed when detector timing is not finite and audio-aligned."""
    if not isinstance(total_seconds, (int, float)) or not float(total_seconds) > 0 or not float(total_seconds) < float("inf"):
        raise WorkerError("aligned-timing-invalid", "audio duration is not finite and positive")
    if not segments:
        raise WorkerError("aligned-timing-unavailable", "aligned speech-to-text returned no timed segments")
    # Deliberately not sorted. Sorting here would make the ordering check
    # below vacuous, and the live path already hands over time-ordered
    # segments; a cache that does not is corrupt, and quietly repairing it
    # would aim real cuts using timing nothing has vouched for.
    ordered = list(segments)
    previous_start = -1.0
    for segment in ordered:
        try:
            start, end = float(segment.start_s), float(segment.end_s)
        except (AttributeError, TypeError, ValueError) as error:
            raise WorkerError("aligned-timing-invalid", "aligned speech-to-text has malformed timestamps") from error
        if not (start >= 0 and start < end and start < float("inf") and end < float("inf")):
            raise WorkerError("aligned-timing-invalid", "aligned speech-to-text has non-finite or unordered timestamps")
        if (start < previous_start or start >= total_seconds
                or end > total_seconds + ALIGNED_TIMING_TAIL_ALLOWANCE_S):
            raise WorkerError("aligned-timing-invalid", "aligned speech-to-text does not fit the downloaded audio")
        previous_start = start
    return ordered

def _render_codec_arguments(output_path: Path) -> list[str]:
    """Choose a compatible audio codec for the original MP3 or M4A/AAC container."""
    suffix = output_path.suffix.lower()
    if suffix == ".mp3":
        return ["-c:a", "libmp3lame"]
    if suffix in {".m4a", ".aac"}:
        return ["-c:a", "aac"] + (["-movflags", "+faststart"] if suffix == ".m4a" else [])
    raise WorkerError("cut-container-unsupported", f"accurate ad removal does not support {suffix or 'this audio container'}")

def _terminate_render(process) -> None:
    """Never leave an ffmpeg child running after its wait has ended."""
    try:
        if process.poll() is not None:
            return
        term_grace, kill_grace = cleanup_graces(2.0, 2.0)
        for stop, grace in (("terminate", term_grace), ("kill", kill_grace)):
            if stop == "terminate" and grace <= 0.0:
                continue
            try:
                getattr(process, stop)()
                process.wait(timeout=grace)
                return
            except (subprocess.TimeoutExpired, OSError):
                continue
    finally:
        if getattr(process, "stderr", None) is not None:
            with contextlib.suppress(OSError):
                process.stderr.close()

def _run_render_with_progress(command: list[str], *, timeout_s: float,
                              stage: str = "ads.cut.render.progress") -> str:
    """Wait for ffmpeg with a heartbeat and a bound instead of in silence.

    A full episode re-encodes for minutes while the caller holds the shared
    admission slot. `subprocess.run` reports none of that and would wait on a
    wedged encoder indefinitely, so the wait is polled, reported every second
    under `stage`, and cut off once it exceeds its limit. Returns ffmpeg's
    stderr, which is where an analysis pass such as `silencedetect` reports.
    """
    started = time.monotonic()
    effective_s, deadline, timeout_code = _resolve_timeout(
        timeout_s, "cut-render-timeout", now=started
    )
    process = None
    stderr = ""
    try:
        process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                if timeout_code == "cut-render-timeout":
                    raise WorkerError(timeout_code, f"ffmpeg exceeded its {effective_s:.0f}s limit")
                raise WorkerError(timeout_code, f"cloud render deadline exceeded ({timeout_code})")
            try:
                _, stderr = process.communicate(timeout=min(RENDER_PROGRESS_INTERVAL_S, remaining))
            except subprocess.TimeoutExpired:
                _worker_reporting.progress(stage, f"ffmpeg running for {time.monotonic() - started:.0f}s")
                continue
            break
    except BaseException:
        if process is not None:
            _terminate_render(process)
        raise
    if process.returncode != 0:
        raise WorkerError("cut-render-failed", f"ffmpeg exited {process.returncode}: {(stderr or '').strip()[-2048:]}")
    return stderr or ""

def render_keep_segments(audio_path: Path, output_path: Path, keeps: list[KeepInterval], *,
                         timeout_s: float = RENDER_TIMEOUT_S) -> None:
    """Accurately re-encode every keep interval into an atomic replacement."""
    if audio_path.resolve() == output_path.resolve():
        raise WorkerError("cut-output-alias", "prepared output must not replace its input in place")
    if not keeps:
        raise WorkerError("cut-unsafe", "no meaningful programme audio remains after ad detection")
    graph = keep_segment_graph(keeps)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = output_path.with_name(f".{output_path.stem}.rendering-{os.getpid()}{output_path.suffix}")
    temporary.unlink(missing_ok=True)
    command = ["ffmpeg", "-y", "-v", "error", "-i", str(audio_path), "-filter_complex", graph,
               "-map", "[outa]", *_render_codec_arguments(output_path), str(temporary)]
    _worker_reporting.progress("ads.cut.render", f"accurately re-encoding {len(keeps)} kept intervals")
    try:
        _run_render_with_progress(command, timeout_s=timeout_s)
        if not temporary.is_file() or temporary.stat().st_size == 0:
            raise WorkerError("cut-output-empty", "ffmpeg produced no playable audio")
        measured = probe_duration(temporary)
        declared = sum(keep.duration_s for keep in keeps)
        if not (measured > 0 and measured < float("inf") and abs(measured - declared) <= RENDER_DURATION_TOLERANCE_S):
            raise WorkerError("cut-duration-mismatch", f"rendered {measured:.3f}s but keep map declares {declared:.3f}s")
        check_stage_deadline("cut-render-timeout")
        os.replace(temporary, output_path)
    except WorkerError:
        raise
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise WorkerError("cut-render-failed", f"accurate ffmpeg render failed: {type(error).__name__}: {error}") from error
    finally:
        temporary.unlink(missing_ok=True)

def remap_cues(cues: list[dict], keeps: list[KeepInterval]) -> list[dict]:
    """Move cue timing onto the cut audio's clock.

    Cutting ads shifts every timestamp after the first cut, so a transcript
    that was synchronised with the download is wrong the moment the file is
    rewritten. The previous pipeline never did this -- its transcript was read,
    not followed -- which is why this is new code rather than a port.

    A cue landing entirely inside a removed span is dropped. A cue straddling a
    boundary keeps its whole text and is bracketed by the surviving audio: the
    text may then include a few words that were cut, which is a smaller error
    than dropping a line of real content or leaving the timing pointing at
    audio that no longer exists.
    """
    if not keeps:
        return []
    remapped: list[dict] = []
    for cue in cues:
        start, end = float(cue["startSeconds"]), float(cue["endSeconds"])
        covered = [k for k in keeps if k.end_s > start and k.start_s < end]
        if not covered:
            continue
        first, last = covered[0], covered[-1]
        new_start = first.output_start_s + max(0.0, start - first.start_s)
        new_end = last.output_start_s + min(last.duration_s, max(0.0, end - last.start_s))
        if new_end < new_start:
            new_end = new_start
        moved = {
            "startSeconds": round(new_start, 3),
            "endSeconds": round(new_end, 3),
            "text": cue["text"],
        }
        # Cutting an advertisement out moves a cue; it does not change who said
        # it.  This dict is rebuilt by hand, so the key has to be carried
        # explicitly or it is dropped without a word.
        if cue.get("speaker"):
            moved["speaker"] = cue["speaker"]
        remapped.append(moved)
    # Cutting can pull two cues onto the same instant. Order is a contract
    # invariant on the Swift side, so it is restored here rather than there.
    remapped.sort(key=lambda c: c["startSeconds"])
    return remapped

def in_time_order(segments):
    """Return the segments in the order every consumer already assumes.

    Speech-to-text runs in 120-second GPU windows with 15 seconds of overlap,
    and stitching those windows can emit a segment that starts before the one
    ahead of it. The display cues never showed it because `segments_to_cues`
    sorts, but the detector is handed this list unsorted and reads it by
    position: which segments fall in a classification window, where a coarse
    run begins and ends, and which segment the opening review calls first all
    depend on the order being time order. The aligned cache is the only thing
    that ever objected, and it objects by declining to save, so every episode
    paid for speech-to-text twice and nothing said why.
    """
    # A tier that found nothing returns None, and "nothing, in order" is still
    # nothing; sorting is not the place to turn that into an empty list.
    if not segments:
        return segments
    return sorted(segments, key=lambda segment: (float(segment.start_s), float(segment.end_s)))

_SENTENCE_ENDINGS = (".", "?", "!")

def join_split_words(segments) -> list:
    """Reattach word fragments that speech-to-text cut off a segment's start.

    The aligner closes a segment once it reaches its duration cap without
    checking whether the next token begins a word, so a cue can end on "meas"
    while the next one opens on "urable". A token that starts a word begins
    with whitespace, which marks everything ahead of the first such token in
    a segment as the tail of its predecessor's last word. That tail moves back
    onto the predecessor, extending its end to the last moved token, and the
    segment then starts at its first remaining token. A segment made only of
    continuation tokens is merged into its predecessor whole.

    A pair is left alone when either side has no aligned tokens, when the
    predecessor already ends a sentence, when the fragment is not contiguous
    with the predecessor's last token within the alignment tolerance (a gap or
    overlapping stitch, not a split word),
    or when the segment's text does not begin with the fragment's text. Text
    and tokens that disagree are not a basis for rewriting either.

    Args:
        segments: Time-ordered transcript segments. Segments carrying a
            ``tokens`` tuple must be dataclass instances; segments without
            tokens pass through unchanged.

    Returns:
        A new list of segments. The inputs are never mutated; changed
        segments are copies made with ``dataclasses.replace``.
    """
    joined: list = []
    for segment in segments:
        result = _join_onto_previous(joined[-1], segment) if joined else None
        if result is None:
            joined.append(segment)
            continue
        joined[-1], remainder = result
        if remainder is not None:
            joined.append(remainder)
    return joined

def _join_onto_previous(previous, segment):
    """Return ``(previous, remainder or None)`` after a join, or ``None`` when the pair stays as is."""
    previous_tokens = getattr(previous, "tokens", None)
    tokens = getattr(segment, "tokens", None)
    if not previous_tokens or not tokens or not is_dataclass(previous) or not is_dataclass(segment):
        return None
    if previous.text.rstrip().endswith(_SENTENCE_ENDINGS):
        return None
    split = next((index for index, token in enumerate(tokens) if token.text[:1].isspace()), len(tokens))
    if split == 0:
        return None
    moved, remaining = tuple(tokens[:split]), tuple(tokens[split:])
    if abs(float(moved[0].start_s) - float(previous_tokens[-1].end_s)) > SPLIT_WORD_CONTIGUITY_TOLERANCE_S:
        return None
    fragment = "".join(token.text for token in moved)
    text = segment.text.lstrip()
    if not text.startswith(fragment):
        return None
    rest = " ".join(text[len(fragment):].split())
    merged_text = " ".join((previous.text.rstrip() + fragment).split())
    merged_end = max(float(previous.end_s), float(moved[-1].end_s))
    if not rest:
        # Nothing but the fragment: the whole segment belongs to its predecessor.
        extended = replace(previous, text=merged_text, end_s=max(merged_end, float(segment.end_s)),
                           tokens=tuple(previous_tokens) + tuple(tokens))
        return extended, None
    if not remaining:
        return None
    new_start = max(float(segment.start_s), float(remaining[0].start_s))
    if not new_start < float(segment.end_s):
        return None
    extended = replace(previous, text=merged_text, end_s=merged_end, tokens=tuple(previous_tokens) + moved)
    return extended, replace(segment, text=rest, start_s=new_start, tokens=remaining)

def segments_to_cues(segments) -> list[dict]:
    """Project the previous pipeline's segments onto the cue contract.

    Token-level timing is dropped on purpose: it is input to ad-boundary
    refinement, not durable state, and keeping it would multiply the stored
    transcript several times over for no reading benefit.
    """
    cues: list[dict] = []
    for segment in segments:
        text = (segment.text or "").strip()
        if not text:
            continue
        start = max(0.0, float(segment.start_s))
        end = max(start, float(segment.end_s))
        cue = {"startSeconds": round(start, 3), "endSeconds": round(end, 3), "text": text}
        # Only published transcripts name anyone.  Speech-to-text segments have
        # no such attribute, so this asks rather than assumes.
        speaker = getattr(segment, "speaker", None)
        if speaker:
            cue["speaker"] = speaker
        cues.append(cue)
    cues.sort(key=lambda c: c["startSeconds"])
    return cues

def cues_to_text(cues: list[dict]) -> str:
    return " ".join(cue["text"] for cue in cues).strip()

def probe_duration(audio_path: Path) -> float:
    timeout_s, _deadline, timeout_code = _resolve_timeout(
        FFPROBE_TIMEOUT_S, "probe-timeout", now=time.monotonic()
    )
    try:
        result = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=noprint_wrappers=1:nokey=1", str(audio_path)],
            capture_output=True, text=True, check=True, timeout=timeout_s,
        )
    except subprocess.TimeoutExpired as error:
        if timeout_code == "probe-timeout":
            raise WorkerError(timeout_code, f"ffprobe did not answer within {timeout_s:g}s") from error
        raise WorkerError(timeout_code, f"cloud render deadline exceeded ({timeout_code})") from error
    return float(result.stdout.strip())
