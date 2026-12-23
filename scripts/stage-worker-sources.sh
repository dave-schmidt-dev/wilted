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

# Resolve the nearest existing ancestor of the destination so a symlinked
# parent cannot smuggle mkdir -p into a source tree.
resolve_destination() {
  local path=$1 suffix=''
  while [ "$path" != / ] && [ "${path%/}" != "$path" ]; do
    path=${path%/}
  done
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    case "$path" in
      */*) suffix="${path##*/}/$suffix"; path=${path%/*} ;;
      *) return 1 ;;
    esac
  done
  # Not-yet-existing components must be plain names, never dot segments.
  case "/$suffix" in
    */./*|*/../*) return 1 ;;
  esac
  RESOLVED_DEST=$(cd "$path" && pwd -P) || return 1
  [ -z "$suffix" ] || RESOLVED_DEST=$RESOLVED_DEST/${suffix%/}
}
resolve_destination "$DEST_REQUEST" || die "cannot resolve destination: $DEST_ARG"
for source_root in "$REPO/Producer/Workers" "$REPO/Producer/Runtime/src"; do
  case "$RESOLVED_DEST" in
    "$source_root"|"$source_root"/*) die 'destination resolves inside a source tree' ;;
  esac
done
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
  Producer/Workers/wilted_worker/cloud_find_execution.py
  Producer/Workers/wilted_worker/cloud_prepare.py
  Producer/Workers/wilted_worker/cloud_prepare_state.py
  Producer/Workers/wilted_worker/cloud_reuse.py
  Producer/Workers/wilted_worker/cloud_transcript.py
  Producer/Workers/wilted_worker/cohere_timing.py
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
  Producer/Workers/wilted_worker/transcript_correction.py
  Producer/Workers/wilted_worker/transcript_sources.py
  Producer/Workers/wilted_worker/transcript_summary.py
  Producer/Runtime/src/wilted/__init__.py
  Producer/Runtime/src/wilted/ads.py
  Producer/Runtime/src/wilted/article_voice.py
  Producer/Runtime/src/wilted/execution_capability.py
  Producer/Runtime/src/wilted/gguf_repair.py
  Producer/Runtime/src/wilted/gguf_summary.py
  Producer/Runtime/src/wilted/llm.py
  Producer/Runtime/src/wilted/speech_daemon_calls.py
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

# Map the inventory onto the staged tree layout so an unmarked pre-existing
# WiltedWorker can be recognised (or rejected) without touching it.
map_output_rel() {
  case "$1" in
    Producer/Workers/wilted_pipeline.py) MAPPED_REL=Workers/wilted_pipeline.py ;;
    Producer/Workers/wilted_worker/*) MAPPED_REL=Workers/${1#Producer/Workers/} ;;
    Producer/Runtime/src/wilted/*) MAPPED_REL=src/${1#Producer/Runtime/src/} ;;
    *) return 1 ;;
  esac
}

STAGED_RELS=()
STAGED_DIRS=()
add_staged_dir() {
  local dir=$1 known
  for known in ${STAGED_DIRS[@]+"${STAGED_DIRS[@]}"}; do
    [ "$known" = "$dir" ] && return 0
  done
  STAGED_DIRS+=("$dir")
}
for rel in "${worker_sources[@]}"; do
  map_output_rel "$rel" || continue
  STAGED_RELS+=("$MAPPED_REL")
  parent=${MAPPED_REL%/*}
  while [ -n "$parent" ]; do
    add_staged_dir "$parent"
    case "$parent" in */*) parent=${parent%/*} ;; *) parent='' ;; esac
  done
done

# Build products staged before the ownership marker exists have no marker; a
# tree whose files are all staged inventory paths is a prior staging, and
# anything else must be left alone.
is_staged_rel() {
  local known
  for known in ${STAGED_RELS[@]+"${STAGED_RELS[@]}"}; do
    [ "$known" = "$1" ] && return 0
  done
  return 1
}

is_staged_dir() {
  local known
  for known in ${STAGED_DIRS[@]+"${STAGED_DIRS[@]}"}; do
    [ "$known" = "$1" ] && return 0
  done
  return 1
}

unmarked_tree_is_prior_staging() {
  local dir=$1 entry rel
  while IFS= read -r -d '' entry; do
    rel=${entry#"$dir"/}
    if is_staged_dir "$rel"; then
      [ -d "$entry" ] && [ ! -L "$entry" ] || return 1
    elif is_staged_rel "$rel"; then
      [ -f "$entry" ] && [ ! -L "$entry" ] || return 1
    else
      return 1
    fi
  done < <(find "$dir" -mindepth 1 -print0)
  return 0
}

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

# Ownership marker: a WiltedWorker tree without it is only replaced when it
# matches a prior staging (see unmarked_tree_is_prior_staging).
printf 'wilted-worker-staged\n' > "$BUILD_DIR/WiltedWorker/.wilted-staged"

# Bundle resources must remain readable to other local macOS accounts.
find "$BUILD_DIR/WiltedWorker" -type d -exec chmod 755 {} \;
find "$BUILD_DIR/WiltedWorker" -type f -exec chmod 644 {} \;

if [ -e "$STAGE_DIR" ]; then
  [ -d "$STAGE_DIR" ] || die "staging output is not a directory: $STAGE_DIR"
  if [ ! -f "$STAGE_DIR/.wilted-staged" ] || [ -L "$STAGE_DIR/.wilted-staged" ]; then
    unmarked_tree_is_prior_staging "$STAGE_DIR" || die "refusing to replace unmanaged staging output: $STAGE_DIR"
  fi
  BACKUP_DIR=$(mktemp -d "$DEST/.wilted-worker-old.XXXXXX") || die 'cannot preserve prior staging output'
  BACKUP_STAGE=$BACKUP_DIR/WiltedWorker
  mv "$STAGE_DIR" "$BACKUP_STAGE" || die 'cannot preserve prior staging output'
fi
if ! mv "$BUILD_DIR/WiltedWorker" "$STAGE_DIR"; then
  die 'cannot install staged worker sources'
fi
PUBLISHED=1

printf 'staged %d Python files into %s\n' "$STAGED_COUNT" "$STAGE_DIR"
