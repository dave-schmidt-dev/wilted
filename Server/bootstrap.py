"""Run only the pinned offline cloud-server test commands."""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path


_LOCK = Path("/Server/auth-requirements.lock")
_WHEELS = Path("/wheels")
_TARGET = Path("/work/deps")
_STORE = "/work/wilted-authority-test-cloud-interop"


def _install() -> bool:
    try:
        _TARGET.mkdir(mode=0o700, parents=False, exist_ok=False)
        result = subprocess.run(
            [
                sys.executable, "-IB", "-m", "pip", "--isolated", "--disable-pip-version-check",
                "install", "--no-index", "--no-cache-dir", "--no-compile", "--only-binary=:all:",
                "--find-links=/wheels", "--require-hashes", "--target=/work/deps", "-r",
                str(_LOCK),
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=120,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--stdio-bridge", action="store_true")
    modes.add_argument("--unittest", action="store_true")
    args = parser.parse_args()
    if not _LOCK.is_file() or not _WHEELS.is_dir() or not _install():
        if args.stdio_bridge:
            sys.stdout.buffer.write(b'{"ready":false}\n')
            sys.stdout.buffer.flush()
        else:
            sys.stderr.write("error: pinned offline cloud test dependencies are unavailable\n")
        return 2

    environment = {
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONPATH": "/work/deps:/Server",
        "TMPDIR": "/work",
    }
    if args.stdio_bridge:
        argv = [sys.executable, "-B", "-m", "Server.test_transport", "--store-dir", _STORE]
    else:
        argv = [sys.executable, "-B", "-m", "unittest", "discover", "-v", "-s", "/Server/tests"]
    os.execve(sys.executable, argv, environment)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
