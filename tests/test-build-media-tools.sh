#!/bin/bash
# Focused checks for the pinned LGPL media tools build script.
set -u

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

TEST_DIR=$(cd "$(dirname "$0")" && pwd -P)
REPO=$(cd "$TEST_DIR/.." && pwd -P)
BUILDER=$REPO/scripts/build-media-tools.sh
SCRATCH=${TMPDIR:?TMPDIR must point to the session scratch root}
WORK=$(mktemp -d "$SCRATCH/wilted-media-tools.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

[ -f "$BUILDER" ] || { printf 'missing %s\n' "$BUILDER" >&2; exit 1; }

# Relocated copy of the script: its .build cache then lives inside this
# test's scratch tree, so no run can touch the real repository's .build.
FIXTURE=$WORK/fixture
mkdir -p "$FIXTURE/scripts"
cp "$BUILDER" "$FIXTURE/scripts/build-media-tools.sh"
BUILDER=$FIXTURE/scripts/build-media-tools.sh

# A curl stand-in that records every invocation and returns garbage: any
# download attempt is observable, and its content can never match a pin.
STUB_BIN=$WORK/stubbin
mkdir -p "$STUB_BIN"
cat >"$STUB_BIN/curl" <<'EOF'
#!/bin/bash
out=
previous=
for argument in "$@"; do
  case "$previous" in
    --output) out=$argument ;;
  esac
  previous=$argument
done
printf 'curl invoked: %s\n' "$*" >>"${CURL_LOG:?stub needs CURL_LOG}"
printf 'corrupted download\n' >"${out:?stub got no --output}"
exit 0
EOF
chmod 755 "$STUB_BIN/curl"
CURL_LOG=$WORK/curl.log
export CURL_LOG

run_builder() {
  PATH="$STUB_BIN:$PATH" "$BUILDER" "$@"
}

# --check-config prints the pinned configure lines without downloading.
CONFIG_OUT=$WORK/check-config.out
CONFIG_ERR=$WORK/check-config.err
rm -f "$CURL_LOG"
if run_builder --check-config >"$CONFIG_OUT" 2>"$CONFIG_ERR" && \
   [ ! -e "$CURL_LOG" ] && [ ! -e "$FIXTURE/.build" ] && \
   grep -Fq -- '--disable-decoder' "$CONFIG_OUT" && \
   grep -Fq -- '--disable-frontend' "$CONFIG_OUT" && \
   grep -Fq -- '--enable-libmp3lame' "$CONFIG_OUT" && \
   grep -Fq -- '--install-name-dir=@rpath' "$CONFIG_OUT" && \
   grep -Fq -- '--disable-network' "$CONFIG_OUT" && \
   grep -Fq -- '-mmacosx-version-min=14.0' "$CONFIG_OUT" && \
   grep -Fq -- '-arch arm64' "$CONFIG_OUT" && \
   grep -Fq -- '--extra-cflags="-arch arm64 -mmacosx-version-min=14.0 -I' "$CONFIG_OUT" && \
   grep -Fq -- '--extra-ldflags="-arch arm64 -mmacosx-version-min=14.0 -L' "$CONFIG_OUT" && \
   grep -Fq -- '/prefix/include' "$CONFIG_OUT" && \
   grep -Fq -- '/prefix/lib' "$CONFIG_OUT" && \
   grep -Fq 'src/lame-4.0' "$CONFIG_OUT" && \
   grep -Fq 'src/ffmpeg-9.1' "$CONFIG_OUT" && \
   [ "$(wc -l <"$CONFIG_OUT" | tr -d '[:space:]')" -eq 2 ]; then
  ok '--check-config prints both pinned configure lines without downloading'
else
  bad '--check-config prints both pinned configure lines without downloading'
fi

# The configure lines must never opt into GPL, nonfree or version3 terms.
if ! grep -Fq -- '--enable-gpl' "$CONFIG_OUT" && \
   ! grep -Fq -- '--enable-nonfree' "$CONFIG_OUT" && \
   ! grep -Fq -- '--enable-version3' "$CONFIG_OUT"; then
  ok '--check-config output contains no GPL, nonfree or version3 flags'
else
  bad '--check-config output contains no GPL, nonfree or version3 flags'
fi

# Argument validation: the script refuses every shape but one OUT_DIR and a
# standalone --check-config, before it touches the network or the cache.
OUT_DIR=$WORK/should-not-exist
VALIDATION_ERR=$WORK/validation.err
if ! run_builder >"$WORK/no-args.out" 2>"$VALIDATION_ERR" && \
   grep -Fq 'usage:' "$VALIDATION_ERR" && [ ! -e "$OUT_DIR" ]; then
  ok 'no arguments exits non-zero with a usage message'
else
  bad 'no arguments exits non-zero with a usage message'
fi

if ! run_builder --check-config extra-out >"$WORK/flag-arg.out" 2>"$VALIDATION_ERR" && \
   grep -Fq 'usage:' "$VALIDATION_ERR"; then
  ok '--check-config with an extra argument is refused'
else
  bad '--check-config with an extra argument is refused'
fi

if ! run_builder "$OUT_DIR" "$OUT_DIR" >"$WORK/two-args.out" 2>"$VALIDATION_ERR" && \
   grep -Fq 'usage:' "$VALIDATION_ERR" && [ ! -e "$OUT_DIR" ]; then
  ok 'two positional arguments are refused'
else
  bad 'two positional arguments are refused'
fi

if ! run_builder '' >"$WORK/empty-arg.out" 2>"$VALIDATION_ERR"; then
  ok 'an empty OUT_DIR is refused'
else
  bad 'an empty OUT_DIR is refused'
fi

if ! run_builder "$FIXTURE/.build/media-tools/prefix" >"$WORK/cache-arg.out" 2>"$VALIDATION_ERR"; then
  ok 'an OUT_DIR inside the build cache is refused'
else
  bad 'an OUT_DIR inside the build cache is refused'
fi

# --check-flags greps each ./configure --help and fails on an unknown option.
# Fake configure scripts stand in for the real sources (no download needed).
make_fake_src() {
  local dir=$1 help_file=$2
  mkdir -p "$dir"
  {
    printf '#!/bin/sh\n'
    printf "cat <<'HELP'\n"
    cat "$help_file"
    printf 'HELP\n'
  } >"$dir/configure"
  chmod 755 "$dir/configure"
}
LAME_HELP=$WORK/lame.help
FFMPEG_HELP=$WORK/ffmpeg.help
printf '%s\n' '  --prefix=PREFIX' '  --enable-shared[=PKGS]' '  --enable-static[=PKGS]' \
  '  --disable-decoder       disable decoder' '  --disable-frontend      disable frontend' >"$LAME_HELP"
printf '%s\n' '  --prefix=PREFIX' '  --enable-shared' '  --disable-static' '  --disable-programs' \
  '  --disable-ffmpeg' '  --disable-ffprobe' '  --disable-doc' '  --disable-network' \
  '  --disable-autodetect' '  --enable-audiotoolbox' '  --enable-libmp3lame' \
  '  --install-name-dir=DIR' '  --extra-cflags=ECFLAGS' '  --extra-ldflags=ELDFLAGS' >"$FFMPEG_HELP"
make_fake_src "$WORK/fake-lame" "$LAME_HELP"
make_fake_src "$WORK/fake-ffmpeg" "$FFMPEG_HELP"
if run_builder --check-flags "$WORK/fake-lame" "$WORK/fake-ffmpeg" >/dev/null 2>"$WORK/flags-ok.err"; then
  ok '--check-flags accepts sources whose configure knows every option'
else
  bad '--check-flags accepts sources whose configure knows every option'
fi
grep -v -e 'disable-decoder' "$LAME_HELP" >"$WORK/lame-bad.help"
make_fake_src "$WORK/fake-lame-bad" "$WORK/lame-bad.help"
if ! run_builder --check-flags "$WORK/fake-lame-bad" "$WORK/fake-ffmpeg" >/dev/null 2>"$WORK/flags-lame.err" && \
   grep -Fq 'LAME: ./configure does not know --disable-decoder' "$WORK/flags-lame.err"; then
  ok '--check-flags fails when LAME configure lacks --disable-decoder'
else
  bad '--check-flags fails when LAME configure lacks --disable-decoder'
fi
grep -v -e 'install-name-dir' "$FFMPEG_HELP" >"$WORK/ffmpeg-bad.help"
make_fake_src "$WORK/fake-ffmpeg-bad" "$WORK/ffmpeg-bad.help"
if ! run_builder --check-flags "$WORK/fake-lame" "$WORK/fake-ffmpeg-bad" >/dev/null 2>"$WORK/flags-ff.err" && \
   grep -Fq 'FFmpeg: ./configure does not know --install-name-dir=@rpath' "$WORK/flags-ff.err"; then
  ok '--check-flags fails when FFmpeg configure lacks --install-name-dir'
else
  bad '--check-flags fails when FFmpeg configure lacks --install-name-dir'
fi
if ! run_builder --check-flags "$WORK/fake-lame" >/dev/null 2>"$VALIDATION_ERR" && \
   grep -Fq 'usage:' "$VALIDATION_ERR"; then
  ok '--check-flags without both source directories is refused'
else
  bad '--check-flags without both source directories is refused'
fi

# A corrupted cached tarball must be refused before anything is downloaded,
# compiled, or installed, even though the cache directory itself is reused.
DOWNLOADS=$FIXTURE/.build/media-tools/downloads
mkdir -p "$DOWNLOADS"
printf 'not the real lame tarball\n' >"$DOWNLOADS/lame-4.0.tar.gz"
rm -f "$CURL_LOG"
CORRUPT_OUT=$WORK/corrupt-out
CORRUPT_ERR=$WORK/corrupt.err
if ! run_builder "$CORRUPT_OUT" >"$WORK/corrupt.out" 2>"$CORRUPT_ERR" && \
   grep -Fq 'checksum mismatch for lame-4.0.tar.gz' "$CORRUPT_ERR" && \
   grep -Fq '3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb' "$CORRUPT_ERR" && \
   [ ! -e "$CURL_LOG" ] && \
   [ ! -e "$CORRUPT_OUT" ] && \
   [ -f "$DOWNLOADS/lame-4.0.tar.gz" ]; then
  ok 'corrupted cached tarball fails checksum refusal without downloading'
else
  bad 'corrupted cached tarball fails checksum refusal without downloading'
fi

# A corrupted download must be refused the same way: nothing that fails the
# SHA-256 pin may ever reach OUT_DIR, and no real network call is attempted.
rm -f "$CURL_LOG"
rm -rf "$DOWNLOADS"
DOWNLOAD_OUT=$WORK/download-out
if ! run_builder "$DOWNLOAD_OUT" >"$WORK/download.out" 2>"$WORK/download.err" && \
   grep -Fq 'checksum mismatch for lame-4.0.tar.gz' "$WORK/download.err" && \
   grep -Fq 'lame-4.0' "$CURL_LOG" && \
   [ ! -e "$DOWNLOAD_OUT" ]; then
  ok 'corrupted download fails checksum refusal and installs nothing'
else
  bad 'corrupted download fails checksum refusal and installs nothing'
fi

if [ "$FAIL" -eq 0 ]; then
  printf 'passed %d focused media tools checks\n' "$PASS"
  exit 0
fi
printf 'failed %d of %d focused media tools checks\n' "$FAIL" "$((PASS + FAIL))" >&2
exit 1
