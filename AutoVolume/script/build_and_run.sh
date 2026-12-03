#!/bin/bash
# Builds NetDiskMount for a single architecture. Set TARGET_ARCH=x86_64 for the
# Intel release; it defaults to arm64 so existing invocations are unchanged.
#
# Intermediate objects are kept per-arch (.manual-build-$TARGET_ARCH) so an arm64
# and an x86_64 build can both exist on disk at once. The final bundle always
# lands at dist/NetDiskMount.app — package it (script/package_dmg.sh) before
# building the other architecture, or use script/release_all.sh which does the
# full build→package sweep for both.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET_ARCH="${TARGET_ARCH:-arm64}"
case "$TARGET_ARCH" in
  arm64|x86_64) ;;
  *) echo "error: TARGET_ARCH must be arm64 or x86_64 (got '$TARGET_ARCH')" >&2; exit 1 ;;
esac
export TARGET_ARCH
echo "Building NetDiskMount for $TARGET_ARCH"
BUILD="$ROOT/.manual-build-$TARGET_ARCH"
APP="$ROOT/dist/NetDiskMount.app"

# Ad-hoc signing (--sign -) gives every rebuild a fresh cdhash, which silently
# invalidates any TCC grant (e.g. Full Disk Access for NTFSPrivilegedHelper)
# tied to the previous build. A stable local identity keeps the cdhash — and
# the grant — constant across rebuilds. This is a local, self-signed identity
# created once on this machine (see docs/codesigning.md); if it's missing,
# `codesign` below will fail loudly rather than silently falling back to
# ad-hoc, since a silent fallback is exactly how this problem went unnoticed
# before. Override with SIGN_IDENTITY=- to force ad-hoc on a machine that
# doesn't have the identity (e.g. a fresh checkout that hasn't run the
# certificate setup yet).
#
# (Deliberately not using `security find-identity` here — this project's hard
# rule bans shelling out to the `security` CLI anywhere in script/, since it's
# a Keychain dependency. See CLAUDE.md.)
SIGN_IDENTITY="${SIGN_IDENTITY:-AutoVolume Local Signing}"

cd "$ROOT"

# Credentials live in an encrypted local file, never in macOS Keychain. Checked
# before any compiling so a mistake costs a second, not a full build.
"$ROOT/script/check_no_keychain.sh"

# arm64 stays on the historical flat Resources/NTFSDriver layout; x86_64 and any
# future arch keep their driver in a per-arch subdirectory.
if [[ "$TARGET_ARCH" == "arm64" ]]; then
  NTFS_DRIVER_SRC="$ROOT/Resources/NTFSDriver"
else
  NTFS_DRIVER_SRC="$ROOT/Resources/NTFSDriver/$TARGET_ARCH"
fi
for ntfs_binary in "$NTFS_DRIVER_SRC/ntfs-3g" "$NTFS_DRIVER_SRC/libntfs-3g.89.dylib"; do
  if [[ ! -f "$ntfs_binary" ]]; then
    echo "error: missing $ntfs_binary — build it first:" >&2
    echo "  TARGET_ARCH=$TARGET_ARCH script/build_ntfs3g.sh" >&2
    exit 1
  fi
done
if [[ "$(lipo -archs "$NTFS_DRIVER_SRC/ntfs-3g")" != *"$TARGET_ARCH"* ]]; then
  echo "error: $NTFS_DRIVER_SRC/ntfs-3g has no $TARGET_ARCH slice — rebuild the driver for this arch" >&2
  exit 1
fi
MACFUSE_DRIVER_SRC="$ROOT/Resources/NTFSDriverMacFUSE/$TARGET_ARCH"
for ntfs_binary in "$MACFUSE_DRIVER_SRC/ntfs-3g" "$MACFUSE_DRIVER_SRC/libntfs-3g.89.dylib"; do
  [[ -f "$ntfs_binary" ]] || { echo "error: missing $ntfs_binary — run TARGET_ARCH=$TARGET_ARCH script/build_ntfs3g_macfuse.sh" >&2; exit 1; }
  [[ "$(lipo -archs "$ntfs_binary")" == *"$TARGET_ARCH"* ]] || { echo "error: wrong architecture in $ntfs_binary" >&2; exit 1; }
done

# Each arch publishes to its own Sparkle feed so an Intel Mac is never offered
# an arm64 build (and vice versa). appcast.xml remains the arm64 feed to keep
# every pre-existing install upgrading without interruption.
if [[ "$TARGET_ARCH" == "x86_64" ]]; then
  APPCAST_NAME="appcast-x86_64.xml"
else
  APPCAST_NAME="appcast.xml"
fi
# Ordered feed bases (priority first) live in Resources/UpdateFeedBases.txt.
UPDATE_FEED_URLS=()
while IFS= read -r base; do
  UPDATE_FEED_URLS+=("$base/$APPCAST_NAME")
done < <(sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's#/*$##' "$ROOT/Resources/UpdateFeedBases.txt" | grep -E '^https://' | awk '!seen[$0]++')
[[ ${#UPDATE_FEED_URLS[@]} -gt 0 ]] || { echo "error: no https feed in Resources/UpdateFeedBases.txt" >&2; exit 1; }
SU_FEED_URL="${UPDATE_FEED_URLS[0]}"

SPARKLE_XCFW="$ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
if [[ ! -d "$SPARKLE_XCFW/Sparkle.framework" ]]; then
  swift package resolve
fi
[[ -d "$SPARKLE_XCFW/Sparkle.framework" ]] || { echo "error: Sparkle.framework not found; run swift package resolve" >&2; exit 1; }
SPARKLE_PUBLIC_KEY="$(tr -d '[:space:]' < "$ROOT/Resources/SparklePublicEDKey.txt")"

for shell_test in "$ROOT"/script/tests/test_*.sh; do
  bash "$shell_test"
done

pkill -f "$APP/Contents/MacOS/NetDiskMount" 2>/dev/null || true

mkdir -p "$BUILD/shared" "$BUILD/tests" "$ROOT/dist"

SHARED_SOURCES=(
  Sources/AutoVolumeShared/Localization.swift \
  Sources/AutoVolumeShared/Localization+Tables.swift \
  Sources/AutoVolumeShared/Models.swift \
  Sources/AutoVolumeShared/ConfigStore.swift \
  Sources/AutoVolumeShared/CredentialStore.swift \
  Sources/AutoVolumeShared/CommandRunner.swift \
  Sources/AutoVolumeShared/AutoVolumeLogger.swift \
  Sources/AutoVolumeShared/DiagnosticsContext.swift \
  Sources/AutoVolumeShared/MainThreadPingPong.swift \
  Sources/AutoVolumeShared/DiagnosticsExporter.swift \
  Sources/AutoVolumeShared/AppSettings.swift \
  Sources/AutoVolumeShared/MountPlanning.swift \
  Sources/AutoVolumeShared/MountExposure.swift \
  Sources/AutoVolumeShared/MountState.swift \
  Sources/AutoVolumeShared/AgentEngine.swift \
  Sources/AutoVolumeShared/CheckScheduler.swift \
  Sources/AutoVolumeShared/ConnectivityTesting.swift \
  Sources/AutoVolumeShared/ServerHostSet.swift \
  Sources/AutoVolumeShared/ManagedMountPoints.swift \
  Sources/AutoVolumeShared/SMBPreferencesWriter.swift \
  Sources/AutoVolumeShared/AlertStore.swift \
  Sources/AutoVolumeShared/NTFSVolume.swift \
  Sources/AutoVolumeShared/NTFSDeviceInventory.swift \
  Sources/AutoVolumeShared/MacFUSEPackageSource.swift \
  Sources/AutoVolumeShared/NTFSMountedVolumesStore.swift \
  Sources/AutoVolumeShared/NTFSHelperProtocol.swift \
  Sources/AutoVolumeShared/NTFSMountPlanner.swift \
  Sources/AutoVolumeShared/NTFSMountFailureClassifier.swift \
  Sources/AutoVolumeShared/NTFSDriverInstaller.swift \
  Sources/AutoVolumeShared/NTFSHelperClient.swift \
  Sources/AutoVolumeShared/NTFSDescriptorTransfer.swift \
  Sources/AutoVolumeShared/NTFSLocalDevicePolicy.swift \
  Sources/AutoVolumeShared/NTFSLocalMountRunner.swift \
  Sources/AutoVolumeShared/NTFSLiveReadWriteMounts.swift \
  Sources/AutoVolumeShared/NTFSBusyProcesses.swift \
  Sources/AutoVolumeShared/FullDiskAccessChecker.swift \
  Sources/AutoVolumeShared/NTFSRemountDebouncer.swift \
  Sources/AutoVolumeShared/NTFSAutoMountService.swift \
  Sources/AutoVolumeShared/UpdateSchedule.swift \
  Sources/AutoVolumeShared/NetworkPathFilter.swift \
  Sources/AutoVolumeShared/StatusTransitionTracker.swift \
  Sources/AutoVolumeShared/MountPointRules.swift \
  Sources/AutoVolumeShared/NTFSMountPointChooser.swift \
  Sources/AutoVolumeShared/NTFSMountApproval.swift \
  Sources/AutoVolumeShared/NTFSQuitCoordinator.swift \
  Sources/AutoVolumeShared/NTFSQuitChannel.swift \
  Sources/AutoVolumeShared/NTFSQuitPrompt.swift \
  Sources/AutoVolumeShared/AgentLaunchState.swift \
  Sources/AutoVolumeShared/UpdateFeeds.swift \
  Sources/AutoVolumeShared/NFSExports.swift \
  Sources/AutoVolumeShared/ModalAlertWindowLevelGuard.swift
)

swiftc \
  -target "$TARGET_ARCH-apple-macosx14.0" \
  -enable-testing \
  -emit-module \
  -emit-library \
  -module-name AutoVolumeShared \
  -emit-module-path "$BUILD/shared/AutoVolumeShared.swiftmodule" \
  -Xlinker -install_name \
  -Xlinker @rpath/libAutoVolumeShared.dylib \
  -o "$BUILD/shared/libAutoVolumeShared.dylib" \
  "${SHARED_SOURCES[@]}"

# The Agent has a hardened runtime and is authorized to receive a raw NTFS
# descriptor. Link its shared code statically so a writable app-bundle dylib
# cannot be substituted before that authorization check.
swiftc \
  -target "$TARGET_ARCH-apple-macosx14.0" \
  -emit-library -static \
  -module-name AutoVolumeShared \
  -o "$BUILD/shared/libAutoVolumeShared.a" \
  "${SHARED_SOURCES[@]}"

swiftc \
  -target "$TARGET_ARCH-apple-macosx14.0" \
  -I "$BUILD/shared" \
  -L "$BUILD/shared" \
  -lAutoVolumeShared \
  -Xlinker -rpath \
  -Xlinker @executable_path/../shared \
  -o "$BUILD/tests/AutoVolumeManualTests" \
  ManualTests/AutoVolumeManualTests.swift

"$BUILD/tests/AutoVolumeManualTests"

swiftc \
  -target "$TARGET_ARCH-apple-macosx14.0" \
  -I "$BUILD/shared" \
  "$BUILD/shared/libAutoVolumeShared.a" \
  -framework DiskArbitration \
  -framework Network \
  -framework SystemConfiguration \
  -framework AppKit \
  -Xlinker -rpath \
  -Xlinker @executable_path/../Frameworks \
  -o "$BUILD/NetDiskMountAgent" \
  Sources/AutoVolumeAgent/NetworkPathWatcher.swift \
  Sources/AutoVolumeAgent/ServerReachabilityWatcher.swift \
  Sources/AutoVolumeAgent/MountedVolumeWatcher.swift \
  Sources/AutoVolumeAgent/NTFSLocalClaimCoordinator.swift \
  Sources/AutoVolumeAgent/ScreenUnlockWatcher.swift \
  Sources/AutoVolumeAgent/main.swift

swiftc \
  -target "$TARGET_ARCH-apple-macosx14.0" \
  -I "$BUILD/shared" \
  -L "$BUILD/shared" \
  -lAutoVolumeShared \
  -framework SystemConfiguration \
  -framework DiskArbitration \
  -framework Security \
  -Xlinker -rpath \
  -Xlinker @executable_path/../Frameworks \
  -Xlinker -rpath \
  -Xlinker /Library/PrivilegedHelperTools/com.autovolume.ntfsdriver \
  -o "$BUILD/NTFSPrivilegedHelper" \
  Sources/AutoVolumeNTFSHelper/NTFSLocalPreparation.swift \
  Sources/AutoVolumeNTFSHelper/main.swift

swiftc \
  -target "$TARGET_ARCH-apple-macosx14.0" \
  -I "$BUILD/shared" \
  -L "$BUILD/shared" \
  -lAutoVolumeShared \
  -F "$SPARKLE_XCFW" \
  -framework Sparkle \
  -Xlinker -rpath \
  -Xlinker @executable_path/../Frameworks \
  -o "$BUILD/AutoVolumeApp" \
  Sources/AutoVolumeApp/AutoVolumeApp.swift \
  Sources/AutoVolumeApp/BundleLocalizationOverride.swift \
  Sources/AutoVolumeApp/MainThreadStallWatchdog.swift \
  Sources/AutoVolumeApp/StatusBarController.swift \
  Sources/AutoVolumeApp/UpdateService.swift \
  Sources/AutoVolumeApp/ModalAlertLayering.swift \
  Sources/AutoVolumeApp/NTFSQuitFlow.swift \
  Sources/AutoVolumeApp/LaunchAgentInstaller.swift \
  Sources/AutoVolumeApp/AppViewModel.swift \
  Sources/AutoVolumeApp/ContentView.swift \
  Sources/AutoVolumeApp/LiquidGlass.swift \
  Sources/AutoVolumeApp/VolumeEditorView.swift \
  Sources/AutoVolumeApp/SettingsView.swift \
  Sources/AutoVolumeApp/MacFUSEInstallation.swift

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BUILD/AutoVolumeApp" "$APP/Contents/MacOS/NetDiskMount"
cp "$BUILD/NetDiskMountAgent" "$APP/Contents/Resources/NetDiskMountAgent"
cp "$BUILD/shared/libAutoVolumeShared.dylib" "$APP/Contents/Frameworks/libAutoVolumeShared.dylib"
cp "$ROOT/Resources/com.autovolume.agent.plist" "$APP/Contents/Resources/com.autovolume.agent.plist"
cp "$ROOT/Resources/AutoVolume.icns" "$APP/Contents/Resources/AutoVolume.icns"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SUFeedURL string $SU_FEED_URL" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :AVUpdateFeedURLs array" "$APP/Contents/Info.plist"
for feed in "${UPDATE_FEED_URLS[@]}"; do
  /usr/libexec/PlistBuddy -c "Add :AVUpdateFeedURLs: string $feed" "$APP/Contents/Info.plist"
done
/usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SUEnableAutomaticChecks bool true" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SUScheduledCheckInterval integer 86400" "$APP/Contents/Info.plist"

ditto "$SPARKLE_XCFW/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

mkdir -p "$APP/Contents/Resources/NTFSDriver"
cp "$NTFS_DRIVER_SRC/ntfs-3g" "$APP/Contents/Resources/NTFSDriver/ntfs-3g"
cp "$NTFS_DRIVER_SRC/libntfs-3g.89.dylib" "$APP/Contents/Resources/NTFSDriver/libntfs-3g.89.dylib"
for ntfs_binary in "$APP/Contents/Resources/NTFSDriver/ntfs-3g" "$APP/Contents/Resources/NTFSDriver/libntfs-3g.89.dylib"; do
  if otool -l "$ntfs_binary" | grep -q 'path /usr/local/lib '; then
    install_name_tool -delete_rpath /usr/local/lib "$ntfs_binary"
  fi
  if ! otool -l "$ntfs_binary" | grep -q 'path @loader_path '; then
    install_name_tool -add_rpath @loader_path "$ntfs_binary"
  fi
done
cp "$ROOT/Resources/NTFSDriver/fuse-t-installer.pkg" "$APP/Contents/Resources/NTFSDriver/fuse-t-installer.pkg"
cp "$ROOT/Resources/NTFSDriver/LICENSE-ntfs-3g.txt" "$APP/Contents/Resources/NTFSDriver/LICENSE-ntfs-3g.txt"
cp "$ROOT/Resources/NTFSDriver/LICENSE-fuse-t.txt" "$APP/Contents/Resources/NTFSDriver/LICENSE-fuse-t.txt"
mkdir -p "$APP/Contents/Resources/NTFSDriverMacFUSE"
cp "$MACFUSE_DRIVER_SRC/ntfs-3g" "$APP/Contents/Resources/NTFSDriverMacFUSE/ntfs-3g"
cp "$MACFUSE_DRIVER_SRC/libntfs-3g.89.dylib" "$APP/Contents/Resources/NTFSDriverMacFUSE/libntfs-3g.89.dylib"
cp "$ROOT/Resources/NTFSDriver/LICENSE-ntfs-3g.txt" "$APP/Contents/Resources/NTFSDriverMacFUSE/LICENSE-ntfs-3g.txt"
chmod +x "$APP/Contents/Resources/NTFSDriver/ntfs-3g"
cp "$BUILD/NTFSPrivilegedHelper" "$APP/Contents/Resources/NTFSPrivilegedHelper"
cp "$ROOT/Resources/com.autovolume.ntfshelper.plist" "$APP/Contents/Resources/com.autovolume.ntfshelper.plist"
cp "$ROOT/Resources/com.autovolume.ntfshelper.newsyslog.conf" "$APP/Contents/Resources/com.autovolume.ntfshelper.newsyslog.conf"

codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/libAutoVolumeShared.dylib"
codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/NetDiskMountAgent"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/NTFSDriver/libntfs-3g.89.dylib"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/NTFSDriver/ntfs-3g"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/NTFSDriverMacFUSE/libntfs-3g.89.dylib"
codesign --force --options runtime --entitlements "$ROOT/Resources/NTFSDriverMacFUSE/ntfs3g.entitlements" --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/NTFSDriverMacFUSE/ntfs-3g"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/NTFSPrivilegedHelper"

codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"

codesign --force --sign "$SIGN_IDENTITY" "$APP"

"$ROOT/script/check_binary_compat.sh" "$APP"

if [[ "${1:-}" == "--verify" ]]; then
  plutil -lint "$APP/Contents/Info.plist"
  codesign --verify --deep --strict --verbose=2 "$APP"
  spctl --assess --type execute --verbose=4 "$APP"
fi

if [[ "${1:-}" != "--no-launch" && "${1:-}" != "--verify" ]]; then
  open -n "$APP"
fi
