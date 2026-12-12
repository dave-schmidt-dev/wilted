#!/bin/bash
set -euo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
schema="$root_dir/contracts/domain/schema.json"
fixtures="$root_dir/contracts/fixtures"
source "$root_dir/scripts/lib/test-temp-state.sh"
tmp_dir="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-domain-contract.XXXXXX")"; wilted_temp_mark_owned "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT

domain_validator="$tmp_dir/validate-domain-contract"
bash "$root_dir/scripts/build-contract-validator.sh" "$root_dir/scripts/validate-domain-contract.swift" "$domain_validator"

# The executable fixture gate is its own leg (scripts/phase0-legs.list), so it is not re-run here.
domain_report="$("$domain_validator" "$schema" "$fixtures")"
printf '%s\n' "$domain_report"
expected_fixture_count="$(find "$fixtures" -type f -name '*.json' | wc -l | tr -d '[:space:]')"
if ! grep -Fqx "Validated domain schema and $expected_fixture_count fixture cases" <<<"$domain_report"; then
    echo "error: domain validator summary omitted the checked cloud-parity fixture" >&2
    exit 1
fi

# The required cloud parity vector cannot be silently dropped.
missing_cloud_fixtures="$tmp_dir/missing-cloud-fixtures"
cp -R "$fixtures" "$missing_cloud_fixtures"
rm "$missing_cloud_fixtures/cloud-parity.json"
if "$domain_validator" "$schema" "$missing_cloud_fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted missing cloud-parity.json" >&2
    exit 1
fi
echo "PASS negative mutation: required cloud parity fixture enforced"

# Unknown operations are contractual errors and must fail closed.
cp -R "$fixtures" "$tmp_dir/fixtures"
mutated="$tmp_dir/fixtures/01-publish-decode.json"
sed -i.bak 's/"operation": "publishDecode"/"operation": "unknownOperation"/' "$mutated"
rm -f "$mutated.bak"
if "$domain_validator" "$schema" "$tmp_dir/fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted an unknown operation" >&2
    exit 1
fi
echo "PASS negative mutation: unknown operation rejected"

# Unknown fields in a contractual fixture must also fail closed.
cp -R "$fixtures" "$tmp_dir/field-fixtures"
field_mutated="$tmp_dir/field-fixtures/01-publish-decode.json"
sed -i.bak 's/"title": "Alpha"/"title": "Alpha", "unexpectedField": true/' "$field_mutated"
rm -f "$field_mutated.bak"
if "$domain_validator" "$schema" "$tmp_dir/field-fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted an unknown field" >&2
    exit 1
fi
echo "PASS negative mutation: unknown field rejected"

# Readiness cannot be moved back onto an AudioRevision.
readiness_schema="$tmp_dir/readiness-schema.json"
cp "$schema" "$readiness_schema"
sed -i.bak 's/"values": \["ready"\]/"values": ["preparing"]/' "$readiness_schema"
rm -f "$readiness_schema.bak"
if "$domain_validator" "$readiness_schema" "$fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted non-ready revision readiness" >&2
    exit 1
fi
echo "PASS negative mutation: non-ready revision readiness rejected"

# Tagged producer streams must declare exactly one terminal message.
stream_schema="$tmp_dir/stream-schema.json"
cp "$schema" "$stream_schema"
sed -i.bak 's/"terminalCount": "exactlyOne"/"terminalCount": "atMostOne"/g' "$stream_schema"
rm -f "$stream_schema.bak"
if "$domain_validator" "$stream_schema" "$fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted a non-exact terminal count" >&2
    exit 1
fi
echo "PASS negative mutation: exactly-one terminal rule enforced"

# The CloudKit/domain spelling is publishedTime, never publishedAt.
naming_schema="$tmp_dir/naming-schema.json"
cp "$schema" "$naming_schema"
sed -i.bak 's/"publishedTime": {"type"/"publishedAt": {"type"/' "$naming_schema"
rm -f "$naming_schema.bak"
if "$domain_validator" "$naming_schema" "$fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted non-authoritative publishedAt naming" >&2
    exit 1
fi
echo "PASS negative mutation: publishedTime naming enforced"

# Timeout fixtures must retain the terminal timedOut error contract.
timeout_fixtures="$tmp_dir/timeout-fixtures"
cp -R "$fixtures" "$timeout_fixtures"
timeout_mutated="$timeout_fixtures/16-timeout-terminal-error.json"
sed -i.bak 's/"terminalErrorCode": "timedOut"/"terminalErrorCode": "failed"/' "$timeout_mutated"
rm -f "$timeout_mutated.bak"
if "$domain_validator" "$schema" "$timeout_fixtures" >/dev/null 2>&1; then
    echo "error: domain validator accepted a non-timedOut timeout terminal error" >&2
    exit 1
fi
echo "PASS negative mutation: timeout terminal error code enforced"
