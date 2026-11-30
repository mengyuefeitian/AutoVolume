import DiskArbitration
import Foundation
import AutoVolumeShared

/// Keeps Disk Arbitration from remounting the physical NTFS partition while
/// the helper transfers its descriptor and the user-session FSKit driver starts.
/// The claim belongs to the Agent process, so a crash releases it automatically.
final class NTFSLocalClaimCoordinator {
    private final class Attempt {
        var completed = false
        var succeeded = false
        var canceled = false
    }

    private let session: DASession?
    private struct Claim {
        let disk: DADisk
        let mediaRegistryID: UInt64
    }
    private var claimed: [String: Claim] = [:] // main thread only
    private let markerURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AutoVolume/active-ntfs-claim")

    var hasActiveClaims: Bool {
        precondition(Thread.isMainThread)
        return !claimed.isEmpty
    }

    init() {
        precondition(Thread.isMainThread)
        try? FileManager.default.removeItem(at: markerURL) // previous Agent is gone
        session = DASessionCreate(kCFAllocatorDefault)
        if let session {
            DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
    }

    func claim(_ bsdName: String, expectedMediaRegistryID: UInt64) -> Bool {
        if Thread.isMainThread { return claimOnMain(bsdName, expectedMediaRegistryID: expectedMediaRegistryID) }
        return DispatchQueue.main.sync {
            claimOnMain(bsdName, expectedMediaRegistryID: expectedMediaRegistryID)
        }
    }

    func release(_ bsdName: String) {
        if Thread.isMainThread { releaseOnMain(bsdName) }
        else { DispatchQueue.main.sync { releaseOnMain(bsdName) } }
    }

    private func claimOnMain(_ bsdName: String, expectedMediaRegistryID: UInt64) -> Bool {
        let observedID = NTFSPhysicalIdentity.registryID(for: bsdName)
        if let observedID, observedID != expectedMediaRegistryID { return false }
        if let existing = claimed[bsdName] {
            // The caller's persisted identity can validate an existing claim
            // even if this lookup is temporarily unavailable.
            if existing.mediaRegistryID == expectedMediaRegistryID { return true }
            guard observedID != nil else { return false }
            DADiskUnclaim(existing.disk)
            claimed.removeValue(forKey: bsdName)
            _ = updateMarker()
        }
        guard let currentID = observedID else { return false }
        guard let session,
              bsdName.range(of: #"^disk[0-9]+s[0-9]+$"#, options: .regularExpression) != nil,
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else { return false }
        let attempt = Attempt()
        let callback: DADiskClaimCallback = { disk, dissenter, context in
            guard let context else { return }
            let attempt = Unmanaged<Attempt>.fromOpaque(context).takeRetainedValue()
            attempt.succeeded = dissenter == nil
            attempt.completed = true
            if attempt.canceled && attempt.succeeded { DADiskUnclaim(disk) }
        }
        DADiskClaim(disk, DADiskClaimOptions(), nil, nil, callback,
                    Unmanaged.passRetained(attempt).toOpaque())
        let deadline = Date().addingTimeInterval(5)
        while !attempt.completed && Date() < deadline {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.1, false)
        }
        guard attempt.completed && attempt.succeeded else {
            attempt.canceled = true
            return false
        }
        guard NTFSPhysicalIdentity.registryID(for: bsdName) == currentID,
              currentID == expectedMediaRegistryID else {
            DADiskUnclaim(disk)
            return false
        }
        claimed[bsdName] = Claim(disk: disk, mediaRegistryID: currentID)
        guard updateMarker() else {
            claimed.removeValue(forKey: bsdName)
            DADiskUnclaim(disk)
            return false
        }
        return true
    }

    private func releaseOnMain(_ bsdName: String) {
        if let claim = claimed.removeValue(forKey: bsdName) {
            DADiskUnclaim(claim.disk)
            _ = updateMarker()
        }
    }

    @discardableResult
    private func updateMarker() -> Bool {
        if claimed.isEmpty {
            try? FileManager.default.removeItem(at: markerURL)
            return true
        } else {
            do {
                try FileManager.default.createDirectory(
                    at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "\(getpid())\n".write(to: markerURL, atomically: true, encoding: .utf8)
                return true
            } catch {
                AutoVolumeLogger.ntfs.error("Could not record active NTFS claim: \(error.localizedDescription)")
                return false
            }
        }
    }
}
