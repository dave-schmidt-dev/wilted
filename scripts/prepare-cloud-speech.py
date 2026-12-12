#!/usr/bin/env python3
"""Verify the fixed, ignored offline model and synthetic fixture cache."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "Server/model.lock"
CACHE = ROOT / ".build/cloud-server"
MODEL = CACHE / "model"
SAMPLE = CACHE / "sample.raw"
SAMPLE_MANIFEST = CACHE / "sample.json"
MODEL_ID = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8"
MODEL_REVISION = "ed5d745623472f97cfc2e6c2916ee248798fc5a8"
FILE_NAMES = {"tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx"}
FIXTURE = {
    "file": "sample.raw",
    "sampleRate": 16000,
    "channels": 1,
    "sampleFormat": "s16le",
    "recipe": "coastal-weather-blue-mountain-coffee-v1",
    "voice": "Samantha",
    "textSHA256": "bbf2f9a2eb259ca8c5291e6d04936a512cba0bec04c59568b42c2f1be4bf36da",
    "variants": [
        {"byteCount": 672034, "sha256": "37969569516728ea508ff24a37c1c1caa9c2745be50fccdda6a4cff03e24b11c"},
        {"byteCount": 528988, "sha256": "7655b4fe56da04d1a70459a33f2013a8b48214ed84c0335f49aa5874f8010f55"},
    ],
    "maximumByteCount": 1_500_000,
}


class AssetRejected(ValueError):
    """A pinned local speech asset is missing, changed, or unsafe."""


def _reject_symlink_components(path: Path) -> None:
    try:
        relative = path.relative_to(ROOT)
    except ValueError as error:
        raise AssetRejected("asset_path_outside_project") from error
    current = ROOT
    for component in relative.parts:
        current = current / component
        if current.is_symlink():
            raise AssetRejected("pinned_asset_symlink")


def _digest(path: Path) -> tuple[int, str]:
    _reject_symlink_components(path)
    if not path.is_file():
        raise AssetRejected("pinned_asset_missing")
    value = hashlib.sha256()
    count = 0
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            count += len(chunk)
            value.update(chunk)
    return count, value.hexdigest()


def read_lock() -> dict:
    """Load and validate the fixed model identity and fixture recipe."""
    _reject_symlink_components(LOCK)
    manifest = json.loads(LOCK.read_text(encoding="utf-8"))
    if (not isinstance(manifest, dict)
            or set(manifest) != {"modelID", "modelRevision", "files", "fixture"}
            or manifest["modelID"] != MODEL_ID
            or manifest["modelRevision"] != MODEL_REVISION):
        raise AssetRejected("model_lock_invalid")
    files = manifest["files"]
    if (not isinstance(files, dict) or set(files) != FILE_NAMES
            or any(not isinstance(value, str) or len(value) != 64
                   or any(character not in "0123456789abcdef" for character in value)
                   for value in files.values())):
        raise AssetRejected("model_lock_invalid")
    fixture = manifest["fixture"]
    if not isinstance(fixture, dict) or set(fixture) != set(FIXTURE):
        raise AssetRejected("fixture_recipe_invalid")
    for key, value in FIXTURE.items():
        actual = fixture[key]
        if key != "variants" and (type(actual) is not type(value) or actual != value):
            raise AssetRejected("fixture_recipe_invalid")
    variants = fixture["variants"]
    if (not isinstance(variants, list) or len(variants) != len(FIXTURE["variants"])
            or any(not isinstance(entry, dict) or set(entry) != {"byteCount", "sha256"}
                   or type(entry["byteCount"]) is not int or type(entry["sha256"]) is not str
                   or entry != expected
                   for entry, expected in zip(variants, FIXTURE["variants"]))):
        raise AssetRejected("fixture_recipe_invalid")
    return manifest


def verify() -> None:
    """Check exact model contents and the generated fixture's digest manifest."""
    manifest = read_lock()
    _reject_symlink_components(MODEL)
    if not MODEL.is_dir() or {item.name for item in MODEL.iterdir()} != FILE_NAMES:
        raise AssetRejected("pinned_model_missing_or_unexpected_files")
    for name, expected in manifest["files"].items():
        _, actual = _digest(MODEL / name)
        if actual != expected:
            raise AssetRejected("pinned_model_digest_mismatch")

    if SAMPLE_MANIFEST.exists() or SAMPLE_MANIFEST.is_symlink():
        raise AssetRejected("unexpected_fixture_sidecar")
    count, actual = _digest(SAMPLE)
    if {"byteCount": count, "sha256": actual} not in FIXTURE["variants"]:
        raise AssetRejected("synthetic_fixture_mismatch")
    if count > FIXTURE["maximumByteCount"] or count % 2:
        raise AssetRejected("synthetic_fixture_size_invalid")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="check the prepared cache without writing")
    parser.add_argument("--verify-source", action="store_true", help="check only the fixed source lock")
    args = parser.parse_args()
    if args.verify and args.verify_source:
        parser.error("choose one verification mode")
    try:
        if args.verify_source:
            read_lock()
        else:
            verify()
    except (AssetRejected, OSError, ValueError, TypeError) as error:
        code = str(error) if str(error).isidentifier() else "pinned_asset_rejected"
        print(f"error: {code}")
        return 2
    print("cloud-speech.assets.verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
