#!/usr/bin/env bash
set -euo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

# Proves the rename from WiltedMac.app to Wilted.app handles the previous
# install safely: the former bundle is moved to the Trash only after its
# identifier proves it is this app, it can be moved back when the replacement
# fails, and nothing is deleted blindly.
#
# Hermetic on purpose: no build, no /Applications write, no LaunchServices.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
installer="$repo_root/scripts/install-mac-app.sh"
library="$repo_root/scripts/lib/app-identity.sh"
bundle_id='com.zerodelta.wilted.mac'
failures=0

fail() {
    printf 'install-legacy.fail %s\n' "$*" >&2
    failures=$((failures + 1))
}

pass() { printf 'install-legacy.ok %s\n' "$*" >&2; }

[[ -f "$library" ]] || { fail "missing $library"; exit 1; }
# shellcheck source=../scripts/lib/app-identity.sh
source "$library"

source "$repo_root/scripts/lib/test-temp-state.sh"
tmp_root="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-install-legacy.XXXXXX")"; wilted_temp_mark_owned "$tmp_root"
cleanup() { [[ -d "$tmp_root" ]] && rm -rf "$tmp_root"; }
trap cleanup EXIT

destination="$tmp_root/Applications"
trash="$tmp_root/Trash"
mkdir -p "$destination" "$trash"
export WILTED_INSTALL_TRASH_DIR="$trash"

plant_bundle() {
    local path="$1" identifier="$2" marker="${3:-}"
    mkdir -p "$path/Contents/MacOS" "$path/Contents/Resources"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string '"$identifier" \
        "$path/Contents/Info.plist" >/dev/null
    if [[ -n "$marker" ]]; then
        printf '%s\n' "$marker" >"$path/Contents/Resources/marker"
    fi
}

# 1. A verified former product is moved to the Trash, not deleted. Its
#    contents survive so the owner can recover anything.
legacy="$destination/WiltedMac.app"
plant_bundle "$legacy" "$bundle_id" previous
report="$(wilted_retire_legacy_install "$destination" "$bundle_id" "$destination/Wilted.app" 'WiltedMac.app')"
trash_path="${report#*$'\t'}"
if [[ -e "$legacy" ]]; then
    fail 'the verified former product was left in the destination'
elif [[ -z "$trash_path" || ! -d "$trash_path" ]]; then
    fail "the verified former product did not reach the Trash: ${report:-<none>}"
elif [[ "$(cat "$trash_path/Contents/Resources/marker" 2>/dev/null)" != previous ]]; then
    fail 'the retired bundle lost its contents'
elif [[ "$(dirname "$trash_path")" != "$trash" ]]; then
    fail "the retired bundle left the configured Trash: $trash_path"
else
    pass 'the verified former product moves to the Trash with its contents'
fi

# 2. A bundle at the former name that claims another identifier is not ours and
#    is left alone rather than moved or deleted.
foreign="$destination/WiltedMac.app"
plant_bundle "$foreign" 'com.example.not-wilted' foreign
report="$(wilted_retire_legacy_install "$destination" "$bundle_id" "$destination/Wilted.app" 'WiltedMac.app')"
if [[ -n "$report" ]]; then
    fail "a foreign bundle at the former product name was retired: $report"
elif [[ ! -d "$foreign" ]]; then
    fail 'a foreign bundle at the former product name was removed'
else
    pass 'a foreign bundle at the former product name is untouched'
fi
rm -rf "$foreign"

# 2b. A symlink at the former name is not a bundle the installer owns. The
#     helper leaves the link and its target alone instead of following it.
mkdir -p "$tmp_root/elsewhere"
plant_bundle "$tmp_root/elsewhere/Real.app" "$bundle_id" elsewhere
ln -s "$tmp_root/elsewhere/Real.app" "$legacy"
report="$(wilted_retire_legacy_install "$destination" "$bundle_id" "$destination/Wilted.app" 'WiltedMac.app')"
if [[ -n "$report" || ! -L "$legacy" || ! -d "$tmp_root/elsewhere/Real.app" ]]; then
    fail 'a symlink at the former product name was moved or followed'
else
    pass 'a symlink at the former product name is left untouched'
fi
rm -f "$legacy"

# 3. The current product is never treated as its own predecessor.
plant_bundle "$destination/Wilted.app" "$bundle_id" current
report="$(wilted_retire_legacy_install "$destination" "$bundle_id" "$destination/Wilted.app" 'Wilted.app' 'WiltedMac.app')"
if [[ -n "$report" || ! -d "$destination/Wilted.app" ]]; then
    fail 'the current product was retired by the legacy path'
else
    pass 'the current product is never retired as its own predecessor'
fi

# 4. The conflict scan reports the former product unless the installer names it
#    as the verified predecessor. A second same-identifier copy is still fatal.
plant_bundle "$legacy" "$bundle_id"
copy="$destination/Wilted (hand copy).app"
plant_bundle "$copy" "$bundle_id"
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$destination/Wilted.app")"
if ! grep -Fxq "$legacy" <<<"$conflicts"; then
    fail 'the conflict scan hid an unverified former product'
else
    pass 'the conflict scan sees the former product by default'
fi
conflicts="$(wilted_conflicting_bundles "$destination" "$bundle_id" "$destination/Wilted.app" "$legacy")"
if [[ "$conflicts" != "$copy" ]]; then
    fail "the verified predecessor was not the only ignored bundle: ${conflicts:-<none>}"
else
    pass 'the verified predecessor is ignored while another same-identifier copy is reported'
fi
rm -rf "$legacy" "$copy" "$destination/Wilted.app"

# 5. A failed replacement puts the predecessor back where the owner can launch
#    it. The helper only moves a bundle whose Trash source still exists.
plant_bundle "$legacy" "$bundle_id" previous
report="$(wilted_retire_legacy_install "$destination" "$bundle_id" "$destination/Wilted.app" 'WiltedMac.app')"
if ! wilted_restore_retired_install "$report"; then
    fail 'the previous product could not be restored'
elif [[ ! -d "$legacy" ]]; then
    fail 'the previous product was not restored to its original path'
elif [[ "$(cat "$legacy/Contents/Resources/marker" 2>/dev/null)" != previous ]]; then
    fail 'the restored product lost its contents'
else
    pass 'a failed replacement restores the previous product'
fi
if wilted_restore_retired_install "$report"; then
    fail 'a second restore invented work from the same report'
else
    pass 'a restore report cannot move an already-restored bundle twice'
fi
rm -rf "$legacy"

# 6. Wiring and order. Retirement must follow the quit wait (a running copy is
#    found through its bundle path, which the move removes) and precede the
#    replacement it can roll back. The installer must never rm the legacy path.
retire_line="$(grep -n 'wilted_retire_legacy_install "$destination_dir"' "$installer" | cut -d: -f1)"
wait_line="$(grep -n 'wilted_wait_for_bundle_exit "$bundle_id"' "$installer" | tail -1 | cut -d: -f1)"
replace_line="$(grep -n 'wilted_replace_bundle "$app" "$target"' "$installer" | cut -d: -f1)"
if [[ -z "$retire_line" || -z "$wait_line" || -z "$replace_line" ]]; then
    fail 'installer wiring is missing a retirement, quit wait, or replacement step'
elif (( retire_line < wait_line || retire_line > replace_line )); then
    fail "retirement runs out of order: wait=$wait_line retire=$retire_line replace=$replace_line"
else
    pass 'retirement runs after the quit wait and before the replacement'
fi
for needle in \
    'legacy_ignore="$legacy_app"' \
    'wilted_conflicting_bundles "$destination_dir" "$bundle_id" "$target" "$legacy_ignore"' \
    'wilted_restore_retired_install "$legacy_report"'; do
    grep -Fq "$needle" "$installer" && pass "installer wires $needle" \
        || fail "installer is missing wiring: $needle"
done
if grep -Fq 'rm -rf "$legacy_app"' "$installer"; then
    fail 'installer deletes the former product instead of retiring it'
else
    pass 'installer never deletes the former product blindly'
fi
bash -n "$library" || fail 'identity library failed a syntax check'
bash -n "$installer" || fail 'installer failed a syntax check'

if (( failures > 0 )); then
    printf 'install-legacy.failed count=%s\n' "$failures" >&2
    exit 1
fi
printf 'install-legacy.passed\n' >&2
