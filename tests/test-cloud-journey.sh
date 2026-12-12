#!/bin/bash
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
mode="${1:---preflight-only}"
if [[ $# -gt 1 || ( "$mode" != "--preflight-only" && "$mode" != "--preflight-endpoint" ) ]]; then
  printf '%s\n' 'usage: tests/test-cloud-journey.sh [--preflight-only|--preflight-endpoint]' >&2
  exit 64
fi

if [[ "$mode" == "--preflight-endpoint" ]]; then
  printf '%s\n' 'cloud-journey.preflight.begin' >&2
else
  printf '%s\n' 'cloud-journey.preflight.begin'
fi
set +e
speech_report="$(WILTED_BOUNDED_ENTRY=1 bash "$repo_root/tests/test-cloud-server.sh" --preflight-only 2>&1)"
speech_status=$?
set -e
if [[ "$speech_status" -ne 0 ]]; then
  if [[ -n "$speech_report" ]]; then printf '%s\n' "$speech_report" >&2; fi
  printf 'error: pinned cloud journey runtime preflight failed status=%s\n' "$speech_status" >&2
  exit "$speech_status"
fi
if [[ "$speech_report" != *"cloud-server.preflight.passed speech-assets=verified network=none pulls=disabled"* ]]; then
  if [[ -n "$speech_report" ]]; then printf '%s\n' "$speech_report" >&2; fi
  printf '%s\n' 'error: cloud server preflight omitted the required verified speech-assets result.' >&2
  exit 4
fi

if [[ "$mode" == "--preflight-only" ]]; then
  printf '%s\n' 'cloud-journey.preflight.passed network=none pulls=disabled'
  exit 0
fi

set +e
endpoint="$(WILTED_BOUNDED_ENTRY=1 bash "$repo_root/tests/test-cloud-server.sh" --preflight-endpoint 2>&1)"
endpoint_status=$?
set -e
if [[ "$endpoint_status" -ne 0 ]]; then
  if [[ -n "$endpoint" ]]; then printf '%s\n' "$endpoint" >&2; fi
  printf 'error: local Docker endpoint preflight failed status=%s\n' "$endpoint_status" >&2
  exit "$endpoint_status"
fi
if [[ "$endpoint" != unix:///* || "$endpoint" == *$'\n'* || "$endpoint" == *$'\r'* ]]; then
  if [[ -n "$endpoint" ]]; then printf '%s\n' "$endpoint" >&2; fi
  printf '%s\n' 'error: local Docker endpoint preflight returned invalid output.' >&2
  exit 4
fi
printf '%s\n' "$endpoint"
