#!/usr/bin/env bash
set -euo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
    repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    source "$repo_root/scripts/lib/test-runner.sh"
    wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

# Proves the normal Mac install is the live Development build, and that the
# library publisher is its default engine without any launch-only flag.
#
# Hermetic on purpose: it never builds, never signs, never contacts the
# developer portal or CloudKit, and never launches or installs an app. The
# installer runs against PATH-scoped fakes that record xcodebuild's arguments
# and serve synthetic entitlements, so the audit's refusal is exercised before
# any quit or bundle replacement could happen.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
project="$repo_root/project.yml"
entitlements_file="$repo_root/WiltedMac/WiltedMac.entitlements"
installer="$repo_root/scripts/install-mac-app.sh"
attended="$repo_root/scripts/attended-cloudkit-run.sh"
selection_source="$repo_root/WiltedMac/Sync/WiltedMacLibraryRuntimeSelection.swift"
bootstrap_source="$repo_root/WiltedMac/ViewModel/WiltedMacModel+StoreBootstrap.swift"
sync_source="$repo_root/WiltedMac/ViewModel/WiltedMacModel+LibrarySync.swift"
container='iCloud.com.zerodelta.wilted'
failures=0

fail() {
    printf 'install-contract.fail %s\n' "$*" >&2
    failures=$((failures + 1))
}

pass() { printf 'install-contract.ok %s\n' "$*" >&2; }

source "$repo_root/scripts/lib/test-temp-state.sh"
tmp_root="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-install-contract.XXXXXX")"; wilted_temp_mark_owned "$tmp_root"
test_home="$tmp_root/home"
mkdir -p "$test_home"
test_home="$(cd "$test_home" && pwd -P)"
lock_holder_pid=''
lock_release=''
cleanup() {
    if [[ -n "$lock_holder_pid" ]]; then
        : >"$lock_release"
        wait "$lock_holder_pid" 2>/dev/null || true
    fi
    [[ -d "$tmp_root" ]] && rm -rf "$tmp_root"
}
trap cleanup EXIT

for required in "$project" "$entitlements_file" "$installer" "$attended" \
    "$selection_source" "$bootstrap_source" "$sync_source"; do
    [[ -f "$required" ]] || { fail "missing $required"; exit 1; }
done

# Prints one build configuration's settings block of the WiltedMac target.
# Indentation-scoped rather than a YAML parse, so it needs no Python module.
mac_config() {
    awk -v wanted="$1" '
        /^  [A-Za-z]/ { in_target = ($0 == "  WiltedMac:") ; in_config = 0; next }
        in_target && /^        [A-Za-z]+:$/ {
            name = $1; sub(":", "", name); in_config = (name == wanted); next
        }
        in_target && in_config && /^          / { print }
        in_target && in_config && !/^          / && !/^ *$/ { in_config = 0 }
    ' "$project"
}

expect_setting() {
    local config="$1" setting="$2" label="$3"
    if mac_config "$config" | grep -Fq -- "$setting"; then
        pass "$label"
    else
        fail "$label (missing '$setting' in WiltedMac $config)"
    fi
}

# 1. project.yml: Development is the live, entitled, Apple Development build;
#    Debug compiles no live transport; Release is the separate Production build.
development="$(mac_config Development)"
[[ -n "$development" ]] || fail 'project.yml has no WiltedMac Development configuration'
expect_setting Development 'WILTED_CLOUDKIT_LIVE' 'Development compiles the live CloudKit transport'
expect_setting Development 'CODE_SIGN_ENTITLEMENTS: WiltedMac/WiltedMac.entitlements' \
    'Development carries the Development entitlements'
expect_setting Development 'CODE_SIGN_IDENTITY: "Apple Development"' 'Development signs as Apple Development'
expect_setting Development 'CODE_SIGN_STYLE: Automatic' 'Development uses the cached automatic profile'
expect_setting Development 'DEVELOPMENT_TEAM: 4CJ49V6QHW' 'Development names the team'
if mac_config Debug | grep -Fq 'WILTED_CLOUDKIT_LIVE'; then
    fail 'Debug compiles the live transport; unit tests would default to the publisher'
else
    pass 'Debug compiles no live transport'
fi
expect_setting Debug 'CODE_SIGN_ENTITLEMENTS: ""' 'Debug carries no CloudKit entitlement'
expect_setting Release 'CODE_SIGN_ENTITLEMENTS: WiltedMac/WiltedMacProduction.entitlements' \
    'Release keeps the separate Production entitlements'

# 1b. The product is Wilted.app while the target, scheme and bundle identifier
#     keep their names, so test hosts and existing gate paths still resolve the
#     same targets.
mac_target_block() {
    awk '
        /^  [A-Za-z]/ { in_target = ($0 == "  WiltedMac:") ; next }
        in_target { print }
    ' "$project"
}
target_block="$(mac_target_block)"
[[ -n "$target_block" ]] || fail 'project.yml has no WiltedMac target block'
grep -Fq 'PRODUCT_NAME: Wilted' <<<"$target_block" \
    && pass 'the WiltedMac target produces Wilted.app' \
    || fail 'the WiltedMac target does not set PRODUCT_NAME: Wilted'
grep -Fq 'productName: Wilted' <<<"$target_block" \
    && pass 'XcodeGen productName matches the product for test hosts and schemes' \
    || fail 'XcodeGen productName does not match PRODUCT_NAME; test hosts and UI schemes would name WiltedMac.app'
grep -Fq 'PRODUCT_MODULE_NAME: WiltedMac' <<<"$target_block" \
    && pass 'the Swift module keeps its WiltedMac name for test imports' \
    || fail 'PRODUCT_MODULE_NAME changed; @testable import WiltedMac would stop compiling'
grep -Fq 'PRODUCT_BUNDLE_IDENTIFIER: com.zerodelta.wilted.mac' <<<"$target_block" \
    && pass 'the Mac bundle identifier is unchanged' \
    || fail 'the Mac bundle identifier changed'
grep -Fq 'INFOPLIST_FILE: WiltedMac/Info.plist' <<<"$target_block" \
    && pass 'the Mac target keeps its Info.plist' \
    || fail 'the Mac target no longer names WiltedMac/Info.plist'
grep -Fq '  WiltedMac:' "$project" \
    && pass 'the target keeps the WiltedMac name' || fail 'the target was renamed'
if awk '/^schemes:/ { schemes = 1; next } schemes && /^  [A-Za-z]/ { if ($0 == "  WiltedMac:") found = 1 } END { exit !found }' "$project"; then
    pass 'the WiltedMac scheme is still declared'
else
    fail 'the WiltedMac scheme disappeared'
fi
info_plist="$repo_root/WiltedMac/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info_plist" 2>/dev/null)" == '$(EXECUTABLE_NAME)' ]] \
    && pass 'Info.plist executable metadata follows the product name' \
    || fail 'Info.plist no longer derives CFBundleExecutable from EXECUTABLE_NAME'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$info_plist" 2>/dev/null)" == 'Wilted' ]] \
    && pass 'Info.plist bundle name is Wilted' || fail 'Info.plist CFBundleName is not Wilted'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$info_plist" 2>/dev/null)" == 'Wilted' ]] \
    && pass 'Info.plist display name is Wilted' || fail 'Info.plist CFBundleDisplayName is not Wilted'

# The unit-test bundle keeps one explicit host path to the renamed product.
mac_tests_block="$(awk '
    /^  [A-Za-z]/ { in_target = ($0 == "  WiltedMacTests:") ; next }
    in_target { print }
' "$project")"
[[ -n "$mac_tests_block" ]] || fail 'project.yml has no WiltedMacTests target block'
grep -Fq 'TEST_HOST: $(BUILT_PRODUCTS_DIR)/Wilted.app/Contents/MacOS/Wilted' <<<"$mac_tests_block" \
    && pass 'the unit-test host path names Wilted.app/Contents/MacOS/Wilted' \
    || fail 'the unit-test TEST_HOST does not name the shipped app'
grep -Fq 'BUNDLE_LOADER: $(TEST_HOST)' <<<"$mac_tests_block" \
    && pass 'the unit-test bundle loader follows its host' \
    || fail 'the unit-test BUNDLE_LOADER does not follow TEST_HOST'

# 2. The Development entitlements name the container, CloudKit and push.
plist_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$entitlements_file" 2>/dev/null || true; }
[[ "$(plist_value com.apple.developer.icloud-container-identifiers)" == *"$container"* ]] \
    && pass 'entitlements name the CloudKit container' || fail "entitlements omit $container"
[[ "$(plist_value com.apple.developer.icloud-services)" == *CloudKit* ]] \
    && pass 'entitlements enable CloudKit' || fail 'entitlements omit the CloudKit service'
[[ "$(plist_value com.apple.developer.aps-environment)" == development ]] \
    && pass 'entitlements use the development push environment' || fail 'aps-environment is not development'

# 3. Installer static contract.
assert_installer() {
    local needle="$1" label="$2"
    grep -Fq -- "$needle" "$installer" && pass "$label" || fail "$label (missing '$needle')"
}
refute_installer() {
    local pattern="$1" label="$2"
    # Comments may name what the installer deliberately avoids; code may not.
    if grep -Ev '^[[:space:]]*#' "$installer" | grep -Eq -- "$pattern"; then
        fail "$label"
    else
        pass "$label"
    fi
}
assert_installer "configuration='Development'" 'installer builds the Development configuration'
assert_installer '-configuration "$configuration"' 'installer passes its configuration to xcodebuild'
assert_installer "product='Wilted'" 'installer names the shipped product Wilted'
assert_installer 'app_name="$product.app"' 'installer derives the Wilted.app bundle name'
assert_installer 'app="$derived/Build/Products/$configuration/$app_name"' \
    'installer installs the Development product'
assert_installer 'built_executable" == "$product"' 'installer checks CFBundleExecutable names the product executable'
assert_installer 'Contents/MacOS/$built_executable' 'installer checks the executable exists inside the bundle'
assert_installer 'built_name" == "$product"' 'installer checks CFBundleName matches the product'
assert_installer 'codesign --display --entitlements' 'installer audits the built entitlements'
assert_installer 'aps-environment</key><string>development</string>' 'installer requires the development push entitlement'
assert_installer 'embedded.provisionprofile' 'installer requires an embedded cached profile'
assert_installer 'wilted_acquire_background_install_lock "$0" "$@"' \
    'installer takes the shared background-work lock before replacement'
assert_installer 'wilted_background_agent_contract_valid "$app"' \
    'installer preserves an installed background service unless the candidate contract is valid'
refute_installer '-configuration Debug' 'installer no longer builds Debug'
refute_installer 'allowProvisioningUpdates' 'installer never asks the developer portal for a profile'
refute_installer 'WILTED_LIBRARY_SYNC' 'installer sets no library-sync launch flag'
refute_installer '(^|[[:space:]])open([[:space:]]|$)' 'installer never launches the app'
refute_installer '(^|[[:space:]])(launchctl|bootout)([[:space:]]|$)' 'installer never disturbs launchd registration'

# 4. Installer stubbed run: the build receives -configuration Development, and a
#    product without the container entitlement is refused before any quit or
#    replacement.
fake_bin="$tmp_root/bin"
destination="$tmp_root/destination"
mkdir -p "$fake_bin" "$destination"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$fake_bin/xcodegen"
printf '%s\n' '#!/usr/bin/env bash' \
    'printf "%s\\n" "$@" >"$WILTED_TEST_ARGV"' \
    'configuration=unset' \
    'source_commit=""' \
    'while (( $# > 0 )); do' \
    '  [[ "$1" == -configuration ]] && configuration="$2"' \
    '  [[ "$1" == WILTED_SOURCE_COMMIT=* ]] && source_commit="${1#WILTED_SOURCE_COMMIT=}"' \
    '  shift' \
    'done' \
    'app="$WILTED_TEST_DERIVED/Build/Products/$configuration/Wilted.app"' \
    'mkdir -p "$app/Contents/MacOS"' \
    '[[ "${WILTED_TEST_NO_PROFILE:-0}" == 1 ]] || : >"$app/Contents/embedded.provisionprofile"' \
    'if [[ "${WILTED_TEST_LEGACY_EXECUTABLE:-0}" == 1 ]]; then' \
    '  executable=WiltedMac' \
    'else' \
    '  executable=Wilted' \
    '  printf "#!/bin/sh\\nexit 0\\n" >"$app/Contents/MacOS/$executable"' \
    '  chmod +x "$app/Contents/MacOS/$executable"' \
    'fi' \
    '/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.zerodelta.wilted.mac" "$app/Contents/Info.plist" >/dev/null' \
    '/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $executable" "$app/Contents/Info.plist" >/dev/null' \
    '/usr/libexec/PlistBuddy -c "Add :CFBundleName string Wilted" "$app/Contents/Info.plist" >/dev/null' \
    '/usr/libexec/PlistBuddy -c "Add :WiltedSourceCommit string $source_commit" "$app/Contents/Info.plist" >/dev/null' \
    'if [[ "${WILTED_TEST_AGENT_CONTRACT:-0}" == 1 ]]; then' \
    '  agent="$app/Contents/Library/LaunchAgents/com.zerodelta.wilted.mac.background.plist"' \
    '  mkdir -p "$(dirname "$agent")"' \
    '  /usr/libexec/PlistBuddy -c "Add :Label string ${WILTED_TEST_AGENT_LABEL:-com.zerodelta.wilted.mac.background}" -c "Add :BundleProgram string ${WILTED_TEST_AGENT_PROGRAM:-Contents/MacOS/Wilted}" -c "Add :ProgramArguments array" -c "Add :ProgramArguments:0 string ${WILTED_TEST_AGENT_ARGV0:-Wilted}" -c "Add :ProgramArguments:1 string ${WILTED_TEST_AGENT_ARGUMENT:---wilted-background-clock}" -c "Add :RunAtLoad bool true" -c "Add :KeepAlive bool true" -c "Add :ProcessType string Interactive" -c "Add :LowPriorityIO bool true" "$agent" >/dev/null' \
    '  if [[ -n "${WILTED_TEST_AGENT_EXTRA_ARGUMENT:-}" ]]; then /usr/libexec/PlistBuddy -c "Add :ProgramArguments:2 string $WILTED_TEST_AGENT_EXTRA_ARGUMENT" "$agent" >/dev/null; fi' \
    '  case "${WILTED_TEST_AGENT_MUTATION:-}" in' \
    '    start-interval) /usr/libexec/PlistBuddy -c "Add :StartInterval integer 60" "$agent" >/dev/null ;;' \
    '    replace-with-interval) /usr/libexec/PlistBuddy -c "Delete :RunAtLoad" -c "Delete :KeepAlive" -c "Add :StartInterval integer 60" "$agent" >/dev/null ;;' \
    '    calendar-interval) /usr/libexec/PlistBuddy -c "Add :StartCalendarInterval dict" -c "Add :StartCalendarInterval:Hour integer 2" "$agent" >/dev/null ;;' \
    '    watch-paths) /usr/libexec/PlistBuddy -c "Add :WatchPaths array" -c "Add :WatchPaths:0 string /var/empty" "$agent" >/dev/null ;;' \
    '    launch-events) /usr/libexec/PlistBuddy -c "Add :LaunchEvents dict" "$agent" >/dev/null ;;' \
    '    run-at-load-false) /usr/libexec/PlistBuddy -c "Delete :RunAtLoad" -c "Add :RunAtLoad bool false" "$agent" >/dev/null ;;' \
    '    run-at-load-missing) /usr/libexec/PlistBuddy -c "Delete :RunAtLoad" "$agent" >/dev/null ;;' \
    '    run-at-load-int) /usr/libexec/PlistBuddy -c "Delete :RunAtLoad" -c "Add :RunAtLoad integer 1" "$agent" >/dev/null ;;' \
    '    keep-alive-false) /usr/libexec/PlistBuddy -c "Delete :KeepAlive" -c "Add :KeepAlive bool false" "$agent" >/dev/null ;;' \
    '    keep-alive-missing) /usr/libexec/PlistBuddy -c "Delete :KeepAlive" "$agent" >/dev/null ;;' \
    '    keep-alive-dict) /usr/libexec/PlistBuddy -c "Delete :KeepAlive" -c "Add :KeepAlive dict" -c "Add :KeepAlive:SuccessfulExit bool false" "$agent" >/dev/null ;;' \
    '    process-type-background) /usr/libexec/PlistBuddy -c "Delete :ProcessType" -c "Add :ProcessType string Background" "$agent" >/dev/null ;;' \
    '    low-priority-false) /usr/libexec/PlistBuddy -c "Delete :LowPriorityIO" -c "Add :LowPriorityIO bool false" "$agent" >/dev/null ;;' \
    '    program-key) /usr/libexec/PlistBuddy -c "Add :Program string Contents/MacOS/Wilted" "$agent" >/dev/null ;;' \
    '  esac' \
    'fi' \
    >"$fake_bin/xcodebuild"
printf '%s\n' '#!/usr/bin/env bash' \
    'shift' \
    'case "$1" in' \
    '  path) printf "%s\\n" "$WILTED_TEST_DERIVED" ;;' \
    '  run) shift 5; exec "$@" ;;' \
    '  *) exit 64 ;;' \
    'esac' \
    >"$fake_bin/python3"
printf '%s\n' '#!/usr/bin/env bash' \
    '[[ " $* " == *" --display "* ]] && printf "%s\\n" "$WILTED_TEST_ENTITLEMENTS"' \
    'exit 0' >"$fake_bin/codesign"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"$fake_bin/pgrep"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$fake_bin/ps"
for marked in osascript ditto open; do
    printf '%s\n' '#!/usr/bin/env bash' ": >\"\$WILTED_TEST_MARKERS/$marked\"" 'exit 1' >"$fake_bin/$marked"
done
chmod +x "$fake_bin"/*

run_installer() {
    local output="$1" entitlements="$2" no_profile="${3:-0}" legacy_executable="${4:-0}"
    local agent_contract="${5:-0}" agent_label="${6:-com.zerodelta.wilted.mac.background}"
    local agent_program="${7:-Contents/MacOS/Wilted}" agent_argument="${8:---wilted-background-clock}"
    local agent_extra="${9:-}" agent_mutation="${10:-}" agent_argv0="${11:-Wilted}"
    rm -rf "$tmp_root/derived" "$tmp_root/markers"
    mkdir -p "$tmp_root/markers"
    PATH="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        HOME="$test_home" \
        WILTED_INSTALL_LIBRARY_URL="$tmp_root/absent.sqlite" \
        WILTED_INSTALL_TRASH_DIR="$tmp_root/trash" \
        WILTED_TEST_ARGV="$tmp_root/argv" \
        WILTED_TEST_DERIVED="$tmp_root/derived" \
        WILTED_TEST_ENTITLEMENTS="$entitlements" \
        WILTED_TEST_NO_PROFILE="$no_profile" \
        WILTED_TEST_LEGACY_EXECUTABLE="$legacy_executable" \
        WILTED_TEST_AGENT_CONTRACT="$agent_contract" \
        WILTED_TEST_AGENT_LABEL="$agent_label" \
        WILTED_TEST_AGENT_PROGRAM="$agent_program" \
        WILTED_TEST_AGENT_ARGV0="$agent_argv0" \
        WILTED_TEST_AGENT_ARGUMENT="$agent_argument" \
        WILTED_TEST_AGENT_EXTRA_ARGUMENT="$agent_extra" \
        WILTED_TEST_AGENT_MUTATION="$agent_mutation" \
        WILTED_TEST_MARKERS="$tmp_root/markers" \
        bash "$installer" "$destination" >"$output" 2>&1
}

assert_refused() {
    local output="$1" message="$2" label="$3"
    if [[ -n "$(ls -A "$tmp_root/markers")" ]]; then
        fail "$label: quit, replace or launch ran ($(ls "$tmp_root/markers" | tr '\n' ' '))"
    elif ! grep -Fq -- "$message" "$output"; then
        fail "$label: missing '$message'"
    elif [[ -e "$destination/Wilted.app" ]]; then
        fail "$label: a bundle reached the destination"
    else
        pass "$label"
    fi
}

# Hold the actual HOME-scoped flock from a separate fixture process. Contention
# must fail before the build, quit marker, or replacement marker is reached.
background_state="$test_home/Library/Application Support/Wilted"
background_lock="$background_state/background-install.lock"
mkdir -p "$background_state"
chmod 700 "$background_state"
lock_ready="$tmp_root/lock-ready"
lock_release="$tmp_root/lock-release"
lock_holder_log="$tmp_root/lock-holder.log"
rm -f "$tmp_root/argv" "$lock_ready" "$lock_release"
/usr/bin/python3 - "$background_lock" "$lock_ready" "$lock_release" <<'PY' >"$lock_holder_log" 2>&1 &
import fcntl
import os
import sys
import time

fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
open(sys.argv[2], "w", encoding="utf-8").close()
deadline = time.monotonic() + 15
while not os.path.exists(sys.argv[3]) and time.monotonic() < deadline:
    time.sleep(0.01)
os.close(fd)
PY
lock_holder_pid=$!
for ((attempt = 0; attempt < 500; attempt++)); do
    [[ -e "$lock_ready" ]] && break
    sleep 0.01
done
if [[ ! -e "$lock_ready" ]]; then
    fail 'background lock fixture did not acquire the advisory lock'
elif run_installer "$tmp_root/lock-busy.out" '<dict/>'; then
    fail 'installer proceeded while the background lock was held'
elif ! grep -Fq 'background work or another install is active' "$tmp_root/lock-busy.out"; then
    fail 'installer did not report lock contention clearly'
elif [[ -e "$tmp_root/argv" || -n "$(ls -A "$tmp_root/markers")" ]]; then
    fail 'lock contention was detected after building, quitting, or replacing'
else
    pass 'lock contention stops installation before build or quit'
fi
: >"$lock_release"
wait "$lock_holder_pid" 2>/dev/null || true
lock_holder_pid=''

lock_saved="$tmp_root/background-lock-regular"
mv "$background_lock" "$lock_saved"
ln -s "$lock_saved" "$background_lock"
if run_installer "$tmp_root/lock-symlink.out" '<dict/>'; then
    fail 'installer accepted a symlink as the background lock'
elif [[ -e "$tmp_root/argv" || -n "$(ls -A "$tmp_root/markers")" ]]; then
    fail 'symlink lock rejection happened after installation work began'
elif ! grep -Fq 'cannot establish the background work lock' "$tmp_root/lock-symlink.out"; then
    fail 'symlink lock rejection did not explain the lock failure'
else
    pass 'installer rejects a symlink lock before build'
fi
rm -f "$background_lock"
mv "$lock_saved" "$background_lock"

if run_installer "$tmp_root/no-container.out" '<dict/>'; then
    fail 'installer accepted a product without the container entitlement'
else
    assert_refused "$tmp_root/no-container.out" "install.error built app does not carry the $container entitlement" \
        'a product without the container entitlement is refused before quit or replace'
fi
if grep -Fxq -- '-configuration' "$tmp_root/argv" && grep -Fxq -- 'Development' "$tmp_root/argv"; then
    pass 'the stubbed build receives -configuration Development'
else
    fail "the stubbed build did not receive -configuration Development: $(tr '\n' ' ' <"$tmp_root/argv" 2>/dev/null)"
fi
if grep -Fq -- 'allowProvisioningUpdates' "$tmp_root/argv"; then
    fail 'the stubbed build was asked to contact the developer portal'
else
    pass 'the stubbed build is not asked to contact the developer portal'
fi

entitled="<key>com.apple.developer.aps-environment</key>
<string>development</string><string>$container</string>"
if run_installer "$tmp_root/no-push.out" "<string>$container</string>"; then
    fail 'installer accepted a product without the development push entitlement'
else
    assert_refused "$tmp_root/no-push.out" 'install.error built app does not carry the development push entitlement' \
        'a product without the development push entitlement is refused before quit or replace'
fi
if run_installer "$tmp_root/no-profile.out" "$entitled" 1; then
    fail 'installer accepted a product without an embedded provisioning profile'
else
    assert_refused "$tmp_root/no-profile.out" 'install.error built app has no embedded provisioning profile' \
        'a product without the cached profile is refused before quit or replace'
fi
if run_installer "$tmp_root/legacy-executable.out" "$entitled" 0 1; then
    fail 'installer accepted a product whose metadata names the former executable'
else
    assert_refused "$tmp_root/legacy-executable.out" \
        "install.error built bundle executable is 'WiltedMac', expected 'Wilted'" \
        'a product whose CFBundleExecutable does not match the shipped executable is refused'
fi

# An installed agent makes the launch contract part of the upgrade boundary.
# Missing or malformed candidates leave that installed bundle untouched.
background_bundle="$destination/Wilted.app"
background_agent="$background_bundle/Contents/Library/LaunchAgents/com.zerodelta.wilted.mac.background.plist"
mkdir -p "$(dirname "$background_agent")" "$background_bundle/Contents/Resources"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.zerodelta.wilted.mac' \
    -c 'Add :CFBundleExecutable string Wilted' "$background_bundle/Contents/Info.plist" >/dev/null
printf '%s\n' current >"$background_bundle/Contents/Resources/marker"
: >"$background_agent"
assert_background_refused() {
    local output="$1" label="$2" contract="${3:-0}" agent_label="${4:-com.zerodelta.wilted.mac.background}"
    local agent_program="${5:-Contents/MacOS/Wilted}" agent_argument="${6:---wilted-background-clock}"
    local agent_extra="${7:-}" agent_mutation="${8:-}" agent_argv0="${9:-Wilted}"
    if run_installer "$output" "$entitled" 0 0 "$contract" "$agent_label" "$agent_program" "$agent_argument" "$agent_extra" "$agent_mutation" "$agent_argv0"; then
        fail "$label unexpectedly completed the installer"
    elif ! grep -Fq 'built app is missing the installed background worker contract' "$output"; then
        fail "$label did not fail on the missing background contract"
    elif [[ -n "$(ls -A "$tmp_root/markers")" ]]; then
        fail "$label quit or replaced the installed app"
    elif [[ "$(cat "$background_bundle/Contents/Resources/marker")" != current ]]; then
        fail "$label changed the installed app"
    else
        pass "$label preserves the installed background-enabled app"
    fi
}
assert_background_refused "$tmp_root/background-missing.out" 'a missing candidate launch agent' 0
assert_background_refused "$tmp_root/background-label.out" 'a candidate with the wrong launch-agent label' 1 'com.example.wilted.background'
assert_background_refused "$tmp_root/background-path.out" 'a candidate with the wrong BundleProgram path' 1 'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Other'
assert_background_refused "$tmp_root/background-argv0.out" 'a candidate with the wrong ProgramArguments executable token' 1 'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Wilted' '--wilted-background-clock' '' '' 'Other'
assert_background_refused "$tmp_root/background-legacy-arg.out" 'a candidate carrying the legacy background-work argument' 1 'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Wilted' '--wilted-background-work'
assert_background_refused "$tmp_root/background-argument.out" 'a candidate without the clock argument' 1 'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Wilted' '--unexpected-mode'
assert_background_refused "$tmp_root/background-extra-argument.out" 'a candidate with an extra ProgramArguments entry' 1 'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Wilted' '--wilted-background-clock' '--unexpected-extra'
for schedule_case in \
    'start-interval:an extra StartInterval trigger' \
    'replace-with-interval:legacy StartInterval without RunAtLoad and KeepAlive' \
    'calendar-interval:an extra StartCalendarInterval trigger' \
    'watch-paths:an extra WatchPaths trigger' \
    'launch-events:an extra LaunchEvents trigger' \
    'run-at-load-false:RunAtLoad set to false' \
    'run-at-load-missing:missing RunAtLoad' \
    'run-at-load-int:non-boolean RunAtLoad' \
    'keep-alive-false:KeepAlive set to false' \
    'keep-alive-missing:missing KeepAlive' \
    'keep-alive-dict:conditional KeepAlive dictionary' \
    'process-type-background:wrong ProcessType value' \
    'low-priority-false:LowPriorityIO set to false' \
    'program-key:an extra Program key alongside BundleProgram'; do
    mutation="${schedule_case%%:*}"
    reason="${schedule_case#*:}"
    assert_background_refused "$tmp_root/background-$mutation.out" "a candidate with $reason" 1 \
        'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Wilted' '--wilted-background-clock' '' "$mutation"
done

if run_installer "$tmp_root/background-valid.out" "$entitled" 0 0 1; then
    fail 'valid background candidate unexpectedly bypassed the deliberate copy failure'
elif ! grep -Fq 'copy to ' "$tmp_root/background-valid.out"; then
    fail 'valid background candidate was refused before the staged replacement'
elif [[ ! -e "$tmp_root/markers/ditto" || "$(cat "$background_bundle/Contents/Resources/marker")" != current ]]; then
    fail 'valid background candidate did not reach replacement while preserving the old app'
else
    pass 'a valid candidate launch contract reaches replacement and preserves old app on copy failure'
fi
rm -rf "$background_bundle"

# Even on a clean destination with no prior install, a candidate carrying a
# malformed launch agent plist is refused before replacement.
if run_installer "$tmp_root/fresh-bad-agent.out" "$entitled" 0 0 1 'com.zerodelta.wilted.mac.background' 'Contents/MacOS/Wilted' '--wilted-background-clock' '' 'start-interval'; then
    fail 'clean-destination install accepted a malformed candidate launch agent'
else
    assert_refused "$tmp_root/fresh-bad-agent.out" 'built app is missing the installed background worker contract' \
        'a clean-destination candidate with extra schedule triggers is refused before replace'
fi

# 4b. The previous WiltedMac.app is retired to the Trash only after every audit
#     passes, and a failed replacement puts it back. The shared bundle
#     identifier never changed, so this predecessor is not treated as a rival.
legacy_bundle="$destination/WiltedMac.app"
mkdir -p "$legacy_bundle/Contents/MacOS" "$legacy_bundle/Contents/Resources"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.zerodelta.wilted.mac' \
    -c 'Add :CFBundleExecutable string WiltedMac' "$legacy_bundle/Contents/Info.plist" >/dev/null
printf '%s\n' previous >"$legacy_bundle/Contents/Resources/marker"
if run_installer "$tmp_root/legacy-retired.out" "$entitled"; then
    fail 'installer completed with a deliberately failing replacement'
elif ! grep -Fq "install.legacy moved=$legacy_bundle trash=" "$tmp_root/legacy-retired.out"; then
    fail 'installer did not move the verified WiltedMac.app to the Trash'
elif ! grep -Fq 'install.legacy restored=' "$tmp_root/legacy-retired.out"; then
    fail 'installer did not restore the predecessor after replacement failed'
elif [[ "$(cat "$legacy_bundle/Contents/Resources/marker" 2>/dev/null)" != previous ]]; then
    fail 'the restored predecessor lost its contents'
elif [[ -e "$destination/Wilted.app" ]]; then
    fail 'a failed replacement left a Wilted.app in the destination'
elif find "$tmp_root/trash" -name '*legacy*.app' -print -quit 2>/dev/null | grep -q .; then
    fail 'the restored predecessor was left in the Trash'
else
    pass 'the previous WiltedMac.app is retired to the Trash and restored when replacement fails'
fi
rm -rf "$legacy_bundle"

# 5. Swift source contract: one pure selection decides the engine; no env-only gate.
grep -Fq 'struct WiltedMacLibraryRuntimeSelection' "$selection_source" \
    && pass 'the runtime selection is a named policy type' || fail 'runtime selection type missing'
grep -Fq 'selection.engine == .libraryPublisher' "$sync_source" \
    && pass 'library sync starts only when the runtime selection names the publisher' \
    || fail 'library sync start does not consult the runtime selection'
if grep -Fq 'SyncLifecycle' "$bootstrap_source" "$sync_source"; then
    fail 'a second sync engine is still started beside the library publisher'
else
    pass 'the library publisher is the only sync engine'
fi
if grep -Fq 'WiltedMacLibraryPublisher.isEnabled()' "$bootstrap_source" "$sync_source"; then
    fail 'an env-only publisher gate still decides the engine'
else
    pass 'no env-only publisher gate decides the engine'
fi
grep -Fq 'selection.admits(managedTransport:' "$sync_source" \
    && pass 'a live default refuses a transport that reports no account changes' \
    || fail 'library start does not apply the managed-transport admission'

# 6. The attended run relies on the live default, not a launch-only flag.
grep -Fq 'open -n "$mac_app_path"' "$attended" \
    && pass 'attended run launches the Development app plainly' || fail 'attended plain launch missing'
if grep -Fq -- '--env WILTED_LIBRARY_SYNC' "$attended"; then
    fail 'attended run still forces the publisher with a launch-only flag'
else
    pass 'attended run sets no launch-only library flag'
fi

bash -n "$installer" || fail 'installer failed a syntax check'

if (( failures > 0 )); then
    printf 'install-contract.failed count=%s\n' "$failures" >&2
    exit 1
fi
printf 'install-contract.passed\n' >&2
