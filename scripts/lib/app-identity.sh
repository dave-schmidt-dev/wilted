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

# Reexecutes the installer with an exclusive lock on the same private state
# file used by the after-Quit worker. The inherited descriptor keeps the lock
# owned across every installer check and replacement operation. A caller-set
# descriptor cannot bypass the lock: the reentered process verifies its inode
# and takes the lock again nonblockingly before it proceeds.
wilted_acquire_background_install_lock() {
    local mode='acquire'
    if [[ -n "${WILTED_BACKGROUND_INSTALL_LOCK_FD:-}" ]]; then
        mode='verify'
    fi

    /usr/bin/python3 - "$mode" "$1" "${@:2}" <<'PY'
import fcntl
import os
import stat
import sys


class LockError(Exception):
    pass


def open_directory(parent_fd, name, create=False):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        return os.open(name, flags, dir_fd=parent_fd)
    except FileNotFoundError:
        if not create:
            raise LockError("a required user state directory is missing")
        try:
            os.mkdir(name, 0o700, dir_fd=parent_fd)
        except FileExistsError:
            pass
        return os.open(name, flags, dir_fd=parent_fd)


def open_state_directory():
    home = os.environ.get("HOME", "")
    if not home or not os.path.isabs(home):
        raise LockError("HOME must name the current user's home directory")
    home = os.path.abspath(home)
    directory_fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for component in home.split("/"):
            if not component:
                continue
            next_fd = open_directory(directory_fd, component)
            os.close(directory_fd)
            directory_fd = next_fd
        home_stat = os.fstat(directory_fd)
        if not stat.S_ISDIR(home_stat.st_mode) or home_stat.st_uid != os.geteuid():
            raise LockError("HOME is not a directory owned by the current user")
        for component in ("Library", "Application Support", "Wilted"):
            next_fd = open_directory(directory_fd, component, create=True)
            os.close(directory_fd)
            directory_fd = next_fd
            directory_stat = os.fstat(directory_fd)
            if (not stat.S_ISDIR(directory_stat.st_mode)
                    or directory_stat.st_uid != os.geteuid()
                    or directory_stat.st_mode & 0o022):
                raise LockError("the Wilted state path is not a safe user-owned directory")
        return directory_fd
    except BaseException:
        os.close(directory_fd)
        raise


def validate_lock_file(directory_fd, lock_fd):
    try:
        path_stat = os.stat(
            "background-install.lock", dir_fd=directory_fd, follow_symlinks=False
        )
    except OSError as error:
        raise LockError("the installer lock path cannot be verified") from error
    file_stat = os.fstat(lock_fd)
    if (not stat.S_ISREG(file_stat.st_mode)
            or file_stat.st_uid != os.geteuid()
            or file_stat.st_nlink != 1
            or stat.S_ISLNK(path_stat.st_mode)
            or (path_stat.st_dev, path_stat.st_ino) != (file_stat.st_dev, file_stat.st_ino)):
        raise LockError("the installer lock must be a singly linked user-owned regular file")
    if stat.S_IMODE(file_stat.st_mode) != 0o600:
        os.fchmod(lock_fd, 0o600)


def main():
    mode, installer = sys.argv[1:3]
    state_fd = open_state_directory()
    lock_fd = None
    try:
        if mode == "verify":
            try:
                lock_fd = int(os.environ["WILTED_BACKGROUND_INSTALL_LOCK_FD"])
                os.fstat(lock_fd)
            except (KeyError, ValueError, OSError) as error:
                raise LockError("the inherited installer lock descriptor is invalid") from error
        elif mode == "acquire":
            lock_fd = os.open(
                "background-install.lock",
                os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW,
                0o600,
                dir_fd=state_fd,
            )
        else:
            raise LockError("unknown installer lock mode")

        validate_lock_file(state_fd, lock_fd)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise LockError(
                "background work or another install is active; wait for it to finish or stop it in Wilted, then retry"
            ) from error

        if mode == "verify":
            return 0

        inherited_fd = fcntl.fcntl(lock_fd, fcntl.F_DUPFD, 9)
        os.set_inheritable(inherited_fd, True)
        os.environ["WILTED_BACKGROUND_INSTALL_LOCK_FD"] = str(inherited_fd)
        os.execv("/bin/bash", ["/bin/bash", os.path.abspath(installer), *sys.argv[3:]])
    finally:
        os.close(state_fd)
        if lock_fd is not None and mode == "verify":
            os.close(lock_fd)


try:
    status = main()
except LockError as error:
    print(f"install.error {error}", file=sys.stderr)
    status = 1
except OSError as error:
    detail = error.strerror or "file system operation failed"
    print(f"install.error cannot establish the background work lock: {detail}", file=sys.stderr)
    status = 1
sys.exit(status)
PY
}

# A running background-enabled install may only be replaced by a bundle whose
# signed launch agent still names this app, its executable, and its worker mode.
wilted_background_agent_contract_valid() {
    local app="$1"
    local plist="$app/Contents/Library/LaunchAgents/com.zerodelta.wilted.mac.background.plist"
    local bundle_executable label bundle_program
    [[ -d "$app" && ! -L "$app" && -f "$plist" && ! -L "$plist" ]] || return 1
    bundle_executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist" 2>/dev/null)" || return 1
    label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2>/dev/null)" || return 1
    bundle_program="$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$plist" 2>/dev/null)" || return 1
    [[ "$bundle_executable" == 'Wilted' && -x "$app/Contents/MacOS/Wilted" ]] || return 1
    [[ "$label" == 'com.zerodelta.wilted.mac.background' ]] || return 1
    [[ "$bundle_program" == 'Contents/MacOS/Wilted' ]] || return 1
    /usr/bin/python3 - "$plist" <<'PY'
import plistlib
import sys

try:
    with open(sys.argv[1], "rb") as agent_file:
        agent = plistlib.load(agent_file)
except Exception:
    sys.exit(1)

arguments = agent.get("ProgramArguments") if isinstance(agent, dict) else None
if (arguments != ["Wilted", "--wilted-background-work"]
        or type(agent.get("StartInterval")) is not int
        or agent["StartInterval"] != 60):
    sys.exit(1)
PY
}

wilted_has_background_agent() {
    local plist="$1/Contents/Library/LaunchAgents/com.zerodelta.wilted.mac.background.plist"
    [[ -e "$plist" || -L "$plist" ]]
}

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

# Verifies one fresh process snapshot before it can enter an installer signal
# set. Return 0 for this app's foreground process, 1 if it exited, 2 if identity
# is unknown or changed, and 3 for the reserved after-Quit worker mode.
wilted_verify_gui_process() {
    local pid="$1" identifier="$2" expected_path="${3:-}"
    local path app actual_identifier arguments
    path="$(ps -p "$pid" -o comm= 2>/dev/null)" || return 2
    [[ -n "$path" ]] || return 1
    [[ "$path" == *.app/Contents/MacOS/* ]] || return 2
    [[ -z "$expected_path" || "$path" == "$expected_path" ]] || return 2
    app="${path%%.app/Contents/MacOS/*}.app"
    actual_identifier="$(wilted_bundle_identifier "$app")"
    [[ "$actual_identifier" == "$identifier" ]] || return 2
    arguments="$(ps -p "$pid" -o args= 2>/dev/null)" || return 2
    [[ -n "$arguments" ]] || return 2
    [[ ! "$arguments" =~ (^|[[:space:]])--wilted-background-work([[:space:]]|$) ]] || return 3
    [[ "$arguments" == "$path" || "$arguments" == "$path "* ]] || return 2
    return 0
}

# A launchd tick denied by the installer lock should exit promptly. Retry only
# the verified helper classification; churn and unknown identities stay errors.
wilted_verify_gui_process_retry() {
    local attempt verify_status
    for ((attempt = 1; attempt <= 3; attempt++)); do
        if wilted_verify_gui_process "$@"; then
            # An observed helper cannot turn into the GUI. A changed
            # classification indicates a reused PID or changing snapshot.
            (( attempt == 1 )) || return 2
            return 0
        else
            verify_status=$?
        fi
        (( verify_status == 3 )) || return "$verify_status"
        if (( attempt < 3 )); then
            sleep 0.1
        fi
    done
    return 3
}

# Prints every matching foreground process. A helper, unknown command line, or
# reused PID fails the whole query so no partial list can reach a signal call.
wilted_running_bundle_pids() {
    local identifier="$1" pid path app actual_identifier verify_status
    local processes verified_pids=()
    processes="$(ps -axo pid=,comm= 2>/dev/null)" || return 2
    while read -r pid path; do
        [[ -n "$pid" && "$path" == *.app/Contents/MacOS/* ]] || continue
        app="${path%%.app/Contents/MacOS/*}.app"
        actual_identifier="$(wilted_bundle_identifier "$app")"
        if [[ "$actual_identifier" == "$identifier" ]]; then
            if wilted_verify_gui_process_retry "$pid" "$identifier" "$path"; then
                verify_status=0
            else
                verify_status=$?
            fi
            case "$verify_status" in
                0) verified_pids+=("$pid") ;;
                1) continue ;;
                2|3) return "$verify_status" ;;
                *) return 2 ;;
            esac
        elif [[ -z "$actual_identifier" && "${app##*/}" == 'Wilted.app' ]]; then
            return 2
        fi
    done <<<"$processes"
    if (( ${#verified_pids[@]} > 0 )); then
        printf '%s\n' "${verified_pids[@]}" | sort -n
    fi
    return 0
}

# Waits up to <seconds> (default 5) for no process of <identifier> to remain,
# polling twice a second. Returns 0 when none is left, 1 on timeout. A signal
# is a request; only an empty process list says the request was honoured.
wilted_wait_for_bundle_exit() {
    local identifier="$1" seconds="${2:-5}" polls pids
    polls=$(( seconds * 2 ))
    (( polls > 0 )) || polls=1
    while (( polls > 0 )); do
        pids="$(wilted_running_bundle_pids "$identifier")" || return "$?"
        [[ -n "$pids" ]] || return 0
        sleep 0.5
        polls=$(( polls - 1 ))
    done
    pids="$(wilted_running_bundle_pids "$identifier")" || return "$?"
    [[ -z "$pids" ]]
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
