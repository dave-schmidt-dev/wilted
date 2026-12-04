#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

# Mutation meta-test for scripts/audit-walkthrough.sh.
#
# The shipping walkthrough is the passing baseline: if the real report stops
# auditing clean, this leg fails. Every `reject` case then mutates a copy of
# that same report and asserts the audit refuses it, so the audit cannot rot
# into a script that passes everything.

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
audit="$root/scripts/audit-walkthrough.sh"
report="$root/docs/2026-09-22-mac-daily-driver-walkthrough.html"
source "$root/scripts/lib/test-temp-state.sh"
tmp="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-walkthrough-tests.XXXXXX")"; wilted_temp_mark_owned "$tmp"
trap 'rm -rf "$tmp"' EXIT

[[ -f "$report" ]] || { printf 'missing walkthrough: %s\n' "$report" >&2; exit 1; }

printf '%s\n' 'test.stage=report-baseline' >&2
bash "$audit" "$report" >/dev/null

# The audit re-reads and perl-scans the whole report on every run, and the real
# one carries about 6.8MB of embedded screenshots. Every mutation case below
# therefore runs on a small copy of the report where each PNG payload is swapped
# for the same tiny valid PNG. The prose, anchors, figures and captions are the
# real ones. The copy must itself audit clean, so each rejection below can only
# come from its own mutation and never from the shrinking.
tiny_png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iE9TBgAAAABJRU5ErkJggg=='
small="$tmp/small.html"
cp "$report" "$small"
TINY_PNG="$tiny_png" perl -0pi -e 's#(data:image/png;base64,)[^"[:space:]<]+#$1$ENV{TINY_PNG}#g' "$small"
printf '%s\n' 'test.stage=small-baseline' >&2
bash "$audit" "$small" >/dev/null

# A pending report must block (exit 2) rather than pass or error. Strip only the
# <img> tags so the copy carries no image evidence at all, which is what the
# pending branch checks before it blocks; every prose token stays intact.
pending="$tmp/pending.html"
cp "$small" "$pending"
perl -0pi -e 's/<img\b[^>]*>//gs' "$pending"
perl -0pi -e 's/data-candidate-commit="[0-9a-f]{40}"/data-candidate-commit="PENDING_CURRENT_COMMIT"/' "$pending"
perl -0pi -e 's/data-gate-receipt="current-native-ui-receipt"/data-gate-receipt="PENDING_CURRENT_GATE"/' "$pending"
perl -0pi -e 's/data-capture-status="verified-content-viewport"/data-capture-status="pending-content-viewport"/' "$pending"
perl -0pi -e 's#<body><main>#<body><main><div id="capture-slot" class="card">Pending safe capture slot.</div>#' "$pending"
printf '%s\n' 'test.stage=pending-blocked' >&2
set +e
bash "$audit" "$pending" >/dev/null 2>&1
status=$?
set -e
[[ "$status" -eq 2 ]] || { printf 'pending report must be blocked, got %s\n' "$status" >&2; exit 1; }

declare -i cases=0
reject() {
  local name="$1"
  shift
  local candidate="$tmp/$name.html"
  cp "$small" "$candidate"
  "$@" "$candidate"
  if bash "$audit" "$candidate" >/dev/null 2>&1; then
    printf 'expected rejection: %s\n' "$name" >&2
    exit 1
  fi
  ((cases += 1))
}

reject missing-anchor perl -0pi -e 's/id="settings"/id="settings-removed"/'
reject broken-fragment perl -0pi -e 's/href="#menu"/href="#not-present"/'
reject duplicate-anchor perl -0pi -e 's/id="menu"/id="feeds"/'
reject missing-rail-contract perl -0pi -e 's/always-visible bottom rail/conditional rail/g'
reject missing-rendered-larder perl -0pi -e 's/\bLarder\b/LARDER_REMOVED/g'
reject missing-onboarding perl -0pi -e 's/onboarding/ONBOARDING_REMOVED/g'
reject missing-roles perl -0pi -e 's/id="roles"/id="roles-removed"/; s/\brole/ROLE_REMOVED/g'
reject missing-limits perl -0pi -e 's/id="limits"/id="limits-removed"/'
reject missing-disabled-state perl -0pi -e 's/disabled/DISABLED_REMOVED/g'
reject invalid-candidate perl -0pi -e 's/data-candidate-commit="[0-9a-f]{40}"/data-candidate-commit="not-a-commit"/'
reject invalid-gate perl -0pi -e 's/current-native-ui-receipt/stale-gate/g'
reject missing-method perl -0pi -e 's/XCUIElement\.screenshot\(\)/missing-method/g'
reject missing-geometry-scope perl -0pi -e 's/NSApp\.mainWindow\.contentView/missing-scope/g'
reject missing-fullscreen-suppression perl -0pi -e 's/systemAttachmentLifetime/missing-suppression/g'
reject missing-system-boundary perl -0pi -e 's/Finder/FINDER_REMOVED/g'
reject external-resource perl -0pi -e 's#</head>#<link href="https://example.test/x.css"></head>#'
reject missing-image perl -0pi -e 's#data:image/png;base64,[^"[:space:]<]+#data:image/png;base64,#g'
reject malformed-image perl -0pi -e 's#data:image/png;base64,[^"[:space:]<]+#data:image/png;base64,not-a-png#g'
reject truncated-image perl -0pi -e 's#(data:image/png;base64,)[^"[:space:]<]+#$1aGVsbG8=#g'
reject missing-caption perl -0pi -e 's/<figcaption>.*?<\/figcaption>//s'
reject figure-image-mismatch perl -0pi -e 's/<img\b[^>]*>//s'
reject pending-with-image perl -0pi -e 's/data-capture-status="verified-content-viewport"/data-capture-status="pending-content-viewport"/'
reject release-claim perl -0pi -e 's/owner acceptance remains pending/owner acceptance approved/'
reject missing-deferred-frame perl -0pi -e 's#<figure id="fig-menu-deferred-prepare-now">.*?</figure>##s'
reject missing-deferred-control perl -0pi -e 's/wilted-menu-prepare-now-&lt;id&gt;/missing-prepare-now-control/g'
reject missing-grouping-contract perl -0pi -e 's/Group by: Status/GROUPING_REMOVED/g'
reject missing-release-date-contract perl -0pi -e 's/&lt;release date&gt;/RELEASE_DATE_REMOVED/g'
reject missing-play-now-contract perl -0pi -e 's/Play Now inserts the selected episode immediately before the current episode/PLAY_NOW_REMOVED/g'

printf '%s\n' "test.stage=complete cases=$cases" >&2
