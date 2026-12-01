import Foundation
import Darwin

public struct NTFSBundledInstallerPaths {
    public var fuseTInstallerPkgPath: String
    public var helperExecutablePath: String
    public var daemonPlistPath: String
    public var ntfs3gPath: String
    public var localNTFS3GPath: String
    public var localNTFS3GDylibPath: String
    public var ntfs3gDylibPath: String
    public var newsyslogConfPath: String
    public var sharedDylibPath: String
    /// The running app bundle's `CFBundleVersion`, used to detect a Sparkle update that
    /// replaced `/Applications/AutoVolume.app` without reinstalling the root-owned helper
    /// copy under `/Library/PrivilegedHelperTools`.
    public var bundleBuild: String

    public init(bundle: Bundle = .main) {
        let resourcesPath = bundle.resourcePath ?? "/Applications/AutoVolume.app/Contents/Resources"
        self.fuseTInstallerPkgPath = resourcesPath + "/NTFSDriver/fuse-t-installer.pkg"
        self.helperExecutablePath = resourcesPath + "/NTFSPrivilegedHelper"
        self.daemonPlistPath = resourcesPath + "/com.autovolume.ntfshelper.plist"
        self.ntfs3gPath = resourcesPath + "/NTFSDriver/ntfs-3g"
        self.localNTFS3GPath = resourcesPath + "/NTFSDriverMacFUSE/ntfs-3g"
        self.localNTFS3GDylibPath = resourcesPath + "/NTFSDriverMacFUSE/libntfs-3g.89.dylib"
        self.ntfs3gDylibPath = resourcesPath + "/NTFSDriver/libntfs-3g.89.dylib"
        self.newsyslogConfPath = resourcesPath + "/com.autovolume.ntfshelper.newsyslog.conf"
        // The app bundle already places this at Contents/Frameworks (for the app/agent);
        // the installer copies this same file into the privileged driver directory so
        // NTFSPrivilegedHelper (running standalone as a LaunchDaemon) can load it too.
        self.sharedDylibPath = resourcesPath + "/../Frameworks/libAutoVolumeShared.dylib"
        self.bundleBuild = Self.resolveBundleBuild(resourcesPath: resourcesPath)
    }

    /// `bundle.resourcePath` (above) is not itself a fully-formed app bundle — the Agent
    /// process passes a `Bundle` rooted at `.../AutoVolume.app/Contents/Resources`, whose
    /// own `infoDictionary` is empty. The real `Info.plist` (with `CFBundleVersion`) lives
    /// two levels up, at `.../AutoVolume.app/Contents/Info.plist`, so resolve the `.app`
    /// bundle explicitly from the resources path: resources dir → Contents → .app.
    private static func resolveBundleBuild(resourcesPath: String) -> String {
        let appBundlePath = URL(fileURLWithPath: resourcesPath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        return (Bundle(path: appBundlePath)?.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
    }
}

public final class NTFSAutoMountService {
    public static let onboardingAlertID = UUID(uuidString: "00000000-0000-0000-0000-00000000AF01")!

    private let settingsStore: AppSettingsStore
    private let driverInstaller: NTFSDriverInstaller
    private let helperClient: NTFSHelperClientProtocol
    private let mountedVolumesStore: NTFSMountedVolumesStore
    private let commandRunner: CommandRunner
    private let alertStore: AlertStore
    private let debouncer: NTFSRemountDebouncer
    private let bundledInstallerPaths: NTFSBundledInstallerPaths
    private let logger: AutoVolumeLogger
    private let useLocalFSKit: Bool
    private let localFSKitAvailability: (() -> Bool)?
    private let localMountRunner: (Int32, String, String, String) -> NTFSHelperResponse
    private let claimLocalDisk: (String, UInt64) -> Bool
    private let releaseLocalDisk: (String) -> Void
    private let localMountSource: (String) -> String?
    private let diskIdentity: (String) -> UInt64?
    /// Once true, `installPlan` is never re-run for the remainder of this instance's
    /// lifetime (this is an in-memory, instance-scoped flag; it does not persist across
    /// Agent restarts — an accepted scoping tradeoff).
    private var hasAttemptedInstallThisSession = false
    /// Deterministic per-bsdName alert IDs for mount-failure alerts, so a failure on one
    /// device doesn't clobber the onboarding alert or another device's failure alert.
    private var mountFailureAlertIDs: [String: UUID] = [:]
    /// Same purpose as `mountFailureAlertIDs`, for the hibernation-recovered notice — kept as a
    /// separate dictionary/ID space so a device's hibernation notice can't collide with (and get
    /// silently replaced by) a mount-failure alert for that same device, or vice versa.
    private var hibernationRecoveredAlertIDs: [String: UUID] = [:]
    /// bsdNames whose read-write mount attempt failed this session. `CheckScheduler`-style
    /// debouncing (`NTFSRemountDebouncer`) only limits how *often* we retry — it doesn't stop
    /// retrying, so once a volume enters a genuinely stuck failure state, every subsequent
    /// DiskArbitration description-changed event (which the OS itself generates every time it
    /// re-mounts the volume read-only after our failed attempt) fires another cycle of
    /// unmounting whatever the user is currently browsing, failing again, and getting
    /// remounted read-only — indefinitely, every ~30s, for as long as the disk stays inserted.
    /// Once a bsdName fails, skip it entirely until `handleDiskDisappeared` clears it (i.e. the
    /// disk is physically removed and reinserted, or the app restarts) rather than retrying on
    /// a timer against a volume already known not to work right now.
    private var failedBsdNames: Set<String> = []
    /// Claims without a durable mount record are still owned by this process.
    /// A missing source means the driver outcome is uncertain; only physical
    /// removal can safely release that claim until a source becomes visible.
    private struct RetainedLocalClaim {
        let mountPoint: String
        let mediaRegistryID: UInt64
        var source: String?
    }
    private var retainedLocalClaims: [String: RetainedLocalClaim] = [:]

    public init(
        settingsStore: AppSettingsStore = JSONAppSettingsStore(),
        driverInstaller: NTFSDriverInstaller = NTFSDriverInstaller(),
        helperClient: NTFSHelperClientProtocol = NTFSHelperClient(),
        mountedVolumesStore: NTFSMountedVolumesStore = NTFSMountedVolumesStore(),
        commandRunner: CommandRunner = ProcessCommandRunner(),
        alertStore: AlertStore = AlertStore(),
        debouncer: NTFSRemountDebouncer = NTFSRemountDebouncer(),
        bundledInstallerPaths: NTFSBundledInstallerPaths = NTFSBundledInstallerPaths(),
        logger: AutoVolumeLogger = .ntfs,
        useLocalFSKit: Bool = false,
        localFSKitAvailability: (() -> Bool)? = nil,
        localMountRunner: @escaping (Int32, String, String, String) -> NTFSHelperResponse = {
            NTFSLocalMountRunner.mount(descriptor: $0, executable: $1, mountPoint: $2, volumeName: $3)
        },
        claimLocalDisk: @escaping (String, UInt64) -> Bool = { _, _ in true },
        releaseLocalDisk: @escaping (String) -> Void = { _ in },
        localMountSource: @escaping (String) -> String? = {
            NTFSLocalMountRunner.localMountSource(at: $0, ownedBy: getuid())
        },
        diskIdentity: @escaping (String) -> UInt64? = { NTFSPhysicalIdentity.registryID(for: $0) }
    ) {
        self.settingsStore = settingsStore
        self.driverInstaller = driverInstaller
        self.helperClient = helperClient
        self.mountedVolumesStore = mountedVolumesStore
        self.commandRunner = commandRunner
        self.alertStore = alertStore
        self.debouncer = debouncer
        self.bundledInstallerPaths = bundledInstallerPaths
        self.logger = logger
        self.useLocalFSKit = useLocalFSKit
        self.localFSKitAvailability = localFSKitAvailability
        self.localMountRunner = localMountRunner
        self.claimLocalDisk = claimLocalDisk
        self.releaseLocalDisk = releaseLocalDisk
        self.localMountSource = localMountSource
        self.diskIdentity = diskIdentity
    }

    public func handleDiskEligibleForReadWrite(
        bsdName: String,
        devicePath: String,
        volumeName: String,
        mountPoint: String,
        filesystemPersonality: String?,
        mountedFileSystemName: String?
    ) {
        let useLocalFSKit = localFSKitAvailability?() ?? self.useLocalFSKit
        guard NTFSDiskClassifier.isNTFSFileSystem(personality: filesystemPersonality) else { return }
        guard !NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: mountedFileSystemName) else {
            logger.info("NTFS disk bsd=\(bsdName) kind=\(mountedFileSystemName ?? "unknown") name=\(volumeName) path=\(mountPoint) already owned by our driver, skipping")
            return
        }
        if let prior = (try? mountedVolumesStore.load())?.first(where: { $0.bsdName == bsdName }),
           prior.backend == .macFUSELocal,
           NTFSLocalMountRunner.isLocalFSKitMount(at: prior.mountPoint) {
            logger.warning("NTFS local mount remains at \(prior.mountPoint); refusing a duplicate mount for \(bsdName)")
            return
        }
        guard !failedBsdNames.contains(bsdName) else {
            logger.info("NTFS disk bsd=\(bsdName) name=\(volumeName) already failed this session, skipping until physically reinserted")
            return
        }
        guard debouncer.shouldProcess(bsdName: bsdName) else {
            logger.info("NTFS disk bsd=\(bsdName) name=\(volumeName) debounced, skipping")
            return
        }
        debouncer.markProcessed(bsdName: bsdName)

        let settings = (try? settingsStore.load()) ?? AppSettings()
        guard settings.autoMountNTFSReadWrite else {
            logger.info("NTFS disk bsd=\(bsdName) name=\(volumeName) auto-mount setting disabled, recording onboarding alert")
            try? alertStore.record(
                volumeID: Self.onboardingAlertID,
                volumeName: volumeName,
                key: .alertNTFSOnboarding,
                args: [volumeName]
            )
            return
        }

        let wasFullyInstalled = (useLocalFSKit || driverInstaller.isFUSETInstalled())
            && driverInstaller.isHelperInstalled(expectedBuild: bundledInstallerPaths.bundleBuild)
        if !wasFullyInstalled {
            let stampMatches = driverInstaller.isHelperInstalled(expectedBuild: bundledInstallerPaths.bundleBuild)
            logger.info("NTFS driver not fully installed for bsd=\(bsdName) (fuseTInstalled=\(driverInstaller.isFUSETInstalled()) helperBuildMatches=\(stampMatches) expectedBuild=\(bundledInstallerPaths.bundleBuild)); reinstall required")
            guard !hasAttemptedInstallThisSession else {
                logger.info("NTFS install already attempted this session; skipping bsd=\(bsdName)")
                return
            }
            hasAttemptedInstallThisSession = true

            let plan = driverInstaller.installPlan(
                bundledInstallerPkgPath: bundledInstallerPaths.fuseTInstallerPkgPath,
                bundledHelperExecutablePath: bundledInstallerPaths.helperExecutablePath,
                bundledDaemonPlistPath: bundledInstallerPaths.daemonPlistPath,
                bundledNTFS3GPath: bundledInstallerPaths.ntfs3gPath,
                bundledNTFS3GDylibPath: bundledInstallerPaths.ntfs3gDylibPath,
                bundledSharedDylibPath: bundledInstallerPaths.sharedDylibPath,
                bundledLocalNTFS3GPath: bundledInstallerPaths.localNTFS3GPath,
                bundledLocalNTFS3GDylibPath: bundledInstallerPaths.localNTFS3GDylibPath,
                bundledNewsyslogConfPath: bundledInstallerPaths.newsyslogConfPath,
                bundleBuild: bundledInstallerPaths.bundleBuild,
                requiresFuseT: !useLocalFSKit
            )
            logger.info("NTFS driver install started for bsd=\(bsdName)")
            let installStart = DispatchTime.now().uptimeNanoseconds
            let installResult = try? commandRunner.run(plan)
            let installDurationMs = (DispatchTime.now().uptimeNanoseconds - installStart) / 1_000_000
            guard let installResult, installResult.exitCode == 0 else {
                let exitCode = installResult?.exitCode ?? -1
                let stderr = CommandResult.redacted(installResult?.stderr ?? "")
                logger.warning("NTFS driver install finished exitCode=\(exitCode) stderr=\(stderr) duration_ms=\(installDurationMs)")
                try? alertStore.record(
                    volumeID: Self.onboardingAlertID,
                    volumeName: volumeName,
                    key: .alertNTFSInstallFailed,
                    args: [volumeName]
                )
                return
            }
            logger.info("NTFS driver install finished exitCode=0 duration_ms=\(installDurationMs)")
        }

        if useLocalFSKit {
            guard let mediaRegistryID = diskIdentity(bsdName) else {
                logger.error("Could not identify NTFS media \(bsdName); refusing local write mount")
                return
            }
            guard claimLocalDisk(bsdName, mediaRegistryID) else {
                failedBsdNames.insert(bsdName)
                logger.warning("NTFS local mount could not claim disk \(bsdName)")
                try? alertStore.record(volumeID: mountFailureAlertID(for: bsdName),
                    volumeName: volumeName, key: .alertNTFSMountFailed,
                    args: [volumeName, "Could not reserve the disk for local mounting"])
                return
            }
            var claimHeld = true
            defer { if claimHeld { releaseLocalDisk(bsdName) } }
            guard diskIdentity(bsdName) == mediaRegistryID else {
                logger.error("NTFS media \(bsdName) changed during disk claim")
                return
            }
            // Persist the recovery identity *before* a writer can start. If
            // storage is unavailable, do not start the driver at all.
            let intent = NTFSVolume(bsdName: bsdName, volumeName: volumeName,
                devicePath: devicePath, mountPoint: mountPoint, mountedAt: Date(),
                backend: .macFUSELocal, mediaRegistryID: mediaRegistryID)
            do {
                try mountedVolumesStore.add(intent)
            } catch {
                logger.error("NTFS local mount intent could not be saved: \(error.localizedDescription)")
                try? alertStore.record(volumeID: mountFailureAlertID(for: bsdName),
                    volumeName: volumeName, key: .alertNTFSMountFailed,
                    args: [volumeName, "Could not save disk recovery information"])
                return
            }
            logger.info("NTFS local FSKit preparation started: device=\(devicePath) -> mountPoint=\(mountPoint)")
            let prepareRequest = NTFSHelperRequest(action: .prepareLocalMount,
                devicePath: devicePath, mountPoint: mountPoint, volumeName: volumeName,
                expectedMediaRegistryID: mediaRegistryID)
            var prepared = helperClient.prepareLocalMount(prepareRequest)
            if !wasFullyInstalled && prepared.0.message.contains("could not connect") {
                // The installer can return before the new daemon starts listening.
                for _ in 0..<5 {
                    Thread.sleep(forTimeInterval: 0.5)
                    prepared = helperClient.prepareLocalMount(prepareRequest)
                    if prepared.0.success || !prepared.0.message.contains("could not connect") { break }
                }
            }
            let (preparation, descriptor) = prepared
            var localResponse = preparation
            if preparation.success, let descriptor {
                localResponse = localMountRunner(descriptor, NTFSDriverPaths.localNTFS3GPath,
                                                 mountPoint, volumeName)
                close(descriptor)
            } else if preparation.success {
                localResponse = NTFSHelperResponse(success: false, message: "No NTFS device descriptor received")
            }
            if localResponse.success && localResponse.mountSource == nil {
                localResponse = NTFSHelperResponse(success: false,
                    message: NTFSLocalMountRunner.unconfirmedMountMessage)
            }
            if localResponse.success, let source = localResponse.mountSource {
                let volume = NTFSVolume(bsdName: bsdName, volumeName: volumeName,
                    devicePath: devicePath, mountPoint: mountPoint, mountedAt: Date(),
                    backend: .macFUSELocal, mountSource: source,
                    mediaRegistryID: mediaRegistryID)
                do {
                    try mountedVolumesStore.add(volume)
                } catch {
                    // A live writer must remain claimed even if its record cannot
                    // be persisted. Releasing here could permit a native mount.
                    claimHeld = false
                    retainedLocalClaims[bsdName] = RetainedLocalClaim(
                        mountPoint: mountPoint, mediaRegistryID: mediaRegistryID,
                        source: source)
                    logger.error("NTFS local mount record could not be saved: \(error.localizedDescription)")
                    return
                }
                claimHeld = false // Keep the DA claim until this mount is gone.
                try? alertStore.resolve(volumeID: Self.onboardingAlertID)
                logger.info("NTFS local FSKit mount succeeded: \(devicePath) -> \(mountPoint)")
            } else {
                failedBsdNames.insert(bsdName)
                logger.warning("NTFS local FSKit mount failed: \(CommandResult.redacted(localResponse.message))")
                try? alertStore.record(volumeID: mountFailureAlertID(for: bsdName),
                    volumeName: volumeName, key: .alertNTFSMountFailed,
                    args: [volumeName, localResponse.message])
                if localResponse.message.hasPrefix(NTFSLocalMountRunner.unkillableDriverMessage) ||
                   localResponse.message.hasPrefix(NTFSLocalMountRunner.unconfirmedMountMessage) ||
                   localResponse.message.hasPrefix(NTFSLocalMountRunner.timedOutDriverMessage) ||
                   NTFSLocalMountRunner.isLocalFSKitMount(at: mountPoint) {
                    // The driver may still own the partition. Do not expose it
                    // through the native NTFS driver at the same time.
                    claimHeld = false
                    retainedLocalClaims[bsdName] = RetainedLocalClaim(
                        mountPoint: mountPoint, mediaRegistryID: mediaRegistryID,
                        source: localMountSource(mountPoint))
                    logger.warning("NTFS disk \(bsdName) remains claimed until its local mount is gone")
                    return
                }
                try? mountedVolumesStore.remove(bsdName: bsdName)
                releaseLocalDisk(bsdName)
                claimHeld = false
                if !NTFSLocalMountRunner.isLocalFSKitMount(at: mountPoint) {
                    _ = try? commandRunner.run(CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["mount", bsdName]))
                }
            }
            return
        }

        logger.info("NTFS helper request sent: device=\(devicePath) -> mountPoint=\(mountPoint)")
        let responseStart = DispatchTime.now().uptimeNanoseconds
        var response = helperClient.send(NTFSHelperRequest(action: .mount, devicePath: devicePath, mountPoint: mountPoint, volumeName: volumeName))
        if !wasFullyInstalled, response.message.contains("could not connect") {
            // launchctl bootstrap returns once the job is loaded, not once the daemon has
            // created and is listening on its socket, so the very next connect attempt can
            // race the daemon's startup. Retry a few times with a short delay (bounded to
            // 2.5s total) before giving up.
            for _ in 0..<5 where response.message.contains("could not connect") {
                Thread.sleep(forTimeInterval: 0.5)
                response = helperClient.send(NTFSHelperRequest(action: .mount, devicePath: devicePath, mountPoint: mountPoint, volumeName: volumeName))
                if response.success { break }
            }
        }
        let responseDurationMs = (DispatchTime.now().uptimeNanoseconds - responseStart) / 1_000_000
        logger.info("NTFS helper response: \(response.success ? "success" : "failure") message=\(CommandResult.redacted(response.message)) duration_ms=\(responseDurationMs)")

        guard response.success else {
            failedBsdNames.insert(bsdName)
            try? alertStore.record(
                volumeID: mountFailureAlertID(for: bsdName),
                volumeName: volumeName,
                key: .alertNTFSMountFailed,
                args: [volumeName, response.message]
            )
            _ = try? commandRunner.run(CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["mount", bsdName]))
            return
        }

        try? mountedVolumesStore.add(NTFSVolume(bsdName: bsdName, volumeName: volumeName, devicePath: devicePath, mountPoint: mountPoint, mountedAt: Date()))
        logger.info("NTFS volume recorded bsd=\(bsdName) name=\(volumeName) path=\(mountPoint)")
        try? alertStore.resolve(volumeID: Self.onboardingAlertID)

        if response.recoveredFromHibernation {
            // Informational, not a failure: the mount succeeded, but only after the helper
            // discarded a Windows hibernation/Fast-Startup session to do it (see
            // `NTFSMountFailureClassifier`). Surfacing this — rather than mounting silently —
            // matters because it discarded whatever unsaved Windows session state existed.
            logger.warning("NTFS volume bsd=\(bsdName) name=\(volumeName) recovered from Windows hibernation state to mount read-write")
            try? alertStore.record(
                volumeID: hibernationRecoveredAlertID(for: bsdName),
                volumeName: volumeName,
                key: .alertNTFSHibernationRecovered,
                args: [volumeName]
            )
        }
    }

    public func handleDiskDisappeared(bsdName: String) {
        if retainedLocalClaims.removeValue(forKey: bsdName) != nil {
            releaseLocalDisk(bsdName)
        }
        var keepRecord = false
        if let volume = (try? mountedVolumesStore.load())?.first(where: { $0.bsdName == bsdName }) {
            logger.info("NTFS disk disappeared bsd=\(bsdName) name=\(volume.volumeName) path=\(volume.mountPoint), cleaning up")
            if volume.backend == .macFUSELocal {
                if let source = volume.mountSource,
                   NTFSLocalMountRunner.localMountSource(at: volume.mountPoint, ownedBy: getuid()) == source {
                    let result = helperClient.send(NTFSHelperRequest(action: .unmountLocal,
                        mountPoint: volume.mountPoint, mountSource: source))
                    logger.info("local FSKit unmount \(volume.mountPoint): success=\(result.success)")
                }
                keepRecord = NTFSLocalMountRunner.localMountSource(
                    at: volume.mountPoint, ownedBy: getuid()) == volume.mountSource &&
                    volume.mountSource != nil
                if !keepRecord { releaseLocalDisk(bsdName) }
            } else {
                releaseLocalDisk(bsdName)
                _ = helperClient.send(NTFSHelperRequest(action: .unmount, mountPoint: volume.mountPoint))
            }
        } else {
            releaseLocalDisk(bsdName)
            logger.info("NTFS disk disappeared bsd=\(bsdName), cleaning up")
        }
        if !keepRecord { try? mountedVolumesStore.remove(bsdName: bsdName) }
        debouncer.clear(bsdName: bsdName)
        failedBsdNames.remove(bsdName)
        reconcileInactiveLocalMounts()
    }

    /// A local FSKit mount appears as a synthetic disk. Finder Eject removes
    /// that disk, not the underlying NTFS BSD name, so reconcile every disk
    /// disappearance against the recorded mount source.
    public func reconcileInactiveLocalMounts() {
        for (bsdName, var claim) in retainedLocalClaims {
            if let observedID = diskIdentity(bsdName), observedID != claim.mediaRegistryID {
                retainedLocalClaims.removeValue(forKey: bsdName)
                releaseLocalDisk(bsdName)
                continue
            }
            let current = localMountSource(claim.mountPoint)
            if let source = claim.source {
                if current == source { continue }
                retainedLocalClaims.removeValue(forKey: bsdName)
                releaseLocalDisk(bsdName)
                try? mountedVolumesStore.remove(bsdName: bsdName)
                logger.info("Unrecorded NTFS local mount ended for \(bsdName); released its disk claim")
            } else if let current {
                claim.source = current
                retainedLocalClaims[bsdName] = claim
                logger.info("Observed NTFS local mount source for \(bsdName): \(current)")
            }
        }
        guard let volumes = try? mountedVolumesStore.load() else { return }
        for volume in volumes where volume.backend == .macFUSELocal {
            if let expectedID = volume.mediaRegistryID,
               let observedID = diskIdentity(volume.bsdName), observedID != expectedID {
                logger.warning("NTFS recovery record belongs to removed media \(volume.bsdName); clearing")
                releaseLocalDisk(volume.bsdName)
                try? mountedVolumesStore.remove(bsdName: volume.bsdName)
                continue
            }
            let current = localMountSource(volume.mountPoint)
            if volume.mountSource != nil && current == volume.mountSource { continue }
            if volume.mountSource == nil { continue } // recovery intent; outcome uncertain
            releaseLocalDisk(volume.bsdName)
            try? mountedVolumesStore.remove(bsdName: volume.bsdName)
            logger.info("NTFS local mount ended for \(volume.bsdName); released its disk claim")
        }
    }

    public func restoreClaimsForActiveLocalMounts() {
        guard let volumes = try? mountedVolumesStore.load() else { return }
        for volume in volumes where volume.backend == .macFUSELocal {
            if let expectedID = volume.mediaRegistryID,
               let observedID = diskIdentity(volume.bsdName), observedID != expectedID {
                releaseLocalDisk(volume.bsdName)
                try? mountedVolumesStore.remove(bsdName: volume.bsdName)
                continue
            }
            let current = localMountSource(volume.mountPoint)
            guard volume.mountSource == nil || current == volume.mountSource else { continue }
            guard let expectedID = volume.mediaRegistryID ?? diskIdentity(volume.bsdName) else {
                logger.warning("Could not identify NTFS media \(volume.bsdName) for claim recovery")
                continue
            }
            var claimed = false
            for attempt in 0..<3 {
                if claimLocalDisk(volume.bsdName, expectedID) { claimed = true; break }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.25) }
            }
            if claimed, let expectedID = volume.mediaRegistryID,
               let observedID = diskIdentity(volume.bsdName), observedID != expectedID {
                releaseLocalDisk(volume.bsdName)
                claimed = false
            }
            if !claimed {
                logger.warning("Could not restore NTFS disk claim for \(volume.bsdName); unmounting local writer")
                guard let source = volume.mountSource ?? current else {
                    logger.error("Unclaimed NTFS mount intent has no verified source for \(volume.bsdName)")
                    continue
                }
                let result = helperClient.send(NTFSHelperRequest(action: .unmountLocal,
                    mountPoint: volume.mountPoint, mountSource: source))
                if result.success && localMountSource(volume.mountPoint) != source {
                    try? mountedVolumesStore.remove(bsdName: volume.bsdName)
                } else {
                    logger.error("Could not contain unclaimed NTFS local writer for \(volume.bsdName); will retry")
                }
            } else if volume.mountSource == nil, let current {
                var recovered = volume
                recovered.mountSource = current
                do {
                    try mountedVolumesStore.add(recovered)
                } catch {
                    logger.error("Could not record recovered NTFS mount source for \(volume.bsdName): \(error.localizedDescription)")
                }
            }
        }
    }

    public func hasActiveLocalMounts() -> Bool {
        guard let volumes = try? mountedVolumesStore.load() else { return false }
        return volumes.contains { volume in
            guard volume.backend == .macFUSELocal else { return false }
            let source = NTFSLocalMountRunner.localMountSource(
                at: volume.mountPoint, ownedBy: getuid())
            return source != nil && (volume.mountSource == nil || source == volume.mountSource)
        }
    }

    private func mountFailureAlertID(for bsdName: String) -> UUID {
        if let existing = mountFailureAlertIDs[bsdName] {
            return existing
        }
        let newID = UUID()
        mountFailureAlertIDs[bsdName] = newID
        return newID
    }

    private func hibernationRecoveredAlertID(for bsdName: String) -> UUID {
        if let existing = hibernationRecoveredAlertIDs[bsdName] {
            return existing
        }
        let newID = UUID()
        hibernationRecoveredAlertIDs[bsdName] = newID
        return newID
    }
}
