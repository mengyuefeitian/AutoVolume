#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PATCH="$SCRIPT_DIR/patches/ntfs3g-macfuse-fd.patch"
BUILD="$SCRIPT_DIR/build_ntfs3g_macfuse.sh"
SOURCE="${NTFS3G_TEST_SOURCE:-/tmp/netdisk-ntfs3g-fd}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

[[ -f "$PATCH" && -f "$BUILD" ]] || { echo 'FAIL: build script or patch missing' >&2; exit 1; }
git clone -q --local --no-hardlinks "$SOURCE" "$TMP/source"
git -C "$TMP/source" checkout -q f0e5cb0274e30334dd03aefb4fd5a14c239e6756
git -C "$TMP/source" apply --check "$PATCH"
git -C "$TMP/source" apply "$PATCH"

cat > "$TMP/fd_test.c" <<'EOF'
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
#include "ntfs-3g_fd.h"

int main(void) {
    char path[64];
    int fd = open("/dev/null", O_RDONLY);
    assert(fd >= 0);
    snprintf(path, sizeof(path), "/dev/fd/%d", fd);
    assert(ntfs_inherited_fd_source(path));
    assert(!ntfs_inherited_fd_source("/dev/fd/"));
    assert(!ntfs_inherited_fd_source("/dev/fd/-1"));
    assert(!ntfs_inherited_fd_source("/dev/fd/+1"));
    assert(!ntfs_inherited_fd_source("/dev/fd/1x"));
    assert(!ntfs_inherited_fd_source("/dev/fd/1/../2"));
    assert(!ntfs_inherited_fd_source("/dev/disk1"));
    assert(!ntfs_inherited_fd_source("/dev/fd/99999999999999999999999999"));
    char long_path[PATH_MAX + 32];
    memset(long_path, '0', sizeof(long_path));
    memcpy(long_path, "/dev/fd/", 8);
    long_path[sizeof(long_path) - 1] = 0;
    assert(!ntfs_inherited_fd_source(long_path));
    close(fd);
    assert(!ntfs_inherited_fd_source(path));
    puts("PASS: exact open fd validation");
}
EOF
clang -Wall -Wextra -Werror -I"$TMP/source/src" "$TMP/fd_test.c" -o "$TMP/fd_test"
"$TMP/fd_test"

# The build has an explicit output override; tests never write app resources.
for arch in arm64 x86_64; do
  if ! NTFS3G_SOURCE="$SOURCE" NTFS3G_WORK="$TMP/build" NTFS3G_OUTPUT="$TMP/output" TARGET_ARCH="$arch" "$BUILD" >"$TMP/build-$arch.log" 2>&1; then
    tail -80 "$TMP/build-$arch.log" >&2
    exit 1
  fi
done
for arch in arm64 x86_64; do
  bin="$TMP/output/$arch/ntfs-3g"
  [[ -x "$bin" ]] || { echo "FAIL: missing $arch binary" >&2; exit 1; }
  [[ "$(lipo -archs "$bin")" == "$arch" ]] || { echo "FAIL: wrong $arch architecture" >&2; exit 1; }
  otool -L "$bin" | grep -q 'libfuse.2.dylib' || { echo "FAIL: $arch not linked to macFUSE" >&2; exit 1; }
  ! otool -L "$bin" | grep -q 'libfuse-t' || { echo "FAIL: $arch links FUSE-T" >&2; exit 1; }
done
echo 'PASS: both macFUSE builds'
