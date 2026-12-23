#!/bin/bash
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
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
verified_endpoint=""
verified_platform=""
checksum_tool=""
auth_wheel_names=()
speech_wheel_names=()
if [[ $# -gt 1 ]]; then
  printf '%s\n' 'usage: tests/test-cloud-server.sh [--preflight-only|--preflight-endpoint]' >&2
  exit 64
fi
if [[ "${1:-}" == "--preflight-only" ]]; then preflight_only=1
elif [[ "${1:-}" == "--preflight-endpoint" ]]; then preflight_endpoint_only=1
elif [[ $# -eq 1 ]]; then
  printf '%s\n' 'usage: tests/test-cloud-server.sh [--preflight-only|--preflight-endpoint]' >&2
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
    Server/Dockerfile.transcribe) ;;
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

# Cloud transcription job image: built offline from the pinned wheels and model,
# then its entrypoint module runs on the synthetic fixture against a loopback
# fake GCS inside a container that has no network.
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
stage_asset_files "$speech_wheel_dir" "$transcribe_context/speech-wheels" "${speech_wheel_names[@]}"
stage_asset_files "$speech_asset_dir/model" "$transcribe_context/model" \
  tokens.txt encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx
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

printf '%s\n' 'cloud-server.container.passed'
