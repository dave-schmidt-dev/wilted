#!/usr/bin/env python3
"""Hermetic source and cache checks for clean-checkout speech provisioning."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def load_script(relative_path: str, module_name: str):
    spec = importlib.util.spec_from_file_location(module_name, ROOT / relative_path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CloudSpeechAssetProvisioningTests(unittest.TestCase):
    def test_cache_verifies_only_exact_model_and_fixture_bytes(self) -> None:
        module = load_script("scripts/prepare-cloud-speech.py", "cloud_speech_assets_test")
        with tempfile.TemporaryDirectory(prefix="wilted-cloud-assets-") as temporary:
            root = Path(temporary) / "checkout"
            cache = root / ".build/cloud-server"
            model = cache / "model"
            model.mkdir(parents=True)
            raw = b"synthetic PCM fixture" * 8
            fixture = dict(module.FIXTURE)
            fixture["variants"] = [{"byteCount": len(raw), "sha256": hashlib.sha256(raw).hexdigest()}]
            files = {}
            for name in module.FILE_NAMES:
                data = ("synthetic model " + name).encode("ascii")
                (model / name).write_bytes(data)
                files[name] = hashlib.sha256(data).hexdigest()
            (cache / "sample.raw").write_bytes(raw)
            (root / "Server").mkdir()
            (root / "Server/model.lock").write_text(json.dumps({
                "modelID": module.MODEL_ID, "modelRevision": module.MODEL_REVISION,
                "files": files, "fixture": fixture,
            }), encoding="utf-8")
            module.ROOT = root
            module.LOCK = root / "Server/model.lock"
            module.CACHE = cache
            module.MODEL = model
            module.SAMPLE = cache / "sample.raw"
            module.SAMPLE_MANIFEST = cache / "sample.json"
            module.FIXTURE = fixture

            module.verify()
            module.SAMPLE.write_bytes(raw + b"\x00\x00")
            with self.assertRaisesRegex(module.AssetRejected, "synthetic_fixture_mismatch"):
                module.verify()
            module.SAMPLE.write_bytes(raw)
            module.SAMPLE_MANIFEST.write_text("{}\n", encoding="utf-8")
            with self.assertRaisesRegex(module.AssetRejected, "unexpected_fixture_sidecar"):
                module.verify()
            module.SAMPLE_MANIFEST.unlink()

            outside = root / "outside-model-file"
            outside.write_bytes(b"synthetic model content")
            encoder = model / "encoder.int8.onnx"
            encoder.unlink()
            encoder.symlink_to(outside)
            with self.assertRaisesRegex(module.AssetRejected, "pinned_asset_symlink"):
                module.verify()

    def test_dependency_recipe_reads_pinned_hashes_and_bounds_explicit_download(self) -> None:
        module = load_script("scripts/prepare-cloud-dependencies.py", "cloud_speech_wheels_test")
        hashes = module.pinned_hashes()
        self.assertEqual(set(hashes), set(module.WHEEL_FILES))
        self.assertEqual(hashes["imageio-ffmpeg"],
                         "4749aa8d7c46c0c194373e97d0dba0b8cee66cd1c4fcea84a91ac37d46f79dc1")
        source = (ROOT / "scripts/prepare-cloud-dependencies.py").read_text(encoding="utf-8")
        self.assertIn("--require-hashes", source)
        self.assertIn("--no-cache-dir", source)
        self.assertIn("--no-input", source)
        self.assertIn("timeout=1800", source)

    def test_model_recipe_rejects_symlinked_file_components(self) -> None:
        module = load_script("scripts/prepare-cloud-model.py", "cloud_speech_model_test")
        with tempfile.TemporaryDirectory(prefix="wilted-cloud-model-") as temporary:
            root = Path(temporary) / "checkout"
            lock = root / "Server/model.lock"
            model = root / ".build/cloud-server/model"
            model.mkdir(parents=True)
            data = {}
            for name in module.FILES:
                content = ("synthetic " + name).encode("ascii")
                (model / name).write_bytes(content)
                data[name] = hashlib.sha256(content).hexdigest()
            lock.parent.mkdir(parents=True, exist_ok=True)
            lock.write_text(json.dumps({
                "modelID": module.MODEL_ID, "modelRevision": module.MODEL_REVISION,
                "files": data, "fixture": {},
            }), encoding="utf-8")
            module.ROOT = root
            module.LOCK = lock
            module.CACHE = root / ".build/cloud-server"
            module.MODEL = model
            module.verify()
            token_file = model / "tokens.txt"
            token_file.unlink()
            token_file.symlink_to(lock)
            with self.assertRaisesRegex(module.AssetRejected, "pinned_asset_symlink"):
                module.verify()


if __name__ == "__main__":
    unittest.main()
