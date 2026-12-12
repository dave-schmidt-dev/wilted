#!/usr/bin/env python3
"""Fetch only the SHA-256-pinned Parakeet files into the ignored cache."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import tempfile
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "Server/model.lock"
CACHE = ROOT / ".build/cloud-server"
MODEL = CACHE / "model"
MODEL_ID = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8"
MODEL_REVISION = "ed5d745623472f97cfc2e6c2916ee248798fc5a8"
FILES = {"tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx"}
MAX_FILE_BYTES = 1_500_000_000
BASE_URL = f"https://huggingface.co/csukuangfj/{MODEL_ID}/resolve/{MODEL_REVISION}"


class AssetRejected(ValueError):
    """The fixed model lock or cache does not match its trusted contract."""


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


def _hash(path: Path) -> tuple[int, str]:
    _reject_symlink_components(path)
    if not path.is_file():
        raise AssetRejected("pinned_model_file_missing")
    value = hashlib.sha256()
    count = 0
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            count += len(chunk)
            if count > MAX_FILE_BYTES:
                raise AssetRejected("pinned_model_file_too_large")
            value.update(chunk)
    return count, value.hexdigest()


def read_lock() -> dict:
    """Load exact model names and hashes for the recorded public revision."""
    _reject_symlink_components(LOCK)
    manifest = json.loads(LOCK.read_text(encoding="utf-8"))
    if (not isinstance(manifest, dict)
            or set(manifest) != {"modelID", "modelRevision", "files", "fixture"}
            or manifest["modelID"] != MODEL_ID or manifest["modelRevision"] != MODEL_REVISION
            or not isinstance(manifest["files"], dict) or set(manifest["files"]) != FILES):
        raise AssetRejected("model_lock_invalid")
    for digest in manifest["files"].values():
        if (not isinstance(digest, str) or len(digest) != 64
                or any(character not in "0123456789abcdef" for character in digest)):
            raise AssetRejected("model_lock_invalid")
    return manifest


def verify() -> None:
    """Verify the exact cached model without making a request."""
    manifest = read_lock()
    _reject_symlink_components(MODEL)
    if not MODEL.is_dir() or {item.name for item in MODEL.iterdir()} != FILES:
        raise AssetRejected("pinned_model_missing_or_unexpected_files")
    for name, expected in manifest["files"].items():
        _, actual = _hash(MODEL / name)
        if actual != expected:
            raise AssetRejected("pinned_model_digest_mismatch")


def _fetch(name: str, expected_digest: str) -> None:
    destination = MODEL / name
    if destination.exists() or destination.is_symlink():
        _reject_symlink_components(destination)
        _, actual = _hash(destination)
        if actual != expected_digest:
            raise AssetRejected("prepared_model_conflict")
        return

    temporary_name: str | None = None
    try:
        with tempfile.NamedTemporaryFile(prefix=f".{name}.", suffix=".part", dir=MODEL,
                                         delete=False) as temporary:
            temporary_name = temporary.name
            digest = hashlib.sha256()
            count = 0
            last_report = 0
            request = urllib.request.Request(
                f"{BASE_URL}/{name}", headers={"User-Agent": "Wilted pinned offline asset preparation"}
            )
            with urllib.request.urlopen(request, timeout=60) as response:
                while chunk := response.read(1024 * 1024):
                    count += len(chunk)
                    if count > MAX_FILE_BYTES:
                        raise AssetRejected("pinned_model_file_too_large")
                    temporary.write(chunk)
                    digest.update(chunk)
                    if count - last_report >= 64 * 1024 * 1024:
                        print(f"cloud-model.downloaded file={name} bytes={count}", flush=True)
                        last_report = count
                temporary.flush()
                os.fsync(temporary.fileno())
            if count == 0 or digest.hexdigest() != expected_digest:
                raise AssetRejected("pinned_model_digest_mismatch")

        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
        if hasattr(os, "O_NOFOLLOW"):
            flags |= os.O_NOFOLLOW
        descriptor = os.open(destination, flags, 0o600)
        try:
            with open(temporary_name, "rb") as source, os.fdopen(descriptor, "wb") as output:
                while chunk := source.read(1024 * 1024):
                    output.write(chunk)
                output.flush()
                os.fsync(output.fileno())
        except BaseException:
            destination.unlink(missing_ok=True)
            raise
        _, actual = _hash(destination)
        if actual != expected_digest:
            destination.unlink(missing_ok=True)
            raise AssetRejected("pinned_model_digest_mismatch")
    finally:
        if temporary_name:
            Path(temporary_name).unlink(missing_ok=True)


def prepare() -> None:
    """Fetch the fixed model artifacts; there are no path or revision arguments."""
    manifest = read_lock()
    _reject_symlink_components(MODEL)
    if MODEL.exists() and not MODEL.is_dir():
        raise AssetRejected("model_cache_not_directory")
    MODEL.mkdir(mode=0o700, parents=True, exist_ok=True)
    if any(item.name not in FILES for item in MODEL.iterdir()):
        raise AssetRejected("pinned_model_unexpected_files")
    for name, digest in manifest["files"].items():
        print(f"cloud-model.fetch.begin file={name}", flush=True)
        _fetch(name, digest)
    verify()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="check the cache without network access")
    args = parser.parse_args()
    try:
        verify() if args.verify else prepare()
    except (AssetRejected, OSError, ValueError, TypeError, TimeoutError) as error:
        code = str(error) if str(error).isidentifier() else "pinned_model_rejected"
        print(f"error: {code}", flush=True)
        return 2
    print("cloud-model.assets.verified", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
