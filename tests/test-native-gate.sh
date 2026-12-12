#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gate="$repo_root/scripts/test-gate.sh"
native_gate_validation="$repo_root/scripts/lib/native-gate-validation.sh"
native_gate_xcode="$repo_root/scripts/lib/native-gate-xcode.sh"
native_gate_simulator="$repo_root/scripts/lib/native-gate-simulator.sh"
# shellcheck source=../scripts/lib/mac-test-parent.sh
source "$repo_root/scripts/lib/mac-test-parent.sh"
# shellcheck source=../scripts/lib/temp-sweep.sh
source "$repo_root/scripts/lib/temp-sweep.sh"
wilted_sweep_stale_temp_dirs
# shellcheck source=../scripts/lib/test-temp-state.sh
source "$repo_root/scripts/lib/test-temp-state.sh"
tmp_dir="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-native-gate-meta.XXXXXX")"; wilted_temp_mark_owned "$tmp_dir"
cleanup_native_gate_meta() {
  local exit_status=$? cleanup_status
  trap - EXIT
  wait 2>/dev/null || true
  rm -rf "$tmp_dir" || {
    cleanup_status=$?
    (( exit_status != 0 )) || exit_status=$cleanup_status
  }
  exit "$exit_status"
}
trap cleanup_native_gate_meta EXIT

load_xctest_count_parser() {
  local native_self_test=0
  source "$native_gate_validation"
}
load_xctest_count_parser
assert_xctest_count() {
  local fixture="$1" expected="$2" reported
  reported="$(parse_xctest_output_count "$tmp_dir/$fixture.log")"
  [[ "$reported" == "$expected" ]] || {
    printf 'assertion failed: XCTest count fixture=%s reported=%s expected=%s\n' \
      "$fixture" "$reported" "$expected" >&2
    exit 1
  }
}

# Aggregate each bundle's outer XCTest total once, plus every Swift Testing product.
cat >"$tmp_dir/wiltedkit-count.log" <<'XCTEST'
Test Suite 'WiltedDomainTests.xctest' passed.
Executed 30 tests, with 0 failures.
Test Suite 'All tests' passed.
Executed 0 tests, with 0 failures.
􁁛 Test run with 30 tests in 3 suites passed.
Test Suite 'WiltedKitTests.xctest' passed.
Executed 75 tests, with 0 failures.
Test Suite 'All tests' passed.
Executed 75 tests, with 0 failures.
􁁛 Test run with 1 test in 1 suite passed.
Test Suite 'WiltedLibraryTests.xctest' passed.
Executed 524 tests, with 0 failures.
Test Suite 'All tests' passed.
Executed 524 tests, with 0 failures.
􁁛 Test run with 37 tests in 3 suites passed.
Test Suite 'WiltedWeatherTests.xctest' passed.
Executed 0 tests, with 0 failures.
Test Suite 'All tests' passed.
Executed 0 tests, with 0 failures.
􁁛 Test run with 0 tests in 0 suites passed.
XCTEST
assert_xctest_count wiltedkit-count 667

cat >"$tmp_dir/cloudsync-count.log" <<'XCTEST'
Test Suite 'WiltedCloudKitTests.xctest' passed.
Executed 2 tests, with 0 failures.
Test Suite 'All tests' passed.
Executed 2 tests, with 0 failures.
􁁛 Test run with 8 tests in 1 suite passed.
Test Suite 'WiltedCloudKitLibraryTests.xctest' passed.
Executed 247 tests, with 0 failures.
Test Suite 'All tests' passed.
Executed 247 tests, with 0 failures.
􁁛 Test run with 0 tests in 0 suites passed.
XCTEST
assert_xctest_count cloudsync-count 257

cat >"$tmp_dir/singular-xctest-count.log" <<'XCTEST'
Test Suite 'All tests' passed.
Executed 1 test, with 0 failures.
XCTEST
assert_xctest_count singular-xctest-count 1

cat >"$tmp_dir/zero-xctest-count.log" <<'XCTEST'
Test Suite 'All tests' passed.
Executed 0 tests, with 0 failures.
􁁛 Test run with 0 tests in 0 suites passed.
XCTEST
assert_xctest_count zero-xctest-count 0

# With no All tests suite, use the final aggregate rather than summing nested totals.
cat >"$tmp_dir/legacy-xctest-count.log" <<'XCTEST'
Executed 20 tests, with 0 failures.
Executed 8 tests, with 0 failures.
Test run with 1 test in 1 suite passed.
XCTEST
assert_xctest_count legacy-xctest-count 9

cat >"$tmp_dir/case-fallback-count.log" <<'XCTEST'
Test Case '-[FixtureTests testPasses]' passed (0.001 seconds).
Test Case '-[FixtureTests testFails]' failed (0.001 seconds).
Test Case '-[FixtureTests testSkips]' skipped (0.001 seconds).
XCTEST
assert_xctest_count case-fallback-count 3
printf '%s\n' 'native.xctest-count-aggregation.passed wiltedkit=667 cloudsync=257 zero=0 fallback=9,3'

run_case() {
  local label="$1"
  local output="$2"
  local case_tmp="$tmp_dir/$label-parent"
  shift 2
  mkdir -p "$case_tmp"
  set +e
  # Every pre-existing case asserts against a gate that RUNS the macOS UI leg.
  # The leg now defers unless opted in, so opt in here; the deferral path has
  # its own dedicated cases below, which re-override this to 0.
  #
  # A passing macOS UI leg also clears the retained
  # failure bundle. Without a per-case diagnostics directory that clear lands
  # on the repository's own `.logs/native-gate-diagnostics`, so running the
  # headless gate destroyed the evidence the previous `make native-ui` kept.
  # Cases that need their own directory pass it in "$@", which wins over this.
  env TMPDIR="$case_tmp" NATIVE_SELF_TEST=1 WILTED_MAC_UI=1 \
    WILTED_MAC_UI_FAILURE_DIAGNOSTICS_DIR="$tmp_dir/diagnostics/$label" \
    "$@" >"$output" 2>&1
  local result=$?
  set -e
  printf 'meta-test[%s] status=%s\n' "$label" "$result" >&2
  printf '%s\n' "$result"
}
assert_contains() {
  local needle="$1"
  local file="$2"
  grep -Fq -- "$needle" "$file" || {
    printf 'assertion failed: missing %s\n' "$needle" >&2
    cat "$file" >&2
    exit 1
  }
}

assert_absent() {
  ! grep -Fq -- "$1" "$2" || { printf 'assertion failed: unexpected %s\n' "$1" >&2; exit 1; }
}

assert_validation_contains() {
  grep -Fq -- "$1" "$native_gate_validation" || assert_contains "$1" "$repo_root/scripts/lib/native-gate-mac-snapshots.sh"
}

assert_block_contains() {
  local needle="$1"
  local block="$2"
  [[ "$block" == *"$needle"* ]] || {
    printf 'assertion failed: missing %s\n' "$needle" >&2
    printf '%s\n' "$block" >&2
    exit 1
  }
}

# A gate copy cut off right after one of its EXIT traps and ending in a parse
# error must fail. Bash leaves $? at 0 for a parse error, so a trap that only
# returned $? let an edit made during a run turn a failed leg into a pass.
truncated_gate_status() {
  local source="$1" stop="$2" fixture="$3" helper copy
  mkdir -p "$fixture/scripts" "$fixture/scratch"
  ln -s "$repo_root/scripts/lib" "$fixture/scripts/lib"
  for helper in run-bounded.py check-temp-leaks.py build-with-cache.py; do
    ln -s "$repo_root/scripts/$helper" "$fixture/scripts/$helper"
  done
  copy="$fixture/scripts/$(basename "$source")"
  awk -v stop="$stop" '{ print } $0 == stop { exit }' "$source" >"$copy"
  grep -Fxq -- "$stop" "$copy" || { printf 'truncation line missing: %s\n' "$stop" >&2; exit 1; }
  printf '%s\n' 'echo "unterminated' >>"$copy"
  set +e
  env TMPDIR="$fixture/scratch" bash "$copy" >"$fixture/output.log" 2>&1
  local result=$?
  set -e
  printf '%s\n' "$result"
}

check_truncated_gates() {
  local truncation fixture truncated_status
  for truncation in "${truncations[@]}"; do
    fixture="$tmp_dir/truncated-${truncation##*|}"
    truncated_status="$(cat "$fixture.status")"
    [[ "$truncated_status" -ne 0 ]] || { cat "$fixture/output.log" >&2; printf 'a truncated gate passed\n' >&2; exit 1; }
    assert_contains "native.error stopped ${truncation##*|}" "$fixture/output.log"
  done
}

# The retained failure bundle is the only record of why a macOS UI journey
# failed, and it is written by a run that cannot be repeated cheaply. Prove the
# meta-test leaves it alone rather than trusting the override above.
real_diagnostics="$repo_root/.logs/native-gate-diagnostics"
real_bundle="$real_diagnostics/macos-ui-tests.xcresult"
retained_bundle_before=absent
if [[ -e "$real_bundle" ]]; then
  retained_bundle_before=present
fi

# Every gate run below is independent (own TMPDIR, own diagnostics directory, own
# log), so they all start now in the background and overlap with each other and
# with the static contract checks. Their verdicts are read and asserted in the
# original order after `wait`; a status file stands in for run_case's stdout.
launch_case() {
  local label="$1"
  shift
  ( run_case "$label" "$tmp_dir/$label.log" "$@" >"$tmp_dir/$label.status" ) &
}
launch_gate() { launch_case "$1" env "${@:2}" bash "$gate"; }

truncations=("trap 'cleanup_initialization; exit 129' HUP|during initialization" "trap 'cleanup; exit 129' HUP|before its verdict")
for truncation in "${truncations[@]}"; do
  ( truncated_gate_status "$gate" "${truncation%%|*}" "$tmp_dir/truncated-${truncation##*|}" \
      >"$tmp_dir/truncated-${truncation##*|}.status" ) &
done

success_diagnostics="$tmp_dir/success-diagnostics"
mkdir -p "$success_diagnostics/macos-ui-tests.xcresult"
printf '%s\n' stale >"$success_diagnostics/macos-ui-tests.xcresult/stale"
launch_gate success WILTED_MAC_UI=1 WILTED_MAC_UI_FAILURE_DIAGNOSTICS_DIR="$success_diagnostics"
launch_gate unit-zero-and-mvp-missing NATIVE_FORCE_ZERO_TEST_LEG=ios-unit-tests \
  NATIVE_FORCE_FAIL_LEG=macos-unit-tests NATIVE_FORCE_MISSING_IOS_MVP_JOURNEY=1
launch_gate appintents-zero-and-ui-summary NATIVE_FORCE_ZERO_TEST_LEG=ios27-appintents-tests \
  NATIVE_FORCE_FAIL_LEG=cloudsync-tests NATIVE_FORCE_FAILED_RESULT_SUMMARY_LEG=macos-ui-tests
launch_gate pixel-zero-and-playback-failure NATIVE_FORCE_ZERO_TEST_LEG=ios-pixel-snapshot-tests \
  NATIVE_FORCE_FAIL_LEG=playback-tests
launch_gate producer-zero-and-ui-failure NATIVE_FORCE_ZERO_TEST_LEG=wiltedproducer-tests \
  NATIVE_FORCE_FAIL_LEG=macos-ui-tests
launch_gate cloudsync-zero-and-producer-failure NATIVE_FORCE_ZERO_TEST_LEG=cloudsync-tests \
  NATIVE_FORCE_FAIL_LEG=wiltedproducer-tests
launch_gate mac-ui-zero NATIVE_FORCE_ZERO_TEST_LEG=macos-ui-tests
for snapshot_failure in missing zero malformed; do
  launch_gate "snapshot-$snapshot_failure" NATIVE_FORCE_SNAPSHOT_BASELINE="$snapshot_failure" \
    WILTED_GATE_LEGS=ios-pixel-snapshot-tests
done
launch_gate mac-ui-deferred WILTED_MAC_UI=0 \
  WILTED_MAC_UI_FAILURE_DIAGNOSTICS_DIR="$tmp_dir/mac-ui-deferred-diagnostics"
launch_gate mac-ui-locked WILTED_MAC_UI=1 NATIVE_FORCE_SCREEN_LOCKED=1

source "$repo_root/tests/lib/native-gate-static-contracts.sh"

ui_wait_helper="$(sed -n '/^wait_macos_ui_supervisor()/,/^}/p' "$gate")"
set +e; bash -c 'eval "$1"; WILTED_UI_LOCK_PID_FILE=fixture; wilted_wait_active_supervisor() { return 42; }; wait_macos_ui_supervisor; status=$?; [[ -z "$WILTED_UI_LOCK_PID_FILE" ]] || exit 99; exit "$status"' _ "$ui_wait_helper"
ui_wait_status=$?; set -e
[[ "$ui_wait_status" -eq 42 ]] || { printf 'assertion failed: UI supervisor status was masked (%s)\n' "$ui_wait_status" >&2; exit 1; }


wait
check_truncated_gates

# Opted in: the leg actually runs, the summary claims no deferral, and a prior
# failure bundle for a leg that now passes is cleared. One run observes all of it.
success_log="$tmp_dir/success.log"
success_status="$(cat "$tmp_dir/success.status")"
[[ "$success_status" -eq 0 ]] || { cat "$success_log" >&2; exit 1; }
assert_contains 'native.passed count=10' "$success_log"
assert_contains 'native.tests label=macos-unit-tests reported=30' "$success_log"
assert_contains 'native.tests label=ios27-appintents-tests reported=3' "$success_log"
assert_contains 'native.tests label=macos-ui-tests reported=' "$success_log"
assert_contains 'native.tests label=ios-pixel-snapshot-tests reported=14' "$success_log"
for package_leg in wiltedkit-tests cloudsync-tests playback-tests wiltedproducer-tests; do
  assert_contains "native.tests label=$package_leg reported=3 evidence=xctest" "$success_log"
done
assert_contains 'native.leg.start name=macos-ui-tests' "$success_log"
assert_contains 'native.leg.complete name=macos-ui-tests status=0' "$success_log"
if grep -Fq 'native.leg.deferred' "$success_log"; then
  printf '%s\n' 'assertion failed: opted-in run still deferred the macOS UI leg' >&2
  cat "$success_log" >&2
  exit 1
fi
[[ ! -e "$success_diagnostics/macos-ui-tests.xcresult" ]] || {
  printf '%s\n' 'assertion failed: successful Mac UI run retained failure evidence' >&2
  exit 1
}

# Forced failures, zero-test results and the other fail-closed switches are
# independent per leg, so one gate run observes several at once. A switch takes
# one leg each (the fail and zero switches hold a single leg name), the verdict
# must count exactly the forced legs, and every leg's own evidence is asserted
# by name.
run_failing_case() {
  local label="$1" failed_count="$2"
  failing_log="$tmp_dir/$label.log"
  failing_diagnostics="$tmp_dir/diagnostics/$label"
  local failing_status
  failing_status="$(cat "$tmp_dir/$label.status")"
  [[ "$failing_status" -ne 0 ]] || { cat "$failing_log" >&2; exit 1; }
  assert_contains "native.failed count=$failed_count" "$failing_log"
}
assert_leg_forced_failure() {
  assert_contains "native.leg.complete name=$1 status=1" "$failing_log"
  assert_contains 'forced_self_test_failure' "$failing_log"
}
assert_result_bundle_zero() {
  assert_contains "native.zero-tests label=$1 reported=0 result_bundle=" "$failing_log"
}
assert_xctest_zero() {
  assert_contains "native.zero-tests label=$1 reported=0 xctest=" "$failing_log"
}

# iOS unit zero tests, a forced macOS unit failure, and the missing MVP journey.
run_failing_case unit-zero-and-mvp-missing 3
assert_result_bundle_zero ios-unit-tests
assert_leg_forced_failure macos-unit-tests
assert_contains 'native.insufficient-tests label=ios-pixel-snapshot-tests reported=13 expected_minimum=14' "$failing_log"

# App Intents zero tests, a forced CloudSync failure, and a failed macOS UI result summary.
run_failing_case appintents-zero-and-ui-summary 3
assert_result_bundle_zero ios27-appintents-tests
assert_leg_forced_failure cloudsync-tests
assert_contains 'native.result-summary-failed label=macos-ui-tests' "$failing_log"
[[ -f "$failing_diagnostics/macos-ui-tests.xcresult/self-test-evidence" ]] || { cat "$failing_log" >&2; exit 1; }

# Pixel zero tests and a forced Playback failure.
run_failing_case pixel-zero-and-playback-failure 2
assert_result_bundle_zero ios-pixel-snapshot-tests
assert_leg_forced_failure playback-tests

# Producer zero tests and a forced macOS UI failure. Deferral must not become a
# way to hide a real failure: the opted-in failure fails the gate and keeps its result bundle.
run_failing_case producer-zero-and-ui-failure 2
assert_xctest_zero wiltedproducer-tests
assert_leg_forced_failure macos-ui-tests
assert_contains 'native.ui-leg.failure-bundle leg=macos-ui-tests path=' "$failing_log"
[[ -f "$failing_diagnostics/macos-ui-tests.xcresult/self-test-evidence" ]] || {
  printf '%s\n' 'assertion failed: failed Mac UI run did not retain its result bundle' >&2
  exit 1
}
assert_contains 'self_test_macos_ui_failure_evidence' \
  "$failing_diagnostics/macos-ui-tests.xcresult/self-test-evidence"

# CloudSync zero tests and a forced Producer failure.
run_failing_case cloudsync-zero-and-producer-failure 2
assert_xctest_zero cloudsync-tests
assert_leg_forced_failure wiltedproducer-tests

# A zero-test result is a failed UI leg even when xcodebuild itself exited 0,
# and its result bundle is equally necessary for diagnosis.
run_failing_case mac-ui-zero 1
assert_result_bundle_zero macos-ui-tests
assert_contains 'native.ui-leg.failure-bundle leg=macos-ui-tests path=' "$failing_log"
assert_contains 'self_test_macos_ui_zero_test_evidence' \
  "$failing_diagnostics/macos-ui-tests.xcresult/self-test-evidence"

# The baseline check runs before any leg, so one narrowed leg is enough to reach it.
for snapshot_failure in missing zero malformed; do
  snapshot_log="$tmp_dir/snapshot-$snapshot_failure.log"
  snapshot_status="$(cat "$tmp_dir/snapshot-$snapshot_failure.status")"
  [[ "$snapshot_status" -ne 0 ]] || { cat "$snapshot_log" >&2; exit 1; }
  assert_contains 'native.error' "$snapshot_log"
done

# The macOS UI leg drives real HID events through WindowServer and cannot run
# headless, so it defers unless explicitly opted into. The danger of any skip
# mechanism is that a skipped leg reads as a passed leg. These cases exist to
# prove it never does.
assert_deferred_mac_ui_contract() {
  assert_contains 'wilted_mac_ui="${WILTED_MAC_UI:-0}"' "$gate"
  assert_contains 'is_deferred_leg()' "$gate"
  assert_contains '[[ "$1" == "macos-ui-tests" && "$wilted_mac_ui" != "1" ]]' "$gate"
  assert_contains 'native.leg.deferred' "$gate"
  assert_contains 'deferred_leg_names' "$gate"
  assert_contains 'WILTED_MAC_UI_FAILURE_DIAGNOSTICS_DIR' "$gate"
  assert_contains '$repo_root/.logs/native-gate-diagnostics' "$gate"
  assert_contains 'source "$repo_root/scripts/lib/native-gate-validation.sh"' "$gate"
  assert_validation_contains 'retain_ui_failure_bundle'
  assert_validation_contains 'clear_ui_failure_bundle'
  # The Makefile must keep an opt-in route, or the leg becomes unreachable
  # rather than deferred.
  assert_contains 'bash scripts/verify-once-gate.sh ui-verify' "$repo_root/Makefile"
  assert_contains 'WILTED_MAC_UI=1 caffeinate -disu bash scripts/test-gate.sh' "$repo_root/scripts/verify-once-gate.sh"
}
assert_deferred_mac_ui_contract

# Default: the leg defers, says so by name, and the summary carries the debt.
mac_ui_deferred_log="$tmp_dir/mac-ui-deferred.log"
mac_ui_deferred_diagnostics="$tmp_dir/mac-ui-deferred-diagnostics"
mac_ui_deferred_status="$(cat "$tmp_dir/mac-ui-deferred.status")"
[[ "$mac_ui_deferred_status" -eq 0 ]] || { cat "$mac_ui_deferred_log" >&2; exit 1; }
assert_contains 'native.leg.deferred name=macos-ui-tests' "$mac_ui_deferred_log"
assert_contains 'native.deferred count=1 legs=macos-ui-tests' "$mac_ui_deferred_log"
# A deferred run must never emit the unqualified pass line, because that is the
# line a human or a script reads as "every leg ran".
assert_contains 'native.passed count=9 deferred=1' "$mac_ui_deferred_log"
if grep -Eq 'native\.passed count=[0-9]+$' "$mac_ui_deferred_log"; then
  printf '%s\n' 'assertion failed: deferred run emitted an unqualified native.passed line' >&2
  cat "$mac_ui_deferred_log" >&2
  exit 1
fi
# A deferred leg is not a completed leg.
if grep -Fq 'native.leg.complete name=macos-ui-tests' "$mac_ui_deferred_log"; then
  printf '%s\n' 'assertion failed: deferred macOS UI leg reported completion' >&2
  cat "$mac_ui_deferred_log" >&2
  exit 1
fi
[[ ! -e "$mac_ui_deferred_diagnostics/macos-ui-tests.xcresult" ]] || {
  printf '%s\n' 'assertion failed: deferred Mac UI run retained failure evidence' >&2
  exit 1
}

# A locked screen makes every UI journey fail its activation timeout, which
# reads as a broken application. The leg must say so before it spends twenty
# minutes proving it.
mac_ui_locked_log="$tmp_dir/mac-ui-locked.log"
mac_ui_locked_status="$(cat "$tmp_dir/mac-ui-locked.status")"
[[ "$mac_ui_locked_status" -ne 0 ]] || { cat "$mac_ui_locked_log" >&2; exit 1; }
assert_contains 'native.macos-ui.screen-locked' "$mac_ui_locked_log"
assert_contains 'cannot activate an application while the screen is locked' "$mac_ui_locked_log"
if rg -q 'Testing started' "$mac_ui_locked_log"; then
  printf '%s\n' 'assertion failed: the locked-screen leg still started xcodebuild' >&2
  exit 1
fi

retained_bundle_after=absent
if [[ -e "$real_bundle" ]]; then
  retained_bundle_after=present
fi
if [[ "$retained_bundle_before" != "$retained_bundle_after" ]]; then
  printf '%s\n' \
    "assertion failed: the meta-test changed $real_bundle from $retained_bundle_before to $retained_bundle_after" >&2
  exit 1
fi

printf '%s\n' 'native gate aggregate meta-test passed (ten gate legs; the macOS UI leg defers unless WILTED_MAC_UI=1 and its deferral is fail-loud; forced and zero-test failures are fail-closed; the retained failure bundle is untouched)'
