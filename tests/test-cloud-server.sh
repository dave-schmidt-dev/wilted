#!/bin/bash
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016"
wheel_dir="$repo_root/.build/cloud-server/wheels"
preflight_only=0
preflight_endpoint_only=0
verified_endpoint=""
verified_platform=""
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

  if [[ ! -d "$wheel_dir" || -L "$wheel_dir" ]]; then
    printf '%s\n' 'error: pinned cloud test wheels are missing; run `make prepare-cloud-runtime` explicitly when dependency downloads are permitted.' >&2
    return 4
  fi
  local checksum_tool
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
  done <<'WHEELS'
cffi-2.0.0-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.whl|219572|3e17ed538242334bf70832644a32a7aae3d83b57567f9fd60a26257e992b79ba
cryptography-50.0.2-cp311-abi3-manylinux_2_28_x86_64.whl|4753050|4061c0079120205fb760c58acab6443e217307dcf05e3702cf970e0689972856
pycparser-3.0-py3-none-any.whl|48172|b727414169a36b7d524c1c3e31839a521725078d7b2ff038656844266160a992
WHEELS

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
if [[ "$preflight_only" == 1 ]]; then exit 0; fi

# The preflight rejects nonlocal contexts and pins every subsequent command to
# the same local Unix socket, even if Docker environment settings change.
docker_endpoint="$verified_endpoint"
unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH

source "$repo_root/scripts/lib/test-temp-state.sh"
tmp_dir="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/cloud-server.XXXXXX")"; trap 'rm -rf "$tmp_dir"' EXIT
wilted_temp_mark_owned "$tmp_dir"
printf 'cloud-server.container.begin image=%s platform=%s network=none\n' "$image" "$verified_platform"
set +e
docker --host "$docker_endpoint" run --rm --pull=never --platform linux/amd64 --network none --read-only \
  --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /work:rw,exec,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=128m \
  --env PYTHONDONTWRITEBYTECODE=1 --env TMPDIR=/work \
  --mount "type=bind,src=$repo_root/Server,dst=/Server,readonly" \
  --mount "type=bind,src=$repo_root/contracts/fixtures/cloud-parity.json,dst=/contracts/fixtures/cloud-parity.json,readonly" \
  --mount "type=bind,src=$repo_root/.build/cloud-server/wheels,dst=/wheels,readonly" \
  --workdir / "$image" \
  python -I -B /Server/bootstrap.py --unittest 2>&1 | tee "$tmp_dir/unittest.log"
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
printf '%s\n' 'cloud-server.container.passed'
