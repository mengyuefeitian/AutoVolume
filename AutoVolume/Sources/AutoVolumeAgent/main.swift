import Foundation
import Darwin
import DiskArbitration
import AutoVolumeShared

AutoVolumeLogger.migrateLegacyLogIfNeeded()

let sessionFilePath = parsedSessionFilePath(arguments: CommandLine.arguments)
let launchAgentLabel = "com.autovolume.agent"
let store = JSONConfigStore()
let credentialStore = EncryptedFileCredentialStore()
// Bounded: a mount/umount against a hard NFS mount whose server is away can block forever, and the
// agent checks every volume from one loop, so one hung command would freeze them all.
let commandRunner = ProcessCommandRunner(timeout: 90)
let connectivityTester = ConnectivityTester()
let mountStateProvider = FileSystemMountStateProvider(healthCheckTimeout: 3, validatesResponsiveness: true)
let engine = AgentEngine(
    mountState: mountStateProvider,
    credentialStore: credentialStore,
    commandRunner: commandRunner,
    mountPlanner: MountPlanner(),
    validatesAfterMount: true
)
let mountPlanner = MountPlanner()
var scheduler = CheckScheduler()
let alertStore = AlertStore()
var networkFailedVolumeIDs = Set<UUID>()
/// Remembers what was last logged per volume so a healthy volume is logged once, not on every check.
var statusLogTracker = StatusTransitionTracker()
/// Guards `runCheckCycle` against overlapping runs: the periodic 60s timer and the real-time
/// watchers added in later tasks all funnel through the same entry point, and a check pass can
/// take several seconds (each unreachable volume's connectivity test has its own multi-second
/// timeout). If a trigger arrives while a pass is already running, it's recorded here instead
/// of starting a second concurrent pass; the in-flight pass re-runs once more immediately after
/// finishing if this is set, so nothing is silently dropped.
///
/// This coalescing only works because the wait inside a check pass spins the main run loop: the
/// `curl`/`nc` connectivity probes run via `ProcessCommandRunner`, which waits on the child
/// process with `Process.waitUntilExit()` on the main thread. That call blocks by running the
/// current run loop in the default mode rather than truly parking the thread, which is what lets
/// a `Timer` fire or a watcher's `DispatchQueue.main.async` block interleave mid-pass and set
/// `checkVolumesAgainAfter` above. If `ProcessCommandRunner` ever changed to wait some other way
/// (e.g. a semaphore that blocks without spinning the run loop), triggers arriving during a pass
/// would queue up behind it and each run as its own separate full pass afterwards instead of
/// coalescing into one — still correct, just less efficient.
var isCheckingVolumes = false
var checkVolumesAgainAfter = false
var checkVolumesAgainAfterBypassSchedule = false

/// Snapshot of `ManagedMountPoints.paths(for:planner:)`, refreshed at the end of every
/// `performCheckCycle` while volumes are (or should be) actually mounted. `MountedVolumeWatcher`
/// needs this because for WebDAV/AFP/NFS, the real live mount point can only be resolved via the
/// system mount table (`SystemMountTable`) — and by the time an unmount notification fires, the
/// volume is already gone from `mount`'s output, so a fresh lookup at that point falls back to
/// `config.mountPoint`, which is wrong for these protocols (WebDAV mounts via `osascript` land
/// under `/Volumes/<name>`, not at the user-configured path). Comparing against this snapshot
/// (unioned with a fresh lookup, to still catch a volume added since the last snapshot) lets the
/// watcher correctly recognize the volume that just disappeared.
var lastKnownManagedMountPoints: Set<String> = []

let agentExecutableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let appResourcesPath = agentExecutableURL.deletingLastPathComponent().path // .../AutoVolume.app/Contents/Resources
let ntfsLocalClaims = NTFSLocalClaimCoordinator()
// Shares the Agent's own `alertStore` instance (declared above) rather than default-constructing
// a second one: both point at the same alerts.json, and now that NTFS handling runs on its own
// queue (see `ntfsDiskQueue` below) concurrently with the main-thread check cycle, two separate
// instances — each locking only itself — would not actually serialize access to that shared file.
let ntfsAutoMountService = NTFSAutoMountService(
    alertStore: alertStore,
    bundledInstallerPaths: NTFSBundledInstallerPaths(bundle: Bundle(path: appResourcesPath) ?? Bundle.main),
    localFSKitAvailability: { NTFSDriverInstaller().isMacFUSELocalAvailable() },
    claimLocalDisk: { ntfsLocalClaims.claim($0, expectedMediaRegistryID: $1) },
    releaseLocalDisk: { ntfsLocalClaims.release($0) }
)

func logEnvironmentLine() {
    let appBundlePath = URL(fileURLWithPath: appResourcesPath).deletingLastPathComponent().deletingLastPathComponent().path
    let info = Bundle(path: appBundlePath)?.infoDictionary ?? [:]
    let version = info["CFBundleShortVersionString"] as? String ?? "-"
    let build = info["CFBundleVersion"] as? String ?? "-"
    var systemInfo = utsname()
    uname(&systemInfo)
    let arch = withUnsafePointer(to: &systemInfo.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
    AutoVolumeLogger.shared.info("Environment app=\(version)(\(build)) macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) arch=\(arch)")
}

logEnvironmentLine()

/// Pulls the fields we need out of a disk's DiskArbitration description and, if the disk
/// looks like an eligible NTFS volume, hands it to the auto-mount service. Shared by both
/// the disk-appeared and disk-description-changed callbacks below, since either one may be
/// the first to observe `kDADiskDescriptionVolumePathKey` becoming available (see comment
/// on `DARegisterDiskDescriptionChangedCallback` registration for why both are needed).
func handleDiskDescriptionIfEligible(_ disk: DADisk, event: String) {
    guard let description = DADiskCopyDescription(disk) as? [String: Any] else { return }
    guard let namePtr = DADiskGetBSDName(disk) else { return }
    let bsdName = String(cString: namePtr)
    guard !bsdName.isEmpty else { return }
    // `personality` (filesystem-type check) and `mountedFileSystemName` (already-ours check)
    // are intentionally read from the same kDADiskDescriptionVolumeKindKey — DiskArbitration
    // doesn't expose two separate keys for this. Not a bug; don't "fix" it into two lookups.
    let personality = description[kDADiskDescriptionVolumeKindKey as String] as? String
    let volumeName = description[kDADiskDescriptionVolumeNameKey as String] as? String ?? bsdName
    let volumePathValue = description[kDADiskDescriptionVolumePathKey as String] as? URL
    AutoVolumeLogger.ntfs.info("NTFS disk \(event) bsd=\(bsdName) kind=\(personality ?? "unknown") name=\(volumeName) path=\(volumePathValue?.path ?? "unavailable")")
    guard let volumePath = volumePathValue else { return }
    let mountedFileSystemName = description[kDADiskDescriptionVolumeKindKey as String] as? String
    ntfsAutoMountService.handleDiskEligibleForReadWrite(
        bsdName: bsdName,
        devicePath: "/dev/\(bsdName)",
        volumeName: volumeName,
        mountPoint: volumePath.path,
        filesystemPersonality: personality,
        mountedFileSystemName: mountedFileSystemName
    )
}

/// NTFS disk-appeared/description-changed/disappeared handling runs here, off the DiskArbitration
/// session's own run loop (main). `handleDiskEligibleForReadWrite` calls `NTFSHelperClient.send`,
/// a raw blocking socket `read()`/`write()` — unlike `Process.waitUntilExit()` elsewhere in this
/// file, a blocked socket read does not spin the run loop, so calling it directly from a
/// DASession callback would hold the main run loop hostage for the whole multi-second mount.
/// Confirmed in the field: `diskutil unmount` (issued by the very same mount attempt, moments
/// later) consistently took ~11s through this path versus well under 1s standalone, and
/// diskarbitrationd's own log showed a "not responding" client warning spanning that same ~11s
/// window — with the session's run loop stuck servicing this callback, diskarbitrationd had no
/// live client to coordinate with and fell back to its own wait before proceeding. After moving
/// this work off the run loop, the same unmount step dropped to 250-1050ms. A serial (not concurrent)
/// queue keeps every callback here running one at a time, in registration order, matching the
/// single-threaded behavior `NTFSAutoMountService`'s unsynchronized state (`failedBsdNames`,
/// the debouncer, etc.) already assumes.
let ntfsDiskQueue = DispatchQueue(label: "com.autovolume.agent.ntfsDisk")

func startNTFSDiskWatcher() {
    guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
    DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

    let appearedCallback: DADiskAppearedCallback = { disk, _ in
        ntfsDiskQueue.async {
            handleDiskDescriptionIfEligible(disk, event: "appeared")
        }
    }
    // DADiskAppearedCallback typically fires BEFORE diskarbitrationd finishes mounting the
    // volume, at which point kDADiskDescriptionVolumePathKey is still absent and the guard
    // above bails out. The description-changed callback fires again once the volume path
    // (and other description fields) become available, so we re-run the same eligibility
    // check there. NTFSRemountDebouncer (see handleDiskEligibleForReadWrite) makes duplicate
    // delivery across the two callbacks safe.
    let descriptionChangedCallback: DADiskDescriptionChangedCallback = { disk, _, _ in
        ntfsDiskQueue.async {
            handleDiskDescriptionIfEligible(disk, event: "description-changed")
        }
    }
    let disappearedCallback: DADiskDisappearedCallback = { disk, _ in
        guard let namePtr = DADiskGetBSDName(disk) else { return }
        let bsdName = String(cString: namePtr)
        guard !bsdName.isEmpty else { return }
        ntfsDiskQueue.async {
            AutoVolumeLogger.ntfs.info("NTFS disk disappeared bsd=\(bsdName)")
            ntfsAutoMountService.handleDiskDisappeared(bsdName: bsdName)
        }
        ntfsDiskQueue.asyncAfter(deadline: .now() + 1) {
            ntfsAutoMountService.reconcileInactiveLocalMounts()
        }
    }
    DARegisterDiskAppearedCallback(session, nil, appearedCallback, nil)
    let watchedKeys = [kDADiskDescriptionVolumePathKey] as CFArray
    DARegisterDiskDescriptionChangedCallback(session, nil, watchedKeys, descriptionChangedCallback, nil)
    DARegisterDiskDisappearedCallback(session, nil, disappearedCallback, nil)
}

ntfsAutoMountService.restoreClaimsForActiveLocalMounts()
startNTFSDiskWatcher()

let networkPathWatcher = NetworkPathWatcher()
networkPathWatcher.start {
    checkVolumesNow(reason: "network-path-changed")
}

let serverReachabilityWatcher = ServerReachabilityWatcher()

let mountedVolumeWatcher = MountedVolumeWatcher()
mountedVolumeWatcher.start(
    managedMountPoints: {
        lastKnownManagedMountPoints.union(ManagedMountPoints.paths(for: (try? store.load()) ?? [], planner: mountPlanner))
    },
    onUnmount: {
        checkVolumesNow(reason: "volume-unmounted")
    }
)

let screenUnlockWatcher = ScreenUnlockWatcher()
screenUnlockWatcher.start {
    checkVolumesNow(reason: "screen-unlocked")
}

/// The actual per-volume check/reconnect/alert body, unchanged from the original `runOnce()`
/// except for the `bypassSchedule` guard added below. Called by both the periodic timer path
/// and the real-time event-triggered path (Tasks 4–6) — everything downstream of this function
/// (AgentEngine, MountPlanner, ConnectivityTester, alerts) is identical either way; only whether
/// `CheckScheduler.isDue` gates each volume differs.
func checkVolumes(configs: [VolumeConfig], now: Date, bypassSchedule: Bool) {
    for config in configs where config.isEnabled {
        if !bypassSchedule {
            guard scheduler.isDue(volumeID: config.id, interval: config.checkIntervalSeconds, now: now) else {
                continue
            }
        }

        do {
            let connectivity = try serverReachability(config)
            guard connectivity.isReachable else {
                networkFailedVolumeIDs.insert(config.id)
                let isNewOutage = statusLogTracker.shouldLog(volumeID: config.id, state: "unreachable")
                scheduler.markChecked(volumeID: config.id, at: retryCheckedDate(interval: config.checkIntervalSeconds, retryInterval: 60, now: now))
                if isNewOutage {
                    AutoVolumeLogger.shared.warning("Server is not reachable for \(config.name): \(connectivity.message ?? "network unavailable")")
                }
                if let key = connectivity.messageKey {
                    try? alertStore.record(volumeID: config.id, volumeName: config.name, key: key, args: connectivity.messageArgs, date: now)
                } else {
                    try? alertStore.record(volumeID: config.id, volumeName: config.name, message: connectivity.message ?? "Server is not reachable. NetDiskMount will retry after the network returns.", date: now)
                }
                continue
            }

            let status: VolumeStatus
            let statusBefore = mountStateProvider.mountStatus(config: config)
            let wasMounted = statusBefore.isMounted
            if networkFailedVolumeIDs.contains(config.id) {
                status = try engine.reconnect(config)
                if status == .mounted {
                    openMountedVolume(config)
                }
            } else {
                status = try engine.check(config)
                if !wasMounted, status == .mounted, mountPlanner.shouldOpenFinderAfterMount(for: config) {
                    openMountedVolume(config)
                }
            }
            scheduler.markChecked(volumeID: config.id, at: checkedDate(for: status, interval: config.checkIntervalSeconds, now: now))
            switch status {
            case .mounted:
                networkFailedVolumeIDs.remove(config.id)
                try? alertStore.resolve(volumeID: config.id)
                if statusLogTracker.shouldLog(volumeID: config.id, state: "mounted") {
                    AutoVolumeLogger.shared.info("Agent check mounted for \(config.name) at \(statusBefore.entry?.mountPoint ?? mountPlanner.browsePath(for: config))")
                }
            case .failed(let message, let key, let args):
                if let key {
                    try? alertStore.record(volumeID: config.id, volumeName: config.name, key: L10nKey(rawValue: key), args: args, date: now)
                } else {
                    try? alertStore.record(volumeID: config.id, volumeName: config.name, message: message, date: now)
                }
                if statusLogTracker.shouldLog(volumeID: config.id, state: "failed: \(message)") {
                    AutoVolumeLogger.shared.warning("Agent check failed for \(config.name): \(message)\(statusBefore.foundElsewhere.map { " (same share is mounted at \($0.mountPoint))" } ?? "")")
                }
            case .unmounted, .checking:
                // Not worth a line, but remembered so the next "mounted" is reported as news.
                _ = statusLogTracker.shouldLog(volumeID: config.id, state: "unmounted")
            }
        } catch {
            scheduler.markChecked(volumeID: config.id, at: checkedDate(for: error, interval: config.checkIntervalSeconds, now: now))
            let message = CommandResult.redacted(error.localizedDescription)
            try? alertStore.record(volumeID: config.id, volumeName: config.name, message: message, date: now)
            if statusLogTracker.shouldLog(volumeID: config.id, state: "error: \(message)") {
                AutoVolumeLogger.shared.error("Agent mount error for \(config.name): \(message)")
            }
            fputs("NetDiskMountAgent mount error for \(config.name): \(message)\n", stderr)
        }
    }
}

/// Loads the current config and runs one `checkVolumes` pass. Also re-syncs which server
/// hosts `serverReachabilityWatcher` (Task 5) should be watching, since the volume list can
/// change between calls (added/edited/removed) and this is the one place both the periodic
/// and real-time paths always pass through.
func performCheckCycle(bypassSchedule: Bool) {
    let configs: [VolumeConfig]
    do {
        configs = try store.load()
    } catch {
        AutoVolumeLogger.shared.error("Agent config load error: \(error.localizedDescription)")
        fputs("NetDiskMountAgent config error: \(error)\n", stderr)
        return
    }
    serverReachabilityWatcher.sync(hosts: ServerHostSet.hosts(for: configs)) { host, isReachable in
        checkVolumesNow(reason: "server-reachability-changed:\(host):\(isReachable ? "reachable" : "unreachable")")
    }
    checkVolumes(configs: configs, now: Date(), bypassSchedule: bypassSchedule)
    lastKnownManagedMountPoints = ManagedMountPoints.paths(for: configs, planner: mountPlanner)
}

/// Shared entry point for both the periodic timer and the real-time watchers. Coalesces
/// overlapping triggers (see `isCheckingVolumes` above) and reproduces the original
/// `runOnce()`'s session-inactive handling exactly, but *only* on the periodic path
/// (`bypassSchedule == false`) — a stray real-time event must never itself clean up the
/// LaunchAgent and exit the process; that stays exclusive to the periodic tick, matching the
/// original behavior.
func runCheckCycle(bypassSchedule: Bool, reason: String?) {
    guard appSessionIsActive() else {
        if !bypassSchedule {
            if ntfsLocalClaims.hasActiveClaims || ntfsAutoMountService.hasActiveLocalMounts() {
                AutoVolumeLogger.ntfs.info("Keeping Agent alive while local NTFS volume is mounted")
                return
            }
            AutoVolumeLogger.shared.info("Agent session is inactive; cleaning up")
            cleanupOrphanedLaunchAgent()
            exit(0)
        }
        return
    }

    if isCheckingVolumes {
        checkVolumesAgainAfter = true
        checkVolumesAgainAfterBypassSchedule = checkVolumesAgainAfterBypassSchedule || bypassSchedule
        return
    }
    isCheckingVolumes = true
    defer { isCheckingVolumes = false }

    var currentBypassSchedule = bypassSchedule
    if let reason {
        AutoVolumeLogger.shared.info("Real-time check triggered: \(reason)")
    }

    repeat {
        checkVolumesAgainAfter = false
        performCheckCycle(bypassSchedule: currentBypassSchedule)
        currentBypassSchedule = checkVolumesAgainAfterBypassSchedule
        checkVolumesAgainAfterBypassSchedule = false
    } while checkVolumesAgainAfter
}

func runOnce() {
    ntfsDiskQueue.async {
        ntfsAutoMountService.reconcileInactiveLocalMounts()
        ntfsAutoMountService.restoreClaimsForActiveLocalMounts()
    }
    runCheckCycle(bypassSchedule: false, reason: nil)
}

/// Called by the real-time watchers (Tasks 4–6) the moment they observe a change worth
/// reacting to immediately, instead of waiting for the next 60s timer tick. `reason` is a
/// short machine-readable tag (e.g. "network-path-changed") logged so a later read of
/// `AutoVolume.log` can tell a real-time-triggered check apart from a routine poll. Dispatched
/// onto the main queue because Tasks 4-6's watchers call this from their own background
/// dispatch queues, and the coalescing globals above (`isCheckingVolumes` etc.) are otherwise
/// mutated only from the main-thread `Timer` path — hopping onto the main queue here keeps all
/// access to that shared state single-threaded instead of introducing a data race.
func checkVolumesNow(reason: String) {
    DispatchQueue.main.async {
        runCheckCycle(bypassSchedule: true, reason: reason)
    }
}

func serverReachability(_ config: VolumeConfig) throws -> ConnectivityCheckResult {
    let password = config.protocolType == .webdav ? try credentialStore.password(for: config.id) : nil
    let plan = try connectivityTester.testPlan(for: config, password: password)
    let result = try commandRunner.run(plan).redacting(secrets: [password])
    return connectivityTester.checkResult(for: config, result: result)
}

func openMountedVolume(_ config: VolumeConfig) {
    guard mountPlanner.shouldOpenFinderAfterMount(for: config) else { return }
    let browsePath = mountPlanner.resolvedBrowsePath(for: config)
    Thread.sleep(forTimeInterval: 0.6)
    cleanupFinderWindows(config, resolvedBrowsePath: browsePath)
    let plan = mountPlanner.finderRevealPlan(for: config, resolvedBrowsePath: browsePath)
    _ = try? commandRunner.run(plan)
}

func cleanupFinderWindows(_ config: VolumeConfig, resolvedBrowsePath: String) {
    let paths = mountPlanner.finderCleanupPaths(for: config, resolvedBrowsePath: resolvedBrowsePath)
    guard !paths.isEmpty else { return }
    let script = """
    tell application "Finder"
        repeat with windowPath in {\(paths.map { "\"\(appleScriptEscaped($0))\"" }.joined(separator: ", "))}
            repeat with finderWindow in windows
                try
                    if POSIX path of (target of finderWindow as alias) is (windowPath as text) then
                        close finderWindow
                    end if
                end try
            end repeat
        end repeat
    end tell
    """
    _ = try? commandRunner.run(CommandPlan(executable: "/usr/bin/osascript", arguments: ["-"], standardInput: script))
}

func appleScriptEscaped(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

func checkedDate(for status: VolumeStatus, interval: TimeInterval, now: Date) -> Date {
    switch status {
    case .mounted:
        return now
    case .unmounted, .checking, .failed:
        if case .failed(let message, _, _) = status, isNetworkFailure(message) {
            return retryCheckedDate(interval: interval, retryInterval: 60, now: now)
        }
        return now
    }
}

func checkedDate(for error: Error, interval: TimeInterval, now: Date) -> Date {
    if isNetworkFailure(error.localizedDescription) {
        return retryCheckedDate(interval: interval, retryInterval: 60, now: now)
    }
    return now
}

func retryCheckedDate(interval: TimeInterval, retryInterval: TimeInterval, now: Date) -> Date {
    return now.addingTimeInterval(retryInterval - interval)
}

func isNetworkFailure(_ message: String) -> Bool {
    let normalized = message.lowercased()
    return [
        "network is down",
        "network is unreachable",
        "no route to host",
        "host is down",
        "timed out",
        "timeout",
        "could not connect",
        "couldn't connect",
        "connection refused",
        "connection reset",
        "not responding",
        "server unavailable"
    ].contains { normalized.contains($0) }
}

func parsedSessionFilePath(arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: "--session-file"),
          arguments.indices.contains(index + 1) else {
        return nil
    }
    return arguments[index + 1]
}

func appSessionIsActive() -> Bool {
    guard let sessionFilePath else { return true }
    guard let rawPID = try? String(contentsOfFile: sessionFilePath, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
        let pid = Int32(rawPID) else {
        return false
    }
    return kill(pid, 0) == 0 || errno == EPERM
}

func cleanupOrphanedLaunchAgent() {
    if let sessionFilePath {
        try? FileManager.default.removeItem(atPath: sessionFilePath)
    }
    if let launchAgentsDirectory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("LaunchAgents", isDirectory: true) {
        try? FileManager.default.removeItem(at: launchAgentsDirectory.appendingPathComponent("\(launchAgentLabel).plist"))
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = ["bootout", "gui/\(getuid())/\(launchAgentLabel)"]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try? process.run()
}

let timer = Timer(timeInterval: 60, repeats: true) { _ in
    runOnce()
}

RunLoop.main.add(timer, forMode: .default)
RunLoop.main.run()
