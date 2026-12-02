#!/bin/bash
#
# Builds the minimal static FFmpeg that the FFmpeg release builds of macSubtitleOCR link, from the pinned
# upstream source release below. Only LGPL code is enabled: no --enable-gpl, --enable-nonfree or
# --enable-version3, and no external libraries beyond the zlib and bzip2 that ship with macOS.
#
# Usage: Scripts/build-ffmpeg.sh [PREFIX]
#
# PREFIX defaults to .ffmpeg/install in the repository. The static libraries, headers and pkg-config files go
# there, along with FFmpeg's license and a notice for the release tarball in PREFIX/share/macSubtitleOCR.
# Then build against it with:
#
#   PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" USE_FFMPEG=1 swift build --configuration release
#
# Building with a Homebrew FFmpeg (brew install ffmpeg) needs none of this.

set -euo pipefail

FFMPEG_VERSION="9.1"
FFMPEG_SHA256="1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"
MACOS_DEPLOYMENT_TARGET="14.0"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFIX="${1:-$ROOT/.ffmpeg/install}"
mkdir -p "$PREFIX"
PREFIX="$(cd "$PREFIX" && pwd)"
WORK="$ROOT/.ffmpeg/build"

# What the FFmpeg decoder reads: the bitmap subtitle formats, in the containers that carry them.
# --disable-autodetect keeps out every library FFmpeg would otherwise find on the system, such as
# VideoToolbox, SecureTransport or Homebrew's libraries; zlib and bzip2, from macOS itself, are enabled for
# Matroska tracks compressed with them.
# shellcheck disable=SC2054 # The commas separate FFmpeg component names, not array elements.
CONFIGURE_FLAGS=(
    --disable-everything
    --disable-autodetect
    --disable-programs
    --disable-doc
    --disable-network
    --disable-debug
    --disable-avdevice
    --disable-avfilter
    --disable-swscale
    --disable-swresample
    --enable-static
    --disable-shared
    --enable-zlib
    --enable-bzlib
    --enable-protocol=file
    --enable-decoder=pgssub,dvdsub,dvbsub,xsub
    --enable-parser=dvdsub,dvbsub
    --enable-demuxer=matroska,mpegts,mpegps,vobsub,sup,mov,avi
)

for tool in curl shasum tar make clang; do
    command -v "$tool" > /dev/null || { echo "error: $tool is required" >&2; exit 1; }
done

rm -rf "$WORK"
mkdir -p "$WORK"
tarball="$WORK/ffmpeg-${FFMPEG_VERSION}.tar.xz"
echo "Downloading ${FFMPEG_URL}"
curl --fail --silent --show-error --location --retry 3 --output "$tarball" "$FFMPEG_URL"
echo "${FFMPEG_SHA256}  ${tarball}" | shasum -a 256 --check --status || {
    echo "error: checksum mismatch for ${tarball}" >&2
    exit 1
}
tar -xJf "$tarball" -C "$WORK"
source="$WORK/ffmpeg-${FFMPEG_VERSION}"

cd "$source"
./configure \
    --prefix="$PREFIX" \
    --arch=arm64 \
    --cc=clang \
    --extra-cflags="-mmacosx-version-min=${MACOS_DEPLOYMENT_TARGET}" \
    --extra-ldflags="-mmacosx-version-min=${MACOS_DEPLOYMENT_TARGET}" \
    "${CONFIGURE_FLAGS[@]}"
# Fails the build if configure turned on anything that is not LGPL.
for option in GPL NONFREE VERSION3; do
    grep -q "^#define CONFIG_${option} 0" config.h || {
        echo "error: CONFIG_${option} is enabled, so this FFmpeg would not be LGPL 2.1" >&2
        exit 1
    }
done
make -j "$(sysctl -n hw.ncpu)"
make install

# SwiftPM reads the pkg-config files itself and never asks for --static, so the libraries the static
# archives need, listed under Libs.private, are moved into Libs.
for pc in "$PREFIX"/lib/pkgconfig/libav*.pc; do
    private="$(sed -n 's/^Libs\.private: *//p' "$pc")"
    sed -i '' -e "s|^\(Libs: .*\)$|\1 ${private}|" -e '/^Libs\.private:/d' "$pc"
done

license_dir="$PREFIX/share/macSubtitleOCR"
mkdir -p "$license_dir"
cp COPYING.LGPLv2.1 "$license_dir/COPYING.LGPLv2.1"
cat > "$license_dir/NOTICE-FFmpeg.txt" << EOF
This build of macSubtitleOCR includes FFmpeg ${FFMPEG_VERSION} (https://ffmpeg.org), statically linked.

FFmpeg is licensed under the GNU Lesser General Public License, version 2.1 or later; see COPYING.LGPLv2.1.
No GPL, nonfree or version 3 parts of FFmpeg are enabled. FFmpeg is copyright its contributors.
It uses the zlib and bzip2 libraries that are part of macOS, linked dynamically.

Source: ${FFMPEG_URL}
SHA-256: ${FFMPEG_SHA256}

Configured with:
  --arch=arm64 --cc=clang --extra-cflags=-mmacosx-version-min=${MACOS_DEPLOYMENT_TARGET} --extra-ldflags=-mmacosx-version-min=${MACOS_DEPLOYMENT_TARGET}
  ${CONFIGURE_FLAGS[*]}

The FFmpeg source above is unmodified. To relink macSubtitleOCR against a different or modified FFmpeg,
get the macSubtitleOCR source (https://github.com/ecdye/macSubtitleOCR, MIT licensed) at the version this
binary was built from, build that FFmpeg as Scripts/build-ffmpeg.sh does, or install it with Homebrew, and
build macSubtitleOCR with USE_FFMPEG=1 as the README describes.
EOF

echo "FFmpeg ${FFMPEG_VERSION} installed in ${PREFIX}"
