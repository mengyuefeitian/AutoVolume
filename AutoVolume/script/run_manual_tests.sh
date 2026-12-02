#!/bin/bash
# Fast test loop: compiles only the shared library and ManualTests, then runs
# the manual test binary. Skips the driver checks, Agent/App/helper builds and
# signing that script/build_and_run.sh performs. The shared source list is read
# from build_and_run.sh's SHARED_SOURCES block so the two never drift apart.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.manual-build-tests"
TARGET="arm64-apple-macosx14.0"

export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

cd "$ROOT"

SHARED_SOURCES=()
while IFS= read -r source; do
  [[ -n "$source" ]] && SHARED_SOURCES+=("$source")
done < <(awk '
  /^SHARED_SOURCES=\(/ { inside = 1; next }
  inside && /^\)/ { exit }
  inside { gsub(/\\/, ""); gsub(/[[:space:]]/, ""); print }
' "$ROOT/script/build_and_run.sh")

if [[ ${#SHARED_SOURCES[@]} -eq 0 ]]; then
  echo "error: could not parse SHARED_SOURCES from script/build_and_run.sh" >&2
  exit 1
fi

mkdir -p "$BUILD/shared" "$BUILD/tests"

swiftc \
  -target "$TARGET" \
  -enable-testing \
  -emit-module \
  -emit-library \
  -module-name AutoVolumeShared \
  -emit-module-path "$BUILD/shared/AutoVolumeShared.swiftmodule" \
  -Xlinker -install_name \
  -Xlinker @rpath/libAutoVolumeShared.dylib \
  -o "$BUILD/shared/libAutoVolumeShared.dylib" \
  "${SHARED_SOURCES[@]}"

swiftc \
  -target "$TARGET" \
  -I "$BUILD/shared" \
  -L "$BUILD/shared" \
  -lAutoVolumeShared \
  -Xlinker -rpath \
  -Xlinker "$BUILD/shared" \
  -o "$BUILD/tests/AutoVolumeManualTests" \
  ManualTests/AutoVolumeManualTests.swift

"$BUILD/tests/AutoVolumeManualTests"
