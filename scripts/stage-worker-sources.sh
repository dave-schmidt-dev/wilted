#!/bin/bash
# Stage the first-party Python worker sources into the app resources.
set -euo pipefail

die() {
  printf 'stage-worker-sources: %s\n' "$*" >&2
  exit 1
}

if [ "$#" -ne 2 ]; then
  die 'usage: stage-worker-sources.sh REPO_ROOT DEST_RESOURCES'
fi

REPO_ARG=$1
DEST_ARG=$2
[ -n "$DEST_ARG" ] || die 'destination must not be empty'
[ -d "$REPO_ARG" ] && [ ! -L "$REPO_ARG" ] || die "invalid repository root: $REPO_ARG"
REPO=$(cd "$REPO_ARG" && pwd -P)

# Reject obvious source-tree destinations before mkdir can create anything.
case "$DEST_ARG" in
  /*) DEST_REQUEST=$DEST_ARG ;;
  *) DEST_REQUEST=$(pwd -P)/$DEST_ARG ;;
esac
for source_root in "$REPO/Producer/Workers" "$REPO/Producer/Runtime/src"; do
  case "$DEST_REQUEST" in
    "$source_root"|"$source_root"/*) die 'destination is inside a source tree' ;;
  esac
done
[ ! -L "$DEST_ARG" ] || die "destination is a symlink: $DEST_ARG"
mkdir -p "$DEST_ARG"
DEST=$(cd "$DEST_ARG" && pwd -P)
[ "$DEST" != / ] || die 'refusing to stage into /'

for path in \
  "$REPO/Producer/Workers" \
  "$REPO/Producer/Workers/wilted_worker" \
  "$REPO/Producer/Runtime" \
  "$REPO/Producer/Runtime/src" \
  "$REPO/Producer/Runtime/src/wilted"; do
  [ ! -L "$path" ] && [ -d "$path" ] || die "missing or symlinked source directory: $path"
done

# This is the production inventory for both checkout and gitless gate roots;
# the focused test compares it with the tracked source set to catch drift.
worker_sources=(
  Producer/Workers/wilted_pipeline.py
  Producer/Workers/wilted_worker/__init__.py
  Producer/Workers/wilted_worker/constants.py
  Producer/Workers/wilted_worker/cue_timing.py
  Producer/Workers/wilted_worker/cut_support.py
  Producer/Workers/wilted_worker/glossary.py
  Producer/Workers/wilted_worker/gpu_admission.py
  Producer/Workers/wilted_worker/labelled_outcome.py
  Producer/Workers/wilted_worker/labeller_cues.py
  Producer/Workers/wilted_worker/loudness.py
  Producer/Workers/wilted_worker/microgap_reconcile.py
  Producer/Workers/wilted_worker/microgap_refill.py
  Producer/Workers/wilted_worker/render_graph.py
  Producer/Workers/wilted_worker/reporting.py
  Producer/Workers/wilted_worker/silence_trim.py
  Producer/Workers/wilted_worker/stt_refill.py
  Producer/Workers/wilted_worker/transcript_sources.py
  Producer/Workers/wilted_worker/transcript_summary.py
  Producer/Runtime/src/wilted/__init__.py
  Producer/Runtime/src/wilted/ads.py
  Producer/Runtime/src/wilted/article_voice.py
  Producer/Runtime/src/wilted/execution_capability.py
  Producer/Runtime/src/wilted/gguf_repair.py
  Producer/Runtime/src/wilted/gguf_summary.py
  Producer/Runtime/src/wilted/llm.py
  Producer/Runtime/src/wilted/transcribe.py
)

STAGE_DIR=$DEST/WiltedWorker
[ ! -L "$STAGE_DIR" ] || die "staging directory is a symlink: $STAGE_DIR"
for source_root in "$REPO/Producer/Workers" "$REPO/Producer/Runtime/src"; do
  case "$DEST" in
    "$source_root"|"$source_root"/*) die 'destination is inside a source tree' ;;
  esac
  case "$STAGE_DIR" in
    "$source_root"|"$source_root"/*) die 'staging output overlaps a source tree' ;;
  esac
  case "$source_root" in
    "$STAGE_DIR"|"$STAGE_DIR"/*) die 'staging output contains a source tree' ;;
  esac
done

BUILD_DIR=$(mktemp -d "$DEST/.wilted-worker-build.XXXXXX") || die 'cannot create staging workspace'
BACKUP_DIR=''
BACKUP_STAGE=''
PUBLISHED=0
cleanup() {
  [ -z "$BUILD_DIR" ] || rm -rf "$BUILD_DIR"
  if [ -n "$BACKUP_DIR" ]; then
    if [ "$PUBLISHED" -eq 0 ] && [ -d "$BACKUP_STAGE" ]; then
      if [ -e "$STAGE_DIR" ] || [ -L "$STAGE_DIR" ]; then
        printf 'stage-worker-sources: prior output preserved at %s (restore target is occupied)\n' "$BACKUP_STAGE" >&2
        BACKUP_DIR=''
      elif mv "$BACKUP_STAGE" "$STAGE_DIR"; then
        :
      else
        printf 'stage-worker-sources: prior output preserved at %s (restore failed)\n' "$BACKUP_STAGE" >&2
        BACKUP_DIR=''
      fi
    fi
    [ -z "$BACKUP_DIR" ] || rm -rf "$BACKUP_DIR"
  fi
}
trap cleanup EXIT

check_source() {
  local rel=$1 rest=$1 parent=$REPO part current
  while [[ "$rest" == */* ]]; do
    part=${rest%%/*}
    rest=${rest#*/}
    parent=$parent/$part
    [ ! -L "$parent" ] && [ -d "$parent" ] || die "symlinked or missing source path: $parent"
  done
  current=$parent/$rest
  [ ! -L "$current" ] && [ -f "$current" ] || die "source is not a regular file: $current"
}

mkdir -p "$BUILD_DIR/WiltedWorker"
STAGED_COUNT=0
for rel in "${worker_sources[@]}"; do
  case "$rel" in
    Producer/Workers/wilted_pipeline.py) dest_rel=Workers/wilted_pipeline.py ;;
    Producer/Workers/wilted_worker/*) dest_rel=Workers/${rel#Producer/Workers/} ;;
    Producer/Runtime/src/wilted/*) dest_rel=src/${rel#Producer/Runtime/src/} ;;
    *) continue ;;
  esac
  check_source "$rel"
  mkdir -p "$BUILD_DIR/WiltedWorker/${dest_rel%/*}"
  cp "$REPO/$rel" "$BUILD_DIR/WiltedWorker/$dest_rel"
  STAGED_COUNT=$((STAGED_COUNT + 1))
done

[ -f "$BUILD_DIR/WiltedWorker/Workers/wilted_pipeline.py" ] || die 'tracked inventory omits wilted_pipeline.py'
[ -f "$BUILD_DIR/WiltedWorker/Workers/wilted_worker/__init__.py" ] || die 'tracked inventory omits wilted_worker package'
[ -f "$BUILD_DIR/WiltedWorker/src/wilted/__init__.py" ] || die 'tracked inventory omits runtime package'
[ -f "$BUILD_DIR/WiltedWorker/src/wilted/execution_capability.py" ] || die 'tracked inventory omits execution capability module'

# Bundle resources must remain readable to other local macOS accounts.
find "$BUILD_DIR/WiltedWorker" -type d -exec chmod 755 {} \;
find "$BUILD_DIR/WiltedWorker" -type f -exec chmod 644 {} \;

if [ -e "$STAGE_DIR" ]; then
  [ -d "$STAGE_DIR" ] || die "staging output is not a directory: $STAGE_DIR"
  BACKUP_DIR=$(mktemp -d "$DEST/.wilted-worker-old.XXXXXX") || die 'cannot preserve prior staging output'
  BACKUP_STAGE=$BACKUP_DIR/WiltedWorker
  mv "$STAGE_DIR" "$BACKUP_STAGE" || die 'cannot preserve prior staging output'
fi
if ! mv "$BUILD_DIR/WiltedWorker" "$STAGE_DIR"; then
  die 'cannot install staged worker sources'
fi
PUBLISHED=1

printf 'staged %d Python files into %s\n' "$STAGED_COUNT" "$STAGE_DIR"
