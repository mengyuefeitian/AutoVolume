import Foundation

/// What the DiskArbitration mount-approval callback knows about a disk.
public struct NTFSMountApprovalInput: Sendable {
    public var bsdName: String
    /// DiskArbitration `kDADiskDescriptionVolumeKindKey`.
    public var volumeKind: String?
    public var mediaRegistryID: UInt64?
    /// `NTFSLocalDevicePolicy.isEligibleExternalNTFSSlice(facts)`.
    public var isEligibleDevice: Bool

    public init(bsdName: String, volumeKind: String?, mediaRegistryID: UInt64?, isEligibleDevice: Bool) {
        self.bsdName = bsdName
        self.volumeKind = volumeKind
        self.mediaRegistryID = mediaRegistryID
        self.isEligibleDevice = isEligibleDevice
    }
}

public enum NTFSMountApprovalDecision: Equatable, Sendable {
    case approve
    case dissent(scheduleMount: Bool)
}

/// Decides whether macOS may mount an external disk, or whether we refuse it and mount it read-write ourselves.
/// Accessed concurrently by the DA approval callback (its own queue) and ntfsDiskQueue: one NSLock guards all state.
public final class NTFSMountApprovalState: @unchecked Sendable {
    public static let allowOnceLifetime: TimeInterval = 60

    private struct AllowOnceEntry {
        let mediaRegistryID: UInt64?
        let expiresAt: Date
    }

    private let lock = NSLock()
    private var sessionActive = true
    private var quitting = false
    /// When the current quit started; nil while not quitting.
    private var quittingSince: Date?
    private var interceptionReady = false
    /// Live read-write mounts of ours, by bsdName, with the media they belong to (nil when unknown).
    private var readWriteActive: [String: UInt64?] = [:]
    private var exiting: Set<String> = []
    private var failed: Set<String> = []
    private var pending: Set<String> = []
    private var allowOnceEntries: [String: AllowOnceEntry] = [:]

    public init() {}

    public func setSessionActive(_ active: Bool) {
        withLock { sessionActive = active }
    }

    /// Every `true` (re)starts the quit clock: each call comes from a new `prepareQuit`, which is a new
    /// quit attempt. A failed attempt sets `false` before the user can retry.
    public func setQuitting(_ quitting: Bool, now: Date = Date()) {
        withLock {
            self.quitting = quitting
            quittingSince = quitting ? now : nil
        }
    }

    /// True when a quit has been in progress for more than `seconds`. The Agent uses this to recover from a lost Cancel.
    public func isQuittingLongerThan(_ seconds: TimeInterval, now: Date = Date()) -> Bool {
        withLock {
            guard quitting, let quittingSince else { return false }
            return now.timeIntervalSince(quittingSince) > seconds
        }
    }

    /// Rule 4: we only turn a disk read-write while the App runs and is not quitting.
    public var allowsReadWriteTakeover: Bool {
        withLock { sessionActive && !quitting }
    }

    /// True when the setting is on, local FSKit is available and the helper is installed for this build.
    public func setInterceptionReady(_ ready: Bool) {
        withLock { interceptionReady = ready }
    }

    /// Live read-write mounts by bsdName, each with its media registry ID. A nil ID matches any media.
    public func setReadWriteActive(_ entries: [String: UInt64?]) {
        withLock { readWriteActive = entries }
    }

    public func setReadWriteActive(_ bsdNames: Set<String>) {
        setReadWriteActive(Dictionary(uniqueKeysWithValues: bsdNames.map { ($0, UInt64?.none) }))
    }

    /// Quit hand-back: the disk is no longer our read-write mount, so its system mount must not be refused.
    public func removeReadWriteActive(_ bsdName: String) {
        withLock { _ = readWriteActive.removeValue(forKey: bsdName) }
    }

    public func setExiting(_ bsdName: String, _ isExiting: Bool) {
        withLock {
            if isExiting {
                exiting.insert(bsdName)
            } else {
                exiting.remove(bsdName)
            }
        }
    }

    public func isExiting(_ bsdName: String) -> Bool {
        withLock { exiting.contains(bsdName) }
    }

    public func markFailed(_ bsdName: String) {
        withLock { _ = failed.insert(bsdName) }
    }

    /// Clears the pending mark so a later approval request may schedule a mount again.
    public func finishMountAttempt(bsdName: String) {
        withLock { _ = pending.remove(bsdName) }
    }

    /// Lets the next mount of this exact media through once. A newer call replaces an older entry for the same bsdName.
    /// Expired entries are ignored by `decide` but left in place until replaced or `diskDisappeared` clears them.
    public func allowOnce(bsdName: String, mediaRegistryID: UInt64?, now: Date = Date()) {
        let entry = AllowOnceEntry(mediaRegistryID: mediaRegistryID, expiresAt: now.addingTimeInterval(Self.allowOnceLifetime))
        withLock { allowOnceEntries[bsdName] = entry }
    }

    public func diskDisappeared(bsdName: String) {
        withLock {
            allowOnceEntries.removeValue(forKey: bsdName)
            pending.remove(bsdName)
            failed.remove(bsdName)
            exiting.remove(bsdName)
        }
    }

    public func decide(_ input: NTFSMountApprovalInput, now: Date = Date()) -> NTFSMountApprovalDecision {
        let bsdName = input.bsdName
        return withLock {
            if let entry = allowOnceEntries[bsdName],
               entry.mediaRegistryID == input.mediaRegistryID,
               now < entry.expiresAt {
                allowOnceEntries.removeValue(forKey: bsdName)
                return .approve
            }
            if NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: input.volumeKind) {
                return .approve
            }
            // Only the media that has our mount: a re-enumerated or swapped disk reusing the bsdName gets a
            // new registry ID and falls through. A nil on either side cannot prove a swap, so it still matches.
            if let recorded = readWriteActive[bsdName],
               recorded == nil || input.mediaRegistryID == nil || recorded == input.mediaRegistryID {
                return .dissent(scheduleMount: false)
            }
            if !sessionActive || quitting || exiting.contains(bsdName) {
                return .approve
            }
            if !interceptionReady
                || !NTFSDiskClassifier.isNTFSFileSystem(personality: input.volumeKind)
                || !input.isEligibleDevice
                || failed.contains(bsdName) {
                return .approve
            }
            if pending.contains(bsdName) {
                return .dissent(scheduleMount: false)
            }
            pending.insert(bsdName)
            return .dissent(scheduleMount: true)
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
