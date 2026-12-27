"""Measured, opt-in integrated-loudness normalization for prepared episodes."""
from __future__ import annotations

import contextlib
import json
import math
import os
import re
import selectors
import signal
import subprocess
import threading
import time
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pathlib import Path

from . import cue_timing as _cue
from . import reporting
from .constants import FFPROBE_TIMEOUT_S, RENDER_PROGRESS_INTERVAL_S, RENDER_TIMEOUT_S
from .reporting import WorkerError

TARGET_I = -16.0
TARGET_TP = -1.5
# Short-speech limiter ceiling sits below TARGET_TP so the AAC/MP3 encode's
# inter-sample overshoot still passes the TARGET_TP + 0.1 acceptance check.
_SHORT_LIMITER_CEILING_DBTP = -2.0
_SHORT_RETRY_TOLERANCE_LU = 0.3
_SHORT_MAX_RENDERS = 4
# Limiting absorbs part of each gain step; measured Kokoro voices return about
# 0.5-0.9 LU per dB, so the first correction assumes 0.6 and later ones use the
# slope observed between the last two renders, clamped to this range.
_SHORT_FIRST_SLOPE = 0.6
_SHORT_SLOPE_RANGE = (0.2, 1.0)
# Low AAC bitrates add up to ~1.4 dB of true-peak overshoot on some voices; at
# 128 kbps the measured overshoot stays near 0.1 dB.
_SHORT_BITRATE = "128k"
VOICE_LEVEL_FILTER = "dynaudnorm=f=500:g=3:p=0.95:m=30:r=0.1,alimiter=limit=0.5:attack=5:release=50:level=0"
_JSON_OBJECT = re.compile(r"\{[^{}]*\}", re.DOTALL)
# The paired input measurements keep at most one candidate JSON object in
# memory each; every other byte ffmpeg prints is drained in bounded chunks and
# discarded, so a chatty encoder can neither deadlock the pipe nor grow the
# worker. Content past this bound is dropped while brace scanning continues.
_MEASURE_CAPTURE_LIMIT_BYTES = 64 * 1024
_MEASURE_DRAIN_CHUNK_BYTES = 64 * 1024
# One shared TERM deadline and then one shared KILL deadline reap both
# children together, keeping an interrupted pass inside the supervisor's
# five-second termination grace. Two serial single-child shutdowns would not.
_MEASURE_REAP_TERM_S = 2.0
_MEASURE_REAP_KILL_S = 2.0
_MEASURE_STAGES = ("audio.loudness.measure.progress", "audio.loudness.measure.level.progress")


def _measurement_command(path: Path, *, filter_chain: str | None = None) -> list[str]:
    """The exact ffmpeg analysis pass for one loudness measurement."""
    analysis = ",".join(part for part in (filter_chain,
                                          f"loudnorm=I={TARGET_I}:TP={TARGET_TP}:LRA=11:print_format=json")
                        if part)
    return ["ffmpeg", "-hide_banner", "-nostats", "-v", "info", "-i", str(path), "-map", "0:a:0",
            "-af", analysis, "-f", "null", "-"]


def _parse_measurement(measurement: str) -> tuple[float, float]:
    """Turn one loudness JSON object into verified finite measurements."""
    try:
        data = json.loads(measurement)
        integrated, peak = float(data["input_i"]), float(data["input_tp"])
    except (KeyError, TypeError, ValueError, OverflowError, RecursionError) as error:
        raise WorkerError("loudness-measure-failed", "ffmpeg returned invalid loudness measurements") from error
    if not (math.isfinite(integrated) and math.isfinite(peak)):
        raise WorkerError("loudness-measure-failed", "audio has no measurable integrated loudness")
    return integrated, peak


def measure(path: Path, *, filter_chain: str | None = None,
            stage: str = "audio.loudness.measure.progress") -> tuple[float, float]:
    """Return measured LUFS and true peak dBTP, reporting under the pass's stage."""
    command = _measurement_command(path, filter_chain=filter_chain)
    stderr = _cue._run_render_with_progress(command, timeout_s=RENDER_TIMEOUT_S, stage=stage)
    match = _JSON_OBJECT.search(stderr)
    if not match:
        raise WorkerError("loudness-measure-failed", "ffmpeg returned no loudness measurement")
    return _parse_measurement(match.group(0))


class _FirstBraceObject:
    """Stream the same first non-nested object as _JSON_OBJECT, with a size limit."""

    def __init__(self) -> None:
        self._candidate: bytearray | None = None
        self._complete = False
        self._oversized = False

    def feed(self, chunk: bytes) -> None:
        if self._complete:
            return
        start = 0
        for brace in re.finditer(rb"[{}]", chunk):
            if brace[0] == b"{":
                # A nested opening disqualifies the outer pair, just as in the regex.
                self._candidate = bytearray()
                self._oversized = False
                start = brace.start()
            elif self._candidate is not None:
                self._retain(chunk[start:brace.end()])
                self._complete = True
                return
        if self._candidate is not None:
            self._retain(chunk[start:])

    def _retain(self, piece: bytes) -> None:
        assert self._candidate is not None
        room = _MEASURE_CAPTURE_LIMIT_BYTES - len(self._candidate)
        self._candidate.extend(piece[:room])
        if len(piece) > room:
            self._oversized = True

    def measurement(self) -> tuple[float, float]:
        if not self._complete or self._candidate is None:
            raise WorkerError("loudness-measure-failed", "ffmpeg returned no loudness measurement")
        if self._oversized:
            raise WorkerError("loudness-measure-failed", "ffmpeg loudness measurement exceeded 64 KiB")
        # Decode only the selected object, once, even across split UTF-8 reads.
        return _parse_measurement(self._candidate.decode("utf-8", errors="replace"))


class _MeasurementChild:
    """Keep the command's result, pipe and heartbeat clock in the same slot."""

    def __init__(self, command: list[str], stage: str):
        self.stage = stage
        self.capture = _FirstBraceObject()
        self.result: tuple[float, float] | None = None
        self.started = time.monotonic()
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    @property
    def running(self) -> bool:
        return self.process.poll() is None


@contextlib.contextmanager
def _defer_worker_termination():
    """Let the worker's SIGTERM handler unwind only after a child has an owner.

    Blocking the signal with a thread mask would also block it in ffmpeg.
    Leave the default handling of non-worker callers alone.
    """
    handler = signal.getsignal(signal.SIGTERM)
    if not callable(handler) or threading.current_thread() is not threading.main_thread():
        yield
        return
    pending = False

    def defer(signum, frame):
        nonlocal pending
        pending = True

    signal.signal(signal.SIGTERM, defer)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, handler)
        if pending:
            handler(signal.SIGTERM, None)


def _measure_pair(audio_path: Path) -> tuple[tuple[float, float], tuple[float, float]]:
    """Read the same edited programme twice. Only filtered metrics set gain."""
    return _run_measurement_pair([
        _measurement_command(audio_path),
        _measurement_command(audio_path, filter_chain=VOICE_LEVEL_FILTER),
    ])


def _run_measurement_pair(commands: list[list[str]]) -> tuple[tuple[float, float], tuple[float, float]]:
    """Own both measurement children from launch through cancellation or exit."""
    children: list[_MeasurementChild] = []
    try:
        for command, stage in zip(commands, _MEASURE_STAGES, strict=True):
            _cue.check_stage_deadline("cut-render-timeout")
            with _defer_worker_termination():
                children.append(_MeasurementChild(command, stage))
        with selectors.DefaultSelector() as pipes:
            for child in children:
                pipes.register(child.process.stderr, selectors.EVENT_READ, child)
            return _drain_measurement_pair(children, pipes)
    finally:
        with _defer_worker_termination():
            _reap_measurement_children(children)


def _drain_measurement_pair(children: list[_MeasurementChild], pipes: selectors.BaseSelector):
    original, filtered = children
    normal_deadline = original.started + RENDER_TIMEOUT_S
    stage_end, stage_code = _cue.active_deadline()
    if stage_end is not None and stage_end <= normal_deadline:
        deadline = stage_end
        timeout_code = stage_code or "cut-render-timeout"
        timeout_message = f"cloud render deadline exceeded ({timeout_code})"
    else:
        deadline = normal_deadline
        timeout_code = "cut-render-timeout"
        timeout_message = f"ffmpeg exceeded its {RENDER_TIMEOUT_S:.0f}s limit"
    next_heartbeat = original.started + RENDER_PROGRESS_INTERVAL_S
    while True:
        # Check in source order. Only a parsed result can complete a slot:
        # exit can race EOF or happen between any two calls to poll().
        for child in children:
            if child.result is not None:
                continue
            code = child.process.poll()
            if code is None:
                continue
            if code != 0:
                raise WorkerError("cut-render-failed", f"ffmpeg exited {code}")
            if child.process.stderr.closed:
                child.result = child.capture.measurement()
        if original.result is not None and filtered.result is not None:
            return original.result, filtered.result

        now = time.monotonic()
        if now >= deadline:
            raise WorkerError(timeout_code, timeout_message)
        if now >= next_heartbeat:
            _report_pair_heartbeat(children, now)
            next_heartbeat = now + RENDER_PROGRESS_INTERVAL_S

        delay = max(0.0, min(next_heartbeat, deadline) - time.monotonic())
        # A child can close stderr just before exiting. No pipe event will
        # wake us for that exit, so poll it with a small, bounded sleep.
        if any(c.process.stderr.closed and c.result is None for c in children):
            delay = min(delay, 0.02)
        if not pipes.get_map():
            time.sleep(delay)
            continue
        for key, _ in pipes.select(delay):
            chunk = os.read(key.fd, _MEASURE_DRAIN_CHUNK_BYTES)
            if chunk:
                key.data.capture.feed(chunk)
            else:
                pipes.unregister(key.fd)
                key.fileobj.close()


def _report_pair_heartbeat(children: list[_MeasurementChild], now: float) -> None:
    # The journal coalesces consecutive beats of one stage. Transfer the
    # label once, preserving elapsed time since the reported child's launch.
    for child in children:
        if child.running:
            reporting.progress(child.stage, f"ffmpeg running for {now - child.started:.0f}s")
            return


def _reap_measurement_children(children: list[_MeasurementChild]) -> None:
    """Give both children the same TERM and KILL deadlines, inside the Mac grace."""
    for child in children:
        with contextlib.suppress(OSError):
            child.process.stderr.close()
    term_grace, kill_grace = _cue.cleanup_graces(_MEASURE_REAP_TERM_S, _MEASURE_REAP_KILL_S)
    for action, grace in (("terminate", term_grace), ("kill", kill_grace)):
        if action == "terminate" and grace <= 0.0:
            continue
        alive = [child.process for child in children if child.running]
        if not alive:
            return
        deadline = time.monotonic() + grace
        for process in alive:
            with contextlib.suppress(OSError):
                getattr(process, action)()
        for process in alive:
            with contextlib.suppress(subprocess.TimeoutExpired):
                process.wait(timeout=max(0.0, deadline - time.monotonic()))


def normalize(audio_path: Path, output_path: Path) -> tuple[dict[str, float] | None, str | None]:
    """Normalize a render, preserving its timeline and reporting before/after metrics."""
    bounds = _cue.active_cloud_bounds()
    optional_end = bounds.optional_deadline if bounds is not None else None
    with _cue.stage_deadline(optional_end, timeout_code="loudness-timeout"):
        return _normalize_episode(audio_path, output_path)


def _normalize_episode(audio_path: Path, output_path: Path) -> tuple[dict[str, float] | None, str | None]:
    temporary: Path | None = None
    corrected: Path | None = None
    try:
        _cue.check_stage_deadline("loudness-timeout")
        if not audio_path.is_file() or audio_path.stat().st_size == 0:
            raise WorkerError("loudness-input-invalid", "audio to normalize is missing or empty")
        _cue._render_codec_arguments(output_path)
        before_duration = _cue.probe_duration(audio_path)
        (before_i, before_tp), (leveled_i, leveled_tp) = _measure_pair(audio_path)
    except (WorkerError, OSError, subprocess.SubprocessError) as error:
        reason = error.code if isinstance(error, WorkerError) else "loudness-io-failed"
        return None, reason
    gain = min(TARGET_I - leveled_i, TARGET_TP - leveled_tp)
    if not math.isfinite(gain):
        raise WorkerError("loudness-measure-failed", "normalization gain is not finite")

    try:
        _cue.check_stage_deadline("loudness-timeout")
        output_path.parent.mkdir(parents=True, exist_ok=True)
        temporary = output_path.with_name(f".{output_path.stem}.leveling-{os.getpid()}{output_path.suffix}")
        temporary.unlink(missing_ok=True)
        command = ["ffmpeg", "-y", "-v", "error", "-i", str(audio_path), "-map", "0:a:0",
                   "-af", f"{VOICE_LEVEL_FILTER},volume={gain:.6f}dB",
                   *_cue._render_codec_arguments(output_path), str(temporary)]
        reporting.progress("audio.loudness.render", f"normalizing to {TARGET_I:g} LUFS")
        _cue._run_render_with_progress(command, timeout_s=RENDER_TIMEOUT_S,
                                       stage="audio.loudness.render.progress")
        if not temporary.is_file() or temporary.stat().st_size == 0:
            raise WorkerError("loudness-output-empty", "normalization produced no playable audio")
        after_i, after_tp = measure(temporary, stage="audio.loudness.verify.progress")
        if abs(after_i - TARGET_I) > 1.0 or after_tp > TARGET_TP + 0.1:
            # One measured correction compensates for codec quantization and the
            # first pass's peak-constrained gain calculation.
            correction = min(TARGET_I - after_i, TARGET_TP - after_tp)
            corrected = temporary.with_name(f".{temporary.stem}.corrected{temporary.suffix}")
            corrected.unlink(missing_ok=True)
            command = ["ffmpeg", "-y", "-v", "error", "-i", str(temporary), "-map", "0:a:0",
                       "-af", f"volume={correction:.6f}dB", *_cue._render_codec_arguments(output_path), str(corrected)]
            _cue._run_render_with_progress(command, timeout_s=RENDER_TIMEOUT_S,
                                           stage="audio.loudness.correct.progress")
            if not corrected.is_file() or corrected.stat().st_size == 0:
                raise WorkerError("loudness-output-empty", "corrected normalization produced no playable audio")
            corrected_i, corrected_tp = measure(corrected, stage="audio.loudness.verify.final.progress")
            temporary.unlink(missing_ok=True)
            temporary = corrected
            corrected = None
            after_i, after_tp = corrected_i, corrected_tp
        after_duration = _cue.probe_duration(temporary)
        if abs(after_duration - before_duration) > 0.05:
            raise WorkerError("loudness-duration-changed", "normalization changed the audio timeline")
        if abs(after_i - TARGET_I) > 1.0 or after_tp > TARGET_TP + 0.1:
            raise WorkerError("loudness-target-unreachable", "audio could not meet loudness and peak targets")
        _cue.check_stage_deadline("loudness-timeout")
        os.replace(temporary, output_path)
        return {
            "inputIntegratedLufs": round(before_i, 2),
            "inputTruePeakDbtp": round(before_tp, 2),
            "outputIntegratedLufs": round(after_i, 2),
            "outputTruePeakDbtp": round(after_tp, 2),
            "targetIntegratedLufs": TARGET_I,
            "truePeakCeilingDbtp": TARGET_TP,
        }, None
    except (WorkerError, OSError, subprocess.SubprocessError) as error:
        reason = error.code if isinstance(error, WorkerError) else "loudness-io-failed"
        return None, reason
    finally:
        # Both temporary names are cleaned on every exit, including a failed
        # or interrupted correction: the corrected render used to be left on
        # disk next to the destination whenever verification rejected it.
        if temporary is not None:
            temporary.unlink(missing_ok=True)
        if corrected is not None:
            corrected.unlink(missing_ok=True)


def normalize_short(audio_path: Path, output_path: Path) -> tuple[dict[str, float] | None, str | None]:
    """Normalize short generated speech with measured gain into a true-peak margin limiter.

    Renders at most ``_SHORT_MAX_RENDERS`` times. Each retry scales the measured
    loudness shortfall by the observed gain-to-loudness slope and lowers the
    limiter ceiling by any measured peak overshoot. Duration and sample rate are kept.
    """
    with _cue.cloud_render_bounds(None):
        return _normalize_short_unbounded(audio_path, output_path)


def _normalize_short_unbounded(audio_path: Path, output_path: Path) -> tuple[dict[str, float] | None, str | None]:
    temporary: Path | None = None
    try:
        if not audio_path.is_file() or audio_path.stat().st_size == 0:
            raise WorkerError("loudness-input-invalid", "audio to normalize is missing or empty")
        _cue._render_codec_arguments(output_path)
        before_duration = _cue.probe_duration(audio_path)
        sample_rate = _probe_sample_rate(audio_path)
        before_i, before_tp = measure(audio_path)
    except (WorkerError, OSError, subprocess.SubprocessError) as error:
        reason = error.code if isinstance(error, WorkerError) else type(error).__name__
        return None, reason

    output_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = output_path.with_name(f".{output_path.stem}.short-leveling-{os.getpid()}{output_path.suffix}")
    temporary.unlink(missing_ok=True)
    # Quiet synthesized speech has peaks far above its loudness, so reaching the
    # target forces several dB of limiting, which costs loudness, and the lossy
    # encode then lifts true peak past the limiter ceiling. A measured linear
    # gain into an oversampled limiter with a margin below TARGET_TP, corrected
    # by the measured shortfall, avoids both and needs no loudnorm 3 s window.
    gain = TARGET_I - before_i
    ceiling = _SHORT_LIMITER_CEILING_DBTP
    previous: tuple[float, float] | None = None
    reporting.progress("audio.loudness.render", f"normalizing to {TARGET_I:g} LUFS")
    try:
        for _ in range(_SHORT_MAX_RENDERS):
            if not math.isfinite(gain):
                raise WorkerError("loudness-measure-failed", "normalization gain is not finite")
            command = [
                "ffmpeg", "-y", "-v", "error", "-i", str(audio_path), "-map", "0:a:0",
                "-af", (f"aresample={sample_rate * 4},volume={gain:.6f}dB,"
                        f"alimiter=limit={10 ** (ceiling / 20):.6f}:level=0:attack=5:release=50:latency=1,"
                        f"aresample={sample_rate},atrim=duration={before_duration:.6f},asetpts=PTS-STARTPTS"),
                "-ar", str(sample_rate), *_cue._render_codec_arguments(output_path),
                "-b:a", _SHORT_BITRATE, str(temporary),
            ]
            _cue._run_render_with_progress(command, timeout_s=RENDER_TIMEOUT_S,
                                           stage="audio.loudness.render.progress")
            if not temporary.is_file() or temporary.stat().st_size == 0:
                raise WorkerError("loudness-output-empty", "normalization produced no playable audio")
            after_i, after_tp = measure(temporary)
            after_duration = _cue.probe_duration(temporary)
            after_rate = _probe_sample_rate(temporary)
            if abs(after_duration - before_duration) > 0.05 or after_rate != sample_rate:
                raise WorkerError("loudness-duration-changed", "normalization changed the audio timeline or sample rate")
            level_ok = abs(after_i - TARGET_I) <= _SHORT_RETRY_TOLERANCE_LU
            peak_ok = after_tp <= TARGET_TP + 0.1
            if level_ok and peak_ok:
                break
            if not peak_ok:
                # A lower ceiling changes the gain-to-loudness slope, so restart its estimate.
                ceiling -= after_tp - (TARGET_TP + 0.1) + 0.2
                previous = None
            if not level_ok:
                slope = _SHORT_FIRST_SLOPE
                if previous is not None and gain != previous[0]:
                    slope = (after_i - previous[1]) / (gain - previous[0])
                slope = min(max(slope, _SHORT_SLOPE_RANGE[0]), _SHORT_SLOPE_RANGE[1])
                # A render made at the old ceiling is no slope reference for the new one.
                previous = (gain, after_i) if peak_ok else None
                gain += (TARGET_I - after_i) / slope
        if abs(after_i - TARGET_I) > 1.0 or after_tp > TARGET_TP + 0.1:
            raise WorkerError("loudness-target-unreachable", "audio could not meet loudness and peak targets")
        os.replace(temporary, output_path)
        return {
            "inputIntegratedLufs": round(before_i, 2),
            "inputTruePeakDbtp": round(before_tp, 2),
            "outputIntegratedLufs": round(after_i, 2),
            "outputTruePeakDbtp": round(after_tp, 2),
            "targetIntegratedLufs": TARGET_I,
            "truePeakCeilingDbtp": TARGET_TP,
        }, None
    except (WorkerError, OSError, subprocess.SubprocessError) as error:
        reason = error.code if isinstance(error, WorkerError) else type(error).__name__
        return None, reason
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def _probe_sample_rate(path: Path) -> int:
    """Return the first audio stream's sample rate for sample-rate-preserving renders."""
    try:
        result = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=sample_rate",
             "-of", "default=noprint_wrappers=1:nokey=1", str(path)],
            capture_output=True, text=True, check=True, timeout=FFPROBE_TIMEOUT_S,
        )
        sample_rate = int(result.stdout.strip())
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise WorkerError("loudness-measure-failed", "ffprobe returned an invalid sample rate") from error
    if sample_rate <= 0:
        raise WorkerError("loudness-measure-failed", "ffprobe returned an invalid sample rate")
    return sample_rate
