# Sourced by tests/test-native-gate.sh; a helper library, not a test entrypoint.
wilted_mac_test_parent_selftest "$tmp_dir" "$gate"
cleanup_proof="$(wilted_mac_test_host_cleanup_selftest "$tmp_dir" "$repo_root")"
assert_block_contains 'owned-host-matched=1' "$cleanup_proof"
assert_block_contains 'foreign-peer-preserved=1' "$cleanup_proof"
assert_block_contains 'gate-owned-host-quit=1' "$cleanup_proof"
assert_block_contains 'peer-gate-host-preserved=1' "$cleanup_proof"

# shellcheck source=../scripts/lib/native-gate-capability-contract.sh
source "$repo_root/scripts/lib/native-gate-capability-contract.sh"

assert_capability_source_contract

# A leg function that is defined but never invoked is invisible: the macOS UI
# leg was dropped from the run list in 040e7b8 while `leg_macos_ui_tests` stayed
# in the file, so for two days nothing drove the real Mac window and a window
# composition the owner rejected on sight cleared a green gate. Assert the leg
# is executed, not merely present, and pin its launch ledger contract.
assert_macos_ui_leg_is_executed() {
  local legs
  legs="$(bash "$gate" --list-legs)"
  local expected
  expected="$(printf '%s\n' xcodegen-reproducible wiltedkit-tests cloudsync-tests playback-tests wiltedproducer-tests \
    macos-unit-tests ios-unit-tests ios27-appintents-tests macos-ui-tests ios-pixel-snapshot-tests)"
  [[ "$legs" == "$expected" ]] || { printf 'unexpected default gate legs:\n%s\n' "$legs" >&2; return 1; }
  # One launch per run: every journey shares the app, and the gate counts launches.
  local ledger="$tmp_dir/ui-launches.jsonl" report="$tmp_dir/ui-launches.out"
  printf '%s\n' '{"event":"launch"}' '{"event":"switch"}' '{"event":"switch"}' >"$ledger"
  wilted_mac_ui_report_launches "$ledger" >"$report" 2>&1 || { printf 'assertion failed: %s\n' 'one launch must pass the launch count' >&2; exit 1; }
  assert_contains 'native.macos-ui.app-launches count=1 switches=2' "$report"
  [[ ! -e "$ledger" ]] || { printf 'assertion failed: %s\n' 'the launch count must remove its ledger' >&2; exit 1; }
  printf '%s\n' '{"event":"launch"}' '{"event":"launch"}' >"$ledger"
  ! wilted_mac_ui_report_launches "$ledger" >"$report" 2>&1 || { printf 'assertion failed: %s\n' 'a second launch must fail the launch count' >&2; exit 1; }
  assert_contains 'launched the app 2 times' "$report"
  ! wilted_mac_ui_report_launches "$ledger" >"$report" 2>&1 || { printf 'assertion failed: %s\n' 'an absent ledger must fail the launch count' >&2; exit 1; }
  assert_contains 'count=unknown ledger=absent' "$report"
  printf '%s\n' '{"event":"switch"}' >"$ledger"
  ! wilted_mac_ui_report_launches "$ledger" >"$report" 2>&1 || { printf 'assertion failed: %s\n' 'zero launches must fail the launch count' >&2; exit 1; }
  assert_contains 'count=0 switches=1' "$report"
}

assert_macos_ui_leg_is_executed

# Security: test products must stay signed; the gate may never switch signing off.
if rg -q 'CODE_SIGNING_(ALLOWED|REQUIRED)=NO' "$gate" "$native_gate_xcode"; then
  printf '%s\n' 'assertion failed: native gate disables code signing' >&2; exit 1
fi

assert_private_simulator_contract() {
  assert_contains 'scripts/select-ios-simulator.py' "$native_gate_simulator"
  assert_contains "name = 'wilted-persistent-'" "$native_gate_simulator"
  assert_contains 'boot_owned = True' "$native_gate_simulator"
  assert_contains "if boot_owned and udid:" "$native_gate_simulator"
  assert_absent "'delete', udid" "$native_gate_simulator"
  assert_contains 'gate_sweep wilted' "$gate"
  assert_contains 'gate_ui_test_lock --label persistent-tests --simulator-udid' "$native_gate_simulator"
  assert_contains 'gate_ui_test_lock --label "$label"' "$gate"
  assert_contains 'python3 "$build_with_cache" run xcode "$cache_key" -- xcodebuild test-without-building' "$gate"
}

assert_private_simulator_contract

assert_ios27_appintents_gate_contract() {
  local ios27="$repo_root/scripts/lib/native-gate-ios27.sh"
  assert_contains 'gate_sim_create wilted ios27-appintents' "$ios27"
  assert_contains 'gate_ui_test_lock --label' "$native_gate_xcode"
  assert_contains 'xcrun simctl boot "$udid"' "$native_gate_xcode"
  assert_contains 'simctl_gate_lib.sh' "$gate"
}

assert_ios27_appintents_gate_contract
