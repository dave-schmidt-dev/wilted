#!/bin/bash
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  export WILTED_TEST_RUNNER_TIMEOUT_SECONDS="${WILTED_TEST_RUNNER_TIMEOUT_SECONDS:-5400}"
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
image="python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016"
gate_image_id=""
wheel_dir="$repo_root/.build/cloud-server/wheels"
speech_wheel_dir="$repo_root/.build/cloud-server/speech-wheels"
speech_asset_dir="$repo_root/.build/cloud-server"
preflight_only=0
preflight_endpoint_only=0
# Only the large-file check, for a caller that runs it beside other work.
large_only=0
verified_endpoint=""
verified_platform=""
checksum_tool=""
auth_wheel_names=()
speech_wheel_names=()
if [[ $# -gt 1 ]]; then
  printf '%s\n' 'usage: tests/test-cloud-server.sh [--preflight-only|--preflight-endpoint|--large-only]' >&2
  exit 64
fi
if [[ "${1:-}" == "--preflight-only" ]]; then preflight_only=1
elif [[ "${1:-}" == "--preflight-endpoint" ]]; then preflight_endpoint_only=1
elif [[ "${1:-}" == "--large-only" ]]; then large_only=1
elif [[ $# -eq 1 ]]; then
  printf '%s\n' 'usage: tests/test-cloud-server.sh [--preflight-only|--preflight-endpoint|--large-only]' >&2
  exit 64
fi

reject_symlink_components() {
  local path="$1" relative current component
  local -a components
  case "$path" in
    "$repo_root"/*) relative="${path#"$repo_root"/}" ;;
    *) printf '%s\n' 'error: a pinned cache path is outside the checkout.' >&2; return 4 ;;
  esac
  current="$repo_root"
  IFS='/' read -r -a components <<<"$relative"
  for component in "${components[@]}"; do
    current="$current/$component"
    if [[ -L "$current" ]]; then
      printf '%s\n' 'error: a pinned cache path contains a symlink.' >&2
      return 4
    fi
  done
}

assert_exact_wheels() (
  local directory="$1" path name expected_name found
  local -a entries expected_names
  shift
  expected_names=("$@")
  shopt -s dotglob nullglob
  entries=("$directory"/*)
  if [[ "${#entries[@]}" -ne "${#expected_names[@]}" ]]; then
    printf '%s\n' 'error: a pinned wheel cache contains an unexpected file.' >&2
    return 4
  fi
  for path in "${entries[@]}"; do
    name="${path##*/}"
    if [[ ! -f "$path" || -L "$path" ]]; then
      printf '%s\n' 'error: a pinned wheel cache contains a non-file entry.' >&2
      return 4
    fi
    found=0
    for expected_name in "${expected_names[@]}"; do
      if [[ "$name" == "$expected_name" ]]; then found=1; break; fi
    done
    if [[ "$found" -ne 1 ]]; then
      printf '%s\n' 'error: a pinned wheel cache contains an unexpected file.' >&2
      return 4
    fi
  done
)

preflight() {
  if ! command -v docker >/dev/null 2>&1; then
    printf '%s\n' 'error: Docker CLI is missing; install Docker Desktop or OrbStack to run the offline cloud checks.' >&2
    return 2
  fi

  local endpoint="${DOCKER_HOST:-}" context="${DOCKER_CONTEXT:-}" platform=""
  if [[ -n "$context" ]]; then
    endpoint="$(env -u DOCKER_HOST -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH \
      docker context inspect "$context" --format '{{ (index .Endpoints "docker").Host }}' 2>/dev/null || true)"
  elif [[ -z "$endpoint" ]]; then
    context="$(docker context show 2>/dev/null || true)"
    if [[ -n "$context" ]]; then
      endpoint="$(env -u DOCKER_HOST -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH \
        docker context inspect "$context" --format '{{ (index .Endpoints "docker").Host }}' 2>/dev/null || true)"
    fi
  fi
  if [[ "$endpoint" != unix:///* ]]; then
    printf '%s\n' 'error: cloud checks require a local Unix-socket Docker context; select a local Docker Desktop or OrbStack context.' >&2
    return 3
  fi

  docker_local() (
    unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH
    docker --host "$endpoint" "$@"
  )
  if ! docker_local info >/dev/null 2>&1; then
    printf '%s\n' 'error: local Docker daemon is unavailable; start Docker Desktop or OrbStack and rerun this check.' >&2
    return 3
  fi

  if ! reject_symlink_components "$wheel_dir"; then return 4; fi
  if [[ ! -d "$wheel_dir" || -L "$wheel_dir" ]]; then
    printf '%s\n' 'error: pinned cloud test wheels are missing; run `make prepare-cloud-runtime` explicitly when dependency downloads are permitted.' >&2
    return 4
  fi
  if command -v shasum >/dev/null 2>&1; then checksum_tool=shasum
  elif command -v sha256sum >/dev/null 2>&1; then checksum_tool=sha256sum
  else
    printf '%s\n' 'error: SHA-256 utility is missing; install the standard macOS command line tools.' >&2
    return 4
  fi
  local name size checksum actual_size actual_checksum path
  while IFS='|' read -r name size checksum; do
    path="$wheel_dir/$name"
    if [[ ! -f "$path" || -L "$path" ]]; then
      printf '%s\n' 'error: a pinned cloud test wheel is missing; run `make prepare-cloud-runtime` explicitly when dependency downloads are permitted.' >&2
      return 4
    fi
    actual_size="$(wc -c < "$path" | tr -d '[:space:]')"
    if [[ "$checksum_tool" == shasum ]]; then
      actual_checksum="$(shasum -a 256 "$path" | awk '{print $1}')"
    else
      actual_checksum="$(sha256sum "$path" | awk '{print $1}')"
    fi
    if [[ "$actual_size" != "$size" || "$actual_checksum" != "$checksum" ]]; then
      printf '%s\n' 'error: a pinned cloud test wheel failed integrity checks; replace it from the verified dependency set before rerunning.' >&2
      return 4
    fi
    auth_wheel_names+=("$name")
  done <<'WHEELS'
cffi-2.0.0-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl|219572|3e17ed538242334bf70832644a32a7aae3d83b57567f9fd60a26257e992b79ba
cryptography-50.0.2-cp311-abi3-manylinux_2_28_x86_64.whl|4753050|4061c0079120205fb760c58acab6443e217307dcf05e3702cf970e0689972856
pycparser-3.0-py3-none-any.whl|48172|b727414169a36b7d524c1c3e31839a521725078d7b2ff038656844266160a992
WHEELS
  if ! assert_exact_wheels "$wheel_dir" "${auth_wheel_names[@]}"; then return 4; fi

  if ! platform="$(docker_local image inspect --format '{{.Os}}/{{.Architecture}}' "$image" 2>/dev/null)"; then
    printf '%s\n' 'error: pinned python:3.12-slim linux/amd64 image is missing locally; load it through the approved offline image process. This check never pulls images.' >&2
    return 5
  fi
  if [[ "$platform" != "linux/amd64" ]]; then
    printf '%s\n' 'error: pinned Python test image must be linux/amd64; load the approved image through the offline image process.' >&2
    return 5
  fi
  verified_endpoint="$endpoint"
  verified_platform="$platform"
  if [[ "$preflight_endpoint_only" != 1 ]]; then
    printf '%s\n' 'cloud-server.preflight.passed network=none pulls=disabled'
  fi
}

set +e
preflight
preflight_status=$?
set -e
if [[ "$preflight_status" -ne 0 ]]; then exit "$preflight_status"; fi
if [[ "$preflight_endpoint_only" == 1 ]]; then
  printf '%s\n' "$verified_endpoint"
  exit 0
fi

speech_wheels() {
  if ! reject_symlink_components "$speech_wheel_dir"; then return 4; fi
  if [[ ! -d "$speech_wheel_dir" || -L "$speech_wheel_dir" ]]; then
    printf '%s\n' 'error: pinned offline speech wheels are missing; restore the approved local cache before rerunning.' >&2
    return 4
  fi
  local name size checksum actual_size actual_checksum path
  while IFS='|' read -r name size checksum; do
    path="$speech_wheel_dir/$name"
    if [[ ! -f "$path" || -L "$path" ]]; then
      printf '%s\n' 'error: a pinned offline speech wheel is missing.' >&2
      return 4
    fi
    actual_size="$(wc -c < "$path" | tr -d '[:space:]')"
    if [[ "$checksum_tool" == shasum ]]; then
      actual_checksum="$(shasum -a 256 "$path" | awk '{print $1}')"
    else
      actual_checksum="$(sha256sum "$path" | awk '{print $1}')"
    fi
    if [[ "$actual_size" != "$size" || "$actual_checksum" != "$checksum" ]]; then
      printf '%s\n' 'error: a pinned offline speech wheel failed integrity checks.' >&2
      return 4
    fi
    speech_wheel_names+=("$name")
  done <<'SPEECH_WHEELS'
imageio_ffmpeg-0.8.2-py3-none-manylinux_2_28_x86_64.whl|67998765|4749aa8d7c46c0c194373e97d0dba0b8cee66cd1c4fcea84a91ac37d46f79dc1
numpy-2.5.5-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl|15720599|704d819265e5d1064d932968e9ee85fff2103ccc78c05b878c06943ba27b8507
sherpa_onnx-2.0.4-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl|5154874|7b36dccf08068325026bd5424213c531620a2439b0e3486d8846e21a024d7210
sherpa_onnx_core-2.0.4-py3-none-manylinux2014_x86_64.whl|11797675|085a997fd0d12f1b0dcc98c72dfeed8127be31d88399fb28122c524cb4585698
SPEECH_WHEELS
  if ! assert_exact_wheels "$speech_wheel_dir" "${speech_wheel_names[@]}"; then return 4; fi
}

if ! speech_wheels; then exit 4; fi
if ! reject_symlink_components "$speech_asset_dir"; then exit 4; fi
if ! python3 -B "$repo_root/scripts/prepare-cloud-speech.py" --verify; then
  printf '%s\n' 'error: pinned model or synthetic speech fixture is missing or changed; run the offline cache preparation step.' >&2
  exit 4
fi
if [[ "$preflight_only" == 1 ]]; then
  printf '%s\n' 'cloud-server.preflight.passed speech-assets=verified network=none pulls=disabled'
  exit 0
fi

# The preflight rejects nonlocal contexts and pins every subsequent command to
# the same local Unix socket, even if Docker environment settings change.
docker_endpoint="$verified_endpoint"
unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH

source "$repo_root/scripts/lib/test-temp-state.sh"
tmp_dir="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/cloud-server.XXXXXX")"; trap 'rm -rf "$tmp_dir"' EXIT
wilted_temp_mark_owned "$tmp_dir"
host_python="$repo_root/Producer/Runtime/.venv/bin/python"
if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
  printf '%s\n' 'error: host ffmpeg and ffprobe are required to build the comparison fixture and run the Mac worker.' >&2
  exit 4
fi
if [[ ! -x "$host_python" ]]; then
  printf '%s\n' 'error: Producer/Runtime/.venv/bin/python is missing; prepare the producer runtime before running this check.' >&2
  exit 4
fi
context_dir="$tmp_dir/context"
mkdir -p "$context_dir/Server/tests/fixtures" "$context_dir/contracts/fixtures"
copy_context_file() {
  local source="$1" destination="$2" target_root="${3:-$context_dir}" relative parent current component
  local -a components
  relative="${source#"$repo_root"/}"
  case "$relative" in
    Server/*.py|Server/*-requirements.lock|Server/model.lock|Server/NOTICE|Server/pilot-template.json|\
    Server/tests/*.py|Server/tests/fixtures/authority.json|\
    contracts/fixtures/cloud-parity.json|Server/Dockerfile|Server/Dockerfile.dockerignore|\
    Server/Dockerfile.transcribe|Producer/Workers/wilted_pipeline.py|\
    Producer/Workers/wilted_worker/*.py|Producer/Runtime/src/wilted/__init__.py|\
    Producer/Runtime/src/wilted/execution_capability.py) ;;
    *) printf '%s\n' 'error: a non-allowlisted file was requested for the Docker build context.' >&2; return 4 ;;
  esac
  if [[ -L "$source" || ! -f "$source" ]]; then
    printf '%s\n' 'error: an allowlisted Docker source file is missing or is a symlink.' >&2
    return 4
  fi
  current="$repo_root"
  parent="$(dirname "$relative")"
  IFS='/' read -r -a components <<< "$parent"
  for component in "${components[@]}"; do
    current="$current/$component"
    if [[ -L "$current" || ! -d "$current" ]]; then
      printf '%s\n' 'error: a Docker context source directory is missing or is a symlink.' >&2
      return 4
    fi
  done
  destination="$target_root/$destination"
  mkdir -p "$(dirname "$destination")"
  cp "$source" "$destination"
}
# The server image: its unit tests and the Linux speech gate.
check_server_image() {
for source_file in "$repo_root"/Server/*.py "$repo_root"/Server/*-requirements.lock \
  "$repo_root"/Server/model.lock "$repo_root"/Server/NOTICE "$repo_root"/Server/pilot-template.json \
  "$repo_root"/Server/tests/*.py "$repo_root"/Server/tests/fixtures/authority.json \
  "$repo_root"/contracts/fixtures/cloud-parity.json; do
  copy_context_file "$source_file" "${source_file#"$repo_root"/}"
done
copy_context_file "$repo_root/Server/Dockerfile" Dockerfile
copy_context_file "$repo_root/Server/Dockerfile.dockerignore" Dockerfile.dockerignore
printf 'cloud-server.container.begin image=%s platform=%s network=none\n' "$image" "$verified_platform"
set +e
env -u BUILDX_BUILDER -u BUILDKIT_HOST DOCKER_BUILDKIT=0 \
  docker --host "$docker_endpoint" build --pull=false --network=none --platform linux/amd64 \
  --iidfile "$tmp_dir/cloud-server.iid" \
  -f "$context_dir/Dockerfile" "$context_dir"
build_status=$?
set -e
if [[ "$build_status" -ne 0 ]]; then
  printf 'error: isolated cloud-server image build failed status=%s\n' "$build_status" >&2
  exit "$build_status"
fi
gate_image_id="$(tr -d '[:space:]' < "$tmp_dir/cloud-server.iid")"
if [[ ! "$gate_image_id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  printf '%s\n' 'error: isolated cloud-server image identity is invalid.' >&2
  exit 1
fi
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --pids-limit=64 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,exec,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=128m \
  --env PYTHONDONTWRITEBYTECODE=1 --env TMPDIR=/work \
  --mount "type=bind,src=$repo_root/.build/cloud-server/wheels,dst=/wheels,readonly" \
  --workdir / "$gate_image_id" --unittest 2>&1 | tee "$tmp_dir/unittest.log"
status="${PIPESTATUS[0]}"
set -e
if [[ "$status" -ne 0 ]]; then
  printf 'error: isolated cloud server tests failed status=%s\n' "$status" >&2
  exit "$status"
fi
if ! grep -Eq '^Ran [1-9][0-9]* tests? in ' "$tmp_dir/unittest.log"; then
  printf '%s\n' 'error: isolated cloud server discovery ran zero tests' >&2
  exit 1
fi
printf '%s\n' 'cloud-server.unit-tests.passed'

printf '%s\n' 'cloud-server.speech.begin cpu=2 memory=4g network=none'
set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --pids-limit=64 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,exec,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=700m \
  --env PYTHONDONTWRITEBYTECODE=1 --env TMPDIR=/work \
  --mount "type=bind,src=$speech_wheel_dir,dst=/speech-wheels,readonly" \
  --mount "type=bind,src=$speech_asset_dir/model,dst=/model,readonly" \
  --mount "type=bind,src=$speech_asset_dir/sample.raw,dst=/fixture/sample.raw,readonly" \
  --workdir / "$gate_image_id" --speech-gate 2>&1 | tee "$tmp_dir/speech.log"
speech_status="${PIPESTATUS[0]}"
set -e
if [[ "$speech_status" -ne 0 ]]; then
  printf 'error: isolated Linux speech gate failed status=%s\n' "$speech_status" >&2
  exit "$speech_status"
fi
if ! grep -Fq 'cloud-speech.gate.passed network=none provider=fixture' "$tmp_dir/speech.log"; then
  printf '%s\n' 'error: isolated Linux speech gate omitted its completion evidence.' >&2
  exit 1
fi
}
(( large_only )) || check_server_image

# Cloud transcription job image: built offline from the pinned wheels and model,
# then its entrypoint module runs on the synthetic fixture against a loopback
# fake GCS inside a container that has no network.
stage_word_list() {
  local destination_dir="$1" real actual
  local expected="be41ad97963bf8dabedd5871d5d691596175269d540956b0f9965a885c2bbab9"
  if [[ ! -f /usr/share/dict/words ]]; then
    printf '%s\n' 'error: the macOS word list at /usr/share/dict/words is missing.' >&2
    return 4
  fi
  real="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' /usr/share/dict/words)"
  if [[ ! -f "$real" || -L "$real" ]]; then
    printf '%s\n' 'error: the macOS word list at /usr/share/dict/words is not a regular file.' >&2
    return 4
  fi
  if [[ "$checksum_tool" == shasum ]]; then
    actual="$(shasum -a 256 "$real" | awk '{print $1}')"
  else
    actual="$(sha256sum "$real" | awk '{print $1}')"
  fi
  if [[ "$actual" != "$expected" ]]; then
    printf '%s\n' 'error: the macOS word list at /usr/share/dict/words differs from the pinned list.' >&2
    return 4
  fi
  mkdir -p "$destination_dir"
  cp "$real" "$destination_dir/words"
}

transcribe_context="$tmp_dir/transcribe-context"
mkdir -p "$transcribe_context/Server"
stage_asset_files() {
  local source_dir="$1" destination_dir="$2" name
  shift 2
  mkdir -p "$destination_dir"
  for name in "$@"; do
    if [[ -L "$source_dir/$name" || ! -f "$source_dir/$name" ]]; then
      printf '%s\n' 'error: a pinned transcription asset is missing or is a symlink.' >&2
      return 4
    fi
    ln "$source_dir/$name" "$destination_dir/$name" 2>/dev/null || cp "$source_dir/$name" "$destination_dir/$name"
  done
}
for source_file in "$repo_root"/Server/*.py "$repo_root/Server/speech-requirements.lock"; do
  copy_context_file "$source_file" "${source_file#"$repo_root"/}" "$transcribe_context"
done
copy_context_file "$repo_root/Server/Dockerfile.transcribe" Dockerfile.transcribe "$transcribe_context"
copy_context_file "$repo_root/Producer/Workers/wilted_pipeline.py" worker/wilted_pipeline.py "$transcribe_context"
for worker_file in "$repo_root"/Producer/Workers/wilted_worker/*.py; do
  copy_context_file "$worker_file" "worker/wilted_worker/${worker_file##*/}" "$transcribe_context"
done
copy_context_file "$repo_root/Producer/Runtime/src/wilted/__init__.py" worker/runtime/wilted/__init__.py "$transcribe_context"
copy_context_file "$repo_root/Producer/Runtime/src/wilted/execution_capability.py" worker/runtime/wilted/execution_capability.py "$transcribe_context"
if ! stage_word_list "$transcribe_context/dict"; then exit 4; fi
stage_asset_files "$speech_wheel_dir" "$transcribe_context/speech-wheels" "${speech_wheel_names[@]}"
stage_asset_files "$speech_asset_dir/model" "$transcribe_context/model" \
  tokens.txt encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx

# Short fixture and Mac worker answers for the cross-platform comparison.
prepare_comparison() {
compare_dir="$tmp_dir/compare"
mkdir -p "$compare_dir/answers" "$compare_dir/work"
compare_fixture="$compare_dir/fixture.mp3"
printf '%s\n' 'cloud-compare.fixture.begin seconds=90'
if ! ffmpeg -y -hide_banner -loglevel error \
  -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=30" \
  -f lavfi -i "anullsrc=r=44100:cl=mono:d=10" \
  -f lavfi -i "anoisesrc=d=10:c=pink:r=44100:a=0.2:seed=1" \
  -f lavfi -i "sine=frequency=660:sample_rate=44100:duration=30" \
  -f lavfi -i "anullsrc=r=44100:cl=mono:d=10" \
  -filter_complex "[0:a]aformat=sample_rates=44100:channel_layouts=mono[a0];[1:a]aformat=sample_rates=44100:channel_layouts=mono[a1];[2:a]aformat=sample_rates=44100:channel_layouts=mono[a2];[3:a]aformat=sample_rates=44100:channel_layouts=mono[a3];[4:a]aformat=sample_rates=44100:channel_layouts=mono[a4];[a0][a1][a2][a3][a4]concat=n=5:v=0:a=1[out]" \
  -map "[out]" -ac 1 -c:a libmp3lame -b:a 128k "$compare_fixture"; then
  printf '%s\n' 'error: could not generate the comparison MP3 fixture with host ffmpeg.' >&2
  exit 4
fi
if ! REPO_ROOT="$repo_root" MAC_COMPARE="$compare_dir" MAC_FIXTURE="$compare_fixture" \
  HOST_PYTHON="$host_python" python3 -B - <<'PY'
import hashlib, json, os, subprocess, sys
from pathlib import Path
from types import SimpleNamespace
repo = Path(os.environ["REPO_ROOT"])
compare = Path(os.environ["MAC_COMPARE"])
fixture = Path(os.environ["MAC_FIXTURE"])
venv_python = os.environ["HOST_PYTHON"]
sys.path.insert(0, str(repo / "Producer" / "Workers"))
sys.path.insert(0, str(repo / "Producer" / "Runtime" / "src"))
# Nothing from Server here: the Mac side must not be built by the code it is compared with.
from wilted_worker.cloud_transcript import TranscriptStore
from wilted_worker.labeller_cues import build_labeller_cues, serialize_labeller_cues
size = fixture.stat().st_size
hash_obj = hashlib.sha256()
with fixture.open("rb") as stream:
    while chunk := stream.read(1 << 20):
        hash_obj.update(chunk)
source_sha = hash_obj.hexdigest()
lines = [
    "leo laporte talks about nasa systems.",
    "welcome back to the program today.",
    "we have a special guest on the line.",
    "they force online platforms to publish.",
    "this episode is brought to you by sponsor.",
    "thank you to our sponsor for supporting the show.",
    "the second half answers listener questions.",
    "leo laporte shares his favorite tools.",
    "nasa missions inspire new technology.",
    "thanks for listening to the program.",
    "see you next time on the show.",
]
segments = [{"start": float(index * 8), "end": float(index * 8 + 8), "text": text}
            for index, text in enumerate(lines)]
notes = "Host: Leo Laporte\nWe use NASA systems.\nWe use NASA often.\nWill Force Online Platforms"
image_digest = "sha256:" + "0" * 64
header = "AD PROMPT\nTRANSCRIPT:\n"
rows = [SimpleNamespace(text=row["text"], start_s=row["start"], end_s=row["end"])
        for row in segments]
store = compare / "work" / "store"
TranscriptStore(store).save(source_sha, image_digest, rows, {"executionName": "mac-compare"})
_payload, cue_hash = serialize_labeller_cues(build_labeller_cues(rows))
ad_break = {"start": 32.0, "end": 40.0, "kind": "sponsor", "label": "must-cut",
            "advertisers": ["Sponsor"]}
cases = []
for outcome in ("cut", "off", "not-sent", "failed"):
    for leveling in (False, True):
        name = f"{outcome}-leveling-{'on' if leveling else 'off'}"
        # The Mac keeps a not-sent episode's original bytes, so it never asks for leveling.
        options = {"episodeTitle": "Fixture Episode", "episodeNotes": notes,
                   "evenOutVoiceLoudness": leveling and outcome != "not-sent"}
        ads = {"outcome": "off", "failure": None, "breaks": [], "rejected": []}
        if outcome in ("cut", "failed"):
            options.update(adPromptHeader=header, labellerPromptVersion="v1")
        if outcome == "cut":
            ads = {"outcome": "checked", "failure": None, "rejected": [], "breaks": [{
                "startCue": 4, "endCue": 4, "startSeconds": 32.0, "endSeconds": 40.0,
                "kind": "sponsor", "label": "must-cut", "advertisers": ["Sponsor"]}]}
        elif outcome == "failed":
            ads = {"outcome": "failed", "failure": "temporary", "breaks": [], "rejected": []}
        cases.append({"name": name, "outcome": outcome, "leveling": leveling,
                      "options": options, "ads": ads})
manifest = {"sourceSha256": source_sha, "sourceByteCount": size, "audioSeconds": 90.0,
            "imageDigest": image_digest, "segments": segments, "cases": cases}
(compare / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")


def mac_request(case, case_dir):
    """What PodcastPreparationPipeline+WorkerRequest.swift and +Labelled.swift write."""
    outcome = case["outcome"]
    request = {
        "protocolVersion": 2,
        "feedID": "https://media.example.org/feed.xml",
        "episodeID": "fixture-episode",
        "audioPath": str(fixture),
        "outputPath": str(case_dir / "prepared.mp3"),
        "workDir": str(case_dir / "work"),
        "transcriptPolicy": "alwaysTranscribe",
        # adRemovalOff() for every route but the cut.
        "removeAds": outcome == "cut",
        "allowSpeechToText": True,
        "sourceHash": source_sha,
        "alignedTranscriptModel": "cloud-parakeet-0.6b-v3-int8",
        # A Cloud snapshot's model revision is its image digest.
        "alignedTranscriptModelRevision": image_digest,
        "cloudTranscript": {
            "bucket": "wilted-transcription-worker", "job": "wilted-transcription",
            "region": "us-central1", "imageDigest": image_digest,
            "project": "wilted-transcription", "storeDirectory": str(store),
        },
        "episodeNotes": notes,
        "episodeTitle": "Fixture Episode",
    }
    # keepWholeOriginal() with a warning (failed, not sent) turns leveling off.
    if case["leveling"] and outcome in ("cut", "off"):
        request["evenOutVoiceLoudness"] = True
    if outcome == "cut":
        request.update({
            "adStage": "cut", "removeAds": True, "labelledBreaks": [ad_break],
            "labellerCuesDigest": cue_hash, "labellerProvider": "google",
            "labellerModelID": "gemini-helium", "labellerLevel": "low",
            "labellerPromptVersion": "v1",
        })
    return request


environment = dict(os.environ, PYTHONPATH=str(repo / "Producer" / "Runtime" / "src"))
for case in cases:
    case_dir = compare / "work" / case["name"]
    case_dir.mkdir(parents=True, exist_ok=True)
    request = mac_request(case, case_dir)
    completed = subprocess.run(
        [venv_python, "-B", str(repo / "Producer" / "Workers" / "wilted_pipeline.py")],
        input=json.dumps(request), text=True, capture_output=True, cwd=str(repo),
        env=environment, timeout=900)
    if completed.returncode != 0:
        sys.stderr.write(completed.stderr[-1200:] + "\n")
        raise SystemExit(f"Mac worker failed for {case['name']}")
    answer = json.loads(completed.stdout)
    if answer.get("ok") is not True:
        raise SystemExit(f"Mac worker returned failure for {case['name']}: {answer.get('code')}")
    # Matching answers prove nothing if the Mac run skipped the work being compared.
    outcome, leveled = case["outcome"], "evenOutVoiceLoudness" in request
    text = " ".join(cue["text"] for cue in answer["cues"])
    checks = {
        "glossary": "Leo Laporte" in text and "they force online platforms" in text,
        "cut": outcome != "cut" or (answer["report"]["outcome"] == "cut"
                                        and len(answer["keepIntervals"]) >= 2),
        "leveling": ("audioLoudness" in answer) == leveled,
        "unchanged": outcome == "cut" or leveled or answer["audioChanged"] is False,
    }
    failed = [name for name, passed in checks.items() if not passed]
    if failed:
        raise SystemExit(f"Mac worker answer for {case['name']} did not exercise {failed}")
    (compare / "answers" / f"{case['name']}.json").write_text(
        json.dumps(answer), encoding="utf-8")
print(f"cloud-compare.fixture.ready cases={len(cases)}", flush=True)
PY
then
  printf '%s\n' 'error: could not create the Mac worker comparison answers.' >&2
  exit 4
fi
chmod -R a+rX "$compare_dir"
}
(( large_only )) || prepare_comparison
printf '%s\n' 'cloud-transcribe.image.begin network=none'
set +e
env -u BUILDX_BUILDER -u BUILDKIT_HOST DOCKER_BUILDKIT=0 \
  docker --host "$docker_endpoint" build --pull=false --network=none --platform linux/amd64 \
  --iidfile "$tmp_dir/cloud-transcribe.iid" \
  -f "$transcribe_context/Dockerfile.transcribe" "$transcribe_context"
build_status=$?
set -e
if [[ "$build_status" -ne 0 ]]; then
  printf 'error: isolated cloud transcription image build failed status=%s\n' "$build_status" >&2
  exit "$build_status"
fi
transcribe_image_id="$(tr -d '[:space:]' < "$tmp_dir/cloud-transcribe.iid")"
if [[ ! "$transcribe_image_id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  printf '%s\n' 'error: isolated cloud transcription image identity is invalid.' >&2
  exit 1
fi
# The job image: transcription, preparation, the Mac comparison and the media shims.
check_job_image() {
set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --pids-limit=64 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=64m \
  --env TMPDIR=/work \
  --mount "type=bind,src=$speech_asset_dir/sample.raw,dst=/fixture/sample.raw,readonly" \
  --mount "type=bind,src=$repo_root/Server/tests/test_transcribe_job.py,dst=/driver/container_driver.py,readonly" \
  --workdir / --entrypoint python "$transcribe_image_id" -B /driver/container_driver.py \
  --container-run /fixture/sample.raw 2>&1 | tee "$tmp_dir/transcribe.log"
transcribe_status="${PIPESTATUS[0]}"
set -e
if [[ "$transcribe_status" -ne 0 ]]; then
  printf 'error: isolated cloud transcription job failed status=%s\n' "$transcribe_status" >&2
  exit "$transcribe_status"
fi
if ! grep -Eq '^cloud-transcribe\.job\.passed network=none cues=[1-9][0-9]*$' "$tmp_dir/transcribe.log"; then
  printf '%s\n' 'error: isolated cloud transcription job omitted its completion evidence.' >&2
  exit 1
fi
printf '%s\n' 'cloud-server.transcribe.passed'

set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --pids-limit=64 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=64m \
  --env TMPDIR=/work \
  --mount "type=bind,src=$speech_asset_dir/sample.raw,dst=/fixture/sample.raw,readonly" \
  --mount "type=bind,src=$repo_root/Server/tests/test_prepare_job.py,dst=/driver/container_driver.py,readonly" \
  --workdir / --entrypoint python "$transcribe_image_id" -B /driver/container_driver.py \
  --container-run /fixture/sample.raw 2>&1 | tee "$tmp_dir/prepare.log"
prepare_status="${PIPESTATUS[0]}"
set -e
if [[ "$prepare_status" -ne 0 ]]; then
  printf 'error: isolated cloud preparation job failed status=%s\n' "$prepare_status" >&2
  exit "$prepare_status"
fi
if ! grep -Eq '^cloud-prepare\.job\.passed network=none cues=[1-9][0-9]*$' "$tmp_dir/prepare.log"; then
  printf '%s\n' 'error: isolated cloud preparation job omitted its completion evidence.' >&2
  exit 1
fi
printf '%s\n' 'cloud-server.prepare.passed'

# Cross-platform comparison: the Mac worker answers are compared inside the
# job image against prepare_render's real worker path.
printf '%s\n' 'cloud-prepare.compare.begin network=none'
set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --pids-limit=64 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=128m \
  --env TMPDIR=/work \
  --mount "type=bind,src=$repo_root/Server/tests,dst=/Server/tests,readonly" \
  --mount "type=bind,src=$compare_dir,dst=/compare,readonly" \
  --workdir / --entrypoint python "$transcribe_image_id" -B -m Server.tests.container_prepare \
  --container-compare /compare/manifest.json /compare/answers /compare/fixture.mp3 \
  2>&1 | tee "$tmp_dir/compare.log"
compare_status="${PIPESTATUS[0]}"
set -e
if [[ "$compare_status" -ne 0 ]]; then
  printf 'error: Mac and job image comparison failed status=%s\n' "$compare_status" >&2
  exit "$compare_status"
fi
if ! grep -Eq '^cloud-prepare\.compare\.passed cases=8$' "$tmp_dir/compare.log"; then
  printf '%s\n' 'error: cross-platform comparison omitted its completion evidence.' >&2
  exit 1
fi
if ! grep -Eq '^cloud-prepare\.postroll\.passed removed=[0-9.]+$' "$tmp_dir/compare.log"; then
  printf '%s\n' 'error: the final ad break check omitted its completion evidence.' >&2
  exit 1
fi
printf '%s\n' 'cloud-server.compare.passed'

# Media shims in the job image: real duration decoding and refusals.
printf '%s\n' 'cloud-media-shims.image.begin network=none'
set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --pids-limit=64 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=64m \
  --env TMPDIR=/work \
  --mount "type=bind,src=$repo_root/Server/tests/test_media_shims.py,dst=/driver/media_driver.py,readonly" \
  --workdir / --entrypoint python "$transcribe_image_id" -B /driver/media_driver.py --container-run \
  2>&1 | tee "$tmp_dir/media-shims.log"
shims_status="${PIPESTATUS[0]}"
set -e
if [[ "$shims_status" -ne 0 ]]; then
  printf 'error: media shim container check failed status=%s\n' "$shims_status" >&2
  exit "$shims_status"
fi
if ! grep -Eq '^cloud-media-shims\.passed duration=[0-9.]+ decoded=[0-9.]+$' "$tmp_dir/media-shims.log"; then
  printf '%s\n' 'error: media shim check omitted its completion evidence.' >&2
  exit 1
fi
printf '%s\n' 'cloud-server.media-shims.passed'
}
(( large_only )) || check_job_image

# Large-file check: 128 kbit/s stereo with a pause every 50 seconds, 4 GiB memory
# limit, 1.5 GB tmpfs counted in it. The four-hour request limit took 13 minutes
# under emulation, so this is a little shorter. Expect about 12 minutes.
# The result is reused while nothing it reads has changed: every file staged into the image
# (code, model, wheels), the driver modules, this script, ffmpeg and Docker.
# WILTED_CLOUD_LARGE_FRESH=1 always runs it. WILTED_CLOUD_LARGE_LATER=1 leaves a needed run
# to the caller: `make validate` runs it with --large-only beside the app tests.
large_key="$(python3 "$repo_root/scripts/reusable-check.py" key \
  --value "ffmpeg=$(ffmpeg -version 2>/dev/null | head -1)" \
  --value "containers=$(DOCKER_HOST="$docker_endpoint" bash "$repo_root/scripts/lib/container-runtime-id.sh")" \
  "$transcribe_context" "$repo_root/Server/tests" "${BASH_SOURCE[0]}" "$repo_root/scripts/reusable-check.py")" || large_key=""
if [[ "${WILTED_CLOUD_LARGE_FRESH:-0}" != 1 && -n "$large_key" ]] &&
  python3 "$repo_root/scripts/reusable-check.py" fresh cloud-large "$large_key"; then
  printf 'cloud-server.large.reused key=%s\n' "$large_key"
elif [[ "$large_only" == 0 && "${WILTED_CLOUD_LARGE_LATER:-0}" == 1 ]]; then
  printf '%s\n' 'cloud-server.large.later'
else
large_started="$SECONDS"
large_seconds=13000
large_fixture="$tmp_dir/large.mp3"
printf 'cloud-prepare.large.fixture.begin seconds=%s\n' "$large_seconds"
if ! ffmpeg -y -hide_banner -loglevel error \
  -f lavfi -i "sine=frequency=330:sample_rate=44100:duration=$large_seconds" \
  -af "volume=0:enable='lt(mod(t,50),2)'" -ac 2 -c:a libmp3lame -b:a 128k "$large_fixture"; then
  printf '%s\n' 'error: could not generate the large MP3 fixture with host ffmpeg.' >&2
  exit 4
fi
large_size="$(wc -c < "$large_fixture" | tr -d '[:space:]')"
printf 'cloud-prepare.large.fixture.ready bytes=%s\n' "$large_size"
if (( large_size < 200000000 || large_size > 250000000 )); then
  printf '%s\n' 'error: the large MP3 fixture is not 200 to 250 MB.' >&2
  exit 1
fi
printf '%s\n' 'cloud-prepare.large.begin network=none memory=4g tmpfs=1536m'
set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --cpus=2 --memory=4g --memory-swap=4g --pids-limit=128 \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=1536m \
  --env TMPDIR=/work \
  --mount "type=bind,src=$large_fixture,dst=/fixture/large.mp3,readonly" \
  --mount "type=bind,src=$repo_root/Server/tests,dst=/Server/tests,readonly" \
  --workdir / --entrypoint python "$transcribe_image_id" -B -m Server.tests.container_prepare \
  --container-large /fixture/large.mp3 "$large_seconds" \
  2>&1 | tee "$tmp_dir/large.log"
large_status="${PIPESTATUS[0]}"
set -e
if [[ "$large_status" -ne 0 ]]; then
  printf 'error: large prepare container check failed status=%s\n' "$large_status" >&2
  exit "$large_status"
fi
if ! grep -Eq '^cloud-prepare\.large\.passed bytes=[0-9]+ seconds=13000 keeps=[0-9]+ elapsed_seconds=[0-9]+ peak_memory_bytes=[0-9]+$' "$tmp_dir/large.log"; then
  printf '%s\n' 'error: large prepare check omitted its completion evidence.' >&2
  exit 1
fi
printf '%s\n' 'cloud-server.large.passed'
  [[ -z "$large_key" ]] || python3 "$repo_root/scripts/reusable-check.py" record cloud-large "$large_key" ||
    printf '%s\n' 'cloud-server.large.record-failed (the check itself passed)' >&2
  python3 "$repo_root/scripts/gate-timings.py" record cloud-large "$((SECONDS - large_started))" || true
fi

printf '%s\n' 'cloud-server.container.passed'
