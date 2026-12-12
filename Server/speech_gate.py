"""Exercise the pinned offline Linux speech, label, and media-cut path."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import tempfile
import wave
from pathlib import Path

from Server import ffmpeg
from Server.labels import validate_response
from Server.providers import DeterministicFixtureProvider
from Server.runtime import RuntimeRejected, verify_model
from Server.speech import OfflineSpeechEngine
from Server.timeline import build_timeline


_EXPECTED_PHRASE = "blue mountain coffee"
_MODEL_ID = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8"
_MODEL_REVISION = "ed5d745623472f97cfc2e6c2916ee248798fc5a8"
_MODEL_LOCK = Path(__file__).with_name("model.lock")


class SpeechGateRejected(ValueError):
    """A real offline speech or media check failed closed."""


def _verified_sample(path: Path, *, lock_path: Path = _MODEL_LOCK) -> bytes:
    """Verify PCM bytes against one of the reviewed synthetic fixture hashes."""
    if path.is_symlink() or not path.is_file():
        raise SpeechGateRejected("pinned_speech_fixture_missing")
    if lock_path.is_symlink() or not lock_path.is_file():
        raise SpeechGateRejected("pinned_speech_fixture_manifest_missing")
    try:
        lock = json.loads(lock_path.read_text(encoding="utf-8"))
        fixture = lock["fixture"]
    except (OSError, ValueError, TypeError, KeyError) as error:
        raise SpeechGateRejected("pinned_speech_fixture_manifest_invalid") from error
    required_fixture = {
        "file": "sample.raw", "sampleRate": 16000, "channels": 1, "sampleFormat": "s16le",
        "recipe": "coastal-weather-blue-mountain-coffee-v1", "voice": "Samantha",
        "textSHA256": "bbf2f9a2eb259ca8c5291e6d04936a512cba0bec04c59568b42c2f1be4bf36da",
        "variants": [
            {"byteCount": 672034, "sha256": "37969569516728ea508ff24a37c1c1caa9c2745be50fccdda6a4cff03e24b11c"},
            {"byteCount": 528988, "sha256": "7655b4fe56da04d1a70459a33f2013a8b48214ed84c0335f49aa5874f8010f55"},
        ],
        "maximumByteCount": 1_500_000,
    }
    if (not isinstance(lock, dict) or lock.get("modelID") != _MODEL_ID
            or lock.get("modelRevision") != _MODEL_REVISION
            or not isinstance(fixture, dict) or set(fixture) != set(required_fixture)):
        raise SpeechGateRejected("pinned_speech_fixture_manifest_invalid")
    for key, value in required_fixture.items():
        actual = fixture[key]
        if key != "variants" and (type(actual) is not type(value) or actual != value):
            raise SpeechGateRejected("pinned_speech_fixture_manifest_invalid")
    variants = fixture["variants"]
    expected_variants = required_fixture["variants"]
    if (not isinstance(variants, list) or len(variants) != len(expected_variants)
            or any(not isinstance(entry, dict) or set(entry) != {"byteCount", "sha256"}
                   or type(entry["byteCount"]) is not int or type(entry["sha256"]) is not str
                   or entry != expected
                   for entry, expected in zip(variants, expected_variants))):
        raise SpeechGateRejected("pinned_speech_fixture_manifest_invalid")
    byte_count = path.stat().st_size
    if byte_count <= 0 or byte_count > fixture["maximumByteCount"] or byte_count % 2:
        raise SpeechGateRejected("pinned_speech_fixture_size_invalid")
    digest = hashlib.sha256()
    chunks: list[bytes] = []
    read_bytes = 0
    with path.open("rb") as source:
        while chunk := source.read(64 * 1024):
            read_bytes += len(chunk)
            digest.update(chunk)
            chunks.append(chunk)
    actual_hash = digest.hexdigest()
    if read_bytes != byte_count or {"byteCount": byte_count, "sha256": actual_hash} not in fixture["variants"]:
        raise SpeechGateRejected("pinned_speech_fixture_mismatch")
    return b"".join(chunks)


def _phrase_cue_range(cues) -> tuple[int, int]:
    for width in range(1, min(len(cues), 5) + 1):
        for start in range(0, len(cues) - width + 1):
            end = start + width - 1
            phrase = " ".join(cue.text for cue in cues[start:end + 1])
            if _EXPECTED_PHRASE in phrase.casefold():
                return cues[start].id, cues[end].id
    raise SpeechGateRejected("expected_phrase_not_recognized")


def run(*, model_dir: Path, sample_path: Path) -> None:
    """Convert the pinned PCM, run actual ASR, and verify a deterministic cut."""
    sample = _verified_sample(sample_path)
    model_hashes = verify_model(model_dir)
    if len(model_hashes) != 4:
        raise SpeechGateRejected("pinned_model_incomplete")
    print("cloud-speech.transcode.begin", flush=True)
    temporary_root = os.environ.get("TMPDIR", "/work")
    with tempfile.TemporaryDirectory(prefix="wilted-speech-gate-", dir=temporary_root) as temporary:
        workspace = Path(temporary)
        source = workspace / "pinned-synthetic.wav"
        encoded = workspace / "source.mp3"
        cut_output = workspace / "cut.mp3"
        with wave.open(str(source), "wb") as audio:
            audio.setnchannels(1)
            audio.setsampwidth(2)
            audio.setframerate(16_000)
            audio.writeframes(sample)
        if source.stat().st_size > len(sample) + 128:
            raise SpeechGateRejected("synthetic_wav_size_limit")

        def report_encoded(count: int) -> None:
            print(f"cloud-speech.encoded-bytes completed={count} limit={ffmpeg.MAX_OUTPUT_BYTES}", flush=True)

        source_hash, source_bytes = ffmpeg.transcode_mp3(
            source, media_type="audio/wav", destination=encoded,
            progress=report_encoded,
        )
        if source_bytes <= 0 or len(source_hash) != 64:
            raise SpeechGateRejected("source_encode_failed")

        engine = OfflineSpeechEngine(model_dir)

        def report_samples(completed: int, _total: int, message: str) -> None:
            if message == "recognizing":
                print(f"cloud-speech.transcribed-samples completed={completed} limit={16_000 * 12 * 60 * 60}",
                      flush=True)

        print("cloud-speech.asr.begin", flush=True)
        transcript = engine.transcribe(encoded, media_type="audio/mpeg", progress=report_samples)
        if (transcript.duration <= 0 or len(transcript.cues) < 1
                or _EXPECTED_PHRASE not in transcript.text.casefold()):
            raise SpeechGateRejected("expected_phrase_not_recognized")
        print(f"cloud-speech.asr.passed cues={len(transcript.cues)} timed-tokens={len(transcript.tokens)}",
              flush=True)

        first, last = _phrase_cue_range(transcript.cues)

        def fixture_reply(cues) -> str:
            return json.dumps({"breaks": [{
                "startSegment": first,
                "endSegment": last,
                "kind": "sponsor",
                "label": "must-cut",
                "advertisers": ["Blue Mountain Coffee"],
            }]}, separators=(",", ":"))

        fixture = DeterministicFixtureProvider(fixture_reply)
        provider_reply = fixture.label(show_title="Offline synthetic speech gate", cues=list(transcript.cues))
        if provider_reply.status != "replied" or provider_reply.response is None or fixture.request_count != 1:
            raise SpeechGateRejected("fixture_label_provider_failed")
        parsed = validate_response(provider_reply.response, list(transcript.cues), transcript.duration)
        if len(parsed.breaks) != 1 or parsed.rejected:
            raise SpeechGateRejected("fixture_label_validation_failed")
        timeline = build_timeline(parsed.breaks, transcript.duration,
                                  remove_ads=True, remove_self_promotion=False)
        if timeline.outcome != "complete" or len(timeline.cuts) != 1 or len(timeline.keeps) != 2:
            raise SpeechGateRejected("fixture_cut_map_failed")
        keep = tuple((interval.start, interval.end) for interval in timeline.keeps)
        print("cloud-speech.cut.begin", flush=True)
        cut_hash, cut_bytes = ffmpeg.transcode_mp3(
            encoded, media_type="audio/mpeg", destination=cut_output,
            keep_intervals=keep,
        )
        cut_duration = ffmpeg.decode_duration(cut_output, media_type="audio/mpeg")
        if (cut_bytes <= 0 or len(cut_hash) != 64
                or abs(cut_duration - timeline.rendered_duration) > 0.2
                or cut_duration >= transcript.duration):
            raise SpeechGateRejected("cut_duration_mismatch")
        print(f"cloud-speech.cut.passed bytes={cut_bytes} duration-ms={round(cut_duration * 1000)}",
              flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", type=Path, required=True)
    parser.add_argument("--sample", type=Path, required=True)
    args = parser.parse_args()
    try:
        run(model_dir=args.model_dir, sample_path=args.sample)
    except (SpeechGateRejected, RuntimeRejected, ffmpeg.FFmpegRejected, OSError, ValueError) as error:
        code = str(error) if str(error).isidentifier() else "offline_speech_gate_failed"
        print(f"error: {code}", flush=True)
        return 2
    print("cloud-speech.gate.passed network=none provider=fixture", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
