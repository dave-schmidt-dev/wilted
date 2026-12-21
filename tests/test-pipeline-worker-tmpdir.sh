#!/usr/bin/env bash
# The pipeline worker leg must give its Python suites its own owned temporary root. Their folders
# carry no owner mark, so in the inherited TMPDIR a gate running at the same time in another
# checkout counted them as its own leaks (2026-12-21). A stub interpreter records the TMPDIR the
# suites would see; the leg then fails its test count, which is expected here.
set -euo pipefail
if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$repo_root/scripts/lib/test-temp-state.sh"
fixture="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-pipeline-tmpdir.XXXXXX")"; wilted_temp_mark_owned "$fixture"
trap 'rm -rf "$fixture"' EXIT
fixture="$(cd -P "$fixture" && pwd)"
fail() { printf 'assertion failed: %s\n' "$1" >&2; exit 1; }

inherited="$fixture/inherited"
mkdir "$inherited"
stub="$fixture/python"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$TMPDIR" >>"%s/seen"\nexit 0\n' "$fixture" >"$stub"
chmod +x "$stub"

if WILTED_BOUNDED_ENTRY=1 TMPDIR="$inherited" WILTED_PIPELINE_PYTHON="$stub" \
  bash "$repo_root/tests/test-pipeline-worker.sh" >"$fixture/leg.log" 2>&1; then
  fail 'the leg passed with a stub interpreter'
fi
[[ -s "$fixture/seen" ]] || fail "the stub interpreter never ran: $(tail -5 "$fixture/leg.log")"
while IFS= read -r seen; do
  case "$seen" in
    "$inherited"/wilted-pipeline-worker.*) ;;
    *) fail "a suite saw TMPDIR=$seen, not the leg's owned root under $inherited" ;;
  esac
done <"$fixture/seen"
[[ -z "$(ls -A "$inherited")" ]] || fail "the leg left entries in the inherited TMPDIR: $(ls -A "$inherited")"
printf '%s\n' 'pipeline worker tmpdir tests: OK'
