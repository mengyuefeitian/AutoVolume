#!/bin/bash
# Build a pinned, patched NTFS-3G against the installed macFUSE 2 API.
# Output is isolated from the app's FUSE-T NTFSDriver resources.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PATCH="$ROOT/script/patches/ntfs3g-macfuse-fd.patch"
REV=f0e5cb0274e30334dd03aefb4fd5a14c239e6756
SOURCE="${NTFS3G_SOURCE:-https://github.com/macos-fuse-t/ntfs-3g.git}"
WORK="${NTFS3G_WORK:-$(mktemp -d "${TMPDIR:-/tmp}/ntfs3g-macfuse.XXXXXX")}"
OUTPUT="${NTFS3G_OUTPUT:-$ROOT/Resources/NTFSDriverMacFUSE}"
FUSE_INCLUDE="${FUSE_INCLUDE:-/usr/local/include/fuse}"
FUSE_LIB="${FUSE_LIB:-/usr/local/lib}"
TARGET_ARCH="${TARGET_ARCH:-arm64}"

case "$TARGET_ARCH" in arm64|x86_64) ;; *) echo 'TARGET_ARCH must be arm64 or x86_64' >&2; exit 1;; esac
[[ -f "$FUSE_INCLUDE/fuse.h" && -f "$FUSE_LIB/libfuse.dylib" ]] || { echo 'macFUSE 2 headers and library required' >&2; exit 1; }
lipo -archs "$FUSE_LIB/libfuse.dylib" | grep -Eq "(^| )${TARGET_ARCH}( |$)" || { echo "macFUSE library lacks $TARGET_ARCH" >&2; exit 1; }
[[ "$OUTPUT" != "$ROOT/Resources/NTFSDriver" && "$OUTPUT" != "$ROOT/Resources/NTFSDriver/"* ]] || { echo 'Refusing FUSE-T output path' >&2; exit 1; }

# Autoconf relies on a correct diff(1); DevEco's toolchain diff can report
# a missing config.h as unchanged. Keep Homebrew tools, then system utilities.
PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
for prefix in /opt/homebrew /usr/local; do
  if [[ -x "$prefix/bin/autoreconf" ]]; then PATH="$prefix/bin:$PATH"; break; fi
done
export PATH
for tool in git autoreconf make pkg-config install_name_tool otool lipo; do
  command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
done
if ! command -v libtoolize >/dev/null && command -v glibtoolize >/dev/null; then
  export LIBTOOLIZE="$(command -v glibtoolize)"
fi

mkdir -p "$WORK"
CHECKOUT="$WORK/$TARGET_ARCH"
if [[ ! -d "$CHECKOUT/.git" ]]; then
  git clone -q --no-checkout "$SOURCE" "$CHECKOUT"
fi
if ! git -C "$CHECKOUT" cat-file -e "$REV^{commit}"; then
  git -C "$CHECKOUT" fetch --depth 1 origin "$REV"
fi
git -C "$CHECKOUT" reset --hard -q "$REV"
git -C "$CHECKOUT" clean -fdxq
git -C "$CHECKOUT" apply --check "$PATCH"
git -C "$CHECKOUT" apply "$PATCH"

cd "$CHECKOUT"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CFLAGS="-arch $TARGET_ARCH -mmacosx-version-min=14.0 -O2"
export CPPFLAGS="-I$CHECKOUT -I$FUSE_INCLUDE"
export LDFLAGS="-arch $TARGET_ARCH -mmacosx-version-min=14.0 -L$FUSE_LIB"
./autogen.sh
./configure --prefix=/usr/local --exec-prefix=/usr/local --with-fuse=external \
  --sbindir=/usr/local/bin --bindir=/usr/local/bin --disable-static
make -j"$(sysctl -n hw.ncpu)" MACFUSE_INCLUDE="$FUSE_INCLUDE" MACFUSE_LIB="$FUSE_LIB"

DEST="$OUTPUT/$TARGET_ARCH"
mkdir -p "$DEST"
cp src/.libs/ntfs-3g "$DEST/ntfs-3g"
cp libntfs-3g/.libs/libntfs-3g.89.dylib "$DEST/libntfs-3g.89.dylib"
install_name_tool -id @loader_path/libntfs-3g.89.dylib "$DEST/libntfs-3g.89.dylib"
old_lib="$(otool -L "$DEST/ntfs-3g" | awk '/libntfs-3g\.89\.dylib/{print $1; exit}')"
[[ -n "$old_lib" ]] || { echo 'Missing NTFS library linkage' >&2; exit 1; }
install_name_tool -change "$old_lib" @loader_path/libntfs-3g.89.dylib "$DEST/ntfs-3g"
for bin in "$DEST/ntfs-3g" "$DEST/libntfs-3g.89.dylib"; do
  [[ "$(lipo -archs "$bin")" == "$TARGET_ARCH" ]] || { echo "Wrong architecture: $bin" >&2; exit 1; }
  ! otool -L "$bin" | grep -q 'libfuse-t' || { echo "FUSE-T linkage: $bin" >&2; exit 1; }
done
otool -L "$DEST/ntfs-3g" | grep -q 'libfuse.2.dylib' || { echo 'Missing macFUSE linkage' >&2; exit 1; }
chmod +x "$DEST/ntfs-3g"
echo "Built $DEST"
