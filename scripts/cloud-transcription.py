#!/usr/bin/env python3
"""Owner-run setup, status and teardown for the cloud transcription job.

Setup creates the bucket, repository, runtime identity and job, builds and
pushes the image locally with Docker against OrbStack, and writes a 0600
non-secret config. Status is read-only; teardown removes only recorded
resources. Dry-run is the default, and --apply also requires typing the printed
confirmation phrase.
"""

from __future__ import annotations

import argparse, datetime, hashlib, json, os, re, shutil, stat, subprocess, sys, tempfile, time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Mapping, Sequence, TextIO

DEFAULT_REGION = "us-central1"
DEFAULT_JOB = DEFAULT_REPOSITORY = DEFAULT_SERVICE_ACCOUNT = "wilted-transcription"
BUCKET_PREFIX = "wilted-transcription-"
IMAGE_NAME, ROLE = "worker", "roles/storage.objectUser"
CUSTOM_ROLE_ID = "wiltedCloudPrepare"
CUSTOM_ROLE_PERMISSION = "aiplatform.endpoints.predict"
CONFIG_NAME, EVENTS_NAME = "cloud-transcription.json", "cloud-transcription-events.jsonl"
CONFIG_FIELDS = ("version", "project", "region", "bucket", "repository", "job", "serviceAccount", "imageDigest")
MODEL_FILES = ("tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx")
LIFECYCLE_RULES = (
    {"action": {"type": "Delete"},
     "condition": {"age": 1, "matchesPrefix": ["in/", "out/", "req/", "probe/"]}},
    {"action": {"type": "Delete"}, "condition": {"age": 14, "matchesPrefix": ["prep/"]}},
)
EXPECTED_LIFECYCLE = (("Delete", 1, ("in/", "out/", "probe/", "req/")),
                      ("Delete", 14, ("prep/",)))
WORD_LIST_PATH = Path("/usr/share/dict/words")
WORD_LIST_SHA256 = "be41ad97963bf8dabedd5871d5d691596175269d540956b0f9965a885c2bbab9"
SPEECH_WHEEL_FILES = (
    "imageio_ffmpeg-0.8.2-py3-none-manylinux_2_28_x86_64.whl",
    "numpy-2.5.5-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
    "sherpa_onnx-2.0.4-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
    "sherpa_onnx_core-2.0.4-py3-none-manylinux2014_x86_64.whl",
)
CONFIRMATIONS = {"setup": "apply setup", "teardown": "apply teardown"}
_PROJECT = re.compile(r"[a-z][a-z0-9-]{4,28}[a-z0-9]")
_REGION = re.compile(r"[a-z]+-[a-z]+[0-9]+")
_BUCKET = re.compile(r"[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]")
_RESOURCE_NAME = re.compile(r"[a-z][a-z0-9-]{0,48}[a-z0-9]")
_SERVICE_ACCOUNT_NAME = re.compile(r"[a-z][a-z0-9-]{4,28}[a-z0-9]")
_SERVICE_ACCOUNT_EMAIL = re.compile(
    r"([a-z][a-z0-9-]{4,28}[a-z0-9])@([a-z][a-z0-9-]{4,28}[a-z0-9])\.iam\.gserviceaccount\.com")
_IMAGE_DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
_PUSH_DIGEST = re.compile(r"digest:\s*(sha256:[0-9a-f]{64})(?![0-9a-f])")
_CONFIG_PATTERNS = {"project": _PROJECT, "region": _REGION, "bucket": _BUCKET, "repository": _RESOURCE_NAME,
                    "job": _RESOURCE_NAME, "imageDigest": _IMAGE_DIGEST}
_MISSING_MARKERS = ("not found", "does not exist", "not_found", "no urls matched", "404", "already deleted", "not bound")
_EXISTS_MARKERS = ("already exists", "already_exists", "alreadyexists", "409")
_AUTH_MARKERS = ("permission denied", "permission_denied", "unauthorized", "not authorized", "authentication", "not logged in", "invalid_grant", "forbidden", "401", "403")
_GCLOUD_HINT = "install Google Cloud CLI and run `gcloud auth login`"
_RETRY_HINT = "check Cloud project permissions and rerun the command"
_INVALID_SHAPE_HINT = "the installed gcloud returned an unexpected resource shape; update gcloud"
_CONFIG_HINT = "run `scripts/cloud-transcription.py setup --project PROJECT_ID --apply` after checking the config"
_CONFIG_UNSAFE_HINT = "the config must be a regular 0600 file owned by you; rerun setup --apply"
_CONFIG_INVALID_HINT = "the recorded config is invalid; rerun setup --apply"
_LOCAL_ASSETS_HINT = "run `make prepare-cloud-runtime` and `make prepare-cloud-speech-assets` first"
_DOCKER_HINT = "install Docker (OrbStack) so the `docker` CLI is on PATH"
_DOCKER_RETRY_HINT = "ensure OrbStack is running and its local Docker socket is available, then rerun setup --apply"
_PUSH_DIGEST_HINT = "the docker push output did not contain a single digest; rerun setup --apply"

class CloudError(RuntimeError):
    """A typed owner-action failure with a safe hint and no raw CLI output."""
    def __init__(self, code: str, hint: str) -> None:
        super().__init__(code)
        self.code, self.hint = code, hint

@dataclass(frozen=True, slots=True)
class Config:
    project: str
    region: str
    bucket: str
    repository: str
    job: str
    service_account: str
    image_digest: str = ""

class Gcloud:
    """Invoke the gcloud executable directly with argv and no shell."""
    def __init__(self, executable: str = "gcloud", *, timeout: float = 3600.0) -> None:
        self._executable, self._timeout = executable, timeout
    def run(self, *arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        try:
            completed = subprocess.run([self._executable, *arguments], capture_output=True, text=True,
                                       encoding="utf-8", errors="replace", timeout=self._timeout,
                                       check=False, shell=False)
        except FileNotFoundError as error: raise CloudError("gcloud-missing", _GCLOUD_HINT) from error
        except (OSError, subprocess.TimeoutExpired) as error: raise CloudError("command-failed", _RETRY_HINT) from error
        completed.stdout, completed.stderr = completed.stdout or "", completed.stderr or ""
        if check and completed.returncode != 0: raise _command_failure(completed)
        return completed

class Docker:
    """Invoke the docker executable directly against the local OrbStack socket."""
    def __init__(self, executable: str = "docker", *, timeout: float = 3600.0) -> None:
        self._executable, self._timeout = executable, timeout
        self._host = f"unix://{Path.home() / '.orbstack' / 'run' / 'docker.sock'}"
    def run(self, *arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        environment = {key: value for key, value in os.environ.items()
                       if key not in ("DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH",
                                      "BUILDX_BUILDER", "BUILDKIT_HOST")}
        environment["DOCKER_BUILDKIT"] = "0"
        try:
            completed = subprocess.run([self._executable, "--host", self._host, *arguments], capture_output=True, text=True,
                                       encoding="utf-8", errors="replace", timeout=self._timeout,
                                       check=False, shell=False, env=environment)
        except FileNotFoundError as error: raise CloudError("docker-missing", _DOCKER_HINT) from error
        except (OSError, subprocess.TimeoutExpired) as error: raise CloudError("command-failed", _DOCKER_RETRY_HINT) from error
        completed.stdout, completed.stderr = completed.stdout or "", completed.stderr or ""
        if check and completed.returncode != 0: raise _docker_failure(completed)
        return completed

def default_config_path() -> Path:
    """Return the fixed owner config path under Application Support."""
    return Path.home() / "Library" / "Application Support" / "Wilted" / CONFIG_NAME

def _command_failure(result: subprocess.CompletedProcess[str]) -> CloudError:
    text = f"{result.stderr}\n{result.stdout}".lower()
    if any(word in text for word in _AUTH_MARKERS):
        return CloudError("cloud-auth", "run `gcloud auth login` with an account allowed to manage this project")
    return CloudError("command-failed", _RETRY_HINT)

def _docker_failure(result: subprocess.CompletedProcess[str]) -> CloudError:
    text = f"{result.stderr}\n{result.stdout}".lower()
    if any(word in text for word in _AUTH_MARKERS):
        return CloudError("cloud-auth", "run `gcloud auth login` with an account allowed to push to Artifact Registry")
    return CloudError("command-failed", _DOCKER_RETRY_HINT)

def _matches(result: subprocess.CompletedProcess[str], markers: tuple[str, ...]) -> bool:
    text = f"{result.stderr}\n{result.stdout}".lower()
    return result.returncode != 0 and any(marker in text for marker in markers)

_PROPAGATION_MARKERS = ("does not exist", "not found", "notfound")

def _run_after_propagation(gcloud: Any, *arguments: str, attempts: int = 12, delay: float = 5.0,
                           sleep: Any = time.sleep) -> subprocess.CompletedProcess[str]:
    """Run a call that names a just-created service account.

    Google takes up to about a minute to make a new service account visible to
    other APIs, so a "does not exist" reply is retried, bounded by ``attempts``.
    Any other failure, or the last attempt's failure, is raised at once.
    """
    for attempt in range(1, attempts + 1):
        result = gcloud.run(*arguments, check=False)
        if result.returncode == 0: return result
        if attempt == attempts or not _matches(result, _PROPAGATION_MARKERS): raise _command_failure(result)
        print(f"cloud-transcription.setup.waiting_for_service_account attempt={attempt}", flush=True)
        sleep(delay)
    raise AssertionError("unreachable")

def _require_pattern(value: Any, pattern: re.Pattern[str], code: str, hint: str) -> str:
    if not isinstance(value, str) or pattern.fullmatch(value) is None:
        raise CloudError(code, hint)
    return value

def _validate_service_account_email(email: Any, project: str) -> str:
    match = _SERVICE_ACCOUNT_EMAIL.fullmatch(email) if isinstance(email, str) else None
    if match is None or match.group(2) != project:
        raise CloudError("config-invalid", _CONFIG_INVALID_HINT)
    return email

def read_config(path: Path) -> Config:
    """Read the owner config without following links and require mode 0600."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    try: descriptor = os.open(path, flags)
    except FileNotFoundError as error: raise CloudError("config-missing", _CONFIG_HINT) from error
    except OSError as error: raise CloudError("config-unsafe", _CONFIG_UNSAFE_HINT) from error
    try:
        info = os.fstat(descriptor)
        if not (stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                and stat.S_IMODE(info.st_mode) == 0o600 and info.st_nlink == 1):
            raise CloudError("config-unsafe", _CONFIG_UNSAFE_HINT)
        raw = os.read(descriptor, 65537)
    except OSError as error:
        raise CloudError("config-unsafe", _CONFIG_UNSAFE_HINT) from error
    finally:
        os.close(descriptor)
    if len(raw) > 65536:
        raise CloudError("config-invalid", _CONFIG_INVALID_HINT)
    try: document = json.loads(raw.decode("utf-8"))
    except (UnicodeError, ValueError, RecursionError) as error: raise CloudError("config-invalid", _CONFIG_INVALID_HINT) from error
    if (not isinstance(document, dict) or set(document) != set(CONFIG_FIELDS)
            or type(document.get("version")) is not int or document["version"] != 1):
        raise CloudError("config-invalid", _CONFIG_INVALID_HINT)
    for key, pattern in _CONFIG_PATTERNS.items():
        if not isinstance(document[key], str) or pattern.fullmatch(document[key]) is None:
            raise CloudError("config-invalid", _CONFIG_INVALID_HINT)
    _validate_service_account_email(document["serviceAccount"], document["project"])
    return Config(*(document[key] for key in ("project", "region", "bucket", "repository", "job",
                                              "serviceAccount", "imageDigest")))

def _ensure_state_directory(path: Path) -> None:
    try:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = path.lstat()
    except OSError as error:
        raise CloudError("config-unsafe", "could not prepare Wilted's state directory") from error
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid(): raise CloudError("config-unsafe", "Wilted's state directory must be a real directory owned by you")

def write_config(path: Path, config: Config) -> None:
    """Atomically replace the non-secret config with a 0600 file."""
    _ensure_state_directory(path.parent)
    document = {"version": 1, "project": config.project, "region": config.region, "bucket": config.bucket,
                "repository": config.repository, "job": config.job, "serviceAccount": config.service_account,
                "imageDigest": config.image_digest}
    payload = (json.dumps(document, sort_keys=True, indent=2) + "\n").encode("utf-8")
    descriptor, temporary_name = tempfile.mkstemp(prefix="." + path.name + ".", suffix=".tmp", dir=str(path.parent))
    temporary = Path(temporary_name)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb", closefd=True) as stream:
            descriptor = -1
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        if path.is_symlink(): raise CloudError("config-unsafe", "refusing to replace a symlinked config")
        os.replace(temporary, path)
        directory = os.open(str(path.parent), os.O_RDONLY)
        try: os.fsync(directory)
        finally: os.close(directory)
    except OSError as error:
        raise CloudError("config-unsafe", "could not write the config file") from error
    finally:
        if descriptor >= 0: os.close(descriptor)
        temporary.unlink(missing_ok=True)

def append_event(path: Path, action: str, event: str, fields: Mapping[str, object]) -> None:
    """Append one private JSONL event without any CLI output or credentials."""
    _ensure_state_directory(path.parent)
    safe_fields = {key: str(value) if isinstance(value, Path) else value for key, value in fields.items()}
    record = {"time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
              "action": action, "event": event, **safe_fields}
    line = (json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0)
    hint = "could not write the cloud transcription events log"
    try:
        descriptor = os.open(path, flags, 0o600)
        try:
            info = os.fstat(descriptor)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid(): raise CloudError("events-unsafe", hint)
            os.fchmod(descriptor, 0o600)
            os.write(descriptor, line)
        finally:
            os.close(descriptor)
    except OSError as error:
        raise CloudError("events-unsafe", hint) from error

def _emit(action: str, event: str, log_path: Path | None = None, **fields: object) -> None:
    if log_path is not None:
        append_event(log_path, action, event, fields)
    pairs = " ".join(f"{key}={value}" for key, value in fields.items())
    print(f"cloud-transcription.{action}.{event}" + (f" {pairs}" if pairs else ""), flush=True)

def parse_json_object(text: str) -> dict[str, Any]:
    """Parse one JSON object from gcloud, failing typed on any other value."""
    try: value = json.loads(text)
    except (ValueError, TypeError, RecursionError) as error: raise CloudError("invalid-response", _INVALID_SHAPE_HINT) from error
    if not isinstance(value, dict): raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
    return value

def require_field(document: Any, *path: str | int) -> Any:
    """Walk a decoded resource, failing typed when any field is missing."""
    current = document
    for step in path:
        if isinstance(step, int):
            if not isinstance(current, list) or not 0 <= step < len(current): raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
            current = current[step]
        else:
            if not isinstance(current, dict) or step not in current: raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
            current = current[step]
    return current

def parse_bucket_document(document: dict[str, Any]) -> tuple[int, tuple[tuple[str, int, tuple[str, ...]], ...]]:
    """Return ``(soft_delete_seconds, lifecycle_rules)`` from describe JSON.

    gcloud 594 nests ``retentionDurationSeconds`` and names the lifecycle
    ``lifecycle_config``; older releases used ``retention_duration_seconds``
    and ``lifecycle``. Both shapes are read; anything else fails closed.
    """
    policy = require_field(document, "soft_delete_policy")
    retention_key = "retentionDurationSeconds" if isinstance(policy, dict) and "retentionDurationSeconds" in policy \
        else "retention_duration_seconds"
    retention = require_field(policy, retention_key) if isinstance(policy, dict) else None
    if not isinstance(retention, str) or not retention.isascii() or not retention.isdigit(): raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
    rules: list[tuple[str, int, tuple[str, ...]]] = []
    lifecycle = document.get("lifecycle_config", document.get("lifecycle"))
    if lifecycle is not None:
        raw_rules = require_field(lifecycle, "rule") if isinstance(lifecycle, dict) else None
        if not isinstance(raw_rules, list): raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
        for rule in raw_rules:
            action = require_field(rule, "action") if isinstance(rule, dict) else None
            condition = require_field(rule, "condition") if isinstance(rule, dict) else None
            if not isinstance(action, dict) or not isinstance(condition, dict): raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
            action_type, age = require_field(action, "type"), require_field(condition, "age")
            # A bucket set up before the prefixes has a rule without them; status must still read it.
            prefixes = condition.get("matchesPrefix", condition.get("matches_prefix", []))
            if (not isinstance(action_type, str) or type(age) is not int or not isinstance(prefixes, list)
                    or any(not isinstance(item, str) or not item for item in prefixes)):
                raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
            rules.append((action_type, age, tuple(sorted(prefixes))))
    return int(retention), tuple(sorted(rules))

def parse_binding_present(document: dict[str, Any], role: str, member: str) -> bool:
    """Return whether the IAM policy binds the exact role and principal."""
    bindings = document.get("bindings", [])
    if not isinstance(bindings, list): raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
    unconditional = False
    for binding in bindings:
        binding_role = require_field(binding, "role") if isinstance(binding, dict) else None
        members = require_field(binding, "members") if isinstance(binding, dict) else None
        if (not isinstance(binding_role, str) or not isinstance(members, list)
                or any(not isinstance(item, str) for item in members)):
            raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
        if binding_role == role and member in members:
            if binding.get("condition") in (None, {}, ""): unconditional = True
    return unconditional

def _role_resource(project: str) -> str:
    return f"projects/{project}/roles/{CUSTOM_ROLE_ID}"

def _describe_role(gcloud: Any, project: str) -> dict[str, Any] | None:
    result = gcloud.run("iam", "roles", "describe", CUSTOM_ROLE_ID, f"--project={project}", "--format=json", check=False)
    if result.returncode != 0:
        if _matches(result, _MISSING_MARKERS): return None
        raise _command_failure(result)
    document = parse_json_object(result.stdout)
    permissions = require_field(document, "includedPermissions")
    if not isinstance(permissions, list) or any(not isinstance(item, str) for item in permissions):
        raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
    return {"deleted": document.get("deleted") is True, "permissions": list(permissions)}

def _describe_project_policy(gcloud: Any, project: str) -> dict[str, Any]:
    result = gcloud.run("projects", "get-iam-policy", project, "--format=json")
    return parse_json_object(result.stdout)

def parse_object_count(text: str) -> int:
    """Count the JSON array returned by a bucket object listing."""
    try: value = json.loads(text)
    except (ValueError, TypeError, RecursionError) as error: raise CloudError("invalid-response", _INVALID_SHAPE_HINT) from error
    if not isinstance(value, list) or any(not isinstance(item, dict) for item in value):
        raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
    return len(value)

def parse_image_digest(text: str) -> str:
    """Read the pushed image digest from artifacts docker images describe JSON."""
    return _require_pattern(require_field(parse_json_object(text), "image_summary", "digest"),
                            _IMAGE_DIGEST, "invalid-response", _INVALID_SHAPE_HINT)

def parse_push_digest(text: str) -> str:
    """Read the single pushed digest from docker push output."""
    digests = [match.group(1) for match in _PUSH_DIGEST.finditer(text)]
    if len(digests) != 1: raise CloudError("invalid-response", _PUSH_DIGEST_HINT)
    return digests[0]

def parse_job_image(text: str) -> str:
    """Read the deployed container image from Cloud Run jobs describe JSON."""
    image = require_field(parse_json_object(text), "spec", "template", "spec", "template", "spec", "containers", 0, "image")
    if not isinstance(image, str) or not image: raise CloudError("invalid-response", _INVALID_SHAPE_HINT)
    return image

def _image_repository_path(project: str, region: str, repository: str) -> str:
    return f"{region}-docker.pkg.dev/{project}/{repository}/{IMAGE_NAME}"

def _utc_timestamp() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")

def _describe_bucket_state(gcloud: Gcloud, project: str, bucket: str) -> tuple[int, int | None]:
    result = gcloud.run("storage", "buckets", "describe", f"gs://{bucket}", f"--project={project}", "--format=json")
    return parse_bucket_document(parse_json_object(result.stdout))

def _describe_policy(gcloud: Gcloud, project: str, bucket: str) -> dict[str, Any]:
    result = gcloud.run("storage", "buckets", "get-iam-policy", f"gs://{bucket}", f"--project={project}", "--format=json")
    return parse_json_object(result.stdout)

def _copy_regular(source: Path, destination: Path) -> None:
    if source.is_symlink() or not source.is_file(): raise CloudError("local-assets-missing", _LOCAL_ASSETS_HINT)
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, destination)

def _copy_required_files(source: Path, destination: Path, names: tuple[str, ...]) -> None:
    if source.is_symlink() or not source.is_dir(): raise CloudError("local-assets-missing", _LOCAL_ASSETS_HINT)
    destination.mkdir(parents=True, exist_ok=True)
    for name in names:
        _copy_regular(source / name, destination / name)

def _copy_word_list(destination: Path) -> None:
    hint = "the macOS word list at /usr/share/dict/words is missing or differs from the expected list"
    try: source = WORD_LIST_PATH.resolve(strict=True)
    except OSError as error: raise CloudError("local-assets-missing", hint) from error
    if not source.is_file(): raise CloudError("local-assets-missing", hint)
    data = source.read_bytes()
    if hashlib.sha256(data).hexdigest() != WORD_LIST_SHA256: raise CloudError("local-assets-missing", hint)
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(data)

def stage_build_context(repo_root: Path, destination: Path) -> None:
    """Assemble the offline Dockerfile.transcribe build context from pinned caches."""
    server = repo_root / "Server"
    if server.is_symlink() or not server.is_dir(): raise CloudError("local-assets-missing", _LOCAL_ASSETS_HINT)
    python_files = sorted(server.glob("*.py"))
    if not python_files: raise CloudError("local-assets-missing", _LOCAL_ASSETS_HINT)
    for path in python_files:
        _copy_regular(path, destination / "Server" / path.name)
    _copy_regular(server / "speech-requirements.lock", destination / "Server" / "speech-requirements.lock")
    _copy_regular(server / "Dockerfile.transcribe", destination / "Dockerfile.transcribe")
    workers, runtime = repo_root / "Producer" / "Workers", repo_root / "Producer" / "Runtime" / "src" / "wilted"
    _copy_regular(workers / "wilted_pipeline.py", destination / "worker" / "wilted_pipeline.py")
    worker_package = workers / "wilted_worker"
    if worker_package.is_symlink() or not worker_package.is_dir(): raise CloudError("local-assets-missing", _LOCAL_ASSETS_HINT)
    worker_files = sorted(worker_package.glob("*.py"))
    if not worker_files: raise CloudError("local-assets-missing", _LOCAL_ASSETS_HINT)
    for path in worker_files:
        _copy_regular(path, destination / "worker" / "wilted_worker" / path.name)
    for name in ("__init__.py", "execution_capability.py"):
        _copy_regular(runtime / name, destination / "worker" / "runtime" / "wilted" / name)
    _copy_word_list(destination / "dict" / "words")
    cache = repo_root / ".build" / "cloud-server"
    _copy_required_files(cache / "speech-wheels", destination / "speech-wheels", SPEECH_WHEEL_FILES)
    _copy_required_files(cache / "model", destination / "model", MODEL_FILES)

def _validate_setup_params(args: argparse.Namespace) -> Config:
    hint = "provide a valid project, region, bucket, job, repository and service account name"
    project = _require_pattern(args.project, _PROJECT, "invalid-argument", hint)
    region = _require_pattern(args.region, _REGION, "invalid-argument", hint)
    bucket = _require_pattern(args.bucket or BUCKET_PREFIX + project, _BUCKET, "invalid-argument", hint)
    repository = _require_pattern(args.repository, _RESOURCE_NAME, "invalid-argument", hint)
    job = _require_pattern(args.job, _RESOURCE_NAME, "invalid-argument", hint)
    service_account = _require_pattern(args.service_account, _SERVICE_ACCOUNT_NAME, "invalid-argument", hint)
    return Config(project, region, bucket, repository, job, service_account)

def _service_account_email(name: str, project: str) -> str:
    return _validate_service_account_email(f"{name}@{project}.iam.gserviceaccount.com", project)

def print_setup_plan(params: Config, config_path: Path) -> None:
    """Print every resource setup would create without running any command."""
    email = _service_account_email(params.service_account, params.project)
    repository_path = _image_repository_path(params.project, params.region, params.repository)
    role = _role_resource(params.project)
    print("cloud-transcription.setup.plan dry_run=true")
    print(f"resource=bucket name={params.bucket} location={params.region} uniform_access=true public_access_prevention=true lifecycle_delete_days=1 lifecycle_rules=1d:in/,out/,req/,probe/;14d:prep/ soft_delete=disabled")
    print(f"resource=image_repository name={params.repository} location={params.region}")
    print(f"resource=image_build builder=local_docker platform=linux/amd64 network=none tag={repository_path}:<utc-timestamp> digest=recorded_after_push")
    print(f"resource=runtime_identity name={email}"); print(f"resource=iam_binding bucket={params.bucket} role={ROLE} member=serviceAccount:{email}")
    print("resource=api service=aiplatform.googleapis.com")
    print(f"resource=custom_role role={role} permissions={CUSTOM_ROLE_PERMISSION}")
    print(f"resource=project_iam_binding project={params.project} role={role} member=serviceAccount:{email} condition=None")
    print(f"resource=job name={params.job} region={params.region} cpu=2 memory=4Gi tasks=1 max_retries=0 bucket={params.bucket}")
    print(f"resource=config path={config_path}"); print(f"hint=run with --apply and type `{CONFIRMATIONS['setup']}` to create these resources")

def print_teardown_plan(config: Config, config_path: Path) -> None:
    """Print only the resources recorded in the config; run no command."""
    role = _role_resource(config.project)
    print("cloud-transcription.teardown.plan dry_run=true")
    print(f"resource=job name={config.job} region={config.region} action=delete"); print(f"resource=bucket name={config.bucket} action=delete")
    print(f"resource=image_repository name={config.repository} location={config.region} action=delete")
    print(f"resource=project_iam_binding project={config.project} role={role} member=serviceAccount:{config.service_account} action=remove")
    print(f"resource=custom_role role={role} action=delete")
    print(f"resource=runtime_identity name={config.service_account} action=delete"); print(f"resource=config path={config_path} action=remove")
    print(f"hint=run with --apply and type `{CONFIRMATIONS['teardown']}` to remove these recorded resources")

def _record_failure(log_path: Path, action: str, error: CloudError) -> None:
    try: append_event(log_path, action, "failed", {"code": error.code})
    except CloudError: pass

def _ensure_custom_role(project: str, gcloud: Gcloud, emit: Any) -> None:
    role = _role_resource(project)
    current = _describe_role(gcloud, project)
    if current is None:
        created = gcloud.run("iam", "roles", "create", CUSTOM_ROLE_ID, f"--project={project}",
                             "--title=Wilted cloud preparation", "--description=Wilted cloud preparation model access",
                             f"--permissions={CUSTOM_ROLE_PERMISSION}", check=False)
        if created.returncode != 0 and not _matches(created, _EXISTS_MARKERS): raise _command_failure(created)
        emit("custom_role_created", role=role)
    elif current["deleted"]:
        gcloud.run("iam", "roles", "undelete", CUSTOM_ROLE_ID, f"--project={project}")
        emit("custom_role_undeleted", role=role)
        gcloud.run("iam", "roles", "update", CUSTOM_ROLE_ID, f"--project={project}",
                   f"--permissions={CUSTOM_ROLE_PERMISSION}")
        emit("custom_role_updated", role=role)
    elif current["permissions"] != [CUSTOM_ROLE_PERMISSION]:
        gcloud.run("iam", "roles", "update", CUSTOM_ROLE_ID, f"--project={project}",
                   f"--permissions={CUSTOM_ROLE_PERMISSION}")
        emit("custom_role_updated", role=role)
    readback = _describe_role(gcloud, project)
    if (readback is None or readback["deleted"]
            or readback["permissions"] != [CUSTOM_ROLE_PERMISSION]):
        raise CloudError("readback-mismatch", "the project custom role did not read back; rerun setup --apply")
    emit("custom_role_ready", role=role, permissions=CUSTOM_ROLE_PERMISSION)

def _ensure_project_binding(project: str, email: str, member: str, gcloud: Gcloud, emit: Any) -> None:
    role = _role_resource(project)
    policy = _describe_project_policy(gcloud, project)
    if not parse_binding_present(policy, role, member):
        _run_after_propagation(gcloud, "projects", "add-iam-policy-binding", project,
                               f"--member={member}", f"--role={role}", "--condition=None")
        emit("project_iam_binding_added", role=role, member=member)
    readback = _describe_project_policy(gcloud, project)
    if not parse_binding_present(readback, role, member):
        raise CloudError("readback-mismatch", "the project role binding did not read back; rerun setup --apply")
    emit("project_iam_binding_ready", role=role, member=member)

def _apply_setup(params: Config, gcloud: Gcloud, docker: Docker, config_path: Path, log_path: Path, repo_root: Path) -> Config:
    def emit(event: str, **fields: object) -> None:
        _emit("setup", event, log_path, **fields)
    emit("begin", project=params.project, region=params.region, bucket=params.bucket, job=params.job)
    try:
        with tempfile.TemporaryDirectory(prefix="wilted-cloud-transcription-") as temporary:
            lifecycle = Path(temporary) / "lifecycle.json"
            lifecycle.write_text(json.dumps({"rule": list(LIFECYCLE_RULES)}) + "\n", encoding="utf-8")
            os.chmod(lifecycle, 0o600)
            context = Path(temporary) / "context"
            stage_build_context(repo_root, context)
            emit("assets_ready")
            bucket_url = f"gs://{params.bucket}"
            create = gcloud.run("storage", "buckets", "create", bucket_url, f"--project={params.project}", f"--location={params.region}", "--uniform-bucket-level-access", "--public-access-prevention", f"--lifecycle-file={lifecycle}", check=False)
            if create.returncode != 0 and not _matches(create, _EXISTS_MARKERS): raise _command_failure(create)
            gcloud.run("storage", "buckets", "update", bucket_url, f"--project={params.project}", "--uniform-bucket-level-access", "--public-access-prevention", f"--lifecycle-file={lifecycle}", "--clear-soft-delete")
            soft_delete, rules = _describe_bucket_state(gcloud, params.project, params.bucket)
            if soft_delete != 0 or rules != EXPECTED_LIFECYCLE:
                raise CloudError("readback-mismatch", "bucket settings did not read back as requested; rerun setup --apply")
            emit("bucket_ready", bucket=params.bucket, soft_delete="disabled", lifecycle_delete_days=1)
            created_repo = gcloud.run("artifacts", "repositories", "create", params.repository, f"--project={params.project}", f"--location={params.region}", "--repository-format=docker", "--description=Wilted cloud transcription job", check=False)
            if created_repo.returncode != 0 and not _matches(created_repo, _EXISTS_MARKERS): raise _command_failure(created_repo)
            emit("repository_ready", repository=params.repository)
            repository_path = _image_repository_path(params.project, params.region, params.repository)
            tag = f"{repository_path}:{_utc_timestamp()}"
            docker_config = Path(temporary) / "docker-config"
            docker_config.mkdir(mode=0o700)
            docker_config_file = docker_config / "config.json"
            docker_config_file.write_text(json.dumps({"credHelpers": {f"{params.region}-docker.pkg.dev": "gcloud"}}) + "\n", encoding="utf-8")
            os.chmod(docker_config_file, 0o600)
            emit("image_build_begin", tag=tag)
            docker.run("--config", str(docker_config), "build", "--pull=false", "--network=none", "--platform", "linux/amd64",
                       "--tag", tag, "-f", str(context / "Dockerfile.transcribe"), str(context))
            emit("image_built", tag=tag)
            emit("image_push_begin", tag=tag)
            try:
                pushed = docker.run("--config", str(docker_config), "push", tag)
                digest = parse_push_digest(f"{pushed.stdout}\n{pushed.stderr}")
                describe = gcloud.run("artifacts", "docker", "images", "describe", f"{repository_path}@{digest}", f"--project={params.project}", "--format=json")
                if parse_image_digest(describe.stdout) != digest:
                    raise CloudError("readback-mismatch", "the pushed image digest did not read back from Artifact Registry; rerun setup --apply")
            finally:
                docker.run("--config", str(docker_config), "image", "rm", tag, check=False)
            emit("image_pushed", digest=digest)
            email = _service_account_email(params.service_account, params.project)
            created_identity = gcloud.run("iam", "service-accounts", "create", params.service_account, f"--project={params.project}", "--display-name=Wilted cloud transcription", check=False)
            if created_identity.returncode != 0 and not _matches(created_identity, _EXISTS_MARKERS): raise _command_failure(created_identity)
            emit("runtime_identity_ready", service_account=email)
            member = f"serviceAccount:{email}"
            _run_after_propagation(gcloud, "storage", "buckets", "add-iam-policy-binding", bucket_url, f"--project={params.project}", f"--member={member}", f"--role={ROLE}")
            policy = _describe_policy(gcloud, params.project, params.bucket)
            if not parse_binding_present(policy, ROLE, member):
                raise CloudError("readback-mismatch", "the bucket role binding did not read back; rerun setup --apply")
            emit("iam_binding_ready", role=ROLE, member=member)
            gcloud.run("services", "enable", "aiplatform.googleapis.com", f"--project={params.project}")
            emit("api_enabled", service="aiplatform.googleapis.com")
            _ensure_custom_role(params.project, gcloud, emit)
            _ensure_project_binding(params.project, email, member, gcloud, emit)
            digest_ref = f"{repository_path}@{digest}"
            env_vars = f"WILTED_TRANSCRIBE_BUCKET={params.bucket},WILTED_IMAGE_DIGEST={digest}"
            _run_after_propagation(gcloud, "run", "jobs", "deploy", params.job, f"--project={params.project}", f"--region={params.region}", f"--image={digest_ref}", "--tasks=1", "--max-retries=0", "--cpu=2", "--memory=4Gi", f"--service-account={email}", f"--set-env-vars={env_vars}")
            described_job = gcloud.run("run", "jobs", "describe", params.job, f"--project={params.project}", f"--region={params.region}", "--format=json")
            if parse_job_image(described_job.stdout) != digest_ref:
                raise CloudError("readback-mismatch", "the deployed job image did not match the pushed digest; rerun setup --apply")
            emit("job_ready", job=params.job, cpu=2, memory="4Gi", tasks=1, max_retries=0)
        config = Config(params.project, params.region, params.bucket, params.repository, params.job, email, digest)
        write_config(config_path, config)
        emit("config_written", path=config_path)
        emit("complete", image_digest=digest)
        return config
    except CloudError as error:
        _record_failure(log_path, "setup", error)
        raise

def _describe_job_image(config: Config, gcloud: Gcloud) -> str:
    result = gcloud.run("run", "jobs", "describe", config.job, f"--project={config.project}",
                        f"--region={config.region}", "--format=json", check=False)
    if result.returncode != 0:
        if _matches(result, _MISSING_MARKERS): return ""
        raise _command_failure(result)
    return parse_job_image(result.stdout)

def _run_status(config: Config, gcloud: Gcloud, check: bool = False) -> int:
    state, rules = _describe_bucket_state(gcloud, config.project, config.bucket)
    policy = _describe_policy(gcloud, config.project, config.bucket)
    present = parse_binding_present(policy, ROLE, f"serviceAccount:{config.service_account}")
    role_name = _role_resource(config.project)
    role = _describe_role(gcloud, config.project)
    project_policy = _describe_project_policy(gcloud, config.project)
    member = f"serviceAccount:{config.service_account}"
    project_binding = parse_binding_present(project_policy, role_name, member)
    deployed = _describe_job_image(config, gcloud)
    listed = gcloud.run("storage", "objects", "list", f"gs://{config.bucket}", f"--project={config.project}", "--format=json")
    print("cloud-transcription.status")
    print(f"project={config.project} region={config.region} bucket={config.bucket} job={config.job}")
    print(f"image_digest={config.image_digest}"); print(f"deployed_image_digest={deployed}")
    print(f"soft_delete={'disabled' if state == 0 else 'enabled'} retention_seconds={state}")
    print(f"lifecycle_delete_days={'1' if any(r[1] == 1 for r in rules) else 'missing'}")
    for action, age, prefixes in rules:
        print(f"lifecycle_rule action={action} age={age} prefixes={','.join(prefixes) or 'all'}")
    print(f"role_object_user={'present' if present else 'missing'}")
    if role is None:
        print(f"role_custom={role_name} state=missing")
    else:
        permissions = ",".join(role["permissions"])
        print(f"role_custom={role_name} state={'deleted' if role['deleted'] else 'present'} permissions={permissions}")
    print(f"project_role_binding={'present' if project_binding else 'missing'} role={role_name} member={member}")
    print(f"object_count={parse_object_count(listed.stdout)}")
    if not check: return 0
    expected_image = f"{_image_repository_path(config.project, config.region, config.repository)}@{config.image_digest}"
    match = (deployed == expected_image and state == 0 and present and rules == EXPECTED_LIFECYCLE
             and role is not None and not role["deleted"]
             and role["permissions"] == [CUSTOM_ROLE_PERMISSION] and project_binding)
    print(f"cloud-transcription.status.check result={'match' if match else 'mismatch'}")
    return 0 if match else 1

def _apply_teardown(config: Config, config_path: Path, log_path: Path, gcloud: Gcloud) -> None:
    def emit(event: str, **fields: object) -> None:
        _emit("teardown", event, log_path, **fields)
    emit("begin", project=config.project, region=config.region, job=config.job, bucket=config.bucket)
    role = _role_resource(config.project)
    member = f"serviceAccount:{config.service_account}"
    try:
        commands = (
            ("delete_job", ("run", "jobs", "delete", config.job, f"--project={config.project}", f"--region={config.region}", "--quiet"), {"job": config.job}),
            ("delete_bucket", ("storage", "rm", "--recursive", f"gs://{config.bucket}", f"--project={config.project}", "--quiet"), {"bucket": config.bucket}),
            ("delete_repository", ("artifacts", "repositories", "delete", config.repository, f"--project={config.project}", f"--location={config.region}", "--quiet"), {"repository": config.repository}),
            ("remove_project_binding", ("projects", "remove-iam-policy-binding", config.project, f"--member={member}", f"--role={role}", "--condition=None", "--quiet"), {"role": role, "member": member}),
            ("delete_custom_role", ("iam", "roles", "delete", CUSTOM_ROLE_ID, f"--project={config.project}", "--quiet"), {"role": role}),
            ("delete_runtime_identity", ("iam", "service-accounts", "delete", config.service_account, f"--project={config.project}", "--quiet"), {"service_account": config.service_account}),
        )
        for event, arguments, fields in commands:
            result = gcloud.run(*arguments, check=False)
            if result.returncode != 0 and not _matches(result, _MISSING_MARKERS): raise _command_failure(result)
            emit(event, outcome="absent" if result.returncode != 0 else "removed", **fields)
        try: info = config_path.lstat()
        except OSError as error: raise CloudError("config-unsafe", "could not remove the recorded config") from error
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
            raise CloudError("config-unsafe", "refusing to remove a symlinked or foreign config")
        try: config_path.unlink()
        except OSError as error: raise CloudError("config-unsafe", "could not remove the recorded config") from error
        emit("config_removed", path=config_path)
        emit("complete")
    except CloudError as error:
        _record_failure(log_path, "teardown", error)
        raise

def require_confirmation(action: str, stream: TextIO | None = None) -> None:
    """Require the exact typed confirmation phrase before any apply action."""
    phrase = CONFIRMATIONS[action]
    print(f"Type `{phrase}` to continue: ", end="", file=sys.stderr, flush=True)
    line = (sys.stdin if stream is None else stream).readline()
    print(file=sys.stderr)
    if line.strip() != phrase: raise CloudError("confirmation-mismatch", f"rerun with --apply and type exactly `{phrase}` when asked")

def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    setup = commands.add_parser("setup", help="create resources, build the image and write the config")
    for name, default, text in (("--region", DEFAULT_REGION, "Cloud Run and Artifact Registry region"), ("--job", DEFAULT_JOB, "Cloud Run job name"),
                                ("--repository", DEFAULT_REPOSITORY, "Artifact Registry repository"), ("--service-account", DEFAULT_SERVICE_ACCOUNT, "runtime service account name")):
        setup.add_argument(name, default=default, help=text)
    setup.add_argument("--project", required=True, help="Google Cloud project ID")
    setup.add_argument("--bucket", help="globally unique bucket name")
    setup.add_argument("--apply", action="store_true", help="create or update resources after typed confirmation")
    commands.add_parser("status", help="report bucket settings, custom role, bindings and object count")
    teardown = commands.add_parser("teardown", help="remove only resources recorded in the config")
    teardown.add_argument("--apply", action="store_true", help="remove resources after typed confirmation")
    for command in (setup, commands.choices["status"], teardown):
        command.add_argument("--gcloud", default="gcloud", help=argparse.SUPPRESS)
        command.add_argument("--docker", default="docker", help=argparse.SUPPRESS)
        command.add_argument("--repo-root", type=Path, help=argparse.SUPPRESS)
    commands.choices["status"].add_argument("--check", action="store_true", help="exit 1 when deployed state differs from the config")
    return parser

def main(argv: Sequence[str] | None = None) -> int:
    args = _build_parser().parse_args(sys.argv[1:] if argv is None else argv)
    config_path = default_config_path()
    log_path, gcloud, docker = config_path.with_name(EVENTS_NAME), Gcloud(args.gcloud), Docker(args.docker)
    try:
        if args.action == "setup":
            params = _validate_setup_params(args)
            if not args.apply:
                print_setup_plan(params, config_path)
                return 0
            require_confirmation("setup")
            repo_root = args.repo_root.expanduser() if args.repo_root else Path(__file__).resolve().parents[1]
            _apply_setup(params, gcloud, docker, config_path, log_path, repo_root)
            return 0
        config = read_config(config_path)
        if args.action == "status": return _run_status(config, gcloud, check=args.check)
        if not args.apply:
            print_teardown_plan(config, config_path)
            return 0
        require_confirmation("teardown")
        _apply_teardown(config, config_path, log_path, gcloud)
        return 0
    except CloudError as error:
        print(f"error: cloud-transcription.{error.code}", file=sys.stderr)
        print(f"hint: {error.hint}", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print("error: cloud-transcription.cancelled", file=sys.stderr)
        return 130

if __name__ == "__main__": raise SystemExit(main())
