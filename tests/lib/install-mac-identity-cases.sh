#!/usr/bin/env bash
# Identity-helper cases for tests/test-install-mac-app.sh. Sourced, not run
# directly: the caller owns fail/pass, failures, bundle_id, tmp_root and the
# loaded script library.

plant_bundle() {
    local path="$1" identifier="$2"
    mkdir -p "$path/Contents/MacOS"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string '"$identifier" \
        "$path/Contents/Info.plist" >/dev/null
}

destination="$tmp_root/Applications"
mkdir -p "$destination"
target="$destination/Wilted.app"

# 1. A clean destination holding only the target reports no conflict.
plant_bundle "$target" "$bundle_id"
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$target")"
if [[ -n "$conflicts" ]]; then
    fail "clean destination reported conflicts: $conflicts"
else
    pass 'clean destination has no conflict'
fi

# 2. A second bundle claiming the same identifier is reported by path. This is
#    the 2026-09-01 failure: two apps in /Applications both claimed
#    com.zerodelta.wilted.mac, and the installer's one-path check saw nothing
#    wrong.
plant_bundle "$destination/Wilted (hand copy).app" "$bundle_id"
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$target")"
if [[ "$conflicts" != "$destination/Wilted (hand copy).app" ]]; then
    fail "planted duplicate not reported; got: ${conflicts:-<none>}"
else
    pass 'planted duplicate is reported by path'
fi

# 3. An unrelated app in the destination is not a conflict.
plant_bundle "$destination/Unrelated.app" 'com.example.unrelated'
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$target")"
if [[ "$conflicts" != "$destination/Wilted (hand copy).app" ]]; then
    fail "unrelated bundle changed the conflict set: ${conflicts:-<none>}"
else
    pass 'unrelated identifiers are ignored'
fi

# 4. A duplicate one folder down is still a duplicate; LaunchServices does not
#    care that macOS groups some apps into subfolders.
mkdir -p "$destination/Utilities"
plant_bundle "$destination/Utilities/Wilted.app" "$bundle_id"
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$target")"
if ! grep -Fq "$destination/Utilities/Wilted.app" <<<"$conflicts"; then
    fail "nested duplicate not reported; got: ${conflicts:-<none>}"
else
    pass 'nested duplicate is reported'
fi

# 5. Nested helper apps inside a bundle are not scanned; they carry their own
#    identifiers and are not separately launchable candidates.
rm -rf "$destination/Utilities" "$destination/Wilted (hand copy).app"
plant_bundle "$target/Contents/Library/LoginItems/Helper.app" "$bundle_id"
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$target")"
if [[ -n "$conflicts" ]]; then
    fail "descended into the target bundle: $conflicts"
else
    pass 'nested helper apps are not scanned'
fi

# 6. A missing destination is not a crash.
if ! wilted_conflicting_bundles "$tmp_root/absent" "$bundle_id" "$target" >/dev/null; then
    fail 'scanning a missing directory returned non-zero'
else
    pass 'missing destination is handled'
fi

# 7. Identifier read back from a planted bundle.
if [[ "$(wilted_bundle_identifier "$target")" != "$bundle_id" ]]; then
    fail 'wilted_bundle_identifier did not read the planted identifier'
else
    pass 'identifier is read from Info.plist'
fi

# 8. The registration dump parser survives being handed nothing.
if ! wilted_registered_bundle_paths 'com.example.nothing.registered' >/dev/null 2>&1; then
    fail 'wilted_registered_bundle_paths returned non-zero for an unregistered id'
else
    pass 'unregistered identifier is handled'
fi

# 9. Stale products under the repo's build roots are deleted, the kept product
#    and other identifiers are not, and nothing outside those roots is touched.
#    This is the 2026-09-01 relaunch failure: an old build/quickcheck app
#    outlived the registration sweep and won the next click.
fake_repo="$tmp_root/repo"
kept="$fake_repo/.build/xcode/Build/Products/Debug/Wilted.app"
other_cache="$fake_repo/.build/xcode/Build/Products/Development/Wilted.app"
stale="$fake_repo/build/quickcheck/Build/Products/Debug/Wilted.app"
legacy_stale="$fake_repo/build/quickcheck/Build/Products/Debug/WiltedMac.app"
runner="$fake_repo/build/quickcheck/Build/Products/Debug/WiltedMacUITests-Runner.app"
outside="$tmp_root/elsewhere/Wilted.app"
plant_bundle "$kept" "$bundle_id"
plant_bundle "$other_cache" "$bundle_id"
plant_bundle "$stale" "$bundle_id"
plant_bundle "$legacy_stale" "$bundle_id"
plant_bundle "$runner" 'com.zerodelta.wilted.mac.uitests.xctrunner'
plant_bundle "$outside" "$bundle_id"
pruned="$(wilted_prune_build_products "$fake_repo" "$bundle_id" "$kept")"
if [[ "$pruned" != "$stale"$'\n'"$legacy_stale" ]]; then
    fail "prune reported the wrong set; got: ${pruned:-<none>}"
elif [[ -d "$stale" || -d "$legacy_stale" ]]; then
    fail 'prune reported a stale product but left it in place'
elif [[ ! -d "$kept" || ! -d "$other_cache" || ! -d "$runner" || ! -d "$outside" ]]; then
    fail 'prune removed the kept product, another identifier, or a bundle outside the repo'
else
    pass 'stale build products are pruned; shared cache, foreign, and outside bundles survive'
fi
if ! wilted_prune_build_products "$tmp_root/absent" "$bundle_id" "$kept" >/dev/null; then
    fail 'pruning a repo without build roots returned non-zero'
else
    pass 'missing build roots are handled'
fi

# 10. A running copy is found by the identifier of the bundle it runs from,
#     wherever that bundle is. A symlink to a system binary stands in for the
#     app: a copied one is killed by the platform-binary check and raises a
#     crash dialog, and a script's `comm` is its interpreter.
running_app="$tmp_root/Running.app"
mkdir -p "$running_app/Contents/MacOS"
ln -s /bin/sleep "$running_app/Contents/MacOS/Running"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.example.wilted-install-test' \
    "$running_app/Contents/Info.plist" >/dev/null
# Waits (up to 5 s) until the forked shell has exec'd the fixture executable, so a
# loaded host cannot make a check see the shell instead of the copy.
wait_for_running_exec() {
    local pid="$1" attempt
    for ((attempt = 0; attempt < 50; attempt++)); do
        [[ "$(ps -p "$pid" -o comm= 2>/dev/null)" == */Running.app/Contents/MacOS/Running ]] && return 0
        sleep 0.1
    done
    local status=0
    wait "$pid" 2>/dev/null || status=$?
    fail "fixture copy $pid did not start within 5 s (ps: $(ps -p "$pid" -o stat=,comm= 2>&1 | tr -s ' '), exit $status)"
}

"$running_app/Contents/MacOS/Running" 30 &
running_pid=$!
wait_for_running_exec "$running_pid"
found="$(wilted_running_bundle_pids 'com.example.wilted-install-test')"
unrelated="$(wilted_running_bundle_pids 'com.example.wilted-install-test.nobody')"
kill "$running_pid" 2>/dev/null || true
wait "$running_pid" 2>/dev/null || true
if [[ "$found" != "$running_pid" ]]; then
    fail "running bundle pid not found; expected $running_pid, got: ${found:-<none>}"
elif [[ -n "$unrelated" ]]; then
    fail "an unrelated identifier matched running pids: $unrelated"
else
    pass 'running copies are found by bundle identifier, not install path'
fi

# 11. The installer waits for the process list to empty rather than trusting
#     that a quit or a signal was honoured. A copy that ignores the request
#     times the wait out; one that exits ends it early.
"$running_app/Contents/MacOS/Running" 30 &
running_pid=$!
wait_for_running_exec "$running_pid"
if wilted_wait_for_bundle_exit 'com.example.wilted-install-test' 1; then
    fail 'wait reported exit while the copy was still running'
else
    pass 'wait times out while a copy is still running'
fi
disown "$running_pid" 2>/dev/null || true
( sleep 0.7; kill "$running_pid" 2>/dev/null ) &
if wilted_wait_for_bundle_exit 'com.example.wilted-install-test' 5; then
    pass 'wait returns as soon as the last copy exits'
else
    fail 'wait did not notice the copy exiting'
fi
wait "$running_pid" 2>/dev/null || true

# 11b. A copy that exits between the process list and its verification is gone,
#      not an error. Before this, a wait that listed a copy just before it
#      exited failed instead of seeing the exit (seen under host load).
"$running_app/Contents/MacOS/Running" 30 &
exited_pid=$!
wait_for_running_exec "$exited_pid"
kill "$exited_pid" 2>/dev/null || true
wait "$exited_pid" 2>/dev/null || true
verify_status=0
wilted_verify_gui_process "$exited_pid" 'com.example.wilted-install-test' \
    "$running_app/Contents/MacOS/Running" || verify_status=$?
if [[ "$verify_status" == 1 ]]; then
    pass 'a copy that already exited verifies as gone'
else
    fail "a copy that already exited verified as $verify_status, expected 1 (gone)"
fi

# 12. Only a Python interpreter running a wilted_pipeline.py path is the live
#     worker. Command lines that merely mention the word must not block an
#     install. The listing comes from the process-list fixture, never the host.
process_list="$tmp_root/process-list.txt"
export WILTED_TEST_PROCESS_LIST_FILE="$process_list"
rm -f "$tmp_root/generated" "$tmp_root/active" "$tmp_root/quit" "$tmp_root/replaced"
printf '%s\n' \
    '  99 zsh -c "echo wilted_pipeline"' \
    '  100 /bin/zsh -c grep -rn /x/Producer/Workers/wilted_pipeline.py' \
    '  101 /usr/bin/python3 /x/other_script.py wilted_pipeline' \
    '  102 /usr/bin/python3 -c import /x/Producer/Workers/wilted_pipeline.py' \
    '  103 vim /x/Producer/Workers/wilted_pipeline.py' >"$process_list"
if run_guard "$tmp_root/pipeline-mention.out"; then
    fail 'stubbed replacement failure unexpectedly completed the installer'
elif [[ ! -e "$tmp_root/generated" ]] || grep -Fq 'preparation is active' "$tmp_root/pipeline-mention.out"; then
    fail 'a command line that only mentions wilted_pipeline blocked installation'
else
    pass 'command lines that only mention wilted_pipeline do not count as running'
fi
printf '%s\n' \
    '  99 zsh -c "echo wilted_pipeline"' \
    '  4242 /opt/homebrew/bin/python3 /x/Producer/Workers/wilted_pipeline.py' >"$process_list"
assert_guard_refuses "$tmp_root/pipeline-python.out" 'python3 running wilted_pipeline.py'
printf '%s\n' \
    '  4243 /usr/bin/python3 -u /App/Wilted.app/Contents/Resources/wilted_pipeline.py --job x' >"$process_list"
assert_guard_refuses "$tmp_root/pipeline-bundled.out" 'python3 running the bundled worker with options'
printf '%s\n' \
    '  4244 /Library/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python -I /Users/x/Library/Application Support/Wilted/worker/wilted_pipeline.py' >"$process_list"
assert_guard_refuses "$tmp_root/pipeline-framework.out" 'framework Python running a worker path with spaces'
unset WILTED_TEST_PROCESS_LIST_FILE
