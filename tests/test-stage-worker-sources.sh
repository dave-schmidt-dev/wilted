#!/bin/bash
# Focused checks for the app resource staging script.
set -u

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

TEST_DIR=$(cd "$(dirname "$0")" && pwd -P)
REPO=$(cd "$TEST_DIR/.." && pwd -P)
STAGER=$REPO/scripts/stage-worker-sources.sh
SCRATCH=${TMPDIR:?TMPDIR must point to the session scratch root}
WORK=$(mktemp -d "$SCRATCH/wilted-worker-stage.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
mode() {
  case "$(uname -s)" in
    Darwin) stat -f '%Lp' "$1" ;;
    *) stat -c '%a' "$1" ;;
  esac
}

EXPECTED=$WORK/tracked-sources
if ! git -C "$REPO" ls-files -z -- \
  Producer/Workers/wilted_pipeline.py \
  Producer/Workers/wilted_worker \
  Producer/Runtime/src/wilted > "$EXPECTED"; then
  printf 'cannot enumerate tracked production sources\n' >&2
  exit 1
fi

map_output() {
  case "$1" in
    Producer/Workers/wilted_pipeline.py) OUTPUT_REL=Workers/wilted_pipeline.py ;;
    Producer/Workers/wilted_worker/*) OUTPUT_REL=Workers/${1#Producer/Workers/} ;;
    Producer/Runtime/src/wilted/*) OUTPUT_REL=src/${1#Producer/Runtime/src/} ;;
    *) return 1 ;;
  esac
}

copy_tracked_sources() {
  local fixture=$1 rel
  while IFS= read -r -d '' rel; do
    case "$rel" in *.py) ;; *) continue ;; esac
    map_output "$rel" || continue
    mkdir -p "$fixture/$(dirname "$rel")"
    cp "$REPO/$rel" "$fixture/$rel"
  done < "$EXPECTED"
}

verify_tree() {
  local source_root=$1 destination=$2 rel copied=0 actual
  while IFS= read -r -d '' rel; do
    case "$rel" in *.py) ;; *) continue ;; esac
    map_output "$rel" || continue
    if [ ! -f "$destination/WiltedWorker/$OUTPUT_REL" ] || \
       ! cmp -s "$source_root/$rel" "$destination/WiltedWorker/$OUTPUT_REL"; then
      return 1
    fi
    copied=$((copied + 1))
  done < "$EXPECTED"
  actual=$(find "$destination/WiltedWorker" -type f | wc -l | tr -d '[:space:]')
  [ "$copied" -gt 0 ] && [ "$actual" -eq $((copied + 1)) ] && \
    [ -f "$destination/WiltedWorker/.wilted-staged" ] && \
    [ ! -L "$destination/WiltedWorker/.wilted-staged" ] && \
    [ "$(mode "$destination/WiltedWorker")" = 755 ] && \
    [ "$(mode "$destination/WiltedWorker/Workers/wilted_worker")" = 755 ] && \
    [ "$(mode "$destination/WiltedWorker/Workers/wilted_pipeline.py")" = 644 ]
}

run_stage() {
  if /bin/bash "$STAGER" "$1" "$2" > "$WORK/stage.log" 2>&1; then
    return 0
  fi
  return 1
}

ACTUAL_DEST=$WORK/actual-resources
if run_stage "$REPO" "$ACTUAL_DEST" && verify_tree "$REPO" "$ACTUAL_DEST"; then
  ok 'stages every tracked production entry point from the repository'
else
  bad 'stages every tracked production entry point from the repository'
fi

# Model the canonical integration root: complete production sources, no .git,
# plus local-only files that must never enter the app bundle.
FIXTURE=$WORK/integration-root
copy_tracked_sources "$FIXTURE"
mkdir -p \
  "$FIXTURE/Producer/Workers/wilted_worker/fixtures" \
  "$FIXTURE/Producer/Workers/wilted_worker/tests" \
  "$FIXTURE/Producer/Workers/wilted_worker/__pycache__" \
  "$FIXTURE/Producer/Runtime/src/wilted/private"
printf 'fixture\n' > "$FIXTURE/Producer/Workers/wilted_worker/local_fixture.py"
printf 'fixture\n' > "$FIXTURE/Producer/Workers/wilted_worker/fixtures/sample.py"
printf 'test\n' > "$FIXTURE/Producer/Workers/wilted_worker/tests/test_local.py"
printf 'bytecode\n' > "$FIXTURE/Producer/Workers/wilted_worker/__pycache__/bad.pyc"
printf 'private\n' > "$FIXTURE/Producer/Runtime/src/wilted/private/secret.py"
printf 'outside\n' > "$WORK/outside.py"
ln -s "$WORK/outside.py" "$FIXTURE/Producer/Workers/wilted_worker/symlinked.py"

FIXTURE_DEST=$WORK/integration-resources
if [ ! -e "$FIXTURE/.git" ] && run_stage "$FIXTURE" "$FIXTURE_DEST" && verify_tree "$FIXTURE" "$FIXTURE_DEST" && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/Workers/wilted_worker/local_fixture.py" ] && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/Workers/wilted_worker/fixtures" ] && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/Workers/wilted_worker/tests" ] && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/Workers/wilted_worker/__pycache__" ] && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/src/wilted/private" ] && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/Workers/wilted_worker/symlinked.py" ]; then
  ok 'gitless integration root excludes fixtures, bytecode, secrets, and symlinks'
else
  bad 'gitless integration root excludes fixtures, bytecode, secrets, and symlinks'
fi

# A successful restage replaces stale content only after the new tree is ready.
printf 'stale\n' > "$FIXTURE_DEST/WiltedWorker/Workers/stale.py"
printf 'stale\n' > "$FIXTURE_DEST/WiltedWorker/old-resource.txt"
if run_stage "$FIXTURE" "$FIXTURE_DEST" && verify_tree "$FIXTURE" "$FIXTURE_DEST" && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/Workers/stale.py" ] && \
  [ ! -e "$FIXTURE_DEST/WiltedWorker/old-resource.txt" ]; then
  ok 'successful restage removes stale managed output'
else
  bad 'successful restage removes stale managed output'
fi

# Failed validation must leave the previously installed tree untouched.
BAD_DEST=$WORK/bad-resources
mkdir -p "$BAD_DEST/WiltedWorker"
printf 'keep\n' > "$BAD_DEST/WiltedWorker/marker.txt"
CAPABILITY=$FIXTURE/Producer/Runtime/src/wilted/execution_capability.py
mv "$CAPABILITY" "$CAPABILITY.saved"
if ! run_stage "$FIXTURE" "$BAD_DEST" && [ -f "$BAD_DEST/WiltedWorker/marker.txt" ]; then
  ok 'missing execution capability fails without deleting prior output'
else
  bad 'missing execution capability fails without deleting prior output'
fi
mv "$CAPABILITY.saved" "$CAPABILITY"

LATE_SOURCE=$FIXTURE/Producer/Runtime/src/wilted/transcribe.py
mv "$LATE_SOURCE" "$LATE_SOURCE.saved"
if ! run_stage "$FIXTURE" "$BAD_DEST" && \
  [ -f "$BAD_DEST/WiltedWorker/marker.txt" ] && \
  [ -z "$(find "$BAD_DEST" -maxdepth 1 -name '.wilted-worker-build.*' -print)" ]; then
  ok 'late staging failure preserves prior output and cleans temporary files'
else
  bad 'late staging failure preserves prior output and cleans temporary files'
fi
mv "$LATE_SOURCE.saved" "$LATE_SOURCE"

WORKER_DIR=$FIXTURE/Producer/Workers/wilted_worker
mv "$WORKER_DIR" "$WORKER_DIR.saved"
ln -s "$WORKER_DIR.saved" "$WORKER_DIR"
if ! run_stage "$FIXTURE" "$BAD_DEST" && [ -f "$BAD_DEST/WiltedWorker/marker.txt" ]; then
  ok 'symlinked source tree is refused without deleting prior output'
else
  bad 'symlinked source tree is refused without deleting prior output'
fi
rm "$WORKER_DIR"
mv "$WORKER_DIR.saved" "$WORKER_DIR"

# The Swift inventory must list exactly what the script stages into the bundle.
SCRIPT_RELS=$WORK/script-inventory
SWIFT_RELS=$WORK/swift-inventory
: > "$SCRIPT_RELS"
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  map_output "$rel" || continue
  printf '%s\n' "$OUTPUT_REL" >> "$SCRIPT_RELS"
done < <(sed -n '/^worker_sources=(/,/^)/p' "$STAGER" \
  | sed -e 's/^[[:space:]]*//' -e '/^#/d' -e '/^$/d' \
        -e '/^worker_sources=(/d' -e 's/)$//')
sed -n '/static let requiredBundleFiles/,/^[[:space:]]*]/p' \
  "$REPO/Producer/Sources/WiltedProducer/Preparation/PodcastPipelineSourceResolver.swift" \
  | sed -n 's/^[[:space:]]*"\([^"]*\)",[[:space:]]*$/\1/p' > "$SWIFT_RELS"
if [ -s "$SWIFT_RELS" ] && cmp -s <(sort "$SWIFT_RELS") <(sort "$SCRIPT_RELS"); then
  ok 'Swift required bundle inventory matches the staging script inventory'
else
  bad 'Swift required bundle inventory matches the staging script inventory'
fi

# A destination that reaches a source tree through a symlinked parent must be
# rejected before mkdir -p can create anything there.
LINK_PARENT=$WORK/link-to-workers
ln -s "$FIXTURE/Producer/Workers" "$LINK_PARENT"
if ! run_stage "$FIXTURE" "$LINK_PARENT/resources" && \
   [ ! -e "$LINK_PARENT/resources" ] && \
   [ ! -e "$FIXTURE/Producer/Workers/resources" ] && \
   [ ! -e "$FIXTURE/Producer/Workers/WiltedWorker" ]; then
  ok 'symlinked parent into the source tree creates no directory'
else
  bad 'symlinked parent into the source tree creates no directory'
fi

# Dot segments in not-yet-existing components could re-enter the symlink.
if ! run_stage "$FIXTURE" "$WORK/not-yet/../link-to-workers/resources" && \
   [ ! -e "$FIXTURE/Producer/Workers/resources" ] && [ ! -e "$WORK/not-yet" ]; then
  ok 'dot segments through a missing parent creates no directory'
else
  bad 'dot segments through a missing parent creates no directory'
fi

# Migration: a pre-marker staging holds only inventory files and is replaced.
PRIOR_DEST=$WORK/prior-resources
mkdir -p "$PRIOR_DEST/WiltedWorker/Workers/wilted_worker" "$PRIOR_DEST/WiltedWorker/src/wilted"
cp "$FIXTURE/Producer/Workers/wilted_pipeline.py" "$PRIOR_DEST/WiltedWorker/Workers/wilted_pipeline.py"
cp "$FIXTURE/Producer/Workers/wilted_worker/constants.py" "$PRIOR_DEST/WiltedWorker/Workers/wilted_worker/constants.py"
cp "$FIXTURE/Producer/Runtime/src/wilted/execution_capability.py" "$PRIOR_DEST/WiltedWorker/src/wilted/execution_capability.py"
if run_stage "$FIXTURE" "$PRIOR_DEST" && verify_tree "$FIXTURE" "$PRIOR_DEST"; then
  ok 'unmarked prior staging with only inventory files is migrated'
else
  bad 'unmarked prior staging with only inventory files is migrated'
fi

# Migration: an unmarked tree with any other content is left untouched.
UNMARKED_DEST=$WORK/unmarked-resources
mkdir -p "$UNMARKED_DEST/WiltedWorker/Workers"
printf 'keep\n' > "$UNMARKED_DEST/WiltedWorker/Workers/notes.txt"
if ! run_stage "$FIXTURE" "$UNMARKED_DEST" && \
   [ -f "$UNMARKED_DEST/WiltedWorker/Workers/notes.txt" ] && \
   [ ! -e "$UNMARKED_DEST/WiltedWorker/.wilted-staged" ] && \
   [ -z "$(find "$UNMARKED_DEST" -maxdepth 1 -name '.wilted-worker-build.*' -print)" ] && \
   [ -z "$(find "$UNMARKED_DEST" -maxdepth 1 -name '.wilted-worker-old.*' -print)" ]; then
  ok 'unmarked WiltedWorker with foreign content is left unchanged'
else
  bad 'unmarked WiltedWorker with foreign content is left unchanged'
fi

# An inventory path that exists but is not a regular file is also foreign content.
PIPE_DEST=$WORK/pipe-resources
mkdir -p "$PIPE_DEST/WiltedWorker/Workers/wilted_worker"
mkfifo "$PIPE_DEST/WiltedWorker/Workers/wilted_worker/constants.py"
if ! run_stage "$FIXTURE" "$PIPE_DEST" && [ -p "$PIPE_DEST/WiltedWorker/Workers/wilted_worker/constants.py" ]; then
  ok 'unmarked WiltedWorker with a non-regular inventory path is left unchanged'
else
  bad 'unmarked WiltedWorker with a non-regular inventory path is left unchanged'
fi

if [ "$FAIL" -eq 0 ]; then
  printf 'passed %d focused staging checks\n' "$PASS"
  exit 0
fi
printf 'failed %d of %d focused staging checks\n' "$FAIL" "$((PASS + FAIL))" >&2
exit 1
