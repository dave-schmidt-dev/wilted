#!/usr/bin/env bash
set -euo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

# Proves the Mac installer refuses to leave two bundles claiming one identifier.
#
# Hermetic on purpose: it never builds, never writes to /Applications, and never
# touches LaunchServices. It exercises the identity scan against planted fake
# bundles, and asserts by inspection that the installer calls the sweep and the
# resolution check -- the two steps that cannot be tested without seizing the
# real launch database. The pure identity-helper cases live in
# tests/lib/install-mac-identity-cases.sh; the previous product-name retirement
# has its own test in tests/test-install-mac-legacy.sh.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
installer="$repo_root/scripts/install-mac-app.sh"
library="$repo_root/scripts/lib/app-identity.sh"
bundle_id='com.zerodelta.wilted.mac'
failures=0

fail() {
    printf 'install-identity.fail %s\n' "$*" >&2
    failures=$((failures + 1))
}

pass() { printf 'install-identity.ok %s\n' "$*" >&2; }

[[ -f "$library" ]] || { fail "missing $library"; exit 1; }
# shellcheck source=../scripts/lib/app-identity.sh
source "$library"

source "$repo_root/scripts/lib/test-temp-state.sh"
tmp_root="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-install-identity.XXXXXX")"; wilted_temp_mark_owned "$tmp_root"
owner_pid=''
cleanup() {
    if [[ -n "$owner_pid" ]]; then
        kill "$owner_pid" 2>/dev/null || true
        wait "$owner_pid" 2>/dev/null || true
    fi
    [[ -d "$tmp_root" ]] && rm -rf "$tmp_root"
}
trap cleanup EXIT

guard_bin="$tmp_root/bin"
guard_destination="$tmp_root/guard-destination"
journal="$tmp_root/library.sqlite"
mkdir -p "$guard_bin" "$guard_destination"

# By default an inactive guard invocation reaches generation, whose deliberate
# status keeps the rest of the installer outside the test. The complete-build
# mode plants a valid synthetic product and can activate the process signal
# during that build to exercise the last-safe-point recheck.
printf '%s\n' '#!/usr/bin/env bash' \
    ': >"$WILTED_TEST_GENERATE_MARKER"' \
    '[[ "${WILTED_TEST_COMPLETE_BUILD:-0}" == 1 ]] || exit 42' \
    >"$guard_bin/xcodegen"
printf '%s\n' '#!/usr/bin/env bash' \
    'configuration=Debug' \
    'source_commit=""' \
    'while (( $# > 0 )); do' \
    '  [[ "$1" == -configuration ]] && configuration="$2"' \
    '  [[ "$1" == WILTED_SOURCE_COMMIT=* ]] && source_commit="${1#WILTED_SOURCE_COMMIT=}"' \
    '  shift' \
    'done' \
    'app="$WILTED_TEST_DERIVED/Build/Products/$configuration/Wilted.app"' \
    'mkdir -p "$app/Contents/MacOS"' \
    ': >"$app/Contents/embedded.provisionprofile"' \
    'printf "#!/bin/sh\\nexit 0\\n" >"$app/Contents/MacOS/Wilted"' \
    'chmod +x "$app/Contents/MacOS/Wilted"' \
    '/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.zerodelta.wilted.mac" "$app/Contents/Info.plist" >/dev/null' \
    '/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string Wilted" "$app/Contents/Info.plist" >/dev/null' \
    '/usr/libexec/PlistBuddy -c "Add :CFBundleName string Wilted" "$app/Contents/Info.plist" >/dev/null' \
    '/usr/libexec/PlistBuddy -c "Add :WiltedSourceCommit string $source_commit" "$app/Contents/Info.plist" >/dev/null' \
    '[[ "${WILTED_TEST_ACTIVATE_DURING_BUILD:-0}" == 1 ]] && : >"$WILTED_TEST_ACTIVE_MARKER"' \
    'exit 0' \
    >"$guard_bin/xcodebuild"
printf '%s\n' '#!/usr/bin/env bash' \
    'helper="$1"' \
    'shift' \
    'case "$1" in' \
    '  path) [[ "$2" == xcode && "$3" == mac-install ]] || exit 64; printf "%s\\n" "$WILTED_TEST_DERIVED" ;;' \
    '  run) [[ "$2" == xcode && "$3" == mac-install && "$4" == --clean-app-product && "$5" == -- ]] || exit 64; shift 5; exec "$@" ;;' \
    '  *) exit 64 ;;' \
    'esac' \
    >"$guard_bin/python3"
printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ "$*" == *xcodebuild* ]]; then [[ "${WILTED_TEST_XCODEBUILD_TEST:-0}" == 1 ]]; exit; fi' \
    '[[ "${WILTED_TEST_PIPELINE_RUNNING:-0}" == 1 || -e "$WILTED_TEST_ACTIVE_MARKER" ]]' \
    >"$guard_bin/pgrep"
printf '%s\n' '#!/usr/bin/env bash' \
    '[[ " $* " == *" --display "* ]] && printf "%s\\n" "<key>com.apple.developer.aps-environment</key><string>development</string><string>iCloud.com.zerodelta.wilted</string>"' \
    'exit 0' >"$guard_bin/codesign"
printf '%s\n' '#!/usr/bin/env bash' ': >"$WILTED_TEST_REPLACE_MARKER"' 'exit 1' >"$guard_bin/ditto"
printf '%s\n' '#!/usr/bin/env bash' ': >"$WILTED_TEST_QUIT_MARKER"' 'exit 0' >"$guard_bin/osascript"
printf '%s\n' '#!/usr/bin/env bash' \
    '# The running copy honours the quit request: once osascript has been called it is gone.' \
    '[[ "${WILTED_TEST_APP_RUNNING:-0}" == 1 && ! -e "$WILTED_TEST_QUIT_MARKER" ]] && printf "%s %s\\n" "$WILTED_TEST_OWNER_PID" "$WILTED_TEST_OWNER_EXECUTABLE"' \
    >"$guard_bin/ps"
chmod +x "$guard_bin/xcodegen" "$guard_bin/xcodebuild" "$guard_bin/python3" "$guard_bin/pgrep" \
    "$guard_bin/codesign" "$guard_bin/ditto" "$guard_bin/osascript" "$guard_bin/ps"

owner_app="$tmp_root/Owner.app"
mkdir -p "$owner_app/Contents/MacOS"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $bundle_id" \
    "$owner_app/Contents/Info.plist" >/dev/null
owner_executable="$owner_app/Contents/MacOS/Wilted"
/bin/sleep 60 &
owner_pid=$!

run_guard() {
    local output_file="$1" pipeline_running="${2:-0}" app_running="${3:-0}"
    local complete_build="${4:-0}" activate_during_build="${5:-0}" xcodebuild_test="${6:-0}"
    PATH="$guard_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        WILTED_INSTALL_LIBRARY_URL="$journal" \
        WILTED_TEST_PIPELINE_RUNNING="$pipeline_running" \
        WILTED_TEST_APP_RUNNING="$app_running" \
        WILTED_TEST_OWNER_PID="$owner_pid" \
        WILTED_TEST_OWNER_EXECUTABLE="$owner_executable" \
        WILTED_TEST_COMPLETE_BUILD="$complete_build" \
        WILTED_TEST_ACTIVATE_DURING_BUILD="$activate_during_build" \
        WILTED_TEST_XCODEBUILD_TEST="$xcodebuild_test" \
        WILTED_TEST_GENERATE_MARKER="$tmp_root/generated" \
        WILTED_TEST_ACTIVE_MARKER="$tmp_root/active" \
        WILTED_TEST_DERIVED="$tmp_root/derived" \
        WILTED_TEST_QUIT_MARKER="$tmp_root/quit" \
        WILTED_TEST_REPLACE_MARKER="$tmp_root/replaced" \
        bash "$installer" "$guard_destination" >"$output_file" 2>&1
}

assert_guard_refuses() {
    local output_file="$1" signal="$2" pipeline_running="${3:-0}" app_running="${4:-0}"
    rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/replaced"
    if run_guard "$output_file" "$pipeline_running" "$app_running"; then
        fail "$signal did not stop installation"
    elif ! grep -Fqx 'install.error preparation is active; wait for it to finish or stop it in Wilted, then retry' "$output_file"; then
        fail "$signal did not produce the concise active-preparation message"
    elif [[ -e "$tmp_root/generated" ]]; then
        fail "$signal was detected only after installation work began"
    else
        pass "$signal stops installation before build or replacement"
    fi
}

# A live worker is sufficient positive evidence even with no journal store.
# The PATH-scoped pgrep stub avoids reading the host process list.
assert_guard_refuses "$tmp_root/process-guard.out" 'live wilted_pipeline process' 1

# A podcast journal with no terminalResult blocks only when a live app process
# credibly owns it. Synthetic identifiers and status JSON stay inside tmp.
sqlite3 "$journal" \
    "CREATE TABLE ZPREPARATIONRECORD (ZREQUESTID TEXT, ZSTATUSDATA BLOB); INSERT INTO ZPREPARATIONRECORD VALUES ('podcast-prepare|fixture', '{\"detail\":\"working\"}');"
assert_guard_refuses "$tmp_root/journal-owner-guard.out" 'non-terminal podcast journal with live owner' 0 1

# The same unfinished row without a live owner may be crash residue. It must
# not strand installation behind advice that cannot clear it.
rm -f "$tmp_root/generated"
if run_guard "$tmp_root/crashed-journal.out"; then
    fail 'crashed journal unexpectedly completed the stubbed installer'
elif [[ ! -e "$tmp_root/generated" ]]; then
    fail 'crashed journal without live owner blocked installation'
elif grep -Fq 'preparation is active' "$tmp_root/crashed-journal.out"; then
    fail 'crashed journal without live owner was reported as active'
else
    pass 'crashed journal without live owner preserves install flow'
fi

# Adding a terminal row makes the same request inactive. The installer must
# pass the guard and reach the deliberately stubbed project-generation step.
sqlite3 "$journal" \
    "INSERT INTO ZPREPARATIONRECORD VALUES ('podcast-prepare|fixture', '{\"terminalResult\":{\"outcome\":\"succeeded\"}}');"
rm -f "$tmp_root/generated"
if run_guard "$tmp_root/inactive-guard.out"; then
    fail 'inactive guard unexpectedly completed the stubbed installer'
elif [[ ! -e "$tmp_root/generated" ]]; then
    fail 'inactive process and terminal journal did not pass the guard'
elif grep -Fq 'preparation is active' "$tmp_root/inactive-guard.out"; then
    fail 'terminal journal was reported as active'
else
    pass 'inactive process and terminal journal preserve install flow'
fi

# A preparation can start after the first check while xcodebuild runs. The
# second check must observe it before any app quit or bundle replacement.
rm -rf "$tmp_root/derived"
rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
if run_guard "$tmp_root/late-activation.out" 0 1 1 1; then
    fail 'preparation activated during build did not stop installation'
elif [[ ! -e "$tmp_root/active" ]]; then
    fail 'late-activation fixture did not reach the synthetic build'
elif ! grep -Fq 'preparation is active' "$tmp_root/late-activation.out"; then
    fail 'late activation did not produce the active-preparation message'
elif [[ -e "$tmp_root/quit" || -e "$tmp_root/replaced" ]]; then
    fail 'late activation was detected only after app quit or bundle replacement began'
else
    pass 'preparation activated during build stops before quit or replacement'
fi

# A copy outside the install destination while `xcodebuild test` runs is that
# run's test host. Quitting it fails the run mid-test, so the install refuses
# before any build or quit. The same copy with no test running is a leftover
# and must not block the install.
rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
if run_guard "$tmp_root/live-test-host.out" 0 1 0 0 1; then
    fail 'a live test host did not stop installation'
elif ! grep -Fq 'install.error a test run is using a test copy of Wilted' "$tmp_root/live-test-host.out"; then
    fail 'a live test host did not produce the test-run message'
elif [[ -e "$tmp_root/generated" || -e "$tmp_root/quit" ]]; then
    fail 'a live test host was detected only after the build or quit began'
else
    pass 'a live test host stops installation before build or quit'
fi
rm -f "$tmp_root/generated"
if run_guard "$tmp_root/idle-test-host.out" 0 1 0 0 0; then
    fail 'idle test host unexpectedly completed the stubbed installer'
elif grep -Fq 'a test run is using' "$tmp_root/idle-test-host.out"; then
    fail 'a leftover copy with no test running blocked installation'
elif [[ ! -e "$tmp_root/generated" ]]; then
    fail 'a leftover copy with no test running did not reach the build'
else
    pass 'a leftover copy with no test running does not block installation'
fi

# A preparation the installer DID kill: the app is running, no preparation is
# active, so the guard passes and the quit/kill path runs. The installer must
# leave the library exactly as it found it.
#
# It deliberately does not terminalize the journal or delete media. Two reasons.
# A non-terminal run is retained on purpose — LocalLibraryStore.swift:2675, "a
# process that died mid-synthesis is exactly the run a reader most wants to
# see" — so erasing it here would destroy the only evidence of the kill. And
# reclaiming media is the store's audit (`MediaInFlightRegistry`,
# LocalLibraryStore.swift:3942), which reads the library through SwiftData; a
# shell script writing the same CoreData store with sqlite3 would be a second
# owner of one invariant. Both properties are proven in Swift, against the
# store, not here.
rm -rf "$tmp_root/derived"
rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
library_before="$(shasum -a 256 "$journal" | awk '{print $1}')"
nonterminal_before="$(sqlite3 "$journal" \
    "SELECT count(*) FROM ZPREPARATIONRECORD WHERE json_type(CAST(ZSTATUSDATA AS TEXT), '\$.terminalResult') IS NULL;")"
run_guard "$tmp_root/killed-preparation.out" 0 1 1 0 || true
library_after="$(shasum -a 256 "$journal" | awk '{print $1}')"
nonterminal_after="$(sqlite3 "$journal" \
    "SELECT count(*) FROM ZPREPARATIONRECORD WHERE json_type(CAST(ZSTATUSDATA AS TEXT), '\$.terminalResult') IS NULL;")"
if [[ ! -e "$tmp_root/quit" ]]; then
    fail 'kill path did not run, so the library assertion proves nothing'
elif [[ "$library_after" != "$library_before" ]]; then
    fail 'installer wrote to the library while stopping a running copy'
elif [[ "$nonterminal_after" != "$nonterminal_before" ]]; then
    fail "installer changed the non-terminal run count: $nonterminal_before -> $nonterminal_after"
else
    pass 'stopping a running copy leaves the library untouched'
fi

source "$repo_root/tests/lib/install-mac-identity-cases.sh"

# Wiring: the installer must call each step. A helper nothing calls is not a guard.
assert_installer_contains() {
    local needle="$1" why="$2"
    if grep -Fq "$needle" "$installer"; then
        pass "installer $why"
    else
        fail "installer does not $why (missing: $needle)"
    fi
}

assert_installer_contains 'source "$repo_root/scripts/lib/app-identity.sh"' 'sources the identity library'
assert_installer_contains 'wilted_conflicting_bundles "$destination_dir" "$bundle_id" "$target" "$legacy_ignore"' \
    'scans the destination for other bundles claiming the identifier while ignoring the verified predecessor'
assert_installer_contains 'wilted_sweep_registrations "$bundle_id" "$target"' \
    'sweeps stale LaunchServices registrations'
assert_installer_contains 'wilted_registered_bundle_paths "$bundle_id"' \
    'asks LaunchServices what the identifier resolves to'
assert_installer_contains 'wilted_prune_build_products "$repo_root" "$bundle_id" "$app"' \
    'prunes stale products from the repo build roots'
assert_installer_contains 'wilted_running_bundle_pids "$bundle_id"' \
    'quits every running copy by identifier'
assert_installer_contains 'wilted_wait_for_bundle_exit "$bundle_id"' \
    'waits for running copies to exit before replacing the bundle'
assert_installer_contains 'path xcode mac-install' \
    'looks up the installer cache path through the build-cache helper'
assert_installer_contains "product='Wilted'" \
    'names the shipped product Wilted'
assert_installer_contains 'app_name="$product.app"' \
    'derives the bundle name from the shipped product'
assert_installer_contains 'app="$derived/Build/Products/$configuration/$app_name"' \
    'installs the built configuration product even when the shared cache holds other configurations'
assert_installer_contains "configuration='Development'" \
    'builds and installs the live Development configuration'
assert_installer_contains 'run xcode mac-install --clean-app-product -- xcodebuild build' \
    'routes the installer build through the build-cache helper'
assert_installer_contains 'run xcode mac-install --clean-app-product -- xcodebuild build' \
    'cleans the prior app product under the shared cache lock'
assert_installer_contains 'WILTED_SOURCE_COMMIT="$source_commit"' \
    'passes the source commit build setting to xcodebuild'
assert_installer_contains 'Print :WiltedSourceCommit' \
    'checks the built app carries the expected source commit'
if grep -Fq 'pgrep -f "$target/Contents/MacOS/"' "$installer"; then
    fail 'installer still looks for a running copy at the install path only'
else
    pass 'installer no longer keys the running-copy check on the install path'
fi
# test-source-stamp.sh covers the -dirty suffix itself.
assert_installer_contains 'source_commit="$(wilted_source_stamp "$repo_root")"' \
    'stamps the build with a revision that admits a dirty tree'
assert_installer_contains 'commit=$source_commit"' \
    'reports the stamped revision, not a fresh one, when the install completes'

if grep -Fq -- '-derivedDataPath' "$installer"; then
    fail 'installer still supplies a per-run DerivedData path outside the build-cache helper'
else
    pass 'installer delegates DerivedData selection to the build-cache helper'
fi

if grep -Fq 'rev-parse --short HEAD' "$installer"; then
    fail 'installer still stamps rev-parse --short HEAD, which names a commit a dirty build is not from'
else
    pass 'installer no longer stamps a bare revision'
fi

# 12. Replacing the installed bundle never leaves no app: a failed copy keeps
#     the old bundle and its contents, and a good copy swaps in with no
#     staging or previous-bundle leftovers.
signed_bundle() {
    local path="$1" marker="$2"
    mkdir -p "$path/Contents/MacOS" "$path/Contents/Resources"
    cp /usr/bin/true "$path/Contents/MacOS/Wilted"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $bundle_id" \
        -c 'Add :CFBundleExecutable string Wilted' "$path/Contents/Info.plist" >/dev/null
    printf '%s\n' "$marker" >"$path/Contents/Resources/marker"
    codesign -s - --force "$path" >/dev/null 2>&1
}
swap_root="$tmp_root/swap"
installed="$swap_root/Applications/Wilted.app"
signed_bundle "$installed" old
signed_bundle "$swap_root/build/Wilted.app" new
failing_bin="$swap_root/failing-bin"
mkdir -p "$failing_bin"
printf '%s\n' '#!/usr/bin/env bash' 'mkdir -p "$2/Contents"' 'exit 1' >"$failing_bin/ditto"
chmod +x "$failing_bin/ditto"
if PATH="$failing_bin:$PATH" wilted_replace_bundle "$swap_root/build/Wilted.app" "$installed"; then
    fail 'replace reported success after a failed copy'
elif [[ "$(cat "$installed/Contents/Resources/marker" 2>/dev/null)" != old || -e "$installed.installing" ]]; then
    fail 'a failed copy changed or removed the installed bundle'
else
    pass 'a failed copy leaves the installed bundle in place'
fi
if ! wilted_replace_bundle "$swap_root/build/Wilted.app" "$installed"; then
    fail 'replace failed for a good signed copy'
elif [[ "$(cat "$installed/Contents/Resources/marker")" != new || -e "$installed.installing" || -e "$installed.previous" ]]; then
    fail 'a good copy did not replace the bundle cleanly'
else
    pass 'a good copy replaces the bundle with no leftovers'
fi
assert_installer_contains 'wilted_replace_bundle "$app" "$target"' \
    'installs through the staged bundle replace'
if grep -Fq 'rm -rf "$target"' "$installer"; then
    fail 'installer still deletes the installed bundle before copying'
fi

bash -n "$installer" || fail 'installer failed a syntax check'
bash -n "$library" || fail 'identity library failed a syntax check'

if (( failures > 0 )); then
    printf 'install-identity.failed count=%s\n' "$failures" >&2
    exit 1
fi
printf 'install-identity.passed\n' >&2
