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
clock_pid=''
active_lock_pid=''
active_lock_release=''
cleanup() {
    if [[ -n "$active_lock_pid" ]]; then
        : >"$active_lock_release"
        wait "$active_lock_pid" 2>/dev/null || true
    fi
    for pid in "$owner_pid" "$clock_pid"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    [[ -d "$tmp_root" ]] && rm -rf "$tmp_root"
}
trap cleanup EXIT

guard_bin="$tmp_root/bin"
guard_destination="$tmp_root/guard-destination"
test_home="$tmp_root/home"
mkdir -p "$test_home"
test_home="$(cd "$test_home" && pwd -P)"
background_state="$test_home/Library/Application Support/Wilted"
background_lock="$background_state/background-install.lock"
journal="$tmp_root/library.sqlite"
mkdir -p "$guard_bin" "$guard_destination" "$background_state"
chmod 700 "$background_state"

# By default an inactive guard invocation reaches generation, whose deliberate
# status keeps the rest of the installer outside the test. The complete-build
# mode plants a valid synthetic product and can activate the process signal
# during that build to exercise the last-safe-point recheck.
printf '%s\n' '#!/usr/bin/env bash' \
    'printf x >>"$WILTED_TEST_GENERATE_MARKER"' \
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
    'agent="$app/Contents/Library/LaunchAgents/com.zerodelta.wilted.mac.background.plist"' \
    'mkdir -p "$(dirname "$agent")"' \
    'rm -f "$agent"' \
    '/usr/libexec/PlistBuddy -c "Add :Label string com.zerodelta.wilted.mac.background" -c "Add :BundleProgram string Contents/MacOS/Wilted" -c "Add :ProgramArguments array" -c "Add :ProgramArguments:0 string Wilted" -c "Add :ProgramArguments:1 string --wilted-background-clock" -c "Add :RunAtLoad bool true" -c "Add :KeepAlive bool true" -c "Add :ProcessType string Interactive" -c "Add :LowPriorityIO bool true" "$agent" >/dev/null' \
    '[[ "${WILTED_TEST_ACTIVATE_DURING_BUILD:-0}" == 1 ]] && : >"$WILTED_TEST_ACTIVE_MARKER"' \
    'if [[ "${WILTED_TEST_TRY_BACKGROUND_TICK:-0}" == 1 ]]; then' \
    '  if /usr/bin/python3 -c "import fcntl, os, sys; fd=os.open(sys.argv[1], os.O_RDWR); fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)" "$WILTED_TEST_BACKGROUND_LOCK" 2>/dev/null; then' \
    '    : >"$WILTED_TEST_BACKGROUND_OPENED_MARKER"' \
    '  else' \
    '    : >"$WILTED_TEST_BACKGROUND_REFUSED_MARKER"' \
    '  fi' \
    'fi' \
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
    'exit 1' \
    >"$guard_bin/pgrep"
# The installer lists processes through this fixture (never the host list). A
# shell that only mentions the worker is always listed, so every guard case
# also proves it is ignored.
printf '%s\n' '#!/usr/bin/env bash' \
    '[[ -n "${WILTED_TEST_PROCESS_LIST_FILE:-}" ]] && { cat "$WILTED_TEST_PROCESS_LIST_FILE"; exit; }' \
    'echo "  99 zsh -c \"echo wilted_pipeline\""' \
    'if [[ "${WILTED_TEST_PIPELINE_RUNNING:-0}" == 1 || -e "$WILTED_TEST_ACTIVE_MARKER" ]]; then' \
    '  echo "  4242 /opt/homebrew/bin/python3 /x/Producer/Workers/wilted_pipeline.py"' \
    'fi' \
    >"$guard_bin/process-list"
printf '%s\n' '#!/usr/bin/env bash' \
    '[[ " $* " == *" --display "* ]] && printf "%s\\n" "<key>com.apple.developer.aps-environment</key><string>development</string><string>iCloud.com.zerodelta.wilted</string>"' \
    'exit 0' >"$guard_bin/codesign"
printf '%s\n' '#!/usr/bin/env bash' ': >"$WILTED_TEST_REPLACE_MARKER"' 'exit 1' >"$guard_bin/ditto"
printf '%s\n' '#!/usr/bin/env bash' ': >"$WILTED_TEST_QUIT_MARKER"' 'exit 0' >"$guard_bin/osascript"
printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ "${WILTED_TEST_APP_RUNNING:-0}" != 1 ]]; then exit 0; fi' \
    'kind="${WILTED_TEST_PROCESS_KIND:-gui}"' \
    'case "$*" in' \
    '  *" -o comm="*)' \
    '    case "$kind" in' \
    '      churn) printf "%s\n" "$WILTED_TEST_OTHER_EXECUTABLE" ;;' \
    '      churn-late)' \
    '        checks=0; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r checks <"$WILTED_TEST_PROCESS_CHECKS"; checks=$((checks + 1)); printf "%s\n" "$checks" >"$WILTED_TEST_PROCESS_CHECKS"' \
    '        if (( checks >= 4 )); then printf "%s\n" "$WILTED_TEST_OTHER_EXECUTABLE"; else printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE"; fi ;;' \
    '      helper-once)' \
    '        state=; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r state <"$WILTED_TEST_PROCESS_CHECKS"' \
    '        if [[ "$state" == helper-seen ]]; then printf "gone\n" >"$WILTED_TEST_PROCESS_CHECKS"; else printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE"; fi ;;' \
    '      clock-short|clock-full-path|clock-extra|clock-short-extra|clock-bad-argv0|clock-mismatched-path|helper-to-clock)' \
    '        printf "%s\n" "$WILTED_TEST_CLOCK_EXECUTABLE" ;;' \
    '      clock-churn)' \
    '        checks=0; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r checks <"$WILTED_TEST_PROCESS_CHECKS"; checks=$((checks + 1)); printf "%s\n" "$checks" >"$WILTED_TEST_PROCESS_CHECKS"' \
    '        if (( checks >= 2 )); then printf "%s\n" "$WILTED_TEST_OTHER_EXECUTABLE"; else printf "%s\n" "$WILTED_TEST_CLOCK_EXECUTABLE"; fi ;;' \
    '      gui-to-clock-late)' \
    '        checks=0; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r checks <"$WILTED_TEST_PROCESS_CHECKS"; checks=$((checks + 1)); printf "%s\n" "$checks" >"$WILTED_TEST_PROCESS_CHECKS"' \
    '        printf "%s\n" "$WILTED_TEST_CLOCK_EXECUTABLE" ;;' \
    '      clock-and-gui)' \
    '        if [[ " $* " == *" -p $WILTED_TEST_CLOCK_PID "* ]]; then printf "%s\n" "$WILTED_TEST_CLOCK_EXECUTABLE"' \
    '        elif [[ ! -e "$WILTED_TEST_QUIT_MARKER" ]]; then printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE"; fi ;;' \
    '      *) printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '    esac ;;' \
    '  *" -o args="*)' \
    '    case "$kind" in' \
    '      helper) checks=0; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r checks <"$WILTED_TEST_PROCESS_CHECKS"; checks=$((checks + 1)); printf "%s\n" "$checks" >"$WILTED_TEST_PROCESS_CHECKS"; printf "%s --wilted-background-work\n" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '      legacy-short) checks=0; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r checks <"$WILTED_TEST_PROCESS_CHECKS"; checks=$((checks + 1)); printf "%s\n" "$checks" >"$WILTED_TEST_PROCESS_CHECKS"; printf "Wilted --wilted-background-work\n" ;;' \
    '      legacy-extra) printf "%s --wilted-background-work --extra\n" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '      helper-once|helper-reused) state=; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r state <"$WILTED_TEST_PROCESS_CHECKS"; if [[ "$state" != gone && "$state" != helper-seen ]]; then printf "helper-seen\n" >"$WILTED_TEST_PROCESS_CHECKS"; printf "%s --wilted-background-work\n" "$WILTED_TEST_OWNER_EXECUTABLE"; else printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE"; fi ;;' \
    '      helper-to-clock) state=; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r state <"$WILTED_TEST_PROCESS_CHECKS"; if [[ "$state" != helper-seen ]]; then printf "helper-seen\n" >"$WILTED_TEST_PROCESS_CHECKS"; printf "Wilted --wilted-background-work\n"; else printf "Wilted --wilted-background-clock\n"; fi ;;' \
    '      clock-short|clock-uninstalled-bundle|clock-churn) printf "Wilted --wilted-background-clock\n" ;;' \
    '      clock-full-path) printf "%s --wilted-background-clock\n" "$WILTED_TEST_CLOCK_EXECUTABLE" ;;' \
    '      clock-extra) printf "%s --wilted-background-clock --extra\n" "$WILTED_TEST_CLOCK_EXECUTABLE" ;;' \
    '      clock-short-extra) printf "Wilted --wilted-background-clock --extra\n" ;;' \
    '      clock-bad-argv0) printf "Other --wilted-background-clock\n" ;;' \
    '      clock-mismatched-path) printf "%s --wilted-background-clock\n" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '      gui-to-clock-late)' \
    '        checks=0; [[ -f "$WILTED_TEST_PROCESS_CHECKS" ]] && read -r checks <"$WILTED_TEST_PROCESS_CHECKS"' \
    '        if (( checks >= 4 )); then printf "Wilted --wilted-background-clock\n"; else printf "%s\n" "$WILTED_TEST_CLOCK_EXECUTABLE"; fi ;;' \
    '      clock-and-gui)' \
    '        if [[ " $* " == *" -p $WILTED_TEST_CLOCK_PID "* ]]; then printf "Wilted --wilted-background-clock\n"' \
    '        elif [[ ! -e "$WILTED_TEST_QUIT_MARKER" ]]; then printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE"; fi ;;' \
    '      unknown) exit 0 ;;' \
    '      *) printf "%s\n" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '    esac ;;' \
    '  *)' \
    '    if [[ "$kind" == helper-once && -f "$WILTED_TEST_PROCESS_CHECKS" ]]; then state=; read -r state <"$WILTED_TEST_PROCESS_CHECKS"; [[ "$state" == gone ]] && exit 0; fi' \
    '    case "$kind" in' \
    '      clock-short|clock-full-path|clock-extra|clock-short-extra|clock-bad-argv0|clock-mismatched-path|clock-churn|helper-to-clock|gui-to-clock-late)' \
    '        printf "%s %s\n" "$WILTED_TEST_CLOCK_PID" "$WILTED_TEST_CLOCK_EXECUTABLE" ;;' \
    '      clock-uninstalled-bundle)' \
    '        printf "%s %s\n" "$WILTED_TEST_CLOCK_PID" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '      clock-and-gui)' \
    '        printf "%s %s\n" "$WILTED_TEST_CLOCK_PID" "$WILTED_TEST_CLOCK_EXECUTABLE"' \
    '        [[ ! -e "$WILTED_TEST_QUIT_MARKER" ]] && printf "%s %s\n" "$WILTED_TEST_OWNER_PID" "$WILTED_TEST_OWNER_EXECUTABLE"' \
    '        exit 0 ;;' \
    '      *) printf "%s %s\n" "$WILTED_TEST_OWNER_PID" "$WILTED_TEST_OWNER_EXECUTABLE" ;;' \
    '    esac ;;' \
    'esac' \
    >"$guard_bin/ps"
chmod +x "$guard_bin/xcodegen" "$guard_bin/xcodebuild" "$guard_bin/python3" "$guard_bin/pgrep" \
    "$guard_bin/process-list" "$guard_bin/codesign" "$guard_bin/ditto" "$guard_bin/osascript" "$guard_bin/ps"

owner_app="$tmp_root/Owner.app"
mkdir -p "$owner_app/Contents/MacOS"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $bundle_id" \
    "$owner_app/Contents/Info.plist" >/dev/null
owner_executable="$owner_app/Contents/MacOS/Wilted"
installed_clock_app="$guard_destination/Wilted.app"
clock_executable="$installed_clock_app/Contents/MacOS/Wilted"
/bin/sleep 180 &
owner_pid=$!
/bin/sleep 180 &
clock_pid=$!

plant_clock_bundle() {
    local app_path="$1" label="${2:-com.zerodelta.wilted.mac.background}" add_interval="${3:-0}"
    local agent_plist="$app_path/Contents/Library/LaunchAgents/com.zerodelta.wilted.mac.background.plist"
    rm -rf "$app_path"
    mkdir -p "$app_path/Contents/MacOS" "$(dirname "$agent_plist")"
    printf '#!/bin/sh\nexit 0\n' >"$app_path/Contents/MacOS/Wilted"
    chmod +x "$app_path/Contents/MacOS/Wilted"
    /usr/libexec/PlistBuddy \
        -c "Add :CFBundleIdentifier string $bundle_id" \
        -c 'Add :CFBundleExecutable string Wilted' \
        -c 'Add :CFBundleName string Wilted' \
        "$app_path/Contents/Info.plist" >/dev/null
    /usr/libexec/PlistBuddy \
        -c "Add :Label string $label" \
        -c 'Add :BundleProgram string Contents/MacOS/Wilted' \
        -c 'Add :ProgramArguments array' \
        -c 'Add :ProgramArguments:0 string Wilted' \
        -c 'Add :ProgramArguments:1 string --wilted-background-clock' \
        -c 'Add :RunAtLoad bool true' \
        -c 'Add :KeepAlive bool true' \
        -c 'Add :ProcessType string Interactive' \
        -c 'Add :LowPriorityIO bool true' \
        "$agent_plist" >/dev/null
    if [[ "$add_interval" == 1 ]]; then
        /usr/libexec/PlistBuddy -c 'Add :StartInterval integer 60' "$agent_plist" >/dev/null
    fi
}

run_guard() {
    local output_file="$1" pipeline_running="${2:-0}" app_running="${3:-0}"
    local complete_build="${4:-0}" activate_during_build="${5:-0}" xcodebuild_test="${6:-0}"
    local try_background_tick="${7:-0}" process_kind="${8:-gui}"
    PATH="$guard_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        HOME="$test_home" \
        WILTED_INSTALL_LIBRARY_URL="$journal" \
        WILTED_INSTALL_PROCESS_LIST_COMMAND="$guard_bin/process-list" \
        WILTED_TEST_PIPELINE_RUNNING="$pipeline_running" \
        WILTED_TEST_APP_RUNNING="$app_running" \
        WILTED_TEST_OWNER_PID="$owner_pid" \
        WILTED_TEST_OWNER_EXECUTABLE="$owner_executable" \
        WILTED_TEST_CLOCK_PID="$clock_pid" \
        WILTED_TEST_CLOCK_EXECUTABLE="$clock_executable" \
        WILTED_TEST_COMPLETE_BUILD="$complete_build" \
        WILTED_TEST_ACTIVATE_DURING_BUILD="$activate_during_build" \
        WILTED_TEST_XCODEBUILD_TEST="$xcodebuild_test" \
        WILTED_TEST_TRY_BACKGROUND_TICK="$try_background_tick" \
        WILTED_TEST_BACKGROUND_LOCK="$background_lock" \
        WILTED_TEST_BACKGROUND_OPENED_MARKER="$tmp_root/background-opened" \
        WILTED_TEST_BACKGROUND_REFUSED_MARKER="$tmp_root/background-refused" \
        WILTED_TEST_PROCESS_KIND="$process_kind" \
        WILTED_TEST_OTHER_EXECUTABLE="$tmp_root/Other.app/Contents/MacOS/Other" \
        WILTED_TEST_PROCESS_CHECKS="$tmp_root/process-checks" \
        WILTED_TEST_GENERATE_MARKER="$tmp_root/generated" \
        WILTED_TEST_ACTIVE_MARKER="$tmp_root/active" \
        WILTED_TEST_DERIVED="$tmp_root/derived" \
        WILTED_TEST_QUIT_MARKER="$tmp_root/quit" \
        WILTED_TEST_REPLACE_MARKER="$tmp_root/replaced" \
        bash "$installer" "$guard_destination" >"$output_file" 2>&1
}

background_lock_available() {
    /usr/bin/python3 - "$background_lock" <<'PY'
import fcntl
import os
import sys

fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
PY
}

# A scheduled tick arriving during the installer build cannot open the library;
# the same lock remains held through the staged replacement attempt and releases
# on that ordinary failure path.
rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced" \
    "$tmp_root/background-opened" "$tmp_root/background-refused"
if run_guard "$tmp_root/background-lock-race.out" 0 0 1 0 0 1; then
    fail 'stubbed replacement failure unexpectedly completed the installer'
elif ! grep -Fq 'copy to ' "$tmp_root/background-lock-race.out"; then
    fail 'installer did not reach the staged replacement after denying the scheduled tick'
elif [[ "$(cat "$tmp_root/generated")" != x ]]; then
    fail 'one installer request ran the build more than once'
elif [[ ! -e "$tmp_root/background-refused" || -e "$tmp_root/background-opened" ]]; then
    fail 'the scheduled tick was not refused before opening background work'
elif [[ ! -e "$tmp_root/replaced" ]]; then
    fail 'the replacement interleaving fixture did not reach the staged copy'
elif ! background_lock_available; then
    fail 'installer did not release its lock after the replacement failure'
elif [[ "$(stat -f '%Lp' "$background_lock")" != 600 ]]; then
    fail 'installer lock is not owner-only'
else
    pass 'scheduled tick is refused through replacement and lock releases on failure'
fi

assert_guard_refuses() {
    local output_file="$1" signal="$2" pipeline_running="${3:-0}" app_running="${4:-0}" process_kind="${5:-gui}"
    rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
    if run_guard "$output_file" "$pipeline_running" "$app_running" 0 0 0 0 "$process_kind"; then
        fail "$signal did not stop installation"
    elif ! grep -Fqx 'install.error preparation is active; wait for it to finish or stop it in Wilted, then retry' "$output_file"; then
        fail "$signal did not produce the concise active-preparation message"
    elif [[ -e "$tmp_root/generated" ]]; then
        fail "$signal was detected only after installation work began"
    else
        pass "$signal stops installation before build or replacement"
    fi
}

assert_guard_fails_closed() {
    local output_file="$1" label="$2" process_kind="$3"
    rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
    rm -f "$tmp_root/process-checks"
    local expected_message='cannot safely identify a running Wilted process'
    [[ "$process_kind" == helper || "$process_kind" == legacy-short ]] && expected_message='background helper tick is still visible after retries'
    if run_guard "$output_file" 0 1 0 0 0 0 "$process_kind"; then
        fail "$label did not stop installation"
    elif ! grep -Fq "$expected_message" "$output_file"; then
        fail "$label did not produce the fail-closed process message"
    elif [[ -e "$tmp_root/generated" || -e "$tmp_root/quit" || -e "$tmp_root/replaced" ]]; then
        fail "$label was detected after installation work began"
    elif [[ ( "$process_kind" == helper || "$process_kind" == legacy-short ) && "$(cat "$tmp_root/process-checks")" != 3 ]]; then
        fail 'persistent helper detection did not stop after three verified snapshots'
    elif ! kill -0 "$owner_pid" 2>/dev/null || ! kill -0 "$clock_pid" 2>/dev/null; then
        fail "$label signaled an isolated fixture process"
    else
        pass "$label is refused without signaling a process"
    fi
}

assert_guard_fails_closed "$tmp_root/helper-process.out" 'a reserved background helper candidate' helper
assert_guard_fails_closed "$tmp_root/legacy-short-process.out" 'a launchd legacy background-work candidate' legacy-short
assert_guard_fails_closed "$tmp_root/legacy-extra-process.out" 'a legacy background-work candidate with extra arguments' legacy-extra
assert_guard_fails_closed "$tmp_root/helper-reused.out" 'a helper PID now reporting a foreground process' helper-reused
rm -f "$tmp_root/process-checks"
if run_guard "$tmp_root/helper-exited.out" 0 1 0 0 0 0 helper-once; then
    fail 'the helper-exit fixture unexpectedly completed the stubbed installer'
elif [[ ! -e "$tmp_root/generated" ]] || grep -Fq 'background helper tick is still visible' "$tmp_root/helper-exited.out" || grep -Fq 'cannot safely identify a running Wilted process' "$tmp_root/helper-exited.out" || [[ -e "$tmp_root/quit" || -e "$tmp_root/replaced" ]] || ! kill -0 "$owner_pid" 2>/dev/null; then
    fail 'transient helper retry did not resume safely at generation'
else
    pass 'a helper tick that exits during bounded retry does not abort installation'
fi
assert_guard_fails_closed "$tmp_root/unknown-process.out" 'a process with an unreadable command line' unknown
assert_guard_fails_closed "$tmp_root/churn-process.out" 'a PID whose executable changed during inspection' churn
rm -f "$tmp_root/process-checks" "$tmp_root/generated" "$tmp_root/quit" "$tmp_root/replaced"
if run_guard "$tmp_root/late-churn.out" 0 1 1 0 0 0 churn-late; then
    fail 'the installer continued after a PID changed before quit'
elif ! grep -Fq 'process changed before quit; no signal was sent' "$tmp_root/late-churn.out"; then
    fail 'late process churn did not fail closed before the quit request'
    grep -F "install.error" "$tmp_root/late-churn.out" >&2 || true
elif [[ -e "$tmp_root/quit" || -e "$tmp_root/replaced" ]]; then
    fail 'late process churn reached a quit request or replacement'
elif ! kill -0 "$owner_pid" 2>/dev/null; then
    fail 'late process churn signaled the isolated fixture process'
else
    pass 'a PID changing before quit is rechecked and never signaled'
fi
# A live worker is sufficient positive evidence even with no journal store.
# The process-list fixture avoids reading the host process list.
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

# A retry and a fresh ticket both reuse the episode's request ID. A terminal
# result closes only its own attempt. An unreadable row cannot hide valid work.
legacy_journal="$journal"
journal="$tmp_root/attempts.sqlite"
sqlite3 "$journal" <<'SQL'
CREATE TABLE ZPREPARATIONRECORD (ZREQUESTID TEXT, ZSTATUSDATA BLOB);
INSERT INTO ZPREPARATIONRECORD VALUES
  ('podcast-prepare|fixture', CAST('{"terminalResult":{"outcome":"succeeded"}}' AS BLOB)),
  ('podcast-prepare|fixture', CAST('{"attempt":{"requestSequence":7,"attemptCount":1},"terminalResult":{"outcome":"succeeded"}}' AS BLOB)),
  ('podcast-prepare|fixture', CAST('{"attempt":{"requestSequence":7,"attemptCount":2},"detail":"working"}' AS BLOB));
SQL
assert_guard_refuses "$tmp_root/retry-guard.out" 'retry after a terminal attempt' 0 1
sqlite3 "$journal" <<'SQL'
INSERT INTO ZPREPARATIONRECORD VALUES
  ('podcast-prepare|invalid', CAST('invalid' AS BLOB)),
  ('podcast-prepare|fixture', CAST('{"attempt":{"requestSequence":7,"attemptCount":2},"terminalResult":{"outcome":"failed"}}' AS BLOB)),
  ('podcast-prepare|fixture', CAST('{"attempt":{"requestSequence":8,"attemptCount":1},"detail":"working"}' AS BLOB));
SQL
assert_guard_refuses "$tmp_root/new-ticket-guard.out" 'new ticket after a terminal attempt' 0 1
sqlite3 "$journal" <<'SQL'
INSERT INTO ZPREPARATIONRECORD VALUES
  ('podcast-prepare|fixture', CAST('{"attempt":{"requestSequence":8,"attemptCount":1},"terminalResult":{"outcome":"succeeded"}}' AS BLOB));
SQL
rm -f "$tmp_root/generated"
if run_guard "$tmp_root/complete-attempts.out" 0 1 || [[ ! -e "$tmp_root/generated" ]]; then
    fail 'completed attempts with a live app did not reach the stubbed build'
else
    pass 'completed attempts with a live app preserve install flow'
fi
journal="$legacy_journal"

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

# Sleeping clock regressions under the installer lock:
# - Verified idle clock ('Wilted --wilted-background-clock' or confirmed full
#   path) at the installed app path is omitted under the held installer lock,
#   never triggers quit/signals, and is not mistaken for an external test host
#   or a crashed-journal owner.
# - Active clock holding background-install.lock blocks installation up front,
#   and querying running PIDs without holding the lock refuses to omit it.
# - Unverified bundles, invalid plists, malformed arguments, and reused PIDs
#   fail closed without signalling any process.
plant_clock_bundle "$installed_clock_app"
sqlite3 "$journal" \
    "INSERT INTO ZPREPARATIONRECORD VALUES ('podcast-prepare|crashed-clock', '{\"detail\":\"residue\"}');"
for clock_mode in 'clock-short:launchd short clock arguments' 'clock-full-path:confirmed path clock arguments'; do
    kind="${clock_mode%%:*}"
    label="${clock_mode#*:}"
    rm -rf "$tmp_root/derived"
    rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
    if run_guard "$tmp_root/$kind.out" 0 1 1 0 1 0 "$kind"; then
        fail "$label unexpectedly completed past the deliberate copy failure"
    elif ! grep -Fq 'copy to ' "$tmp_root/$kind.out" || [[ ! -e "$tmp_root/replaced" ]]; then
        fail "$label did not reach staged replacement with an idle clock resident"
    elif [[ -e "$tmp_root/quit" ]]; then
        fail "$label sent a quit request when only the verified idle clock was running"
    elif ! kill -0 "$clock_pid" 2>/dev/null || ! kill -0 "$owner_pid" 2>/dev/null; then
        fail "$label signaled a fixture process"
    else
        pass "$label is omitted under the installer lock without quit or signal"
    fi
done

# While both the GUI window owner and the verified idle clock are running, a
# non-terminal preparation journal still blocks installation.
assert_guard_refuses "$tmp_root/clock-and-gui-active.out" 'non-terminal journal with GUI and idle clock' 0 1 clock-and-gui

# Once that journal row is terminal, quitting stops the GUI owner while leaving
# the resident idle clock unsignalled through replacement.
sqlite3 "$journal" \
    "INSERT INTO ZPREPARATIONRECORD VALUES ('podcast-prepare|crashed-clock', '{\"terminalResult\":{\"outcome\":\"succeeded\"}}');"
rm -rf "$tmp_root/derived"
rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
if run_guard "$tmp_root/clock-and-gui.out" 0 1 1 0 0 0 clock-and-gui; then
    fail 'clock-and-gui unexpectedly completed past the deliberate copy failure'
elif [[ ! -e "$tmp_root/quit" || ! -e "$tmp_root/replaced" ]] || ! grep -Fq 'copy to ' "$tmp_root/clock-and-gui.out"; then
    fail 'clock-and-gui did not quit the GUI copy and proceed to replacement with the idle clock resident'
elif ! kill -0 "$clock_pid" 2>/dev/null || ! kill -0 "$owner_pid" 2>/dev/null; then
    fail 'clock-and-gui signaled an isolated fixture process'
else
    pass 'installer quits the GUI copy while keeping the verified idle clock unsignalled'
fi

# Active clock work holds background-install.lock, so installation stops before
# build, quit, or replacement; and without holding that lock, PID classification
# refuses to omit a clock process.
active_lock_ready="$tmp_root/active-lock-ready"
active_lock_release="$tmp_root/active-lock-release"
rm -f "$active_lock_ready" "$active_lock_release" "$tmp_root/generated" "$tmp_root/quit" "$tmp_root/replaced"
/usr/bin/python3 - "$background_lock" "$active_lock_ready" "$active_lock_release" <<'PY' >/dev/null 2>&1 &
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
active_lock_pid=$!
for ((attempt = 0; attempt < 500; attempt++)); do
    [[ -e "$active_lock_ready" ]] && break
    sleep 0.01
done
if [[ ! -e "$active_lock_ready" ]]; then
    fail 'active clock lock fixture did not acquire background-install.lock'
elif run_guard "$tmp_root/active-clock-lock.out" 0 1 0 0 0 0 clock-short; then
    fail 'installer proceeded while an active clock held background-install.lock'
elif ! grep -Fq 'background work or another install is active' "$tmp_root/active-clock-lock.out"; then
    fail 'active clock lock contention did not explain that background work is active'
elif [[ -e "$tmp_root/generated" || -e "$tmp_root/quit" || -e "$tmp_root/replaced" ]]; then
    fail 'active clock lock contention ran build, quit, or replace'
elif ! kill -0 "$clock_pid" 2>/dev/null; then
    fail 'active clock lock contention signaled the clock fixture'
else
    pass 'an active clock holding the installer lock stops installation without signals'
fi
: >"$active_lock_release"
wait "$active_lock_pid" 2>/dev/null || true
active_lock_pid=''

unlocked_pids=''
if unlocked_pids="$(
    PATH="$guard_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        HOME="$test_home" \
        WILTED_BACKGROUND_INSTALL_LOCK_FD='' \
        WILTED_TEST_APP_RUNNING=1 \
        WILTED_TEST_PROCESS_KIND=clock-short \
        WILTED_TEST_CLOCK_PID="$clock_pid" \
        WILTED_TEST_CLOCK_EXECUTABLE="$clock_executable" \
        wilted_running_bundle_pids "$bundle_id" "$installed_clock_app"
)"; then
    fail "clock process was omitted without holding the installer lock: ${unlocked_pids:-<empty>}"
elif [[ -n "$unlocked_pids" ]]; then
    fail "unlocked clock query emitted signallable PIDs: $unlocked_pids"
else
    pass 'clock omission is refused unless the installer lock is verifiably held'
fi

assert_guard_fails_closed "$tmp_root/clock-extra.out" 'a clock command with malformed extra arguments' clock-extra
assert_guard_fails_closed "$tmp_root/clock-short-extra.out" 'a short clock command with malformed extra arguments' clock-short-extra
assert_guard_fails_closed "$tmp_root/clock-bad-argv0.out" 'a clock command with an unverified argv0 token' clock-bad-argv0
assert_guard_fails_closed "$tmp_root/clock-mismatched-path.out" 'a clock command naming a different bundle executable' clock-mismatched-path
assert_guard_fails_closed "$tmp_root/clock-churn.out" 'a clock PID whose executable changed during verification' clock-churn
assert_guard_fails_closed "$tmp_root/helper-to-clock.out" 'a legacy helper PID reused by a clock process' helper-to-clock

plant_clock_bundle "$owner_app"
assert_guard_fails_closed "$tmp_root/clock-uninstalled.out" 'a clock process running from a bundle outside the destination' clock-uninstalled-bundle
rm -rf "$owner_app"
mkdir -p "$owner_app/Contents/MacOS"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $bundle_id" "$owner_app/Contents/Info.plist" >/dev/null

plant_clock_bundle "$installed_clock_app" 'com.example.wrong.label'
assert_guard_fails_closed "$tmp_root/clock-wrong-label.out" 'a clock process whose installed plist has the wrong label' clock-short
plant_clock_bundle "$installed_clock_app" 'com.zerodelta.wilted.mac.background' 1
assert_guard_fails_closed "$tmp_root/clock-wrong-schedule.out" 'a clock process whose installed plist carries StartInterval' clock-short

plant_clock_bundle "$installed_clock_app"
rm -f "$tmp_root/process-checks" "$tmp_root/generated" "$tmp_root/quit" "$tmp_root/replaced"
if run_guard "$tmp_root/gui-to-clock-late.out" 0 1 1 0 0 0 gui-to-clock-late; then
    fail 'the installer continued after a GUI PID changed into the clock before quit'
elif ! grep -Fq 'process changed before quit; no signal was sent' "$tmp_root/gui-to-clock-late.out"; then
    fail 'a GUI PID reused by the clock before quit did not fail closed'
    grep -F "install.error" "$tmp_root/gui-to-clock-late.out" >&2 || true
elif [[ -e "$tmp_root/quit" || -e "$tmp_root/replaced" ]]; then
    fail 'a GUI PID reused by the clock reached quit or replacement'
elif ! kill -0 "$clock_pid" 2>/dev/null; then
    fail 'a GUI PID reused by the clock was signaled'
else
    pass 'a GUI PID reused by the clock before quit is never signaled'
fi
rm -rf "$installed_clock_app"

# Keep the intentional termination last. Earlier cases need both processes alive.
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

assert_installer_contains 'wilted_acquire_background_install_lock "$0" "$@"' \
    'takes the after-Quit worker interlock before installation work'
if grep -Fq 'background work or another install is active; wait for it to finish or stop it in Wilted, then retry' "$library"; then
    pass 'lock contention explains how to clear it'
else
    fail 'lock contention has no recovery instruction'
fi
assert_installer_contains 'wilted_has_background_agent "$target"' \
    'recognizes an installed background-enabled app before replacement'
assert_installer_contains 'wilted_background_agent_contract_valid "$app"' \
    'requires the candidate launch contract before replacing a background-enabled app'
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
