#!/usr/bin/env python3
"""Hermetic tests for the owner-run cloud transcription setup script."""

from __future__ import annotations

import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))  # run as a file or with -m unittest

from cloud_setup_fakes import FAKE_DOCKER, FAKE_GCLOUD  # noqa: E402

SCRIPT = ROOT / "scripts" / "cloud-transcription.py"
PROJECT = "wilted-test-project"
REGION = "us-central1"
BUCKET = "wilted-transcription-wilted-test-project"
REPOSITORY = "wilted-transcription"
JOB = "wilted-transcription"
SERVICE_ACCOUNT_NAME = "wilted-transcription"
SERVICE_ACCOUNT = f"{SERVICE_ACCOUNT_NAME}@{PROJECT}.iam.gserviceaccount.com"
DIGEST = "sha256:" + "a" * 64
IMAGE_REPOSITORY = f"{REGION}-docker.pkg.dev/{PROJECT}/{REPOSITORY}/worker"
IMAGE_REF = f"{IMAGE_REPOSITORY}@{DIGEST}"
SPEECH_WHEELS = (
    "imageio_ffmpeg-0.8.2-py3-none-manylinux_2_28_x86_64.whl",
    "numpy-2.5.5-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
    "sherpa_onnx-2.0.4-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
    "sherpa_onnx_core-2.0.4-py3-none-manylinux2014_x86_64.whl",
)
MODEL_FILES = ("tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx")
CONFIG_RELATIVE = Path("Library/Application Support/Wilted/cloud-transcription.json")
EVENTS_RELATIVE = Path("Library/Application Support/Wilted/cloud-transcription-events.jsonl")
ROLE = "roles/storage.objectUser"
CUSTOM_ROLE = f"projects/{PROJECT}/roles/wiltedCloudPrepare"
PERMISSION = "aiplatform.endpoints.predict"
SECRET = "SECRET_FAKE_GCLOUD_TOKEN=should-never-print"
SECRET_JSON = "SECRET_JSON_TOKEN=should-never-print"
SECRET_DOCKER = "SECRET_DOCKER_TOKEN=should-never-print"

def load_script():
    spec = importlib.util.spec_from_file_location("cloud_transcription_setup_test", SCRIPT)
    assert spec and spec.loader
    module = sys.modules[spec.name] = importlib.util.module_from_spec(spec)  # slots dataclasses need it
    spec.loader.exec_module(module)
    return module

class CloudTranscriptionSetupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="wilted-cloud-transcription-test-")
        self.root = Path(self.temporary.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.fake = self.root / "fake_gcloud"
        self.fake.write_text(FAKE_GCLOUD, encoding="utf-8")
        self.fake.chmod(0o755)
        self.fake_docker = self.root / "fake_docker"
        self.fake_docker.write_text(FAKE_DOCKER, encoding="utf-8")
        self.fake_docker.chmod(0o755)
        self.log = self.root / "gcloud.log"
        self.state = self.root / "gcloud-state.json"
        self.docker_log = self.root / "docker.log"
        self.docker_config_log = self.root / "docker_config.log"
        self.docker_context_log = self.root / "docker_context.log"
        self.config_path = self.home / CONFIG_RELATIVE
        self.events_path = self.home / EVENTS_RELATIVE
    def tearDown(self) -> None:
        self.temporary.cleanup()
    def environment(self, **overrides: str) -> dict[str, str]:
        environment = os.environ.copy()
        environment.pop("FAKE_GCLOUD_BAD", None)
        environment.pop("FAKE_DOCKER_BAD", None)
        environment.update({
            "HOME": str(self.home),
            "FAKE_GCLOUD_LOG": str(self.log),
            "FAKE_GCLOUD_STATE": str(self.state),
            "FAKE_GCLOUD_DIGEST": DIGEST,
            "FAKE_GCLOUD_SA": SERVICE_ACCOUNT,
            "FAKE_GCLOUD_IMAGE": IMAGE_REF,
            "FAKE_GCLOUD_SOFT_DELETE": "0",
            "FAKE_GCLOUD_SECRET": SECRET,
            "FAKE_GCLOUD_SECRET_JSON": SECRET_JSON,
            "FAKE_DOCKER_LOG": str(self.docker_log),
            "FAKE_DOCKER_CONFIG_LOG": str(self.docker_config_log),
            "FAKE_DOCKER_CONTEXT_LOG": str(self.docker_context_log),
            "FAKE_DOCKER_DIGEST": DIGEST,
            "FAKE_DOCKER_SECRET": SECRET_DOCKER,
        })
        environment.update(overrides)
        return environment
    def run_script(self, *arguments: str, stdin: str = "", **environment: str):
        return subprocess.run(
            [sys.executable, "-B", str(SCRIPT), *arguments], input=stdin, text=True,
            capture_output=True, env=self.environment(**environment), timeout=30, cwd=ROOT)
    def commands(self) -> list[list[str]]:
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines() if line.strip()]
    def find_command(self, *prefix: str) -> list[str]:
        matches = [command for command in self.commands() if command[:len(prefix)] == list(prefix)]
        self.assertEqual(len(matches), 1, matches)
        return matches[0]
    def docker_commands(self) -> list[list[str]]:
        if not self.docker_log.exists():
            return []
        return [json.loads(line) for line in self.docker_log.read_text(encoding="utf-8").splitlines() if line.strip()]
    def docker_subcommands(self) -> list[list[str]]:
        subcommands = []
        for command in self.docker_commands():
            index = 0
            while index < len(command) and command[index].startswith("--"):
                index += 2
            subcommands.append(command[index:])
        return subcommands
    def find_docker_command(self, *prefix: str) -> list[str]:
        matches = [command for command in self.docker_subcommands() if command[:len(prefix)] == list(prefix)]
        self.assertEqual(len(matches), 1, matches)
        return matches[0]
    def docker_configs(self) -> list[dict[str, object]]:
        if not self.docker_config_log.exists():
            return []
        return [json.loads(line) for line in self.docker_config_log.read_text(encoding="utf-8").splitlines() if line.strip()]
    def docker_context_files(self) -> list[str]:
        if not self.docker_context_log.exists():
            return []
        return json.loads(self.docker_context_log.read_text(encoding="utf-8"))
    def reset_logs(self) -> None:
        for path in (self.log, self.state, self.docker_log, self.docker_config_log,
                     self.docker_context_log, self.events_path):
            path.unlink(missing_ok=True)
    def write_state(self, *, role=None, project_bindings=None) -> None:
        self.state.write_text(json.dumps({"role": role, "project_bindings": project_bindings or [],
                                          "lifecycle": None}), encoding="utf-8")
    def write_deployed_state(self) -> None:
        self.write_state(role={"deleted": False, "permissions": [PERMISSION]},
                         project_bindings=[{"role": CUSTOM_ROLE,
                                            "members": [f"serviceAccount:{SERVICE_ACCOUNT}"]}])
    def write_config(self, **overrides: str) -> dict[str, object]:
        document: dict[str, object] = {
            "version": 1, "project": PROJECT, "region": REGION, "bucket": BUCKET,
            "repository": REPOSITORY, "job": JOB, "serviceAccount": SERVICE_ACCOUNT,
            "imageDigest": DIGEST,
        }
        document.update(overrides)
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        self.config_path.write_text(json.dumps(document) + "\n", encoding="utf-8")
        os.chmod(self.config_path, 0o600)
        return document
    def write_fake_repo(self, directory: str = "repo") -> Path:
        repo = self.root / directory
        files = {
            "Server/transcribe_job.py": "pass\n",
            "Server/speech-requirements.lock": "lock\n",
            "Server/Dockerfile.transcribe": "FROM scratch\n",
            "Producer/Workers/wilted_pipeline.py": "pipeline\n",
            "Producer/Workers/wilted_worker/__init__.py": "",
            "Producer/Workers/wilted_worker/glossary.py": "glossary\n",
            "Producer/Runtime/src/wilted/__init__.py": "",
            "Producer/Runtime/src/wilted/execution_capability.py": "capability\n",
        }
        for wheel in SPEECH_WHEELS:
            files[f".build/cloud-server/speech-wheels/{wheel}"] = "wheel\n"
        for model in MODEL_FILES:
            files[f".build/cloud-server/model/{model}"] = "model\n"
        for relative, content in files.items():
            path = repo / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
        return repo
    def assert_no_secret(self, *values: str) -> None:
        combined = "\n".join(values)
        for secret in (SECRET, SECRET_JSON, SECRET_DOCKER):
            self.assertNotIn(secret, combined)
    def test_setup_dry_run_prints_planned_resources_and_runs_no_write_command(self) -> None:
        completed = self.run_script("setup", "--project", PROJECT, "--gcloud", str(self.fake), "--docker", str(self.fake_docker))
        self.assertEqual(completed.returncode, 0, completed.stderr)
        output = completed.stdout
        self.assertIn("cloud-transcription.setup.plan dry_run=true", output)
        for expected in (
                BUCKET, REPOSITORY, JOB, SERVICE_ACCOUNT, str(self.config_path),
                "uniform_access=true", "public_access_prevention=true",
                "lifecycle_delete_days=1",
                "lifecycle_rules=1d:in/,out/,req/,probe/;14d:prep/", "soft_delete=disabled",
                "service=aiplatform.googleapis.com", "resource=custom_role",
                f"permissions={PERMISSION}",
                f"resource=project_iam_binding project={PROJECT} role={CUSTOM_ROLE}",
                "condition=None",
                f"tag={IMAGE_REPOSITORY}:<utc-timestamp>", "builder=local_docker",
                "platform=linux/amd64", "network=none",
                "--apply", "apply setup"):
            self.assertIn(expected, output)
        self.assertNotIn(":latest", output)
        self.assertNotIn("builds submit", output)
        self.assertEqual(self.commands(), [])
        self.assertEqual(self.docker_commands(), [])
        self.assertFalse((self.home / ".docker").exists())
        self.assertFalse(self.config_path.exists())
        self.assertFalse(self.events_path.exists())
        self.assert_no_secret(completed.stdout, completed.stderr)
    def test_setup_apply_writes_private_config_and_pinned_resources(self) -> None:
        repo = self.write_fake_repo()
        completed = self.run_script(
            "setup", "--project", PROJECT, "--gcloud", str(self.fake), "--docker", str(self.fake_docker),
            "--repo-root", str(repo), "--apply", stdin="apply setup\n")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn(f"cloud-transcription.setup.complete image_digest={DIGEST}", completed.stdout)
        for progress in ("cloud-transcription.setup.assets_ready",
                         "cloud-transcription.setup.image_build_begin",
                         "cloud-transcription.setup.image_built",
                         "cloud-transcription.setup.image_push_begin",
                         f"cloud-transcription.setup.image_pushed digest={DIGEST}"):
            self.assertIn(progress, completed.stdout)
        self.assertTrue(self.config_path.is_file())
        self.assertEqual(stat.S_IMODE(self.config_path.stat().st_mode), 0o600)
        self.assertEqual(self.config_path.stat().st_uid, os.geteuid())
        self.assertEqual(json.loads(self.config_path.read_text(encoding="utf-8")), {
            "version": 1, "project": PROJECT, "region": REGION, "bucket": BUCKET,
            "repository": REPOSITORY, "job": JOB, "serviceAccount": SERVICE_ACCOUNT,
            "imageDigest": DIGEST,
        })
        self.assertTrue(self.events_path.is_file())
        self.assertEqual(stat.S_IMODE(self.events_path.stat().st_mode), 0o600)
        events = [json.loads(line) for line in self.events_path.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(events[-1]["action"], "setup")
        self.assertEqual(events[-1]["event"], "complete")

        self.assertEqual([command[0] for command in self.docker_subcommands()], ["build", "push", "image"])
        push = self.find_docker_command("push")
        self.assertEqual(len(push), 2)
        tag = push[1]
        self.assertRegex(tag, rf"^{re.escape(IMAGE_REPOSITORY)}:\d{{8}}T\d{{6}}Z$")
        self.assertNotEqual(tag, f"{IMAGE_REPOSITORY}:latest")

        docker_socket = f"unix://{self.home / '.orbstack/run/docker.sock'}"
        config_dirs = set()
        for command in self.docker_commands():
            self.assertEqual(command[:2], ["--host", docker_socket])
            self.assertEqual(command[2], "--config")
            self.assertFalse(Path(command[3]).exists())
            self.assertFalse(Path(command[3]).is_relative_to(self.home))
            config_dirs.add(command[3])
        self.assertEqual(len(config_dirs), 1)
        expected_config = {"credHelpers": {f"{REGION}-docker.pkg.dev": "gcloud"}}
        configs = self.docker_configs()
        self.assertEqual(len(configs), 3)
        for record in configs:
            self.assertTrue(record["exists"])
            self.assertEqual(record["config"], expected_config)
            self.assertEqual(record["dir"], next(iter(config_dirs)))
        self.assertFalse((self.home / ".docker").exists())

        build = self.find_docker_command("build")
        self.assertIn("--pull=false", build)
        self.assertIn("--network=none", build)
        self.assertEqual(build[build.index("--platform") + 1], "linux/amd64")
        self.assertEqual(build[build.index("--tag") + 1], tag)
        self.assertEqual(build[build.index("-f") + 1], str(Path(build[-1]) / "Dockerfile.transcribe"))
        self.assertEqual(self.docker_context_files(), sorted([
            "Dockerfile.transcribe", "Server/speech-requirements.lock", "Server/transcribe_job.py",
            "dict/words", "worker/wilted_pipeline.py", "worker/wilted_worker/__init__.py",
            "worker/wilted_worker/glossary.py", "worker/runtime/wilted/__init__.py",
            "worker/runtime/wilted/execution_capability.py",
            *[f"speech-wheels/{wheel}" for wheel in SPEECH_WHEELS],
            *[f"model/{model}" for model in MODEL_FILES],
        ]))
        self.assertEqual(self.find_docker_command("image", "rm"), ["image", "rm", tag])

        create = self.find_command("storage", "buckets", "create")
        for expected in (f"gs://{BUCKET}", f"--project={PROJECT}", f"--location={REGION}",
                         "--uniform-bucket-level-access", "--public-access-prevention"):
            self.assertIn(expected, create)
        self.assertTrue(any(argument.startswith("--lifecycle-file=") for argument in create))
        update = self.find_command("storage", "buckets", "update")
        self.assertIn("--clear-soft-delete", update)
        self.assertIn("--uniform-bucket-level-access", update)
        self.assertIn("--public-access-prevention", update)
        self.assertEqual(self.find_command("storage", "buckets", "describe"),
                         ["storage", "buckets", "describe", f"gs://{BUCKET}", f"--project={PROJECT}", "--format=json"])
        self.find_command("artifacts", "repositories", "create", REPOSITORY)
        self.assertFalse(any(command[:2] == ["builds", "submit"] for command in self.commands()))
        image_describe = self.find_command("artifacts", "docker", "images", "describe")
        self.assertEqual(image_describe, ["artifacts", "docker", "images", "describe", IMAGE_REF,
                                          f"--project={PROJECT}", "--format=json"])
        self.find_command("iam", "service-accounts", "create", SERVICE_ACCOUNT_NAME)
        binding = self.find_command("storage", "buckets", "add-iam-policy-binding", f"gs://{BUCKET}")
        self.assertIn(f"--member=serviceAccount:{SERVICE_ACCOUNT}", binding)
        self.assertIn(f"--role={ROLE}", binding)
        self.find_command("storage", "buckets", "get-iam-policy", f"gs://{BUCKET}")
        deploy = self.find_command("run", "jobs", "deploy", JOB)
        for expected in (f"--project={PROJECT}", f"--region={REGION}", f"--image={IMAGE_REF}",
                         "--tasks=1", "--max-retries=0", "--cpu=2", "--memory=4Gi",
                         f"--service-account={SERVICE_ACCOUNT}",
                         f"--set-env-vars=WILTED_TRANSCRIBE_BUCKET={BUCKET},WILTED_IMAGE_DIGEST={DIGEST}"):
            self.assertIn(expected, deploy)
        described = self.find_command("run", "jobs", "describe", JOB)
        self.assertIn(f"--region={REGION}", described)
        self.find_command("services", "enable", "aiplatform.googleapis.com")
        role_create = self.find_command("iam", "roles", "create", "wiltedCloudPrepare")
        self.assertIn(f"--project={PROJECT}", role_create)
        self.assertIn(f"--permissions={PERMISSION}", role_create)
        project_binding = self.find_command("projects", "add-iam-policy-binding", PROJECT)
        self.assertIn(f"--member=serviceAccount:{SERVICE_ACCOUNT}", project_binding)
        self.assertIn(f"--role={CUSTOM_ROLE}", project_binding)
        self.assertIn("--condition=None", project_binding)
        state = json.loads(self.state.read_text(encoding="utf-8"))
        self.assertEqual(state["lifecycle"], [
            {"action": {"type": "Delete"},
             "condition": {"age": 1, "matchesPrefix": ["in/", "out/", "req/", "probe/"]}},
            {"action": {"type": "Delete"},
             "condition": {"age": 14, "matchesPrefix": ["prep/"]}},
        ])
        self.assertEqual(state["role"], {"deleted": False, "permissions": [PERMISSION]})
        self.assert_no_secret(completed.stdout, completed.stderr,
                              self.config_path.read_text(encoding="utf-8"),
                              self.events_path.read_text(encoding="utf-8"))
    def test_second_setup_changes_no_role_or_binding(self) -> None:
        repo = self.write_fake_repo()
        arguments = ("setup", "--project", PROJECT, "--gcloud", str(self.fake),
                     "--docker", str(self.fake_docker), "--repo-root", str(repo),
                     "--apply")
        first = self.run_script(*arguments, stdin="apply setup\n")
        self.assertEqual(first.returncode, 0, first.stderr)
        state_after_first = json.loads(self.state.read_text(encoding="utf-8"))
        self.log.unlink(missing_ok=True)
        second = self.run_script(*arguments, stdin="apply setup\n")
        self.assertEqual(second.returncode, 0, second.stderr)
        commands = self.commands()
        self.assertFalse(any(command[:3] in (
            ["iam", "roles", "create"], ["iam", "roles", "update"],
            ["iam", "roles", "undelete"]) for command in commands), commands)
        self.assertFalse(any(command[:2] == ["projects", "add-iam-policy-binding"]
                             for command in commands), commands)
        self.assertEqual(json.loads(self.state.read_text(encoding="utf-8")), state_after_first)
    def test_deleted_custom_role_is_undeleted_then_updated(self) -> None:
        repo = self.write_fake_repo()
        self.write_state(role={"deleted": True, "permissions": ["storage.objects.get"]})
        completed = self.run_script(
            "setup", "--project", PROJECT, "--gcloud", str(self.fake),
            "--docker", str(self.fake_docker), "--repo-root", str(repo),
            "--apply", stdin="apply setup\n")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        commands = self.commands()
        undelete = next(index for index, command in enumerate(commands)
                        if command[:3] == ["iam", "roles", "undelete"])
        update = next(index for index, command in enumerate(commands)
                      if command[:3] == ["iam", "roles", "update"])
        self.assertLess(undelete, update)
        self.assertFalse(any(command[:3] == ["iam", "roles", "create"] for command in commands))
        state = json.loads(self.state.read_text(encoding="utf-8"))
        self.assertEqual(state["role"], {"deleted": False, "permissions": [PERMISSION]})
    def test_teardown_tolerates_missing_role_and_binding(self) -> None:
        self.write_config()
        completed = self.run_script("teardown", "--gcloud", str(self.fake),
                                    "--apply", stdin="apply teardown\n")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertFalse(self.config_path.exists())
    def test_setup_fails_typed_when_pinned_build_assets_are_missing(self) -> None:
        missing = (
            "Server/transcribe_job.py", "Server/speech-requirements.lock", "Server/Dockerfile.transcribe",
            f".build/cloud-server/speech-wheels/{SPEECH_WHEELS[0]}",
            f".build/cloud-server/model/{MODEL_FILES[0]}",
        )
        for index, relative in enumerate(missing):
            repo = self.write_fake_repo(f"repo-missing-{index}")
            (repo / relative).unlink()
            completed = self.run_script(
                "setup", "--project", PROJECT, "--gcloud", str(self.fake), "--docker", str(self.fake_docker),
                "--repo-root", str(repo), "--apply", stdin="apply setup\n")
            self.assertEqual(completed.returncode, 2, relative + completed.stderr)
            self.assertIn("error: cloud-transcription.local-assets-missing", completed.stderr)
            self.assertIn("hint:", completed.stderr)
            self.assertEqual(self.commands(), [])
            self.assertEqual(self.docker_commands(), [])
            self.assertFalse(self.config_path.exists())
            self.assert_no_secret(completed.stdout, completed.stderr)
    def test_setup_fails_typed_without_one_push_digest_or_matching_describe(self) -> None:
        for bad in ("no-digest", "two-digests"):
            repo = self.write_fake_repo(f"repo-{bad}")
            self.reset_logs()
            completed = self.run_script(
                "setup", "--project", PROJECT, "--gcloud", str(self.fake), "--docker", str(self.fake_docker),
                "--repo-root", str(repo), "--apply", stdin="apply setup\n", FAKE_DOCKER_BAD=bad)
            self.assertEqual(completed.returncode, 2, completed.stderr)
            self.assertIn("error: cloud-transcription.invalid-response", completed.stderr)
            self.assertIn("hint:", completed.stderr)
            self.assertFalse(self.config_path.exists())
            self.assertFalse(any(command[:4] == ["artifacts", "docker", "images", "describe"] for command in self.commands()))
            self.assertFalse(any(command[:3] == ["run", "jobs", "deploy"] for command in self.commands()))
            self.assertEqual(self.find_docker_command("image", "rm")[0:2], ["image", "rm"])
            self.assert_no_secret(completed.stdout, completed.stderr)

        repo = self.write_fake_repo("repo-mismatch")
        self.reset_logs()
        other_digest = "sha256:" + "b" * 64
        completed = self.run_script(
            "setup", "--project", PROJECT, "--gcloud", str(self.fake), "--docker", str(self.fake_docker),
            "--repo-root", str(repo), "--apply", stdin="apply setup\n", FAKE_GCLOUD_DIGEST=other_digest)
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("error: cloud-transcription.readback-mismatch", completed.stderr)
        self.assertFalse(self.config_path.exists())
        self.assertFalse(any(command[:3] == ["run", "jobs", "deploy"] for command in self.commands()))
        self.assertEqual(self.find_docker_command("image", "rm")[0:2], ["image", "rm"])
        self.assert_no_secret(completed.stdout, completed.stderr)
    def test_apply_requires_exact_typed_confirmation_and_writes_nothing(self) -> None:
        repo = self.write_fake_repo()
        for wrong in ("", "apply\n", "yes\n"):
            completed = self.run_script(
                "setup", "--project", PROJECT, "--gcloud", str(self.fake),
                "--repo-root", str(repo), "--apply", stdin=wrong)
            self.assertEqual(completed.returncode, 2, completed.stderr)
            self.assertIn("error: cloud-transcription.confirmation-mismatch", completed.stderr)
            self.assertIn("hint:", completed.stderr)
            self.assertEqual(self.commands(), [])
            self.assertFalse(self.config_path.exists())
            self.assertFalse(self.events_path.exists())
        self.write_config()
        completed = self.run_script("teardown", "--gcloud", str(self.fake), "--apply", stdin="apply setup\n")
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("error: cloud-transcription.confirmation-mismatch", completed.stderr)
        self.assertEqual(self.commands(), [])
        self.assertTrue(self.config_path.exists())
    def test_status_is_read_only_and_reports_soft_delete_lifecycle_role_and_objects(self) -> None:
        self.write_config()
        self.write_deployed_state()
        before = self.config_path.read_bytes()
        completed = self.run_script("status", "--gcloud", str(self.fake))
        self.assertEqual(completed.returncode, 0, completed.stderr)
        for expected in (
                "cloud-transcription.status",
                f"project={PROJECT} region={REGION} bucket={BUCKET} job={JOB}",
                f"image_digest={DIGEST}", f"deployed_image_digest={IMAGE_REF}",
                "soft_delete=disabled retention_seconds=0",
                "lifecycle_delete_days=1",
                "lifecycle_rule action=Delete age=1 prefixes=in/,out/,probe/,req/",
                "lifecycle_rule action=Delete age=14 prefixes=prep/",
                "role_object_user=present",
                f"role_custom={CUSTOM_ROLE} state=present permissions={PERMISSION}",
                f"project_role_binding=present role={CUSTOM_ROLE} "
                f"member=serviceAccount:{SERVICE_ACCOUNT}",
                "object_count=2"):
            self.assertIn(expected, completed.stdout)
        self.assertEqual(self.commands(), [
            ["storage", "buckets", "describe", f"gs://{BUCKET}", f"--project={PROJECT}", "--format=json"],
            ["storage", "buckets", "get-iam-policy", f"gs://{BUCKET}", f"--project={PROJECT}", "--format=json"],
            ["iam", "roles", "describe", "wiltedCloudPrepare", f"--project={PROJECT}", "--format=json"],
            ["projects", "get-iam-policy", PROJECT, "--format=json"],
            ["run", "jobs", "describe", JOB, f"--project={PROJECT}", f"--region={REGION}", "--format=json"],
            ["storage", "objects", "list", f"gs://{BUCKET}", f"--project={PROJECT}", "--format=json"],
        ])
        self.assertEqual(self.config_path.read_bytes(), before)
        self.assertFalse(self.events_path.exists())
        self.assert_no_secret(completed.stdout, completed.stderr)
    def test_status_check_exits_zero_when_deployed_state_matches(self) -> None:
        self.write_config()
        self.write_deployed_state()
        completed = self.run_script("status", "--check", "--gcloud", str(self.fake))
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("cloud-transcription.status.check result=match", completed.stdout)
    def test_status_check_exits_one_when_digest_rules_role_or_binding_differ(self) -> None:
        other_image = f"{IMAGE_REPOSITORY}@sha256:" + "b" * 64
        cases = (
            ("digest", {}, {"FAKE_GCLOUD_IMAGE": other_image}),
            ("rule", {}, {"FAKE_GCLOUD_BAD": "wrong-rule"}),
            ("rule-without-prefixes", {}, {"FAKE_GCLOUD_BAD": "old-rule"}),
            ("role", {}, {"FAKE_GCLOUD_BAD": "wrong-permission"}),
            ("deleted-role", {}, {"FAKE_GCLOUD_BAD": "role-deleted"}),
            ("binding", {}, {"FAKE_GCLOUD_BAD": "wrong-binding"}),
            ("bucket-binding", {}, {"FAKE_GCLOUD_BAD": "wrong-bucket-binding"}),
            ("soft-delete", {}, {"FAKE_GCLOUD_SOFT_DELETE": "604800"}),
        )
        for name, state, environment in cases:
            with self.subTest(case=name):
                self.reset_logs()
                self.write_config()
                if state:
                    self.write_state(**state)
                else:
                    self.write_deployed_state()
                completed = self.run_script("status", "--check", "--gcloud", str(self.fake),
                                            **environment)
                self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
                self.assertIn("cloud-transcription.status.check result=mismatch", completed.stdout)
                self.assert_no_secret(completed.stdout, completed.stderr)
        self.reset_logs()
        self.write_config()
        self.write_deployed_state()
        completed = self.run_script("status", "--gcloud", str(self.fake), FAKE_GCLOUD_BAD="old-rule")
        self.assertEqual(completed.returncode, 0, completed.stderr)  # a bucket from before this setup
        completed = self.run_script("status", "--check", "--gcloud", str(self.fake),
                                    FAKE_GCLOUD_BAD="role-missing")
        self.assertEqual(completed.returncode, 1, completed.stderr)
        self.assertIn("role_custom=projects/wilted-test-project/roles/wiltedCloudPrepare state=missing",
                      completed.stdout)
    def test_status_fails_typed_on_missing_fields_and_auth_without_leaking_output(self) -> None:
        self.write_config()
        for bad in ("no-soft-delete", "not-json"):
            completed = self.run_script("status", "--gcloud", str(self.fake), FAKE_GCLOUD_BAD=bad)
            self.assertEqual(completed.returncode, 2, completed.stderr)
            self.assertIn("error: cloud-transcription.invalid-response", completed.stderr)
            self.assertIn("hint:", completed.stderr)
            self.assert_no_secret(completed.stdout, completed.stderr)
        self.log.unlink(missing_ok=True)
        completed = self.run_script("status", "--gcloud", str(self.fake), FAKE_GCLOUD_BAD="auth")
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("error: cloud-transcription.cloud-auth", completed.stderr)
        self.assertIn("hint:", completed.stderr)
        self.assert_no_secret(completed.stdout, completed.stderr)
        self.assertEqual(len(self.commands()), 1)

        module = load_script()
        self.assertEqual(module.parse_push_digest(f"image: digest: {DIGEST} size: 1\n"), DIGEST)
        class _Fake:
            def __init__(self, replies): self.replies, self.calls = list(replies), 0
            def run(self, *arguments, check=True):
                self.calls += 1
                code, err = self.replies.pop(0)
                return subprocess.CompletedProcess(list(arguments), code, "", err)
        waits = []
        fake = _Fake([(1, "ERROR: Service account wilted@p.iam.gserviceaccount.com does not exist."), (0, "")])
        module._run_after_propagation(fake, "x", delay=0, sleep=waits.append)
        self.assertEqual((fake.calls, len(waits)), (2, 1), "a new account that is not visible yet is retried")
        with self.assertRaises(module.CloudError):
            module._run_after_propagation(_Fake([(1, "ERROR: PERMISSION_DENIED")]), "x", delay=0, sleep=waits.append)
        with self.assertRaises(module.CloudError):
            module._run_after_propagation(_Fake([(1, "does not exist")] * 3), "x", attempts=3, delay=0, sleep=waits.append)
        rules = {"rule": [
            {"action": {"type": "Delete"},
             "condition": {"age": 1, "matchesPrefix": ["in/", "out/", "req/", "probe/"]}},
            {"action": {"type": "Delete"},
             "condition": {"age": 14, "matchesPrefix": ["prep/"]}},
        ]}
        expected_rules = (("Delete", 1, ("in/", "out/", "probe/", "req/")),
                          ("Delete", 14, ("prep/",)))
        # gcloud 594 (captured 2026-12-19) and the older snake_case shape both read back.
        self.assertEqual(module.parse_bucket_document(
            {"soft_delete_policy": {"retentionDurationSeconds": "0"},
             "lifecycle_config": rules}), (0, expected_rules))
        self.assertEqual(module.parse_bucket_document(
            {"soft_delete_policy": {"retention_duration_seconds": "0"},
             "lifecycle": rules}), (0, expected_rules))
        for call in (
                lambda: module.parse_job_image('{"spec": {}}'),
                lambda: module.parse_image_digest('{"image_summary": {}}'),
                lambda: module.parse_push_digest("no digest here"),
                lambda: module.parse_push_digest(f"digest: {DIGEST}\ndigest: {DIGEST}"),
                lambda: module.parse_push_digest("digest: sha256:" + "a" * 64 + "\ndigest: sha256:" + "b" * 64),
                lambda: module.parse_bucket_document({"soft_delete_policy": {}}),
                lambda: module.parse_bucket_document({
                    "soft_delete_policy": {"retentionDurationSeconds": "0"},
                    "lifecycle_config": {"rule": [{"action": {"type": "Delete"},
                                                    "condition": {"age": 1, "matchesPrefix": "in/"}}]}}),
                lambda: module.parse_object_count("{}"),
                lambda: module.parse_json_object("[]")):
            with self.assertRaises(module.CloudError) as caught:
                call()
            self.assertEqual(caught.exception.code, "invalid-response")
            self.assertTrue(caught.exception.hint)
    def test_config_must_be_private_regular_and_opened_without_links(self) -> None:
        completed = self.run_script("status", "--gcloud", str(self.fake))
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("error: cloud-transcription.config-missing", completed.stderr)
        self.assertEqual(self.commands(), [])

        outside = self.root / "outside.json"
        outside.write_text("{}", encoding="utf-8")
        os.chmod(outside, 0o600)
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        self.config_path.symlink_to(outside)
        completed = self.run_script("status", "--gcloud", str(self.fake))
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("error: cloud-transcription.config-unsafe", completed.stderr)
        self.assertEqual(self.commands(), [])
        self.assertTrue(self.config_path.is_symlink())

        self.config_path.unlink()
        self.write_config()
        os.chmod(self.config_path, 0o644)
        completed = self.run_script("status", "--gcloud", str(self.fake))
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("error: cloud-transcription.config-unsafe", completed.stderr)
        self.assertEqual(self.commands(), [])
    def test_teardown_dry_run_prints_only_recorded_names_and_runs_no_command(self) -> None:
        self.write_config(project="wilted-recorded-project", bucket="recorded-cloud-bucket",
                          repository="recorded-repo", job="recorded-job",
                          serviceAccount="recorded-identity@wilted-recorded-project.iam.gserviceaccount.com")
        completed = self.run_script("teardown", "--gcloud", str(self.fake))
        self.assertEqual(completed.returncode, 0, completed.stderr)
        output = completed.stdout
        self.assertIn("cloud-transcription.teardown.plan dry_run=true", output)
        for expected in ("recorded-cloud-bucket", "recorded-repo", "recorded-job",
                         "recorded-identity@wilted-recorded-project.iam.gserviceaccount.com",
                         str(self.config_path), "--apply", "apply teardown"):
            self.assertIn(expected, output)
        self.assertEqual(self.commands(), [])
        self.assertTrue(self.config_path.exists())
        self.assertFalse(self.events_path.exists())
        self.assert_no_secret(completed.stdout, completed.stderr)
    def test_teardown_with_fake_cli_removes_only_recorded_resources(self) -> None:
        project = "wilted-recorded-project"
        bucket = "recorded-cloud-bucket"
        repository = "recorded-repo"
        job = "recorded-job"
        account = f"recorded-identity@{project}.iam.gserviceaccount.com"
        custom_role = f"projects/{project}/roles/wiltedCloudPrepare"
        self.write_config(project=project, bucket=bucket, repository=repository, job=job,
                          serviceAccount=account)
        self.write_state(role={"deleted": False, "permissions": [PERMISSION]},
                         project_bindings=[{
                             "role": custom_role,
                             "members": [f"serviceAccount:{account}"],
                         }])
        completed = self.run_script("teardown", "--gcloud", str(self.fake), "--apply", stdin="apply teardown\n")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(self.commands(), [
            ["run", "jobs", "delete", job, f"--project={project}", f"--region={REGION}", "--quiet"],
            ["storage", "rm", "--recursive", f"gs://{bucket}", f"--project={project}", "--quiet"],
            ["artifacts", "repositories", "delete", repository, f"--project={project}", f"--location={REGION}", "--quiet"],
            ["projects", "remove-iam-policy-binding", project, f"--member=serviceAccount:{account}",
             f"--role={custom_role}", "--condition=None", "--quiet"],
            ["iam", "roles", "delete", "wiltedCloudPrepare", f"--project={project}", "--quiet"],
            ["iam", "service-accounts", "delete", account, f"--project={project}", "--quiet"],
        ])
        state = json.loads(self.state.read_text(encoding="utf-8"))
        self.assertIsNone(state["role"])
        self.assertEqual(state["project_bindings"], [])
        self.assertFalse(self.config_path.exists())
        self.assertTrue(self.events_path.is_file())
        self.assertEqual(stat.S_IMODE(self.events_path.stat().st_mode), 0o600)
        events = [json.loads(line) for line in self.events_path.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(events[-1]["event"], "complete")
        self.assertIn("cloud-transcription.teardown.complete", completed.stdout)
        self.assert_no_secret(completed.stdout, completed.stderr,
                              self.events_path.read_text(encoding="utf-8"))
    def test_script_uses_direct_argv_without_shell_or_credential_printing(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        for forbidden in ("shell=True", "os.system", "print-access-token", "print-identity-token", "auth print",
                          '"builds"', '"submit"', ":latest"):
            self.assertNotIn(forbidden, source)
        for required in ("--clear-soft-delete", '"cloud-transcription.json"', "credHelpers", ".orbstack",
                         '"--pull=false"', '"--network=none"', '"linux/amd64"', '"image", "rm"'):
            self.assertIn(required, source)


if __name__ == "__main__":
    unittest.main()
