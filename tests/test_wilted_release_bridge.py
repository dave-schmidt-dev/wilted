#!/usr/bin/env python3
"""Hermetic tests for the credential-free Wilted ASC bridge boundary."""

from __future__ import annotations

import importlib.util
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "wilted_release_bridge", ROOT / "app" / "wilted_app_store_connect_bridge.py"
)
assert SPEC and SPEC.loader
BRIDGE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BRIDGE)


class IdentityAllocationTests(unittest.TestCase):
    def test_cloud_parity_sources_rekey_the_shared_swift_test_gate(self) -> None:
        adapter = json.loads((ROOT / ".release" / "release-adapter.json").read_text(encoding="utf-8"))
        template = json.loads((ROOT / "Server" / "pilot-template.json").read_text(encoding="utf-8"))
        self.assertIn(template["worker"]["build_base_image"], (ROOT / "Server" / "Dockerfile").read_text())
        inputs = adapter["gateLegs"]["legs"]["wiltedkit-tests"]["inputs"]
        common_inputs = adapter["gateLegs"]["commonInputs"]
        self.assertIn("Server/**/*.py", inputs)
        self.assertIn("Server/auth-requirements.lock", inputs)
        self.assertIn("Server/speech-requirements.lock", inputs)
        self.assertIn("Server/model.lock", inputs)
        self.assertIn("Server/Dockerfile", inputs)
        self.assertIn("Server/Dockerfile.dockerignore", inputs)
        self.assertIn("Server/pilot-template.json", inputs)
        self.assertIn("Server/NOTICE", inputs)
        self.assertIn("Server/tests/fixtures/*.json", inputs)
        self.assertIn("WiltedKit/Tests/**/*", inputs)
        self.assertIn("contracts/fixtures/*.json", inputs)
        self.assertIn("tests/test-cloud-server.sh", inputs)
        self.assertIn("scripts/prepare-cloud-runtime.py", inputs)
        self.assertIn("scripts/prepare-cloud-speech.py", inputs)
        self.assertIn("scripts/prepare-cloud-model.py", inputs)
        self.assertIn("scripts/prepare-cloud-dependencies.py", inputs)
        self.assertIn("scripts/prepare-cloud-fixture.py", inputs)
        self.assertIn("scripts/lib/contract-validation-common.swift", inputs)
        self.assertIn("tests/test-domain-contract.sh", inputs)
        self.assertIn("Makefile", inputs)
        self.assertIn("scripts/test-gate.sh", common_inputs)

        producer_inputs = adapter["gateLegs"]["legs"]["wiltedproducer-tests"]["inputs"]
        for required in ("Server/**/*.py", "Server/speech-requirements.lock", "Server/model.lock",
                         "Server/Dockerfile", "contracts/fixtures/cloud-parity.json",
                         "Server/pilot-template.json",
                         "scripts/prepare-cloud-speech.py", "scripts/prepare-cloud-model.py",
                         "scripts/prepare-cloud-dependencies.py", "scripts/prepare-cloud-fixture.py",
                         "tests/test-cloud-server.sh", "tests/test_wilted_release_bridge.py"):
            self.assertIn(required, producer_inputs)

        gate = (ROOT / "scripts/test-gate.sh").read_text(encoding="utf-8")
        start = gate.index("leg_wiltedkit_tests() {")
        end = gate.index("\nleg_wiltedproducer_tests()", start)
        leg = gate[start:end]
        preflight = leg.index("tests/test-cloud-journey.sh")
        build = leg.index("swift build --package-path")
        xctest = leg.index("run_package_xctest_bundles")
        self.assertEqual(leg.count("tests/test-cloud-journey.sh"), 1)
        self.assertNotIn("tests/test-cloud-server.sh", leg)
        self.assertLess(preflight, build)
        self.assertLess(preflight, xctest)

    def test_cloud_journey_is_registered_and_cache_keyed(self) -> None:
        adapter = json.loads((ROOT / ".release" / "release-adapter.json").read_text(encoding="utf-8"))
        inputs = adapter["gateLegs"]["legs"]["wiltedkit-tests"]["inputs"]
        for required in ("Server/**/*.py", "Server/speech-requirements.lock", "Server/model.lock",
                         "Server/tests/fixtures/*.json", "WiltedKit/Sources/**/*", "WiltedKit/Tests/**/*",
                         "contracts/fixtures/*.json", "scripts/prepare-cloud-runtime.py",
                         "scripts/prepare-cloud-speech.py", "scripts/prepare-cloud-model.py",
                         "scripts/prepare-cloud-dependencies.py", "scripts/prepare-cloud-fixture.py",
                         "tests/test-cloud-journey.sh"):
            self.assertIn(required, inputs)
        self.assertIn("test-cloud-journey test-cloud-journey.sh", (ROOT / "scripts/phase0-legs.list").read_text())
        gate = (ROOT / "scripts/test-gate.sh").read_text(encoding="utf-8")
        start = gate.index("leg_wiltedkit_tests() {")
        end = gate.index("\nleg_wiltedproducer_tests()", start)
        leg = gate[start:end]
        self.assertEqual(leg.count("test-cloud-journey.sh"), 1)
        self.assertLess(leg.index("test-cloud-journey.sh"), leg.index("swift build --package-path"))
        self.assertIn("run_package_xctest_bundles", leg)
        self.assertRegex(leg, r"grep -Eq .*testLinuxParakeetPublishesOneRevisionToPhoneAndMacWithVerifiedRanges.*passed")
        marker = "cloud-journey.passed linuxReady=true journey=complete renderCount=1 duplicatePoll=true revisionCount=1 phoneMacRanges=verified handoff=exact-revision progress=published receipts=durable"
        self.assertIn(marker, leg)
        bridge = (ROOT / "WiltedKit/Tests/WiltedLibraryTests/CloudOfflineBridge.swift").read_text(encoding="utf-8")
        self.assertIn("test-cloud-journey.sh", bridge)
        interop = ROOT / "WiltedKit/Tests/WiltedLibraryTests/CloudCatalogInteropTests.swift"
        interop_source = interop.read_text()
        self.assertIn("testLinuxParakeetPublishesOneRevisionToPhoneAndMacWithVerifiedRanges", interop_source)
        self.assertIn(marker, interop_source)

    def test_offline_cloud_preflight_rejects_conflicting_remote_context(self) -> None:
        script = ROOT / "tests/test-cloud-server.sh"
        bridge = (ROOT / "WiltedKit/Tests/WiltedLibraryTests/CloudOfflineBridge.swift").read_text(encoding="utf-8")
        source = script.read_text(encoding="utf-8")
        self.assertIn("--preflight-only", source)
        self.assertIn("--preflight-endpoint", source)
        self.assertIn("Server/pilot-template.json", source)
        self.assertIn("--pull=never", source)
        self.assertIn("--network none", source)
        self.assertIn("--preflight-endpoint", bridge)
        self.assertIn('dockerEnvironment["DOCKER_HOST"] = dockerEndpoint', bridge)
        self.assertIn('dockerEnvironment.removeValue(forKey: name)', bridge)

        with tempfile.TemporaryDirectory(prefix="wilted-cloud-preflight-") as temporary:
            fake_bin = Path(temporary) / "bin"
            fake_bin.mkdir()
            fake_docker = fake_bin / "docker"
            fake_docker.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = context ] && [ \"$2\" = inspect ]; then\n"
                "  printf '%s\\n' 'ssh://remote.synthetic.invalid'\n"
                "  exit 0\n"
                "fi\n"
                "exit 99\n",
                encoding="utf-8",
            )
            fake_docker.chmod(0o755)
            environment = dict(os.environ)
            environment.update({
                "PATH": f"{fake_bin}:/usr/bin:/bin",
                "WILTED_BOUNDED_ENTRY": "1",
                "DOCKER_CONTEXT": "remote-fixture",
                "DOCKER_HOST": "unix:///tmp/local-fixture.sock",
            })
            result = subprocess.run(
                ["/bin/bash", str(script), "--preflight-only"], cwd=ROOT,
                env=environment, capture_output=True, text=True, timeout=10, check=False,
            )
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("local Unix-socket Docker context", result.stderr)

    def test_container_gate_uses_verified_endpoint_and_propagates_runner_failure(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-cloud-gate-") as temporary:
            temp_root = Path(temporary)
            fake_bin = temp_root / "bin"
            repo = temp_root / "repo"
            scratch = temp_root / "scratch"
            wheel_dir = repo / ".build/cloud-server/wheels"
            speech_wheel_dir = repo / ".build/cloud-server/speech-wheels"
            asset_dir = repo / ".build/cloud-server"
            fake_bin.mkdir()
            wheel_dir.mkdir(parents=True)
            speech_wheel_dir.mkdir(parents=True)
            (asset_dir / "model").mkdir()
            (repo / ".git").mkdir()
            scratch.mkdir()

            source = (ROOT / "tests/test-cloud-server.sh").read_text(encoding="utf-8")
            wheel_data = {
                "cffi-2.0.0-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl": b"synthetic cffi wheel",
                "cryptography-50.0.2-cp311-abi3-manylinux_2_28_x86_64.whl": b"synthetic cryptography wheel",
                "pycparser-3.0-py3-none-any.whl": b"synthetic pycparser wheel",
            }
            pins = []
            for name, data in wheel_data.items():
                (wheel_dir / name).write_bytes(data)
                pins.append(f"{name}|{len(data)}|{hashlib.sha256(data).hexdigest()}")
            wheels_marker = "done <<'WHEELS'\n"
            pins_start = source.index(wheels_marker) + len(wheels_marker)
            pins_end = source.index("\nWHEELS\n", pins_start)
            source = source[:pins_start] + "\n".join(pins) + source[pins_end:]

            speech_wheel_data = {
                "imageio_ffmpeg-0.8.2-py3-none-manylinux_2_28_x86_64.whl": b"synthetic ffmpeg wheel",
                "numpy-2.5.5-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl": b"synthetic numpy wheel",
                "sherpa_onnx-2.0.4-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl": b"synthetic sherpa wheel",
                "sherpa_onnx_core-2.0.4-py3-none-manylinux2014_x86_64.whl": b"synthetic core wheel",
            }
            speech_pins = []
            for name, data in speech_wheel_data.items():
                (speech_wheel_dir / name).write_bytes(data)
                speech_pins.append(f"{name}|{len(data)}|{hashlib.sha256(data).hexdigest()}")
            speech_marker = "done <<'SPEECH_WHEELS'\n"
            speech_start = source.index(speech_marker) + len(speech_marker)
            speech_end = source.index("\nSPEECH_WHEELS\n", speech_start)
            source = source[:speech_start] + "\n".join(speech_pins) + source[speech_end:]

            (repo / "tests").mkdir()
            (repo / "tests/test-cloud-server.sh").write_text(source, encoding="utf-8")
            (repo / "Server").mkdir()
            (repo / "Server/bootstrap.py").write_text("# synthetic fixture\n", encoding="utf-8")
            (repo / "Server/auth-requirements.lock").write_text("# fixture\n", encoding="utf-8")
            (repo / "Server/speech-requirements.lock").write_text("# fixture\n", encoding="utf-8")
            (repo / "Server/model.lock").write_text("{}\n", encoding="utf-8")
            (repo / "Server/NOTICE").write_text("fixture\n", encoding="utf-8")
            shutil.copy2(ROOT / "Server/pilot-template.json", repo / "Server/pilot-template.json")
            server_tests = repo / "Server/tests"
            server_tests.mkdir()
            (server_tests / "test_fixture.py").write_text("# fixture\n", encoding="utf-8")
            (server_tests / "fixtures").mkdir()
            (server_tests / "fixtures/authority.json").write_text("{}\n", encoding="utf-8")
            shutil.copy2(ROOT / "Server/Dockerfile", repo / "Server/Dockerfile")
            shutil.copy2(ROOT / "Server/Dockerfile.dockerignore", repo / "Server/Dockerfile.dockerignore")
            for name in ("tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx"):
                (asset_dir / "model" / name).write_bytes(b"synthetic model " + name.encode("ascii"))
            (asset_dir / "sample.raw").write_bytes(b"synthetic fixture")
            prepare = repo / "scripts/prepare-cloud-speech.py"
            prepare.parent.mkdir(parents=True)
            prepare.write_text("print('cloud-speech.assets.verified')\n", encoding="utf-8")
            fixture = repo / "contracts/fixtures/cloud-parity.json"
            fixture.parent.mkdir(parents=True)
            fixture.write_text("{}\n", encoding="utf-8")
            lib = repo / "scripts/lib"
            lib.mkdir(parents=True)
            for name in ("test-temp-state.sh", "canonical-path.sh", "canonical_path.py"):
                shutil.copy2(ROOT / "scripts/lib" / name, lib / name)

            fake_docker = fake_bin / "docker"
            fake_docker.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = context ] && [ \"$2\" = show ]; then\n"
                "  printf '%s\\n' \"${FAKE_CONTEXT_SHOW-}\"; exit 0\n"
                "fi\n"
                "if [ \"$1\" = context ] && [ \"$2\" = inspect ]; then\n"
                "  printf '%s\\n' \"${FAKE_ENDPOINT-unix:///tmp/context-local.sock}\"; exit 0\n"
                "fi\n"
                "if [ \"$1\" = --host ]; then endpoint=\"$2\"; shift 2; fi\n"
                "printf '%s\\n' \"$*\" >>\"$DOCKER_COMMAND_LOG\"\n"
                "case \"$1\" in\n"
                "  info) exit 0 ;;\n"
                "  image) case \"$*\" in *'{{.Os}}/{{.Architecture}}'*) printf '%s\\n' 'linux/amd64' ;; *) printf '%s\\n' 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;; esac; exit 0 ;;\n"
                "  build) previous=; for argument in \"$@\"; do if [ \"$previous\" = iidfile ]; then printf '%s\\n' 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' >\"$argument\"; break; fi; if [ \"$argument\" = --iidfile ]; then previous=iidfile; fi; done; exit 0 ;;\n"
                "  run) printf '%s\\n' \"$endpoint\" >>\"$DOCKER_ENDPOINT_LOG\"; if [ \"${FAKE_RUN_MODE-}\" = missing-speech-evidence ]; then case \"$*\" in *--unittest*) printf '%s\\n' 'Ran 1 test in 0.1s'; exit 0 ;; *--speech-gate*) exit 0 ;; esac; fi; exit 37 ;;\n"
                "esac\n"
                "exit 99\n",
                encoding="utf-8",
            )
            fake_docker.chmod(0o755)
            fake_ps = fake_bin / "ps"
            fake_ps.write_text("#!/bin/sh\nprintf '%s\\n' 'Sat Dec 12 08:00:00 2026'\n", encoding="utf-8")
            fake_ps.chmod(0o755)
            # The gate requires host media tools and a venv; the fake Docker run never uses them.
            venv_bin = repo / "Producer/Runtime/.venv/bin"
            venv_bin.mkdir(parents=True)
            for stub in (fake_bin / "ffmpeg", fake_bin / "ffprobe", venv_bin / "python"):
                stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                stub.chmod(0o755)

            command_log = temp_root / "docker-commands.txt"
            endpoint_log = temp_root / "docker-endpoint.txt"
            environment = dict(os.environ)
            for name in ("DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH"):
                environment.pop(name, None)
            environment.update({
                "PATH": f"{fake_bin}:{Path(sys.executable).parent}:/usr/bin:/bin",
                "TMPDIR": str(scratch),
                "WILTED_BOUNDED_ENTRY": "1",
                "DOCKER_COMMAND_LOG": str(command_log),
                "DOCKER_ENDPOINT_LOG": str(endpoint_log),
                "FAKE_ENDPOINT": "unix:///tmp/context-local.sock",
            })

            def run_gate(*arguments: str, context: str | None = "local-fixture",
                         run_mode: str = "failure") -> subprocess.CompletedProcess[str]:
                command_log.unlink(missing_ok=True)
                endpoint_log.unlink(missing_ok=True)
                run_environment = dict(environment)
                run_environment["FAKE_RUN_MODE"] = run_mode
                if context is None:
                    run_environment.pop("DOCKER_CONTEXT", None)
                    run_environment.pop("DOCKER_HOST", None)
                    run_environment["FAKE_CONTEXT_SHOW"] = ""
                else:
                    run_environment["DOCKER_CONTEXT"] = context
                    run_environment["DOCKER_HOST"] = "unix:///tmp/conflicting-host.sock"
                return subprocess.run(
                    ["/bin/bash", str(repo / "tests/test-cloud-server.sh"), *arguments],
                    cwd=repo, env=run_environment, capture_output=True, text=True, timeout=15, check=False,
                )

            # With set -u active, an empty default context must fail before daemon access.
            empty_context = run_gate("--preflight-only", context=None)
            self.assertEqual(empty_context.returncode, 3, empty_context.stderr)
            self.assertIn("local Unix-socket Docker context", empty_context.stderr)
            self.assertFalse(command_log.exists())

            missing_name = next(iter(wheel_data))
            (wheel_dir / missing_name).unlink()
            missing_wheel = run_gate("--preflight-only")
            self.assertEqual(missing_wheel.returncode, 4, missing_wheel.stderr)
            self.assertIn("pinned cloud test wheel is missing", missing_wheel.stderr)
            self.assertEqual(command_log.read_text(encoding="utf-8").splitlines(), ["info"])
            (wheel_dir / missing_name).write_bytes(wheel_data[missing_name])

            bad_name = next(iter(wheel_data))
            # A length check alone must not let same-size corruption pass.
            (wheel_dir / bad_name).write_bytes(b"!" + wheel_data[bad_name][1:])
            wrong_hash = run_gate("--preflight-only")
            self.assertEqual(wrong_hash.returncode, 4, wrong_hash.stderr)
            self.assertIn("failed integrity checks", wrong_hash.stderr)
            self.assertEqual(command_log.read_text(encoding="utf-8").splitlines(), ["info"])
            (wheel_dir / bad_name).write_bytes(wheel_data[bad_name])

            missing_speech_wheel = next(iter(speech_wheel_data))
            (speech_wheel_dir / missing_speech_wheel).unlink()
            speech_preflight = run_gate("--preflight-only")
            self.assertEqual(speech_preflight.returncode, 4, speech_preflight.stderr)
            self.assertIn("offline speech wheel is missing", speech_preflight.stderr)
            self.assertEqual(command_log.read_text(encoding="utf-8").splitlines()[0], "info")
            (speech_wheel_dir / missing_speech_wheel).write_bytes(speech_wheel_data[missing_speech_wheel])

            for cache in (wheel_dir, speech_wheel_dir):
                extra = cache / ".unexpected-fixture"
                extra.write_text("synthetic extra file\n", encoding="utf-8")
                unexpected = run_gate("--preflight-only")
                self.assertEqual(unexpected.returncode, 4, unexpected.stderr)
                self.assertIn("unexpected file", unexpected.stderr)
                extra.unlink()

            cloud_cache = repo / ".build/cloud-server"
            moved_cache = temp_root / "moved-cloud-server"
            cloud_cache.rename(moved_cache)
            cloud_cache.symlink_to(moved_cache, target_is_directory=True)
            symlinked_cache = run_gate("--preflight-endpoint")
            cloud_cache.unlink()
            moved_cache.rename(cloud_cache)
            self.assertEqual(symlinked_cache.returncode, 4, symlinked_cache.stderr)
            self.assertIn("contains a symlink", symlinked_cache.stderr)

            result = run_gate()
            commands = command_log.read_text(encoding="utf-8").splitlines()
            used_endpoint = endpoint_log.read_text(encoding="utf-8") if endpoint_log.exists() else ""
            missing_evidence = run_gate(run_mode="missing-speech-evidence")

        self.assertEqual(result.returncode, 37, f"{result.stderr}\n{result.stdout}")
        self.assertIn("cloud-server.container.begin", result.stdout)
        self.assertEqual(used_endpoint, "unix:///tmp/context-local.sock\n")
        self.assertEqual(commands[0], "info")
        self.assertTrue(commands[1].startswith("image inspect "))
        self.assertTrue(commands[2].startswith("build --pull=false --network=none "))
        self.assertTrue(commands[3].startswith("run --rm --pull=never "))

        self.assertEqual(missing_evidence.returncode, 1, missing_evidence.stderr)
        self.assertIn("omitted its completion evidence", missing_evidence.stderr)

    def test_post_upload_proof_includes_a_fresh_observation_time(self) -> None:
        proof = BRIDGE._proof("compliance", "0.1.7-6", "build-6")

        self.assertEqual(proof["candidateId"], "0.1.7-6")
        self.assertEqual(proof["uploadedBuildIdentifier"], "build-6")
        self.assertRegex(proof["observedAt"], r"^\d{4}-\d{2}-\d{2}T")

    def test_tester_group_uses_the_live_bridge_bearer_for_candidate_lookup(self) -> None:
        request = lambda *_: {"data": []}
        with (
            patch.object(BRIDGE, "_request_context", return_value=("live-bearer", request)),
            patch.object(BRIDGE, "_candidate_context", return_value=("upload-1", "app-1", "build-1")) as context,
            patch.object(BRIDGE, "_internal_group", return_value="group-1"),
        ):
            proof = BRIDGE.tester_group_candidate("0.1.8-10")

        self.assertEqual(context.call_args.kwargs["bearer"], "live-bearer")
        self.assertEqual(proof["candidateId"], "0.1.8-10")
        self.assertEqual(proof["lane"], "standard")
        self.assertEqual(proof["groupIdentifierHash"], hashlib.sha256(b"group-1").hexdigest())

    def test_project_configuration_matches_the_current_release(self) -> None:
        self.assertEqual(BRIDGE.marketing_version(), "0.16.1")
        project = (ROOT / "project.yml").read_text(encoding="utf-8")
        self.assertRegex(project, r'(?m)^    CURRENT_PROJECT_VERSION:\s*"46"\s*$')


    def test_assignment_reconciliation_is_read_only_and_binds_the_exact_group_and_build(self) -> None:
        for index, (group_builds, expected) in enumerate((([], "absent"), ([{"type": "builds", "id": "build-1"}], "found")), start=1):
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                candidate = f"0.2.0-{index}"
                manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
                manifest.parent.mkdir(parents=True)
                manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.2.0", "buildNumber": index}}), encoding="utf-8")
                upload = root / ".release-state/evidence" / candidate / "upload.json"
                upload.parent.mkdir(parents=True)
                upload.write_text(json.dumps({"result": "passed", "candidateId": candidate, "uploadedBuildIdentifier": "upload-1"}), encoding="utf-8")
                requests: list[tuple[str, str, dict | None]] = []

                def request(method: str, path: str, _: str, body: dict | None) -> dict:
                    requests.append((method, path, body))
                    if path.startswith("/apps?"):
                        return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                    if path.startswith("/builds?"):
                        return {"data": [{"type": "builds", "id": "build-1", "attributes": {"version": str(index), "processingState": "VALID"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-1"}}}}], "included": [{"type": "preReleaseVersions", "id": "pre-1", "attributes": {"version": "0.2.0"}}]}
                    if path == "/apps/app-1/betaGroups?limit=200":
                        return {"data": [{"type": "betaGroups", "id": "group-1", "attributes": {"name": BRIDGE.INTERNAL_GROUP_NAME, "isInternalGroup": True}}]}
                    self.assertEqual(path, "/betaGroups/group-1/builds?limit=200")
                    return {"data": group_builds}

                proof = BRIDGE.assignment_reconcile_candidate(candidate, root=root, request=request)

            self.assertEqual(proof["lookupResult"], expected)
            self.assertEqual(proof["uploadedBuildIdentifier"], "upload-1")
            self.assertEqual(proof["remoteIdentifier"], "upload-1")
            self.assertEqual(proof["remoteBuildIdentifier"], "build-1")
            self.assertEqual(proof["groupIdentifierHash"], hashlib.sha256(b"group-1").hexdigest())
            self.assertEqual(proof["lane"], "standard")
            self.assertTrue(all(method == "GET" and body is None for method, _, body in requests))
            self.assertIn(("GET", "/apps/app-1/betaGroups?limit=200", None), requests)
            self.assertIn(("GET", "/betaGroups/group-1/builds?limit=200", None), requests)

    def test_assignment_reconciliation_fails_closed_for_ambiguous_or_malformed_groups(self) -> None:
        for group_response, builds_response, error in (
            ({"data": [{"type": "betaGroups", "id": "group-1", "attributes": {"name": BRIDGE.INTERNAL_GROUP_NAME, "isInternalGroup": True}}, {"type": "betaGroups", "id": "group-2", "attributes": {"name": BRIDGE.INTERNAL_GROUP_NAME, "isInternalGroup": True}}]}, None, "app-store-connect-tester-group-ambiguous"),
            ({"data": [{"type": "betaGroups", "id": "group-1", "attributes": {"name": BRIDGE.INTERNAL_GROUP_NAME, "isInternalGroup": True}}]}, {"data": {}}, "app-store-connect-group-builds-response-invalid"),
            ({"data": [{"type": "betaGroups", "id": "group-1", "attributes": {"name": BRIDGE.INTERNAL_GROUP_NAME, "isInternalGroup": True}}], "links": {"next": "https://api.example.invalid/v1/betaGroups?page=2"}}, None, "app-store-connect-tester-group-pagination-unexpected"),
        ):
            with self.subTest(error=error), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                candidate = "0.2.0-1"
                manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
                manifest.parent.mkdir(parents=True)
                manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.2.0", "buildNumber": 1}}), encoding="utf-8")
                upload = root / ".release-state/evidence" / candidate / "upload.json"
                upload.parent.mkdir(parents=True)
                upload.write_text(json.dumps({"result": "passed", "candidateId": candidate, "uploadedBuildIdentifier": "upload-1"}), encoding="utf-8")

                def request(method: str, path: str, _: str, body: dict | None) -> dict:
                    self.assertEqual((method, body), ("GET", None))
                    if path.startswith("/apps?"):
                        return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                    if path.startswith("/builds?"):
                        return {"data": [{"type": "builds", "id": "build-1", "attributes": {"version": "1", "processingState": "VALID"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-1"}}}}], "included": [{"type": "preReleaseVersions", "id": "pre-1", "attributes": {"version": "0.2.0"}}]}
                    if path == "/apps/app-1/betaGroups?limit=200":
                        return group_response
                    self.assertEqual(path, "/betaGroups/group-1/builds?limit=200")
                    assert builds_response is not None
                    return builds_response

                with self.assertRaisesRegex(BRIDGE.ASCError, error):
                    BRIDGE.assignment_reconcile_candidate(candidate, root=root, request=request)

    def test_notification_validates_a_created_resource_for_the_exact_build(self) -> None:
        requests: list[tuple[str, str, str, dict | None]] = []

        def request(method: str, path: str, bearer: str, body: dict | None) -> dict:
            requests.append((method, path, bearer, body))
            return {"data": {"type": "buildBetaNotifications", "id": "notification-1"}}

        with (
            patch.object(BRIDGE, "_request_context", return_value=("live-bearer", request)),
            patch.object(BRIDGE, "_candidate_context", return_value=("upload-1", "app-1", "build-1")),
        ):
            proof = BRIDGE.notification_candidate("0.1.8-10")

        self.assertEqual(requests, [("POST", "/buildBetaNotifications", "live-bearer", {"data": {"type": "buildBetaNotifications", "relationships": {"build": {"data": {"type": "builds", "id": "build-1"}}}}})])
        self.assertNotIn("alreadySent", proof)
        self.assertEqual(proof["deliveryReceiptSha256"], BRIDGE.digest({"buildIdentifier": "build-1", "notificationIdentifier": "notification-1"}))

    def test_notification_409_returns_an_already_sent_proof_for_the_exact_build(self) -> None:
        def conflict(*_: object) -> dict:
            raise BRIDGE.ASCError("app-store-connect-http-409")

        with (
            patch.object(BRIDGE, "_request_context", return_value=("live-bearer", conflict)),
            patch.object(BRIDGE, "_candidate_context", return_value=("upload-1", "app-1", "build-1")),
        ):
            proof = BRIDGE.notification_candidate("0.1.8-10")

        self.assertEqual(proof["candidateId"], "0.1.8-10")
        self.assertEqual(proof["uploadedBuildIdentifier"], "upload-1")
        self.assertTrue(proof["alreadySent"])
        self.assertEqual(proof["deliveryReceiptSha256"], BRIDGE.digest({"buildIdentifier": "build-1", "alreadySent": True}))

    def test_notification_non_409_error_remains_blocked(self) -> None:
        def unavailable(*_: object) -> dict:
            raise BRIDGE.ASCError("app-store-connect-network-failed")

        with (
            patch.object(BRIDGE, "_request_context", return_value=("live-bearer", unavailable)),
            patch.object(BRIDGE, "_candidate_context", return_value=("upload-1", "app-1", "build-1")),
        ):
            with self.assertRaisesRegex(BRIDGE.ASCError, "app-store-connect-network-failed"):
                BRIDGE.notification_candidate("0.1.8-10")

    def test_identity_allocation_evidence_may_advance_for_a_successor(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "allocate-identity.json"
            BRIDGE.write_json(path, {"buildNumber": 5}, exclusive=True)
            BRIDGE.write_json(path, {"buildNumber": 6})
            self.assertEqual(json.loads(path.read_text(encoding="utf-8"))["buildNumber"], 6)

    def test_blocked_proofs_expose_a_safe_runner_code(self) -> None:
        captured: dict = {}
        with patch.object(BRIDGE, "write_json", side_effect=lambda _, payload: captured.update(payload)):
            self.assertEqual(BRIDGE.blocked("identity-allocation", None, "app-identity-count-0"), 3)
        self.assertEqual(captured["code"], "app-identity-count-0")

    def test_identity_allocation_uses_only_the_registered_app_and_highest_build(self) -> None:
        requests: list[str] = []

        def get(path: str, _: str) -> dict:
            requests.append(path)
            if path.startswith("/apps?"):
                return {"data": [{"id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
            return {"data": [
                {"id": "build-3", "attributes": {"version": "3"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-17"}}}},
                {"id": "build-9", "attributes": {"version": "9"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-16"}}}},
            ], "included": [
                {"type": "preReleaseVersions", "id": "pre-17", "attributes": {"version": "0.1.7"}},
                {"type": "preReleaseVersions", "id": "pre-16", "attributes": {"version": "0.1.6"}},
            ]}

        with tempfile.TemporaryDirectory() as temporary:
            proof = BRIDGE.allocate_identity(get=get, root=Path(temporary))

        self.assertEqual(proof["productKey"], "wilted-ios")
        self.assertEqual(proof["marketingVersion"], BRIDGE.marketing_version())
        self.assertEqual(proof["buildNumber"], 10)
        self.assertEqual(proof["remoteHighestMarketingVersion"], "0.1.7")
        self.assertEqual(proof["remoteHighestBuildNumber"], 9)
        self.assertRegex(proof["responseSha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(len(requests), 2)
        self.assertTrue(requests[0].startswith("/apps?filter[bundleId]=com.zerodelta.wilted.ios"))
        self.assertIn("filter%5Bapp%5D=app-1", requests[1])
        self.assertIn("include=preReleaseVersion", requests[1])

    def test_identity_allocation_reports_actual_remote_marketing_version(self) -> None:
        def get(path: str, _: str) -> dict:
            if path.startswith("/apps?"):
                return {"data": [{"id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
            return {
                "data": [{
                    "id": "build-7",
                    "attributes": {"version": "7"},
                    "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-17"}}},
                }],
                "included": [{"type": "preReleaseVersions", "id": "pre-17", "attributes": {"version": "0.1.7"}}],
            }

        with tempfile.TemporaryDirectory() as temporary:
            proof = BRIDGE.allocate_identity(get=get, root=Path(temporary))

        self.assertEqual(proof["marketingVersion"], BRIDGE.marketing_version())
        self.assertEqual(proof["buildNumber"], 8)
        self.assertEqual(proof["remoteHighestMarketingVersion"], "0.1.7")
        self.assertEqual(proof["remoteHighestBuildNumber"], 7)

    def test_identity_allocation_reports_a_redacted_app_count(self) -> None:
        with self.assertRaisesRegex(BRIDGE.ASCError, "app-identity-count-0"):
            BRIDGE._one_app({"data": []})

    def test_identity_allocation_rejects_non_positive_build(self) -> None:
        with self.assertRaisesRegex(BRIDGE.ASCError, "build-response-invalid"):
            BRIDGE._next_build({"data": [{"id": "build-0", "attributes": {"version": "0"}}]})

    def test_identity_allocation_advances_past_a_locally_failed_candidate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            version = BRIDGE.marketing_version()
            manifest = root / f".git/release-state/wilted-ios/candidates/{version}-1/manifest.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"immutable": True, "release": {"marketingVersion": version, "buildNumber": "1"}}), encoding="utf-8")

            def get(path: str, _: str) -> dict:
                if path.startswith("/apps?"):
                    return {"data": [{"id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                return {"data": []}

            proof = BRIDGE.allocate_identity(get=get, root=root)

        self.assertEqual(proof["buildNumber"], 2)
        self.assertEqual(proof["remoteHighestBuildNumber"], 0)
        self.assertIsNone(proof["remoteHighestMarketingVersion"])

    def test_app_registration_uses_fixed_metadata_after_a_bundle_id_check(self) -> None:
        requests: list[tuple[str, str, dict | None]] = []

        def request(method: str, path: str, _: str, body: dict | None) -> dict:
            requests.append((method, path, body))
            if path.startswith("/apps?"):
                return {"data": []}
            if path.startswith("/bundleIds?"):
                return {"data": [{"id": "bundle-1", "attributes": {"identifier": BRIDGE.BUNDLE_ID}}]}
            return {"data": {"id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}}

        result = BRIDGE.register_app(request=request)

        self.assertEqual(result["result"], "registered")
        self.assertEqual(requests[-1][0:2], ("POST", "/apps"))
        self.assertEqual(requests[-1][2]["data"]["attributes"], {"name": "Wilted", "bundleId": BRIDGE.BUNDLE_ID, "sku": "wilted-ios", "primaryLocale": "en-US"})

    def test_app_registration_rejects_an_inexact_bundle_id_response(self) -> None:
        def request(method: str, path: str, _: str, body: dict | None) -> dict:
            del method, body
            if path.startswith("/apps?"):
                return {"data": []}
            return {"data": [{"id": "bundle-other", "attributes": {"identifier": "com.zerodelta.other"}}]}

        with self.assertRaisesRegex(BRIDGE.ASCError, "bundle-id-exact-count-0"):
            BRIDGE.register_app(request=request)

    def test_upload_uses_only_typed_https_ranges_then_commits_the_ipa_checksum(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            candidate = "0.1.6-1"
            manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.1.6", "buildNumber": 1}}), encoding="utf-8")
            ipa = root / ".release-state/artifacts" / candidate / "WiltediOS.ipa"
            ipa.parent.mkdir(parents=True)
            ipa.write_bytes(b"abcdef")
            requests: list[tuple[str, str, dict | None]] = []
            binary: list[tuple[str, str, bytes, dict]] = []

            def request(method: str, path: str, _: str, body: dict | None) -> dict:
                requests.append((method, path, body))
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                if path == "/buildUploads":
                    return {"data": {"type": "buildUploads", "id": "upload-1"}}
                if path == "/buildUploadFiles":
                    return {"data": {"type": "buildUploadFiles", "id": "file-1", "attributes": {"uploadOperations": [{"url": "https://upload.example/one", "method": "PUT", "requestHeaders": [{"name": "x-upload", "value": "one"}], "offset": 0, "length": 3}, {"url": "https://upload.example/two", "method": "PUT", "requestHeaders": [{"name": "x-upload", "value": "two"}], "offset": 3, "length": 3}]}}}
                self.assertEqual(path, "/buildUploadFiles/file-1")
                return {"data": {"type": "buildUploadFiles", "id": "file-1"}}

            def put(method: str, url: str, payload: bytes, headers: dict) -> int:
                binary.append((method, url, payload, headers))
                return 200

            proof = BRIDGE.upload_candidate(candidate, root=root, request=request, binary_request=put)

        self.assertEqual(proof["uploadedBuildIdentifier"], "upload-1")
        self.assertEqual(proof["signedArtifactSha256"], hashlib.sha256(b"abcdef").hexdigest())
        self.assertEqual(binary, [("PUT", "https://upload.example/one", b"abc", {"x-upload": "one"}), ("PUT", "https://upload.example/two", b"def", {"x-upload": "two"})])
        self.assertEqual(requests[-1], ("PATCH", "/buildUploadFiles/file-1", {"data": {"type": "buildUploadFiles", "id": "file-1", "attributes": {"uploaded": True, "sourceFileChecksums": {"file": {"algorithm": "MD5", "hash": hashlib.md5(b"abcdef").hexdigest()}}}}}))

    def test_processing_polls_only_the_uploaded_candidate_exact_build(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            candidate = "0.1.7-1"
            manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.1.7", "buildNumber": 1}}), encoding="utf-8")
            proof_path = root / ".release-state/evidence" / candidate / "upload.json"
            proof_path.parent.mkdir(parents=True)
            proof_path.write_text(json.dumps({"result": "passed", "candidateId": candidate, "uploadedBuildIdentifier": "upload-1"}), encoding="utf-8")
            requests: list[str] = []

            def request(method: str, path: str, _: str, body: dict | None) -> dict:
                self.assertEqual(method, "GET")
                self.assertIsNone(body)
                requests.append(path)
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                if path == "/buildUploads/upload-1":
                    return {"data": {"type": "buildUploads", "id": "upload-1", "attributes": {"state": {"state": "COMPLETE"}}}}
                return {"data": [{"type": "builds", "id": "build-1", "attributes": {"version": "1", "processingState": "VALID"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-1"}}}}], "included": [{"type": "preReleaseVersions", "id": "pre-1", "attributes": {"version": "0.1.7"}}]}

            proof = BRIDGE.process_candidate(candidate, root=root, request=request, sleep=lambda _: self.fail("must not sleep"))

        self.assertEqual(proof["uploadedBuildIdentifier"], "upload-1")
        self.assertEqual(proof["operationClass"], "processing")
        self.assertEqual(len(requests), 3)
        self.assertEqual(requests[1], "/buildUploads/upload-1")
        self.assertIn("filter%5Bversion%5D=1", requests[2])

    def test_build_lookup_records_absent_without_uploading(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            candidate = "0.2.0-1"
            manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.2.0", "buildNumber": 1}}), encoding="utf-8")
            artifact = root / ".release-state/artifacts" / candidate / "WiltediOS.ipa"
            artifact.parent.mkdir(parents=True)
            artifact.write_bytes(b"signed-ipa")
            requests: list[str] = []

            def request(method: str, path: str, _: str, body: dict | None) -> dict:
                self.assertEqual((method, body), ("GET", None))
                requests.append(path)
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                return {"data": []}

            proof = BRIDGE.build_lookup_candidate(candidate, root=root, request=request)

        self.assertEqual(proof["lookupResult"], "absent")
        self.assertEqual(proof["processingState"], "absent")
        self.assertEqual(proof["operationClass"], "buildLookup")
        self.assertEqual(len(requests), 2)
        self.assertIn("filter%5Bversion%5D=1", requests[1])

    def test_build_lookup_main_blocks_cli_identity_mismatch_without_credentials(self) -> None:
        with (
            patch.object(BRIDGE, "_candidate_release", return_value=("0.2.0", "1")),
            patch.object(BRIDGE, "blocked", return_value=3) as blocked,
        ):
            result = BRIDGE.main([
                "--operation", "build-lookup",
                "--product", BRIDGE.PRODUCT,
                "--candidate", "0.2.0-1",
                "--marketing-version", "0.2.1",
                "--build-number", "1",
            ])

        self.assertEqual(result, 3)
        blocked.assert_called_once_with("build-lookup", "0.2.0-1", "candidate-identity-mismatch")

    def test_build_lookup_normalizes_an_exact_found_build(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            candidate = "0.2.0-2"
            manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.2.0", "buildNumber": 2}}), encoding="utf-8")
            artifact = root / ".release-state/artifacts" / candidate / "WiltediOS.ipa"
            artifact.parent.mkdir(parents=True)
            artifact.write_bytes(b"signed-ipa")

            def request(method: str, path: str, _: str, body: dict | None) -> dict:
                self.assertEqual((method, body), ("GET", None))
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                return {"data": [{"type": "builds", "id": "build-2", "attributes": {"version": "2", "processingState": "VALID"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-1"}}}}], "included": [{"type": "preReleaseVersions", "id": "pre-1", "attributes": {"version": "0.2.0"}}]}

            proof = BRIDGE.build_lookup_candidate(candidate, root=root, request=request)

        self.assertEqual(proof["lookupResult"], "found")
        self.assertEqual(proof["processingState"], "ready")
        self.assertEqual(proof["remoteIdentifier"], "build-2")
        self.assertEqual(proof["signedArtifactSha256"], hashlib.sha256(b"signed-ipa").hexdigest())

    def test_build_lookup_normalizes_processing_and_terminal_failure_states(self) -> None:
        for index, (remote_state, expected_state) in enumerate((("PROCESSING", "processing"), ("FAILED", "failed"), ("INVALID", "failed")), start=10):
            with self.subTest(remote_state=remote_state), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                candidate = f"0.2.0-{index}"
                manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
                manifest.parent.mkdir(parents=True)
                manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.2.0", "buildNumber": index}}), encoding="utf-8")
                artifact = root / ".release-state/artifacts" / candidate / "WiltediOS.ipa"
                artifact.parent.mkdir(parents=True)
                artifact.write_bytes(b"signed-ipa")

                def request(method: str, path: str, _: str, body: dict | None) -> dict:
                    self.assertEqual((method, body), ("GET", None))
                    if path.startswith("/apps?"):
                        return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                    return {"data": [{"type": "builds", "id": f"build-{index}", "attributes": {"version": str(index), "processingState": remote_state}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-1"}}}}], "included": [{"type": "preReleaseVersions", "id": "pre-1", "attributes": {"version": "0.2.0"}}]}

                proof = BRIDGE.build_lookup_candidate(candidate, root=root, request=request)

            self.assertEqual(proof["lookupResult"], "found")
            self.assertEqual(proof["processingState"], expected_state)

    def test_build_lookup_rejects_duplicate_or_mismatched_results(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            candidate = "0.2.0-3"
            manifest = root / ".git/release-state/wilted-ios/candidates" / candidate / "manifest.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"formatVersion": 2, "immutable": True, "productIdentifier": "wilted-ios", "candidateId": candidate, "release": {"frozen": True, "marketingVersion": "0.2.0", "buildNumber": 3}}), encoding="utf-8")
            artifact = root / ".release-state/artifacts" / candidate / "WiltediOS.ipa"
            artifact.parent.mkdir(parents=True)
            artifact.write_bytes(b"signed-ipa")

            def request(method: str, path: str, _: str, body: dict | None) -> dict:
                self.assertEqual((method, body), ("GET", None))
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                return {"data": [{"type": "builds", "id": "build-3a", "attributes": {"version": "3", "processingState": "PROCESSING"}, "relationships": {}}, {"type": "builds", "id": "build-3b", "attributes": {"version": "3", "processingState": "PROCESSING"}, "relationships": {}}], "included": []}

            with self.assertRaisesRegex(BRIDGE.ASCError, "exact-build-ambiguous"):
                BRIDGE.build_lookup_candidate(candidate, root=root, request=request)

            def mismatched_request(method: str, path: str, _: str, body: dict | None) -> dict:
                self.assertEqual((method, body), ("GET", None))
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                return {"data": [{"type": "builds", "id": "build-wrong", "attributes": {"version": "99", "processingState": "VALID"}, "relationships": {}}], "included": []}

            with self.assertRaisesRegex(BRIDGE.ASCError, "exact-build-mismatch"):
                BRIDGE.build_lookup_candidate(candidate, root=root, request=mismatched_request)

            def paged_request(method: str, path: str, _: str, body: dict | None) -> dict:
                self.assertEqual((method, body), ("GET", None))
                if path.startswith("/apps?"):
                    return {"data": [{"type": "apps", "id": "app-1", "attributes": {"bundleId": BRIDGE.BUNDLE_ID}}]}
                return {"data": [{"type": "builds", "id": "build-3", "attributes": {"version": "3", "processingState": "VALID"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-1"}}}}], "included": [{"type": "preReleaseVersions", "id": "pre-1", "attributes": {"version": "0.2.0"}}], "links": {"next": "https://api.example.invalid/v1/builds?page=2"}}

            with self.assertRaisesRegex(BRIDGE.ASCError, "pagination-unexpected"):
                BRIDGE.build_lookup_candidate(candidate, root=root, request=paged_request)


if __name__ == "__main__":
    unittest.main()
