"""Run only the pinned offline cloud-server test commands."""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path


_LOCK = Path("/Server/auth-requirements.lock")
_WHEELS = Path("/wheels")
_SPEECH_LOCK = Path("/Server/speech-requirements.lock")
_SPEECH_WHEELS = Path("/speech-wheels")
_TARGET = Path("/work/deps")
_STORE = "/work/wilted-authority-test-cloud-interop"


def _install(lock: Path, wheels: Path,
             additional: tuple[tuple[Path, Path], ...] = ()) -> bool:
    inputs = ((lock, wheels),) + additional
    try:
        _TARGET.mkdir(mode=0o700, parents=False, exist_ok=False)
        command = [
                sys.executable, "-IB", "-m", "pip", "--isolated", "--disable-pip-version-check",
                "install", "--no-index", "--no-cache-dir", "--no-compile", "--only-binary=:all:",
                "--require-hashes", f"--target={_TARGET}",
            ]
        for _lock, wheel_dir in inputs:
            command.append(f"--find-links={wheel_dir}")
        for requirement_lock, _wheel_dir in inputs:
            command.extend(("-r", str(requirement_lock)))
        result = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=300 if additional else 120,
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
    modes.add_argument("--speech-gate", action="store_true")
    modes.add_argument("--cloud-journey", action="store_true")
    args = parser.parse_args()
    if args.speech_gate:
        inputs = ((_SPEECH_LOCK, _SPEECH_WHEELS),)
    elif args.cloud_journey:
        inputs = ((_LOCK, _WHEELS), (_SPEECH_LOCK, _SPEECH_WHEELS))
    else:
        inputs = ((_LOCK, _WHEELS),)
    if (any(not lock.is_file() or not wheels.is_dir() for lock, wheels in inputs)
            or not _install(*inputs[0], additional=inputs[1:])):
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
        "OMP_NUM_THREADS": "2",
        "OPENBLAS_NUM_THREADS": "2",
        "OMP_THREAD_LIMIT": "2",
    }
    if args.stdio_bridge:
        argv = [sys.executable, "-B", "-m", "Server.test_transport", "--store-dir", _STORE]
    elif args.cloud_journey:
        argv = [sys.executable, "-B", "-m", "Server.test_transport", "--store-dir", _STORE,
                "--cloud-journey"]
    elif args.speech_gate:
        argv = [sys.executable, "-B", "-m", "Server.speech_gate",
                "--model-dir", "/model", "--sample", "/fixture/sample.raw"]
    else:
        argv = [sys.executable, "-B", "-m", "unittest", "discover", "-v", "-s", "/Server/tests"]
    os.execve(sys.executable, argv, environment)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
