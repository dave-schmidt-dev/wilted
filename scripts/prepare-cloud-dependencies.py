#!/usr/bin/env python3
"""Download only hash-pinned Linux speech wheels into the ignored cache."""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "Server/speech-requirements.lock"
CACHE = ROOT / ".build/cloud-server"
WHEELS = CACHE / "speech-wheels"
MAX_WHEEL_BYTES = 200_000_000
WHEEL_FILES = {
    "imageio-ffmpeg": "imageio_ffmpeg-0.8.2-py3-none-manylinux_2_28_x86_64.whl",
    "numpy": "numpy-2.5.5-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
    "sherpa-onnx": "sherpa_onnx-2.0.4-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
    "sherpa-onnx-core": "sherpa_onnx_core-2.0.4-py3-none-manylinux2014_x86_64.whl",
}


class AssetRejected(ValueError):
    """The fixed speech dependency lock or wheel cache is invalid."""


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


def pinned_hashes() -> dict[str, str]:
    """Read the one hash for each fixed Linux distribution from the lock."""
    _reject_symlink_components(LOCK)
    text = LOCK.read_text(encoding="utf-8")
    packages: dict[str, tuple[str, str]] = {}
    lines = text.splitlines()
    index = 0
    while index < len(lines):
        requirement = re.fullmatch(r"([A-Za-z0-9_.-]+)==([A-Za-z0-9.]+)\s*\\?", lines[index])
        if requirement is None:
            if lines[index].strip():
                raise AssetRejected("speech_lock_invalid")
            index += 1
            continue
        if index + 1 >= len(lines):
            raise AssetRejected("speech_lock_invalid")
        hash_line = re.fullmatch(r"\s*--hash=sha256:([0-9a-f]{64})", lines[index + 1])
        if hash_line is None:
            raise AssetRejected("speech_lock_invalid")
        name = requirement.group(1).lower().replace("_", "-")
        if name in packages:
            raise AssetRejected("speech_lock_invalid")
        packages[name] = (requirement.group(2), hash_line.group(1))
        index += 2
    if set(packages) != set(WHEEL_FILES):
        raise AssetRejected("speech_lock_invalid")
    expected_versions = {
        "imageio-ffmpeg": "0.8.2", "numpy": "2.5.5",
        "sherpa-onnx": "2.0.4", "sherpa-onnx-core": "2.0.4",
    }
    if any(packages[name][0] != version for name, version in expected_versions.items()):
        raise AssetRejected("speech_lock_invalid")
    return {name: value[1] for name, value in packages.items()}


def _digest(path: Path) -> tuple[int, str]:
    _reject_symlink_components(path)
    if not path.is_file():
        raise AssetRejected("pinned_wheel_missing")
    count = 0
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            count += len(chunk)
            if count > MAX_WHEEL_BYTES:
                raise AssetRejected("pinned_wheel_too_large")
            digest.update(chunk)
    return count, digest.hexdigest()


def verify(directory: Path = WHEELS) -> None:
    """Check exactly the four lock-approved CPython 3.12 Linux wheels."""
    hashes = pinned_hashes()
    _reject_symlink_components(directory)
    if not directory.is_dir() or {path.name for path in directory.iterdir()} != set(WHEEL_FILES.values()):
        raise AssetRejected("pinned_wheel_cache_missing_or_unexpected_files")
    for package, filename in WHEEL_FILES.items():
        _, actual = _digest(directory / filename)
        if actual != hashes[package]:
            raise AssetRejected("pinned_wheel_digest_mismatch")


def prepare() -> None:
    """Explicitly prefetch hashed wheels; this never installs them."""
    pinned_hashes()
    _reject_symlink_components(CACHE)
    CACHE.mkdir(mode=0o700, parents=True, exist_ok=True)
    _reject_symlink_components(WHEELS)
    if WHEELS.exists():
        verify()
        return
    with tempfile.TemporaryDirectory(prefix=".speech-wheels-", dir=CACHE) as staging:
        command = [
            sys.executable, "-m", "pip", "--isolated", "--disable-pip-version-check",
            "download", "--require-hashes", "--no-deps", "--no-cache-dir", "--no-input",
            "--only-binary=:all:",
            "--implementation", "cp", "--python-version", "3.12", "--abi", "cp312",
            "--platform", "manylinux_2_28_x86_64", "--platform", "manylinux2014_x86_64",
            "--platform", "manylinux_2_17_x86_64", "--dest", staging, "-r", str(LOCK),
        ]
        print("cloud-dependencies.download.begin target=linux-amd64-cp312", flush=True)
        try:
            result = subprocess.run(
                command, stdin=subprocess.DEVNULL, timeout=1800, check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise AssetRejected("pinned_wheel_download_failed") from error
        if result.returncode != 0:
            raise AssetRejected("pinned_wheel_download_failed")
        verify(Path(staging))
        WHEELS.mkdir(mode=0o700, exist_ok=False)
        for filename in WHEEL_FILES.values():
            os.replace(Path(staging) / filename, WHEELS / filename)
    verify()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="check cache only; never invoke pip")
    args = parser.parse_args()
    try:
        verify() if args.verify else prepare()
    except (AssetRejected, OSError, ValueError, TypeError) as error:
        code = str(error) if str(error).isidentifier() else "pinned_dependency_rejected"
        print(f"error: {code}", flush=True)
        return 2
    print("cloud-dependencies.wheels.verified", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
