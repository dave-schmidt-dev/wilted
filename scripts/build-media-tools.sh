#!/bin/bash
# Build the pinned, LGPL-only arm64 FFmpeg and LAME that the app bundles.
#
# Produces bin/ffmpeg, bin/ffprobe and lib/*.dylib in OUT_DIR plus the license
# texts, the exact configure command lines and a SOURCES.txt manifest, so the
# bundled tools can be rebuilt and audited. Downloads are cached under
# .build/media-tools/ and pinned by SHA-256; any mismatch is refused.
#
#   build-media-tools.sh OUT_DIR
#   build-media-tools.sh --check-config
#   build-media-tools.sh --check-flags LAME_SRC FFMPEG_SRC
set -euo pipefail

LAME_VERSION=4.0
LAME_URL="https://downloads.sourceforge.net/project/lame/lame/${LAME_VERSION}/lame-${LAME_VERSION}.tar.gz"
LAME_SHA256=3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb
FFMPEG_VERSION=9.1
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"
FFMPEG_SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
FFMPEG_RELEASE_FINGERPRINT=FCF986EA15E6E293A5644F10B4322F04D67658D8

ARCH=arm64
MACOS_DEPLOYMENT_TARGET=14.0
ARCH_FLAGS="-arch ${ARCH} -mmacosx-version-min=${MACOS_DEPLOYMENT_TARGET}"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)
CACHE_ROOT="$REPO_ROOT/.build/media-tools"
DOWNLOADS_DIR="$CACHE_ROOT/downloads"
SRC_ROOT="$CACHE_ROOT/src"
LOG_DIR="$CACHE_ROOT/logs"
PREFIX_DIR="$CACHE_ROOT/prefix"
GNUPG_HOME_DIR="$CACHE_ROOT/gnupg"

# LAME: encoder-only shared library, no decoder and no frontend binary.
LAME_CONFIGURE_FLAGS="--disable-static --enable-shared --disable-decoder --disable-frontend"
# FFmpeg: LGPL-only shared libraries plus exactly the two front ends we bundle.
FFMPEG_CONFIGURE_FLAGS="--enable-shared --disable-static --disable-programs --enable-ffmpeg --enable-ffprobe --disable-doc --disable-network --disable-autodetect --enable-audiotoolbox --enable-libmp3lame --install-name-dir=@rpath"
# FFmpeg's configure does not take its probe flags from CFLAGS/LDFLAGS, and
# --disable-autodetect keeps it from finding LAME on its own. The deployment
# target and the LAME prefix therefore also go through --extra-cflags and
# --extra-ldflags. The rpath lets the built executables find the sibling lib/
# dylibs for the -buildconf check below.
FFMPEG_EXTRA_CFLAGS="${ARCH_FLAGS} -I${PREFIX_DIR}/include"
FFMPEG_EXTRA_LDFLAGS="${ARCH_FLAGS} -L${PREFIX_DIR}/lib -Wl,-rpath,@loader_path/../lib"

die() {
  printf 'build-media-tools: %s\n' "$*" >&2
  exit 1
}

step() {
  printf 'build-media-tools: %s\n' "$*" >&2
}

warn() {
  printf 'build-media-tools: warning: %s\n' "$*" >&2
}

usage() {
  printf 'usage: build-media-tools.sh OUT_DIR | --check-config | --check-flags LAME_SRC FFMPEG_SRC\n' >&2
}

# Guard the license posture at the source: the configure lines may never opt in
# to GPL, nonfree or version3 components, in any mode of the script.
for forbidden_flag in --enable-gpl --enable-nonfree --enable-version3; do
  case " ${LAME_CONFIGURE_FLAGS} ${FFMPEG_CONFIGURE_FLAGS} " in
    *" ${forbidden_flag} "*) die "forbidden configure flag: ${forbidden_flag}" ;;
  esac
done

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    die 'neither shasum nor sha256sum is available for checksum verification'
  fi
}

verify_checksum() {
  local file=$1 expected=$2 actual
  actual=$(sha256_of "$file")
  if [ "$actual" != "$expected" ]; then
    die "checksum mismatch for $(basename "$file"): expected ${expected}, got ${actual}"
  fi
}

download() {
  local url=$1 destination=$2
  command -v curl >/dev/null 2>&1 || die "curl is required to download $(basename "$destination")"
  local tmp_download="${destination}.download"
  rm -f "$tmp_download"
  curl --fail --location --proto '=https' --silent --show-error \
    --output "$tmp_download" "$url" || die "download failed: $url"
  [ -f "$tmp_download" ] || die "download produced no file: $url"
  mv "$tmp_download" "$destination" || die "cannot store download: $destination"
}

# Bring the named archive into the cache, verifying the SHA-256 pin on every
# run: a cached file is never trusted just because it is already on disk.
ensure_archive() {
  local name=$1 url=$2 expected_sha256=$3 destination=$4
  if [ -f "$destination" ]; then
    step "verifying cached ${name}"
  else
    step "downloading ${name}"
    download "$url" "$destination"
  fi
  verify_checksum "$destination" "$expected_sha256"
}

# Verify the detached signature with gpg when it is installed. The SHA-256 pin
# is always enforced; a missing gpg or unreachable key only logs a warning.
verify_ffmpeg_signature() {
  local archive=$1 signature=$2 status_file=$3 listed_fingerprint
  if ! command -v gpg >/dev/null 2>&1; then
    warn 'gpg is not available; skipping the FFmpeg release signature check (SHA-256 pin still enforced)'
    return 0
  fi
  step "verifying FFmpeg release signature against fingerprint ${FFMPEG_RELEASE_FINGERPRINT}"
  mkdir -p "$GNUPG_HOME_DIR"
  chmod 700 "$GNUPG_HOME_DIR"
  if ! gpg --homedir "$GNUPG_HOME_DIR" --batch --keyserver hkps://keyserver.ubuntu.com \
      --recv-keys "$FFMPEG_RELEASE_FINGERPRINT" >/dev/null 2>&1; then
    warn 'could not fetch the FFmpeg release key; skipping the signature check (SHA-256 pin still enforced)'
    return 0
  fi
  listed_fingerprint=$(gpg --homedir "$GNUPG_HOME_DIR" --batch \
    --list-keys --with-colons "$FFMPEG_RELEASE_FINGERPRINT" 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }')
  if [ "$listed_fingerprint" != "$FFMPEG_RELEASE_FINGERPRINT" ]; then
    die 'FFmpeg release key fingerprint does not match the pinned fingerprint'
  fi
  if ! gpg --homedir "$GNUPG_HOME_DIR" --batch --status-file "$status_file" \
      --verify "$signature" "$archive" >/dev/null 2>&1; then
    die "gpg verification of $(basename "$signature") failed"
  fi
  grep -q '^\[GNUPG:\] VALIDSIG ' "$status_file" \
    || die 'gpg reported no valid signature for the FFmpeg archive'
  grep -Eq "^\[GNUPG:\] VALIDSIG .* ${FFMPEG_RELEASE_FINGERPRINT}\$" "$status_file" \
    || die 'FFmpeg signature was not made by the pinned release key'
}

lame_configure_line() {
  printf 'cd "%s/src/lame-%s" && env CFLAGS="%s" LDFLAGS="%s" ./configure --prefix="%s" %s\n' \
    "$CACHE_ROOT" "$LAME_VERSION" "$ARCH_FLAGS" "$ARCH_FLAGS" "$PREFIX_DIR" \
    "$LAME_CONFIGURE_FLAGS"
}

ffmpeg_configure_line() {
  printf 'cd "%s/src/ffmpeg-%s" && env CFLAGS="%s" LDFLAGS="%s" PKG_CONFIG_PATH="%s" ./configure --prefix="%s" %s --extra-cflags="%s" --extra-ldflags="%s"\n' \
    "$CACHE_ROOT" "$FFMPEG_VERSION" "$ARCH_FLAGS" "$ARCH_FLAGS" \
    "${PREFIX_DIR}/lib/pkgconfig" "$PREFIX_DIR" "$FFMPEG_CONFIGURE_FLAGS" \
    "$FFMPEG_EXTRA_CFLAGS" "$FFMPEG_EXTRA_LDFLAGS"
}

# Fail when a source tree's ./configure does not know an option we pass. The
# help text lists only the non-default form of a toggle, so a toggle matches
# either --enable-NAME or --disable-NAME; value options match by name.
check_configure_flags() {
  local label=$1 src_dir=$2 flags=$3 help flag stem
  [ -f "$src_dir/configure" ] || die "${label}: no configure script in ${src_dir}"
  help=$(cd "$src_dir" && ./configure --help 2>&1) \
    || die "${label}: ./configure --help failed"
  for flag in $flags; do
    case "$flag" in
      --enable-*|--disable-*)
        stem=${flag#--*able-}
        stem=${stem%%=*}
        printf '%s\n' "$help" \
          | grep -Eq -- "--(enable|disable)-${stem}([^A-Za-z0-9_-]|\$)" \
          || die "${label}: ./configure does not know ${flag}"
        ;;
      --*)
        stem=${flag%%=*}
        printf '%s\n' "$help" | grep -Fq -- "$stem" \
          || die "${label}: ./configure does not know ${flag}"
        ;;
    esac
  done
}

check_all_flags() {
  step 'checking configure options against ./configure --help'
  check_configure_flags LAME "$1" "--prefix=x $LAME_CONFIGURE_FLAGS"
  check_configure_flags FFmpeg "$2" \
    "--prefix=x $FFMPEG_CONFIGURE_FLAGS --extra-cflags=x --extra-ldflags=x"
}

run_logged() {
  local label=$1 log_file=$2
  shift 2
  if ! "$@" >"$log_file" 2>&1; then
    die "${label} failed; see ${log_file}"
  fi
}

# macOS env has no -C, so enter the source directory in a subshell instead.
configure_logged() {
  local label=$1 log_file=$2 src_dir=$3
  shift 3
  if ! ( cd "$src_dir" && "$@" ) >"$log_file" 2>&1; then
    die "${label} failed; see ${log_file}"
  fi
}

case $# in
  0)
    usage
    exit 1
    ;;
esac

if [ "$1" = "--check-config" ]; then
  if [ $# -ne 1 ]; then
    usage
    exit 1
  fi
  step 'print-config'
  lame_configure_line
  ffmpeg_configure_line
  exit 0
fi

if [ "$1" = "--check-flags" ]; then
  if [ $# -ne 3 ]; then
    usage
    exit 1
  fi
  check_all_flags "$2" "$3"
  step 'all configure options are known'
  exit 0
fi

if [ $# -ne 1 ]; then
  usage
  exit 1
fi

OUT_DIR=$1
[ -n "$OUT_DIR" ] || die 'OUT_DIR must not be empty'
case "$OUT_DIR" in
  /) die 'refusing to install into /' ;;
  -*) usage; exit 1 ;;
esac
case "$OUT_DIR" in
  "$CACHE_ROOT"|"$CACHE_ROOT"/*) die 'OUT_DIR must not be inside the build cache' ;;
esac

command -v shasum >/dev/null 2>&1 || command -v sha256sum >/dev/null 2>&1 \
  || die 'neither shasum nor sha256sum is available for checksum verification'

LAME_ARCHIVE="$DOWNLOADS_DIR/lame-${LAME_VERSION}.tar.gz"
LAME_SRC_DIR="$SRC_ROOT/lame-${LAME_VERSION}"
FFMPEG_ARCHIVE="$DOWNLOADS_DIR/ffmpeg-${FFMPEG_VERSION}.tar.xz"
FFMPEG_SIGNATURE="$DOWNLOADS_DIR/ffmpeg-${FFMPEG_VERSION}.tar.xz.asc"
FFMPEG_SRC_DIR="$SRC_ROOT/ffmpeg-${FFMPEG_VERSION}"

mkdir -p "$DOWNLOADS_DIR" "$SRC_ROOT" "$LOG_DIR"

step "fetching LAME ${LAME_VERSION} (cached under .build/media-tools)"
ensure_archive "lame-${LAME_VERSION}.tar.gz" "$LAME_URL" "$LAME_SHA256" "$LAME_ARCHIVE"

step "fetching FFmpeg ${FFMPEG_VERSION} (cached under .build/media-tools)"
ensure_archive "ffmpeg-${FFMPEG_VERSION}.tar.xz" "$FFMPEG_URL" "$FFMPEG_SHA256" "$FFMPEG_ARCHIVE"
if [ ! -f "$FFMPEG_SIGNATURE" ]; then
  step 'downloading FFmpeg release signature'
  download "${FFMPEG_URL}.asc" "$FFMPEG_SIGNATURE"
fi
verify_ffmpeg_signature "$FFMPEG_ARCHIVE" "$FFMPEG_SIGNATURE" "$LOG_DIR/ffmpeg-gpg-status.log"

# The pins are verified before the toolchain is required, so a checksum
# refusal never depends on build tools being installed.
for required_tool in tar make cc pkg-config install_name_tool otool lipo; do
  command -v "$required_tool" >/dev/null 2>&1 \
    || die "required tool missing from PATH: $required_tool"
done

step "extracting LAME ${LAME_VERSION}"
rm -rf "$LAME_SRC_DIR"
tar -xf "$LAME_ARCHIVE" -C "$SRC_ROOT" \
  || die "extraction of $(basename "$LAME_ARCHIVE") failed"

step "extracting FFmpeg ${FFMPEG_VERSION}"
rm -rf "$FFMPEG_SRC_DIR"
tar -xf "$FFMPEG_ARCHIVE" -C "$SRC_ROOT" \
  || die "extraction of $(basename "$FFMPEG_ARCHIVE") failed"

check_all_flags "$LAME_SRC_DIR" "$FFMPEG_SRC_DIR"

step "configuring LAME ${LAME_VERSION} (arm64, macOS ${MACOS_DEPLOYMENT_TARGET}+)"
# The flag lists are space-separated words without spaces inside a word.
# shellcheck disable=SC2086
configure_logged 'LAME configure' "$LOG_DIR/lame-configure.log" "$LAME_SRC_DIR" \
  env CFLAGS="$ARCH_FLAGS" LDFLAGS="$ARCH_FLAGS" \
  ./configure --prefix="$PREFIX_DIR" $LAME_CONFIGURE_FLAGS

step 'building and installing LAME'
run_logged 'LAME make' "$LOG_DIR/lame-make.log" make -C "$LAME_SRC_DIR"
run_logged 'LAME install' "$LOG_DIR/lame-install.log" \
  make -C "$LAME_SRC_DIR" install

# LAME records its install path as the dylib id; retarget it to @rpath before
# FFmpeg links against it, so every later reference is @rpath-based.
LAME_DYLIB="$PREFIX_DIR/lib/libmp3lame.dylib"
[ -f "$LAME_DYLIB" ] || die 'libmp3lame.dylib missing after the LAME install'
install_name_tool -id @rpath/libmp3lame.dylib "$LAME_DYLIB"
step 'retargeted libmp3lame.dylib install name to @rpath'

step "configuring FFmpeg ${FFMPEG_VERSION} (arm64, macOS ${MACOS_DEPLOYMENT_TARGET}+)"
# shellcheck disable=SC2086
configure_logged 'FFmpeg configure' "$LOG_DIR/ffmpeg-configure.log" "$FFMPEG_SRC_DIR" \
  env CFLAGS="$ARCH_FLAGS" LDFLAGS="$ARCH_FLAGS" \
  PKG_CONFIG_PATH="$PREFIX_DIR/lib/pkgconfig" \
  ./configure --prefix="$PREFIX_DIR" $FFMPEG_CONFIGURE_FLAGS \
  "--extra-cflags=$FFMPEG_EXTRA_CFLAGS" "--extra-ldflags=$FFMPEG_EXTRA_LDFLAGS"

step 'building and installing FFmpeg'
run_logged 'FFmpeg make' "$LOG_DIR/ffmpeg-make.log" make -C "$FFMPEG_SRC_DIR"
run_logged 'FFmpeg install' "$LOG_DIR/ffmpeg-install.log" \
  make -C "$FFMPEG_SRC_DIR" install

step "installing binaries, libraries and manifests into ${OUT_DIR}"
mkdir -p "$OUT_DIR/bin" "$OUT_DIR/lib" "$OUT_DIR/LICENSES"
for binary in ffmpeg ffprobe; do
  [ -f "$PREFIX_DIR/bin/$binary" ] || die "$binary missing from the FFmpeg install"
  cp "$PREFIX_DIR/bin/$binary" "$OUT_DIR/bin/$binary"
  chmod 755 "$OUT_DIR/bin/$binary"
done
for dylib in "$PREFIX_DIR"/lib/*.dylib; do
  [ -f "$dylib" ] || die 'no dylibs found in the FFmpeg install'
  cp "$dylib" "$OUT_DIR/lib/$(basename "$dylib")"
done

# LGPL compliance: ship the license texts of everything in the bundle.
if [ -f "$LAME_SRC_DIR/COPYING" ]; then
  cp "$LAME_SRC_DIR/COPYING" "$OUT_DIR/LICENSES/lame-COPYING.txt"
elif [ -f "$LAME_SRC_DIR/LICENSE" ]; then
  cp "$LAME_SRC_DIR/LICENSE" "$OUT_DIR/LICENSES/lame-COPYING.txt"
else
  die 'no LAME license text found in the extracted sources'
fi
[ -f "$FFMPEG_SRC_DIR/COPYING.LGPLv2.1" ] \
  || die 'COPYING.LGPLv2.1 missing from the FFmpeg sources'
cp "$FFMPEG_SRC_DIR/COPYING.LGPLv2.1" "$OUT_DIR/LICENSES/ffmpeg-COPYING.LGPLv2.1.txt"
if [ -f "$FFMPEG_SRC_DIR/COPYING.LGPLv3" ]; then
  cp "$FFMPEG_SRC_DIR/COPYING.LGPLv3" "$OUT_DIR/LICENSES/ffmpeg-COPYING.LGPLv3.txt"
fi

{
  printf '%s\n' '# Exact configure command lines used for this build.'
  printf '%s\n' "# LAME ${LAME_VERSION}:"
  lame_configure_line
  printf '%s\n' "# FFmpeg ${FFMPEG_VERSION}:"
  ffmpeg_configure_line
} >"$OUT_DIR/CONFIGURE-COMMANDS.txt"

{
  printf '%s\n' '# Pinned upstream sources for the bundled media tools.'
  printf 'lame-%s.tar.gz %s sha256=%s\n' \
    "$LAME_VERSION" "$LAME_URL" "$LAME_SHA256"
  printf 'ffmpeg-%s.tar.xz %s sha256=%s\n' \
    "$FFMPEG_VERSION" "$FFMPEG_URL" "$FFMPEG_SHA256"
  printf 'ffmpeg-%s.tar.xz signed-by fingerprint=%s\n' \
    "$FFMPEG_VERSION" "$FFMPEG_RELEASE_FINGERPRINT"
} >"$OUT_DIR/SOURCES.txt"

step 'verifying Mach-O dependencies with otool'
for mach_o in "$OUT_DIR"/bin/* "$OUT_DIR"/lib/*; do
  [ -f "$mach_o" ] || continue
  otool -L "$mach_o" | awk 'NR > 1 { print $1 }' >"$LOG_DIR/otool-deps.txt"
  while IFS= read -r dependency; do
    [ -n "$dependency" ] || continue
    case "$dependency" in
      @rpath/*|/System/*|/usr/lib/*) ;;
      *) die "non-system dependency ${dependency} in $(basename "$mach_o") is not @rpath-based" ;;
    esac
  done <"$LOG_DIR/otool-deps.txt"
  [ "$(lipo -archs "$mach_o" 2>/dev/null)" = "$ARCH" ] \
    || die "$(basename "$mach_o") is not arm64-only"
done

step 'verifying the built configuration is LGPL-only'
for binary in ffmpeg ffprobe; do
  buildconf=$("$OUT_DIR/bin/$binary" -buildconf 2>&1) \
    || die "$binary -buildconf failed"
  case "$buildconf" in
    *--enable-gpl*) die "$binary was built with --enable-gpl" ;;
    *--enable-nonfree*) die "$binary was built with --enable-nonfree" ;;
    *--enable-version3*) die "$binary was built with --enable-version3" ;;
  esac
done

step "done: LGPL media tools installed into ${OUT_DIR}"
