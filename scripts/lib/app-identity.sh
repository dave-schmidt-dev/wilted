#!/usr/bin/env bash
# Bundle-identity helpers shared by the Mac installer and its test.
#
# Why this exists: macOS resolves a click, a Dock icon, Spotlight, and
# `open -b <id>` through LaunchServices, which keys on CFBundleIdentifier
# across *every registered bundle on the machine* -- not on /Applications, and
# not on the path anyone last wrote. Two bundles claiming one identifier makes
# which binary launches a lottery.
#
# On 2026-09-01 that lottery cost a morning: `/Applications/Wilted.app`, a
# hand-copied build from a scratch tree, and dozens of gate and capture builds
# under temporary build roots and DerivedData all claimed com.zerodelta.wilted.mac.
# LaunchServices held 435 registrations for it and 56 of those bundles were
# still launchable. Their migration plans stopped at schema V6, the library had
# moved to V7, and the app the owner clicked failed to open the larder while
# the freshly installed one at a different path was fine.
#
# Registrations outlive the bundle: a gate builds into a temp root, registers,
# and deletes the root, and the record stays. So the sweep belongs at install
# time, where one known-good path exists to keep, rather than in each build.

# Prints the CFBundleIdentifier of an app bundle, or nothing.
wilted_bundle_identifier() {
    local app="$1"
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true
}

# Prints every *.app under <dir> that claims <identifier>, except <keep> and
# an optional <ignore>. The installer passes the verified former product
# `WiltedMac.app` as <ignore>: it is this app's known predecessor, retired
# separately to the Trash, not a competing bundle.
#
# Depth 3 with -prune covers /Applications/Foo.app and the one level of
# grouping folders macOS itself uses (/Applications/Utilities/Foo.app) without
# descending into bundles, whose nested helper apps carry their own identifiers.
wilted_conflicting_bundles() {
    local dir="$1" identifier="$2" keep="${3:-}" ignore="${4:-}" app
    [[ -d "$dir" ]] || return 0
    while IFS= read -r app; do
        [[ -n "$app" ]] || continue
        [[ "$app" == "$keep" ]] && continue
        [[ -n "$ignore" && "$app" == "$ignore" ]] && continue
        [[ "$(wilted_bundle_identifier "$app")" == "$identifier" ]] && printf '%s\n' "$app"
    done < <(find "$dir" -maxdepth 3 -type d -name '*.app' -prune -print 2>/dev/null | sort)
    return 0
}

wilted_lsregister() {
    printf '%s\n' \
        '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
}

# Prints every bundle path LaunchServices has registered for <identifier>.
#
# The dump is one record per bundle separated by a dashed rule; a record can
# repeat `identifier:` and `path:` for its document types, so only the first of
# each is the bundle's own.
wilted_registered_bundle_paths() {
    local identifier="$1" lsregister
    lsregister="$(wilted_lsregister)"
    [[ -x "$lsregister" ]] || return 0
    "$lsregister" -dump 2>/dev/null | awk '
        /^-{20,}$/ { if (id != "" && path != "") print id "\t" path; id=""; path=""; next }
        /^identifier:[[:space:]]+/ { if (id == "") { sub(/^identifier:[[:space:]]+/, ""); id = $0 } next }
        /^path:[[:space:]]+/ {
            if (path == "") { sub(/^path:[[:space:]]+/, ""); sub(/ \(0x[0-9a-f]+\)$/, ""); path = $0 }
            next
        }
        END { if (id != "" && path != "") print id "\t" path }
    ' | awk -F'\t' -v want="$identifier" '$1 == want { print $2 }' | sort -u
    return 0
}

# Deletes stale *.app bundles claiming <identifier> under the repo's own
# build roots, except <keep> and the reused .build/xcode cache, and prints
# each path removed. The cache is shared by concurrent builds and must not be
# pruned outside its helper lock.
#
# The registration sweep is not enough on its own. On 2026-09-01, an hour
# after a clean install, the owner reopened the app and got an eleven-hour-old
# gate build from build/quickcheck: the sweep had dropped its record, but the
# bundle still existed under ~/Documents, which Spotlight indexes and the Dock
# remembers, and launching it by path registered it again. A bundle that no
# longer exists cannot come back. These roots are gitignored build output the
# repo owns, so removing them destroys nothing that cannot be rebuilt; bundles
# anywhere else are still only unregistered, never deleted.
wilted_prune_build_products() {
    local repo_root="$1" identifier="$2" keep="${3:-}" root app
    for root in "$repo_root/build" "$repo_root/.build"; do
        [[ -d "$root" ]] || continue
        while IFS= read -r app; do
            [[ -n "$app" && "$app" != "$keep" ]] || continue
            [[ "$(wilted_bundle_identifier "$app")" == "$identifier" ]] || continue
            rm -rf "$app"
            printf '%s\n' "$app"
        done < <(find "$root" -path "$repo_root/.build/xcode" -prune -o \
            -type d -name '*.app' -prune -print 2>/dev/null | sort)
    done
    return 0
}

# Prints the pid of every running process whose executable lives inside a
# bundle claiming <identifier>, whatever path that bundle has. The installer
# used to look only at the install path, which is how a stale build kept
# running through an install that was meant to replace it.
wilted_running_bundle_pids() {
    local identifier="$1" pid path app
    while read -r pid path; do
        [[ -n "$pid" && "$path" == *.app/Contents/MacOS/* ]] || continue
        app="${path%%.app/Contents/MacOS/*}.app"
        [[ "$(wilted_bundle_identifier "$app")" == "$identifier" ]] && printf '%s\n' "$pid"
    done < <(ps -axo pid=,comm= 2>/dev/null || true)
    return 0
}

# Waits up to <seconds> (default 5) for no process of <identifier> to remain,
# polling twice a second. Returns 0 when none is left, 1 on timeout. A signal
# is a request; only an empty process list says the request was honoured.
wilted_wait_for_bundle_exit() {
    local identifier="$1" seconds="${2:-5}" polls
    polls=$(( seconds * 2 ))
    (( polls > 0 )) || polls=1
    while (( polls > 0 )); do
        [[ -n "$(wilted_running_bundle_pids "$identifier")" ]] || return 0
        sleep 0.5
        polls=$(( polls - 1 ))
    done
    [[ -z "$(wilted_running_bundle_pids "$identifier")" ]]
}

# Unregisters every bundle claiming <identifier> except <keep>, then registers
# <keep>. Stale records for paths that no longer exist are dropped the same way.
wilted_sweep_registrations() {
    local identifier="$1" keep="$2" lsregister path
    lsregister="$(wilted_lsregister)"
    [[ -x "$lsregister" ]] || return 0
    while IFS= read -r path; do
        [[ -n "$path" && "$path" != "$keep" ]] || continue
        "$lsregister" -u "$path" >/dev/null 2>&1 || true
    done < <(wilted_registered_bundle_paths "$identifier")
    "$lsregister" -f "$keep" >/dev/null 2>&1 || true
    return 0
}

# Replaces the bundle at <target> with a copy of <source> so a failed or
# interrupted copy never leaves no app installed. The copy is staged beside the
# target under a name LaunchServices does not treat as a bundle, its signature
# is verified, and only then is it renamed over the old bundle. Any failure
# before the rename leaves the installed app untouched.
wilted_replace_bundle() {
    local source="$1" target="$2"
    local staged="$target.installing" previous="$target.previous"
    rm -rf "$staged" "$previous"
    if ! ditto "$source" "$staged"; then
        rm -rf "$staged"
        return 1
    fi
    if ! codesign --verify --strict "$staged"; then
        rm -rf "$staged"
        return 1
    fi
    if [[ -e "$target" ]] && ! mv "$target" "$previous"; then
        rm -rf "$staged"
        return 1
    fi
    if ! mv "$staged" "$target"; then
        [[ -e "$previous" ]] && mv "$previous" "$target"
        rm -rf "$staged"
        return 1
    fi
    rm -rf "$previous"
}

# Moves a known former install of this app out of <destination> and into the
# Trash, after proving the bundle identifier is ours. The Mac product shipped
# as WiltedMac.app before the rename to Wilted.app; the identifier never
# changed, so an old copy is a predecessor, not a foreign app. Nothing is
# deleted here: the move is reversible from the Trash, and a bundle at the same
# path that claims a different identifier is left untouched.
#
# Prints one tab-separated `<old-path>\t<trash-path>` line per moved bundle so
# the caller can report it and move it back if the install fails. Honors
# WILTED_INSTALL_TRASH_DIR for a hermetic test; defaults to ~/.Trash.
wilted_retire_legacy_install() {
    local destination="$1" identifier="$2" target="$3"
    shift 3
    local name legacy trash_dir stamp trash attempt
    trash_dir="${WILTED_INSTALL_TRASH_DIR:-${HOME:-}/.Trash}"
    stamp="$(date +%Y%m%d-%H%M%S)"
    for name in "$@"; do
        legacy="$destination/$name"
        [[ -e "$legacy" && "$legacy" != "$target" ]] || continue
        # Only a real bundle directory is a predecessor; a file or symlink at
        # the former name is not ours to move and is left for the owner.
        [[ -d "$legacy" && ! -L "$legacy" ]] || continue
        [[ "$(wilted_bundle_identifier "$legacy")" == "$identifier" ]] || continue
        mkdir -p "$trash_dir" || return 1
        attempt=0
        while :; do
            if (( attempt == 0 )); then
                trash="$trash_dir/${name%.app} (legacy $stamp).app"
            else
                trash="$trash_dir/${name%.app} (legacy $stamp-$attempt).app"
            fi
            [[ -e "$trash" ]] || break
            attempt=$((attempt + 1))
        done
        mv "$legacy" "$trash" || return 1
        printf '%s\t%s\n' "$legacy" "$trash"
    done
    return 0
}

# Moves retired installs from <report> back to their original paths. Used when
# the replacement fails after retirement, so an upgrade that cannot install
# still leaves the previous app where the owner can launch it.
wilted_restore_retired_install() {
    local report="$1" legacy trash restored=0
    while IFS=$'\t' read -r legacy trash; do
        [[ -n "$legacy" && -n "$trash" ]] || continue
        [[ -d "$trash" && ! -e "$legacy" ]] || continue
        mv "$trash" "$legacy" || return 1
        restored=$((restored + 1))
    done <<<"$report"
    (( restored > 0 ))
}
