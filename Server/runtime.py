"""Independent Linux speech provenance; never imports Mac worker code."""

from __future__ import annotations

import hashlib
import json
import platform
import sys
from pathlib import Path

from Server.feed_policy import policy_digest
from Server.label_prompt import PROMPT_VERSION


ENGINE_VERSION = "wilted-linux-parakeet-v1"
MODEL_ID = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8"
MODEL_REVISION = "ed5d745623472f97cfc2e6c2916ee248798fc5a8"
MODEL_SHA256 = {
    "tokens.txt": "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d",
    "encoder.int8.onnx": "1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479",
    "decoder.int8.onnx": "0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5",
    "joiner.int8.onnx": "cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98",
}


class RuntimeRejected(ValueError):
    """The offline Linux runtime or its pinned model is not trustworthy."""


def require_linux_amd64() -> None:
    """Fail closed outside the pinned x86_64 Linux runtime."""
    if sys.platform != "linux" or platform.machine() not in {"x86_64", "AMD64"}:
        raise RuntimeRejected("unsupported_runtime_architecture")


def verify_model(model_dir: Path) -> dict[str, str]:
    """Verify only the four explicit Parakeet assets before model loading."""
    if model_dir.is_symlink() or not model_dir.is_dir():
        raise RuntimeRejected("pinned_model_missing")
    hashes: dict[str, str] = {}
    for name, expected in MODEL_SHA256.items():
        path = model_dir / name
        if path.is_symlink() or not path.is_file():
            raise RuntimeRejected("pinned_model_missing")
        digest = hashlib.sha256()
        with path.open("rb") as source:
            while chunk := source.read(1024 * 1024):
                digest.update(chunk)
        value = digest.hexdigest()
        if value != expected:
            raise RuntimeRejected("pinned_model_digest_mismatch")
        hashes[name] = value
    return hashes


def provenance(*, model_hashes: dict[str, str], policy: dict,
               sherpa_version: str, numpy_version: str,
               ffmpeg_version: str) -> dict[str, object]:
    """Return immutable independent runtime and effective-policy evidence."""
    runtime = {
        "engineVersion": ENGINE_VERSION,
        "architecture": platform.machine(),
        "pythonVersion": platform.python_version(),
        "sherpaOnnxVersion": sherpa_version,
        "numpyVersion": numpy_version,
        "ffmpegVersion": ffmpeg_version,
        "modelID": MODEL_ID,
        "modelRevision": MODEL_REVISION,
        "modelSHA256": dict(sorted(model_hashes.items())),
        "promptVersion": PROMPT_VERSION,
    }
    encoded = json.dumps(runtime, sort_keys=True, separators=(",", ":"),
                         ensure_ascii=False, allow_nan=False).encode("utf-8")
    version = policy.get("policyVersion")
    if not isinstance(version, str) or not version:
        version = policy_digest(policy)
    return {"runtime": runtime, "runtimeFingerprint": "sha256:" + hashlib.sha256(encoded).hexdigest(),
            "policyVersion": version}
