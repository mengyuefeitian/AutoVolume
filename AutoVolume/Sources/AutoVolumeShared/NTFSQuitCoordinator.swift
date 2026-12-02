import Foundation
import Darwin

/// Why the app is quitting. Only used for logging.
public enum NTFSQuitReason: String, Codable, Equatable, Sendable {
    case quit
    case update
    /// The app session ended without a quit request (crash, force quit); the Agent retries periodically.
    case appGone
}

public struct NTFSBusyVolume: Codable, Equatable, Sendable {
    public var volumeName: String
    public var processes: [NTFSBusyProcess]

    public init(volumeName: String, processes: [NTFSBusyProcess]) {
        self.volumeName = volumeName
        self.processes = processes
    }
}

/// Uses the synthesized Codable form, e.g. `{"ready":{}}`, `{"busy":{"_0":[...]}}`, `{"unconfirmed":{"_0":"..."}}`.
public enum NTFSQuitOutcome: Codable, Equatable, Sendable {
    /// Every read-write mount was unmounted and handed back to the system read-only.
    case ready
    /// These volumes are in use; nothing was forced.
    case busy([NTFSBusyVolume])
    /// We could not confirm the volumes are idle, so nothing was unmounted.
    case unconfirmed(String)
}

/// Spec 6.5 safe quit: preflights every NTFS read-write mount for open files, unmounts them
/// without ever forcing, and hands each disk back to the system read-only.
///
/// Data safety comes first: if any volume is busy or cannot be confirmed idle, no volume is touched.
///
/// Not thread-safe. One serial caller is assumed (the Agent's ntfsDiskQueue).
public final class NTFSQuitCoordinator {
    private let helperClient: NTFSHelperClientProtocol
    private let mountedVolumesStore: NTFSMountedVolumesStore
    private let commandRunner: CommandRunner
    private let approvalState: NTFSMountApprovalState
    private let releaseLocalDisk: (String) -> Void
    private let isLiveReadWriteMount: (NTFSVolume) -> Bool
    private let remountReadWrite: (NTFSVolume) -> Void
    private let logger: AutoVolumeLogger
    private let localMountSource: (String) -> String?
    private let diskIdentity: (String) -> UInt64?
    private let sleep: (TimeInterval) -> Void
    /// Volumes unmounted and handed back read-only since the last `cancelQuit`; they keep their exiting mark.
    private var handedBack: [NTFSVolume] = []

    public init(helperClient: NTFSHelperClientProtocol, mountedVolumesStore: NTFSMountedVolumesStore,
                commandRunner: CommandRunner, approvalState: NTFSMountApprovalState,
                releaseLocalDisk: @escaping (String) -> Void,
                isLiveReadWriteMount: @escaping (NTFSVolume) -> Bool = { NTFSLiveReadWriteMounts.isLive($0) },
                remountReadWrite: @escaping (NTFSVolume) -> Void,
                logger: AutoVolumeLogger = .ntfs,
                localMountSource: @escaping (String) -> String? = {
                    NTFSLocalMountRunner.localMountSource(at: $0, ownedBy: getuid())
                },
                diskIdentity: @escaping (String) -> UInt64? = { NTFSPhysicalIdentity.registryID(for: $0) },
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.helperClient = helperClient
        self.mountedVolumesStore = mountedVolumesStore
        self.commandRunner = commandRunner
        self.approvalState = approvalState
        self.releaseLocalDisk = releaseLocalDisk
        self.isLiveReadWriteMount = isLiveReadWriteMount
        self.remountReadWrite = remountReadWrite
        self.logger = logger
        self.localMountSource = localMountSource
        self.diskIdentity = diskIdentity
        self.sleep = sleep
    }

    public func prepareQuit(reason: NTFSQuitReason) -> NTFSQuitOutcome {
        approvalState.setQuitting(true)
        logger.info("NTFS quit preparation started (reason=\(reason.rawValue))")

        let volumes: [NTFSVolume]
        do {
            volumes = try mountedVolumesStore.load().filter(isLiveReadWriteMount)
        } catch {
            return abort(.unconfirmed("Could not read the NTFS mount records: \(error.localizedDescription)"), reason: reason)
        }

        let targets: [QuitTarget]
        switch preflight(volumes) {
        case .idle(let idleTargets):
            targets = idleTargets
        case .blocked(let outcome):
            return abort(outcome, reason: reason)
        }

        for target in targets {
            let volume = target.volume
            approvalState.setExiting(volume.bsdName, true)
            let response = helperClient.send(request(.unmountGraceful, for: target))
            if !response.success {
                // The reply can be lost after the helper did unmount; a vanished mount still needs its hand-back.
                guard isLiveReadWriteMount(volume) else {
                    logger.warning("Graceful unmount of \(volume.bsdName) reported failure but the mount is gone; handing it back: \(response.message)")
                    handBack(volume)
                    continue
                }
                logger.warning("Graceful unmount of \(volume.bsdName) at \(volume.mountPoint) failed after an idle preflight: \(response.message)")
                approvalState.setExiting(volume.bsdName, false)
                let busy = NTFSBusyVolume(volumeName: volume.volumeName, processes: relistAfterFailedUnmount(target))
                return abort(.busy([busy]), reason: reason)
            }
            handBack(volume)
        }

        logger.info("NTFS quit preparation ready (reason=\(reason.rawValue), handed back \(volumes.count) volume(s))")
        return .ready
    }

    public func cancelQuit() {
        approvalState.setQuitting(false)
        let volumes = handedBack
        handedBack = []
        logger.info("NTFS quit cancelled; remounting \(volumes.count) handed-back volume(s) read-write")
        for volume in volumes {
            approvalState.setExiting(volume.bsdName, false)
            remountReadWrite(volume)
        }
    }

    /// A volume plus the mount source the helper needs to identify a local mount (nil for FUSE-T).
    private struct QuitTarget {
        let volume: NTFSVolume
        let mountSource: String?
    }

    private enum Preflight {
        case idle([QuitTarget])
        case blocked(NTFSQuitOutcome)
    }

    /// `.idle` only when every volume is confirmed idle.
    private func preflight(_ volumes: [NTFSVolume]) -> Preflight {
        var targets: [QuitTarget] = []
        var busyVolumes: [NTFSBusyVolume] = []
        for volume in volumes {
            guard let target = quitTarget(for: volume) else {
                return .blocked(.unconfirmed("Could not confirm \(volume.volumeName) is idle: its local mount source is unknown"))
            }
            targets.append(target)
            let response = helperClient.send(request(.listOpenFiles, for: target))
            guard response.success, let processes = response.busyProcesses else {
                let detail = response.success ? "no process list returned" : response.message
                return .blocked(.unconfirmed("Could not confirm \(volume.volumeName) is idle: \(detail)"))
            }
            let visible = NTFSBusyProcesses.userVisible(processes)
            if !visible.isEmpty {
                busyVolumes.append(NTFSBusyVolume(volumeName: volume.volumeName, processes: visible))
            }
        }
        return busyVolumes.isEmpty ? .idle(targets) : .blocked(.busy(busyVolumes))
    }

    /// A local record written before the driver started has no `mountSource`; read it from the live mount.
    /// Without one the helper would check the mount as FUSE-T and refuse it, so nil means "cannot confirm".
    private func quitTarget(for volume: NTFSVolume) -> QuitTarget? {
        guard volume.backend == .macFUSELocal else {
            return QuitTarget(volume: volume, mountSource: nil)
        }
        guard let source = volume.mountSource ?? localMountSource(volume.mountPoint) else { return nil }
        return QuitTarget(volume: volume, mountSource: source)
    }

    /// Best effort: the unmount already failed, so the volume is reported busy even with an empty list.
    private func relistAfterFailedUnmount(_ target: QuitTarget) -> [NTFSBusyProcess] {
        let response = helperClient.send(request(.listOpenFiles, for: target))
        guard response.success, let processes = response.busyProcesses else { return [] }
        return NTFSBusyProcesses.userVisible(processes)
    }

    /// Spec 6.4: every `diskutil mount` is allowed through the approval callback first.
    /// A failed system remount is retried, then logged; it is not a quit failure, since the disk is unmounted either way.
    /// The helper removes our mount folder on a successful graceful unmount, so the read-only mount gets its plain name.
    private func handBack(_ volume: NTFSVolume) {
        let bsdName = volume.bsdName
        releaseLocalDisk(bsdName)
        do {
            try mountedVolumesStore.remove(bsdName: bsdName)
        } catch {
            logger.warning("Could not remove the NTFS mount record of \(bsdName): \(error.localizedDescription)")
        }
        // The read-write mark would refuse the system mount before quitting/exiting are consulted.
        approvalState.removeReadWriteActive(bsdName)
        // FUSE-T records carry no media ID; the callback compares against the disk's current one.
        let media = volume.mediaRegistryID ?? diskIdentity(bsdName)
        NTFSSystemMountRestore.run(bsdName: bsdName,
            armAllowOnce: { approvalState.allowOnce(bsdName: bsdName, mediaRegistryID: media) },
            commandRunner: commandRunner, sleep: sleep, logger: logger,
            failureContext: "Could not hand \(bsdName) back to the system read-only")
        handedBack.append(volume)
    }

    private func abort(_ outcome: NTFSQuitOutcome, reason: NTFSQuitReason) -> NTFSQuitOutcome {
        approvalState.setQuitting(false)
        logger.warning("NTFS quit preparation stopped (reason=\(reason.rawValue)): \(outcome)")
        return outcome
    }

    private func request(_ action: NTFSHelperAction, for target: QuitTarget) -> NTFSHelperRequest {
        NTFSHelperRequest(action: action, mountPoint: target.volume.mountPoint, mountSource: target.mountSource)
    }
}

/// Spec 6.4 hand-back: `diskutil mount` gives a disk back to the system (read-only for NTFS).
/// A just-ended read-write driver can still hold the device for a moment, so a failed mount is
/// retried. Allow-once is single-use, so it is re-armed before every attempt.
public enum NTFSSystemMountRestore {
    public static let maxAttempts = 3
    public static let retryDelay: TimeInterval = 1

    /// Returns true when an attempt exited 0. A throwing runner counts as a failed attempt.
    @discardableResult
    public static func run(bsdName: String, armAllowOnce: () -> Void, commandRunner: CommandRunner,
                           sleep: (TimeInterval) -> Void, logger: AutoVolumeLogger,
                           failureContext: String) -> Bool {
        let plan = CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["mount", bsdName])
        var lastFailure = ""
        for attempt in 1...maxAttempts {
            if attempt > 1 { sleep(retryDelay) }
            armAllowOnce()
            do {
                let result = try commandRunner.run(plan)
                if result.exitCode == 0 { return true }
                lastFailure = "exitCode=\(result.exitCode) stderr=\(CommandResult.redacted(result.stderr))"
            } catch {
                lastFailure = error.localizedDescription
            }
            if attempt < maxAttempts {
                logger.info("\(failureContext) (attempt \(attempt) of \(maxAttempts)), retrying: \(lastFailure)")
            }
        }
        logger.warning("\(failureContext) after \(maxAttempts) attempts: \(lastFailure)")
        return false
    }
}
