#!/usr/bin/env python3
"""Generate only the fixed local-voice synthetic speech fixture."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import wave
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "Server/model.lock"
CACHE = ROOT / ".build/cloud-server"
SAMPLE = CACHE / "sample.raw"
SAMPLE_MANIFEST = CACHE / "sample.json"
VOICE = "Samantha"
RECIPE = "coastal-weather-blue-mountain-coffee-v1"
TEXT = (
    "Welcome to our evening report on the coastal weather. The ferry will leave at seven in the morning. "
    "This episode is sponsored by Blue Mountain Coffee. Order a fresh bag today with free shipping. "
    "Now back to our forecast. Expect clear skies and light winds through the weekend. Thank you for listening."
)
TEXT_SHA256 = "bbf2f9a2eb259ca8c5291e6d04936a512cba0bec04c59568b42c2f1be4bf36da"
MAXIMUM_BYTES = 1_500_000
FIXTURE_VARIANTS = [
    {"byteCount": 672034, "sha256": "37969569516728ea508ff24a37c1c1caa9c2745be50fccdda6a4cff03e24b11c"},
    {"byteCount": 528988, "sha256": "7655b4fe56da04d1a70459a33f2013a8b48214ed84c0335f49aa5874f8010f55"},
]


class FixtureRejected(ValueError):
    """The fixed fixture recipe or generated local audio is invalid."""


def _reject_symlink_components(path: Path) -> None:
    try:
        relative = path.relative_to(ROOT)
    except ValueError as error:
        raise FixtureRejected("fixture_path_outside_project") from error
    current = ROOT
    for component in relative.parts:
        current = current / component
        if current.is_symlink():
            raise FixtureRejected("fixture_cache_symlink")


def _check_recipe() -> None:
    _reject_symlink_components(LOCK)
    manifest = json.loads(LOCK.read_text(encoding="utf-8"))
    fixture = manifest.get("fixture") if isinstance(manifest, dict) else None
    expected = {
        "file": "sample.raw", "sampleRate": 16000, "channels": 1, "sampleFormat": "s16le",
        "recipe": RECIPE, "voice": VOICE, "textSHA256": TEXT_SHA256, "variants": FIXTURE_VARIANTS,
        "maximumByteCount": MAXIMUM_BYTES,
    }
    if not isinstance(fixture, dict) or set(fixture) != set(expected):
        raise FixtureRejected("fixture_recipe_mismatch")
    for key, value in expected.items():
        actual = fixture[key]
        if key != "variants" and (type(actual) is not type(value) or actual != value):
            raise FixtureRejected("fixture_recipe_mismatch")
    actual_variants = fixture["variants"]
    if (not isinstance(actual_variants, list) or len(actual_variants) != len(FIXTURE_VARIANTS)
            or any(not isinstance(entry, dict) or set(entry) != {"byteCount", "sha256"}
                   or type(entry["byteCount"]) is not int or type(entry["sha256"]) is not str
                   or entry != expected_entry
                   for entry, expected_entry in zip(actual_variants, FIXTURE_VARIANTS))):
        raise FixtureRejected("fixture_recipe_mismatch")
    if hashlib.sha256(TEXT.encode("utf-8")).hexdigest() != TEXT_SHA256:
        raise FixtureRejected("fixture_text_mismatch")


def _sample_identity(path: Path) -> dict[str, int | str]:
    if path.is_symlink() or not path.is_file():
        raise FixtureRejected("fixture_cache_invalid")
    size = path.stat().st_size
    if size <= 0 or size > MAXIMUM_BYTES or size % 2:
        raise FixtureRejected("fixture_cache_invalid")
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(64 * 1024):
            digest.update(chunk)
    return {"byteCount": size, "sha256": digest.hexdigest()}


def prepare() -> None:
    """Use the installed Samantha voice, preserving only a reviewed cached sample."""
    _check_recipe()
    _reject_symlink_components(CACHE)
    CACHE.mkdir(mode=0o700, parents=True, exist_ok=True)
    _reject_symlink_components(SAMPLE_MANIFEST)
    if SAMPLE_MANIFEST.exists() or SAMPLE_MANIFEST.is_symlink():
        raise FixtureRejected("unexpected_fixture_sidecar")
    _reject_symlink_components(SAMPLE)
    if SAMPLE.exists() or SAMPLE.is_symlink():
        if _sample_identity(SAMPLE) in FIXTURE_VARIANTS:
            print("cloud-fixture.cache.verified", flush=True)
            return
        raise FixtureRejected("unreviewed_existing_fixture")
    with tempfile.TemporaryDirectory(prefix="wilted-synthetic-speech-") as temporary:
        wav_path = Path(temporary) / "episode.wav"
        print("cloud-fixture.synthesis.begin voice=Samantha", flush=True)
        try:
            result = subprocess.run(
                ["/usr/bin/say", "-v", VOICE, "-o", str(wav_path), "--data-format=LEI16@16000", TEXT],
                stdin=subprocess.DEVNULL, check=False, timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise FixtureRejected("installed_local_voice_unavailable") from error
        if result.returncode != 0:
            raise FixtureRejected("installed_local_voice_unavailable")

        try:
            with wave.open(str(wav_path), "rb") as audio:
                if (audio.getnchannels() != 1 or audio.getsampwidth() != 2
                        or audio.getframerate() != 16000 or audio.getcomptype() != "NONE"):
                    raise FixtureRejected("synthetic_wave_format_invalid")
                if audio.getnframes() * 2 > MAXIMUM_BYTES:
                    raise FixtureRejected("synthetic_fixture_size_invalid")
                frames = audio.readframes(audio.getnframes())
        except (OSError, wave.Error) as error:
            raise FixtureRejected("synthetic_wave_invalid") from error
        if not frames or len(frames) > MAXIMUM_BYTES or len(frames) % 2:
            raise FixtureRejected("synthetic_fixture_size_invalid")

        sample_hash = hashlib.sha256(frames).hexdigest()
        if {"byteCount": len(frames), "sha256": sample_hash} not in FIXTURE_VARIANTS:
            raise FixtureRejected("unreviewed_synthetic_fixture")
        temporary_paths: list[Path] = []
        try:
            with tempfile.NamedTemporaryFile(prefix=".sample-", suffix=".part", dir=CACHE, delete=False) as output:
                raw_temp = Path(output.name)
                temporary_paths.append(raw_temp)
                output.write(frames)
                output.flush()
                os.fsync(output.fileno())
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
            if hasattr(os, "O_NOFOLLOW"):
                flags |= os.O_NOFOLLOW
            descriptor = os.open(SAMPLE, flags, 0o600)
            try:
                with raw_temp.open("rb") as source, os.fdopen(descriptor, "wb") as destination:
                    while chunk := source.read(64 * 1024):
                        destination.write(chunk)
                    destination.flush()
                    os.fsync(destination.fileno())
            except BaseException:
                SAMPLE.unlink(missing_ok=True)
                raise
            if _sample_identity(SAMPLE) not in FIXTURE_VARIANTS:
                SAMPLE.unlink(missing_ok=True)
                raise FixtureRejected("synthetic_fixture_write_mismatch")
        finally:
            for path in temporary_paths:
                path.unlink(missing_ok=True)
    print(f"cloud-fixture.generated bytes={len(frames)} sha256={sample_hash}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="check the final fixed cache without synthesis")
    args = parser.parse_args()
    try:
        if args.verify:
            result = subprocess.run(
                [sys.executable, "-B",
                 str(ROOT / "scripts/prepare-cloud-speech.py"), "--verify"],
                stdin=subprocess.DEVNULL, check=False, timeout=20,
            )
            return result.returncode
        prepare()
    except (FixtureRejected, OSError, ValueError, TypeError, subprocess.TimeoutExpired) as error:
        code = str(error) if str(error).isidentifier() else "synthetic_fixture_rejected"
        print(f"error: {code}", flush=True)
        return 2
    print("cloud-fixture.generated", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
