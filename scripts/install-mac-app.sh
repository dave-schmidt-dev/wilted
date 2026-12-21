#!/usr/bin/env bash
set -Eeuo pipefail

# Builds the Mac app and installs it as the locally running copy.
#
# Development, not Debug or Release. Development is the live build: it compiles
# WILTED_CLOUDKIT_LIVE and carries WiltedMac/WiltedMac.entitlements (the
# iCloud.com.zerodelta.wilted CloudKit container, development push), so the
# installed app runs the library publisher by default against the Development
# CloudKit environment. Debug compiles no live transport and stays the unit-test
# configuration; Release is the separate Production (Developer ID) build.
#
# Signing uses the Development configuration's own Apple Development identity
# and the provisioning profile already cached on this Mac. The build never
# passes -allowProvisioningUpdates, so it never contacts the developer portal;
# a missing or expired cached profile fails the build here, and refreshing it
# is an attended step in Xcode. The Apple Development signature keeps a
# certificate-anchored designated requirement, which is what keeps the
# Documents TCC grant for com.zerodelta.wilted.mac alive across rebuilds.
#
# Idempotent: run it again after any change and the installed copy is replaced
# in place. A running copy is quit first, because ditto over a live bundle
# leaves a half-replaced app. The shipped product is Wilted.app; a previous
# WiltedMac.app from before the rename is moved to the Trash after its bundle
# identifier is verified, so the identifier resolves to one bundle.
#
# Usage: scripts/install-mac-app.sh [destination-dir]   (default: /Applications)

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/app-identity.sh
source "$repo_root/scripts/lib/app-identity.sh"
# shellcheck source=lib/source-stamp.sh
source "$repo_root/scripts/lib/source-stamp.sh"
wilted_acquire_background_install_lock "$0" "$@" || exit $?
# The first pass reexecs this script after taking the lock. Its shell must not
# resume after that locked pass returns, or one install request would run twice.
[[ -n "${WILTED_BACKGROUND_INSTALL_LOCK_FD:-}" ]] || exit 0
destination_dir="${1:-/Applications}"
bundle_id='com.zerodelta.wilted.mac'
# The shipped bundle and executable. The Xcode target and scheme stay named
# WiltedMac, so every test host and gate path still resolves the same target.
product='Wilted'
legacy_app_name='WiltedMac.app'
app_name="$product.app"
target="$destination_dir/$app_name"
build_cache="$repo_root/scripts/build-with-cache.py"
derived=''
build_log="$repo_root/.logs/install-mac-app.log"
configuration='Development'
container='iCloud.com.zerodelta.wilted'
source_commit=''

status() { printf '%s\n' "$*" >&2; }

wilted_refresh_running_pids() {
  local query_status
  if running_pids="$(wilted_running_bundle_pids "$bundle_id" "$target")"; then
    return 0
  else
    query_status=$?
  fi
  if (( query_status == 3 )); then
    status 'install.error a background helper tick is still visible after retries; wait for it to finish, then retry'
  else
    status 'install.error cannot safely identify a running Wilted process; wait for it to exit, then retry'
  fi
  return 1
}

wilted_require_gui_signal_target() {
  local pid="$1" phase="$2" verify_status
  if wilted_verify_gui_process_retry "$pid" "$bundle_id" "" "$target"; then
    return 0
  else
    verify_status=$?
  fi
  if (( verify_status == 3 )); then
    status 'install.error a background helper tick is still visible after retries; no signal was sent, wait for it to finish and retry'
  elif (( verify_status == 2 || verify_status == 4 )); then
    status "install.error a Wilted process changed before $phase; no signal was sent, retry after it exits"
  else
    status "install.error a Wilted process exited before $phase; no signal was sent, retry the install"
  fi
  return 1
}

# Installation quits every running app copy before replacing its bundle. A
# preparation belongs to that process, so interrupting it wastes the run and
# leaves its journal without a terminal entry. These checks deliberately fail
# only on positive evidence: an unavailable process tool, absent/unreadable
# store, or an older store schema does not turn installation into a dead end.
# Only a Python interpreter running a script named wilted_pipeline.py is the
# worker. An unrelated command line that merely mentions the word (a shell's
# -c string, an editor, a grep) is not. Tests name a fixture command that
# prints `pid command` lines in WILTED_INSTALL_PROCESS_LIST_COMMAND.
wilted_pipeline_is_running() {
  local pid command_line
  # A Python interpreter (python3, python3.12, or the framework's .../MacOS/Python),
  # its own flags, then a script path ending in /wilted_pipeline.py. Paths may
  # contain spaces ("Application Support"), so the whole line is matched, not words.
  local interpreter='(^|/)[Pp]ython[0-9.]*( -[A-Za-z]+)*'
  local worker="$interpreter /.*/wilted_pipeline[.]py( |\$)"
  local inline="$interpreter -[cm]( |\$)"
  if [[ -n "${WILTED_INSTALL_PROCESS_LIST_COMMAND:-}" ]]; then
    command -v "$WILTED_INSTALL_PROCESS_LIST_COMMAND" >/dev/null 2>&1 || return 1
  else
    command -v ps >/dev/null 2>&1 || return 1
  fi
  while read -r pid command_line; do
    [[ -n "$pid" && -n "$command_line" ]] || continue
    # `-c` and `-m` end the interpreter's options: what follows is code or a
    # module name, never a script path.
    [[ "$command_line" =~ $inline ]] && continue
    [[ "$command_line" =~ $worker ]] && return 0
  done < <(
    if [[ -n "${WILTED_INSTALL_PROCESS_LIST_COMMAND:-}" ]]; then
      "$WILTED_INSTALL_PROCESS_LIST_COMMAND" 2>/dev/null
    else
      ps -axo pid=,command= 2>/dev/null
    fi
  )
  return 1
}

wilted_podcast_preparation_is_journalled() {
  local library_url="${WILTED_INSTALL_LIBRARY_URL:-${HOME:-}/Library/Application Support/Wilted/library.sqlite}"
  local found
  [[ -f "$library_url" ]] || return 1
  command -v sqlite3 >/dev/null 2>&1 || return 1
  # Retries share the episode's request ID. Match the journal's attempt
  # identity in one pass. Legacy entries have two NULLs and group by request.
  found="$(sqlite3 -readonly "$library_url" \
    "SELECT 1 FROM ZPREPARATIONRECORD
     WHERE ZREQUESTID LIKE 'podcast-prepare|%' AND json_valid(CAST(ZSTATUSDATA AS TEXT))
     GROUP BY ZREQUESTID,
              json_extract(CAST(ZSTATUSDATA AS TEXT), '\$.attempt.requestSequence'),
              json_extract(CAST(ZSTATUSDATA AS TEXT), '\$.attempt.attemptCount')
     HAVING count(json_extract(CAST(ZSTATUSDATA AS TEXT), '\$.terminalResult')) = 0
     LIMIT 1;" \
    2>/dev/null)" || return 1
  [[ "$found" == '1' ]]
}

wilted_refuse_active_preparation() {
  # A journal row alone may be the residue of a crash. Treat it as current only
  # while a process running from this app's bundle still owns the preparation.
  local app_is_running=false running_pids
  wilted_refresh_running_pids || return 1
  [[ -n "$running_pids" ]] && app_is_running=true
  if wilted_pipeline_is_running || { "$app_is_running" && wilted_podcast_preparation_is_journalled; }; then
    status 'install.error preparation is active; wait for it to finish or stop it in Wilted, then retry'
    return 1
  fi
}

[[ -d "$destination_dir" && -w "$destination_dir" ]] ||
  { status "install.error destination is not a writable directory: $destination_dir"; exit 1; }

# A copy that xcodebuild launched to host a test run belongs to that run: the
# installer quit one mid-test on 2026-11-22 and failed the run's Mac leg. While
# an `xcodebuild test` is running, any copy outside the install destination is
# taken to be its host, and the install waits for the run instead. With no test
# running, a leftover copy is quit with the rest (the 2026-09-01 stale build).
wilted_refuse_live_test_host() {
  local pid path app canonical_app canonical_target canonical_legacy
  command -v pgrep >/dev/null 2>&1 || return 0
  pgrep -f 'xcodebuild.*[[:space:]](test|test-without-building)([[:space:]]|$)' >/dev/null 2>&1 || return 0
  canonical_target="$(wilted_canonical_bundle_path "$target" 2>/dev/null || true)"
  canonical_legacy="$(wilted_canonical_bundle_path "$destination_dir/$legacy_app_name" 2>/dev/null || true)"
  while read -r pid path; do
    [[ -n "$pid" && "$path" == *.app/Contents/MacOS/* ]] || continue
    app="${path%%.app/Contents/MacOS/*}.app"
    [[ "$(wilted_bundle_identifier "$app")" == "$bundle_id" ]] || continue
    [[ "$app" == "$target" ]] && continue
    [[ "$app" == "$destination_dir/$legacy_app_name" ]] && continue
    canonical_app="$(wilted_canonical_bundle_path "$app" 2>/dev/null || true)"
    [[ -n "$canonical_app" && "$canonical_app" == "$canonical_target" ]] && continue
    [[ -n "$canonical_app" && "$canonical_app" == "$canonical_legacy" ]] && continue
    status "install.error a test run is using a test copy of Wilted (pid $pid); retry after it ends"
    return 1
  done < <(ps -axo pid=,comm= 2>/dev/null || true)
}

wilted_refuse_active_preparation || exit 1
wilted_refuse_live_test_host || exit 1

command -v xcodegen >/dev/null 2>&1 || { status 'install.error missing xcodegen'; exit 1; }
command -v xcodebuild >/dev/null 2>&1 || { status 'install.error missing xcodebuild'; exit 1; }
derived="$(python3 "$build_cache" path xcode mac-install)"
mkdir -p "$repo_root/.logs"

status 'install.generate project'
xcodegen generate --spec "$repo_root/project.yml" --project "$repo_root" --project-root "$repo_root" >/dev/null

source_commit="$(wilted_source_stamp "$repo_root")"
status "install.stamp commit=$source_commit"

# Xcode's signing pass rejects Finder metadata on a prior app product.
# The helper removes it under the same lock that serializes the build.
status "install.build configuration=$configuration"
python3 "$build_cache" run xcode mac-install --clean-app-product -- xcodebuild build \
  -project "$repo_root/Wilted.xcodeproj" \
  -scheme WiltedMac \
  -configuration "$configuration" \
  -destination 'platform=macOS' \
  WILTED_SOURCE_COMMIT="$source_commit" \
  -quiet >"$build_log" 2>&1 || {
    status 'install.build failed; last 40 lines follow'
    tail -40 "$build_log" >&2
    status 'install.hint a missing or expired cached Mac Development profile is refreshed in Xcode (attended); this script never asks the portal'
    exit 1
  }

app="$derived/Build/Products/$configuration/$app_name"
[[ -n "$app" && -d "$app" ]] || { status 'install.error no app product was produced'; exit 1; }

# Refuse to install something that is not this app, rather than overwriting
# whatever happens to share the product name.
built_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)"
[[ "$built_id" == "$bundle_id" ]] ||
  { status "install.error built bundle identifier is '$built_id', expected '$bundle_id'"; exit 1; }
# The bundle's metadata must name the executable that is actually inside it.
# A stale Info.plist or a copied old bundle otherwise produces an app that
# LaunchServices and `open` cannot start for no visible reason.
built_executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist" 2>/dev/null || true)"
[[ "$built_executable" == "$product" ]] ||
  { status "install.error built bundle executable is '$built_executable', expected '$product'"; exit 1; }
[[ -x "$app/Contents/MacOS/$built_executable" ]] ||
  { status "install.error built bundle has no executable at Contents/MacOS/$built_executable"; exit 1; }
built_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$app/Contents/Info.plist" 2>/dev/null || true)"
[[ "$built_name" == "$product" ]] ||
  { status "install.error built bundle name is '$built_name', expected '$product'"; exit 1; }
built_commit="$(/usr/libexec/PlistBuddy -c 'Print :WiltedSourceCommit' "$app/Contents/Info.plist" 2>/dev/null || true)"
[[ "$built_commit" == "$source_commit" ]] ||
  { status "install.error built app carries source commit '$built_commit', expected '$source_commit'"; exit 1; }
codesign --verify --strict "$app" || { status 'install.error built app failed signature verification'; exit 1; }

# The live build is only useful with its CloudKit entitlement; without it the
# app would select the library publisher and fail every call. Checked before
# anything running is quit or replaced.
entitlements="$(codesign --display --entitlements :- "$app" 2>/dev/null || true)"
[[ "$entitlements" == *"$container"* ]] ||
  { status "install.error built app does not carry the $container entitlement"; exit 1; }
[[ "$(tr -d '[:space:]' <<<"$entitlements")" == *'aps-environment</key><string>development</string>'* ]] ||
  { status 'install.error built app does not carry the development push entitlement'; exit 1; }
[[ -f "$app/Contents/embedded.provisionprofile" ]] ||
  { status 'install.error built app has no embedded provisioning profile'; exit 1; }
status "install.audit configuration=$configuration entitlement=$container profile=embedded"

if [[ -e "$target" ]]; then
  existing_id="$(wilted_bundle_identifier "$target")"
  [[ "$existing_id" == "$bundle_id" ]] ||
    { status "install.error $target exists and is not $bundle_id; refusing to replace it"; exit 1; }
fi
if { [[ -e "$target" ]] && wilted_has_background_agent "$target"; } || wilted_has_background_agent "$app"; then
  if ! wilted_background_agent_contract_valid "$app"; then
    status 'install.error built app is missing the installed background worker contract; the current app was left in place'
    exit 1
  fi
fi

# The former product name is this app's known predecessor: the identifier never
# changed, so an old WiltedMac.app still claims the same identity. It is
# retired to the Trash after every audit passes, never deleted here. Claiming
# the ignore slot only when its identifier is ours keeps a foreign bundle at
# that path visible to the conflict scan instead of silently skipping it.
legacy_app="$destination_dir/$legacy_app_name"
legacy_ignore=''
if [[ -d "$legacy_app" && "$(wilted_bundle_identifier "$legacy_app")" == "$bundle_id" ]]; then
  legacy_ignore="$legacy_app"
fi

# The check above covers one path. LaunchServices does not: it resolves the
# identifier across every registered bundle, so a second app in the destination
# claiming $bundle_id makes the click a coin flip regardless of what is written
# here. Refuse and name it rather than deleting someone else's app.
conflicts=()
while IFS= read -r conflict; do
  [[ -n "$conflict" ]] && conflicts+=("$conflict")
done < <(wilted_conflicting_bundles "$destination_dir" "$bundle_id" "$target" "$legacy_ignore")
if (( ${#conflicts[@]} > 0 )); then
  status "install.error another bundle in $destination_dir already claims $bundle_id:"
  for conflict in "${conflicts[@]}"; do status "install.error   $conflict"; done
  status 'install.error move it to the Trash and run this again; two bundles for one identifier'
  status 'install.error make which binary launches unpredictable'
  exit 1
fi

# Every running copy, not just the one at the install path: on 2026-09-01 the
# owner was running a stale gate build from build/quickcheck, which an install
# keyed on $target would have left running and believing itself current.
# Recheck at the last safe point: preparation may have started while the build
# above was running.
wilted_refuse_active_preparation || exit 1
wilted_refuse_live_test_host || exit 1
running=()
wilted_refresh_running_pids || exit 1
initial_running="$running_pids"
while IFS= read -r pid; do
  [[ -n "$pid" ]] && running+=("$pid")
done <<<"$running_pids"
if (( ${#running[@]} > 0 )); then
  for pid in "${running[@]}"; do
    wilted_require_gui_signal_target "$pid" quit || exit 1
  done
  wilted_refresh_running_pids || exit 1
  [[ "$initial_running" == "$running_pids" ]] || {
    status 'install.error the Wilted process set changed before quit; no signal was sent, retry after it exits'
    exit 1
  }
  status 'install.quit requests=verified foreground app copies'
  osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
  # A copy the Apple Event did not reach (a second bundle under the same
  # identifier only sometimes answers) gets a plain terminate, then a kill.
  # Each is a request; the install proceeds only once the process list is
  # empty, otherwise the old binary outlives the bundle it was loaded from and
  # keeps running while believing itself current.
  wait_status=0
  wilted_wait_for_bundle_exit "$bundle_id" 5 "$target" || wait_status=$?
  if (( wait_status == 3 )); then
    status 'install.error a background helper tick is still visible after retries; no signal was sent, wait for it to finish and retry'
    exit 1
  elif (( wait_status == 2 )); then
    status 'install.error a changing or unknown Wilted process appeared; no signal was sent, retry after it exits'
    exit 1
  elif (( wait_status == 1 )); then
    wilted_refresh_running_pids || exit 1
    while IFS= read -r pid; do
      [[ -n "$pid" ]] || continue
      wilted_require_gui_signal_target "$pid" terminate || exit 1
      kill -TERM "$pid" 2>/dev/null || true
    done <<<"$running_pids"

    wait_status=0
    wilted_wait_for_bundle_exit "$bundle_id" 5 "$target" || wait_status=$?
    if (( wait_status == 3 )); then
      status 'install.error a background helper tick is still visible after retries; no further signal was sent, wait for it to finish and retry'
      exit 1
    elif (( wait_status == 2 )); then
      status 'install.error a changing or unknown Wilted process appeared; no further signal was sent, retry after it exits'
      exit 1
    elif (( wait_status == 1 )); then
      wilted_refresh_running_pids || exit 1
      while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        wilted_require_gui_signal_target "$pid" kill || exit 1
        kill -KILL "$pid" 2>/dev/null || true
      done <<<"$running_pids"
      wait_status=0
      wilted_wait_for_bundle_exit "$bundle_id" 3 "$target" || wait_status=$?
      if (( wait_status == 3 )); then
        status 'install.error a background helper tick is still visible after retries; no further signal was sent, wait for it to finish and retry'
        exit 1
      elif (( wait_status != 0 )); then
        status 'install.error a verified foreground app process would not exit; the installed app was left in place'
        exit 1
      fi
    fi
  fi
fi

# Every audit passed and every running copy is gone, so the known predecessor
# can leave the destination. It goes to the Trash, not the void: the move is
# verified by identifier inside the helper, and a failed replacement moves it
# back below. Retiring any earlier would either hide a running copy from the
# quit loop (its bundle path disappears from ps) or strand the owner with no
# app if the build turned out unusable.
legacy_report=''
legacy_report="$(wilted_retire_legacy_install "$destination_dir" "$bundle_id" "$target" "$legacy_app_name")" || {
  status 'install.error could not retire the previous WiltedMac.app; it was left in place'
  exit 1
}
while IFS=$'\t' read -r legacy_path legacy_trash; do
  [[ -n "$legacy_path" ]] || continue
  status "install.legacy moved=$legacy_path trash=$legacy_trash"
done <<<"$legacy_report"

restore_legacy_on_failure() {
  [[ -n "$legacy_report" ]] || return 0
  if wilted_restore_retired_install "$legacy_report"; then
    status 'install.legacy restored=previous app is back in the destination'
  else
    status 'install.error could not restore the previous app; it remains in the Trash'
  fi
}

wilted_replace_bundle "$app" "$target" || {
  restore_legacy_on_failure
  status "install.error copy to $target failed; the previously installed app is unchanged"
  exit 1
}
if ! codesign --verify --strict "$target"; then
  restore_legacy_on_failure
  status 'install.error installed app failed signature verification'
  exit 1
fi

# Stale products under the repo's legacy build roots are deleted, not merely
# unregistered; the shared .build/xcode cache is retained: Spotlight indexes ~/Documents and the Dock remembers paths, so
# a bundle that still exists can be launched by path and re-register itself.
# That is how an eleven-hour-old build/quickcheck app came back an hour after
# a clean install. Bundles outside the repo and in the shared cache are retained.
while IFS= read -r pruned; do
  [[ -n "$pruned" ]] && status "install.prune removed=$pruned"
done < <(wilted_prune_build_products "$repo_root" "$bundle_id" "$app")

# Gate and capture runs build into temp roots they then delete, and every one of
# those bundles registered under this identifier on the way past. The records
# survive the deletion, so they are swept here where exactly one path is known
# to be the right answer.
status 'install.register sweep'
wilted_sweep_registrations "$bundle_id" "$target"

# The check that would have caught the 2026-09-01 failure. Writing the bundle
# proves nothing about what a click resolves to; only asking LaunchServices does.
registered=()
while IFS= read -r path; do
  [[ -n "$path" ]] && registered+=("$path")
done < <(wilted_registered_bundle_paths "$bundle_id")
if (( ${#registered[@]} != 1 )) || [[ "${registered[0]}" != "$target" ]]; then
  status "install.error $bundle_id does not resolve to $target after the sweep; registered paths:"
  if (( ${#registered[@]} == 0 )); then
    status 'install.error   (none)'
  else
    for path in "${registered[@]}"; do status "install.error   $path"; done
  fi
  exit 1
fi
status "install.register resolves=$target"

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$target/Contents/Info.plist" 2>/dev/null || echo unknown)"
# The stamp carries -dirty: a plain revision stamped from a dirty tree names a
# commit the installed binary was not built from.
status "install.complete path=$target version=$version commit=$source_commit"
