#!/usr/bin/env python3
"""Fetch only the pinned Linux wheels used by the offline cloud tests."""

from __future__ import annotations

import hashlib
import os
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WHEELS = ROOT / ".build" / "cloud-server" / "wheels"
MAX_SECONDS = 120
CHUNK_BYTES = 128 * 1024
PACKAGES = (
    (
        "cffi-2.0.0-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
        "https://files.pythonhosted.org/packages/78/2d/7fa73dfa841b5ac06c7b8855cfc18622132e365f5b81d02230333ff26e9e/cffi-2.0.0-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
        219_572,
        "3e17ed538242334bf70832644a32a7aae3d83b57567f9fd60a26257e992b79ba",
    ),
    (
        "cryptography-50.0.2-cp311-abi3-manylinux_2_28_x86_64.whl",
        "https://files.pythonhosted.org/packages/1a/f1/b474e930c4d910328780e3940da76f5aa5cbc48ce1fc14e44d239d9ea9db/cryptography-50.0.2-cp311-abi3-manylinux_2_28_x86_64.whl",
        4_753_050,
        "4061c0079120205fb760c58acab6443e217307dcf05e3702cf970e0689972856",
    ),
    (
        "pycparser-3.0-py3-none-any.whl",
        "https://files.pythonhosted.org/packages/0c/c3/44f3fbbfa403ea2a7c779186dc20772604442dde72947e7d01069cbe98e3/pycparser-3.0-py3-none-any.whl",
        48_172,
        "b727414169a36b7d524c1c3e31839a521725078d7b2ff038656844266160a992",
    ),
)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, _request, _response, _code, _message, _headers, _new_url):
        return None


def _verified(path: Path, size: int, checksum: str) -> bool:
    if not path.is_file() or path.is_symlink() or path.stat().st_size != size:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(CHUNK_BYTES):
            digest.update(chunk)
    return digest.hexdigest() == checksum


def _download(name: str, url: str, expected_size: int, expected_hash: str) -> None:
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != "https" or parsed.hostname != "files.pythonhosted.org" or parsed.port is not None:
        raise ValueError("invalid pinned wheel source")
    destination = WHEELS / name
    if _verified(destination, expected_size, expected_hash):
        print(f"cloud-runtime.verified name={name} source=cache", flush=True)
        return
    if destination.exists() or destination.is_symlink():
        raise ValueError("wheel cache contains an unverified file")

    WHEELS.mkdir(parents=True, exist_ok=True)
    if WHEELS.is_symlink() or not WHEELS.resolve().is_relative_to(ROOT):
        raise ValueError("wheel cache path is invalid")
    temporary = WHEELS / f".{name}.{uuid.uuid4().hex}.part"
    digest = hashlib.sha256()
    count = 0
    deadline = time.monotonic() + MAX_SECONDS
    request = urllib.request.Request(url, headers={
        "Accept": "application/octet-stream",
        "User-Agent": "WiltedCloudRuntimePrep/1",
    })
    opener = urllib.request.build_opener(_NoRedirect())
    print(f"cloud-runtime.fetch.begin name={name}", flush=True)
    try:
        with opener.open(request, timeout=15) as response, temporary.open("xb") as output:
            if response.status != 200 or response.geturl() != url:
                raise ValueError("pinned wheel source was redirected")
            while chunk := response.read(CHUNK_BYTES):
                if time.monotonic() > deadline:
                    raise TimeoutError("pinned wheel download timed out")
                count += len(chunk)
                if count > expected_size:
                    raise ValueError("pinned wheel exceeded its size limit")
                digest.update(chunk)
                output.write(chunk)
                print(f"cloud-runtime.fetch.progress name={name} bytes={count}", flush=True)
        if count != expected_size or digest.hexdigest() != expected_hash:
            raise ValueError("pinned wheel verification failed")
        try:
            os.link(temporary, destination)
        except FileExistsError:
            if not _verified(destination, expected_size, expected_hash):
                raise ValueError("wheel cache changed during preparation")
        print(f"cloud-runtime.verified name={name} source=download", flush=True)
    except (OSError, urllib.error.URLError, TimeoutError, ValueError) as error:
        raise ValueError("pinned wheel could not be prepared") from error
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def main() -> int:
    try:
        for name, url, size, checksum in PACKAGES:
            _download(name, url, size, checksum)
    except (OSError, ValueError):
        print("error: pinned offline cloud runtime preparation failed", flush=True)
        return 1
    print(f"cloud-runtime.prepared count={len(PACKAGES)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
