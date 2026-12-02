import Foundation
import IOKit

public enum NTFSBackend: String, Codable {
    case fuseT
    case macFUSELocal
}

public struct NTFSVolume: Codable, Identifiable, Equatable {
    public var id: String { bsdName }
    public var bsdName: String
    public var volumeName: String
    public var devicePath: String
    public var mountPoint: String
    public var mountedAt: Date
    /// Nil in records saved before local FSKit support; those used FUSE-T.
    public var backend: NTFSBackend?
    /// Kernel mount source recorded after the local FSKit mount succeeds.
    /// Nil for FUSE-T and older records; never authorize a local force unmount from nil.
    public var mountSource: String?
    /// IOMedia identity survives an Agent crash but changes on unplug/reboot.
    /// Prevents a stale recovery intent from claiming a different disk that
    /// receives the same BSD name later.
    public var mediaRegistryID: UInt64?

    public init(bsdName: String, volumeName: String, devicePath: String, mountPoint: String, mountedAt: Date,
                backend: NTFSBackend = .fuseT, mountSource: String? = nil,
                mediaRegistryID: UInt64? = nil) {
        self.bsdName = bsdName
        self.volumeName = volumeName
        self.devicePath = devicePath
        self.mountPoint = mountPoint
        self.mountedAt = mountedAt
        self.backend = backend
        self.mountSource = mountSource
        self.mediaRegistryID = mediaRegistryID
    }
}

public enum NTFSPhysicalIdentity {
    public static func registryID(for bsdName: String) -> UInt64? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var identifier: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(media, &identifier) == KERN_SUCCESS else { return nil }
        return identifier
    }
}

public enum NTFSDiskClassifier {
    public static func isNTFSFileSystem(personality: String?) -> Bool {
        guard let personality else { return false }
        return personality.lowercased().contains("ntfs")
    }

    public static func isOwnedByOurDriver(mountedFileSystemName: String?) -> Bool {
        guard let mountedFileSystemName else { return false }
        // FUSE-T mounts report "fusefs_ntfs". The local macFUSE/FSKit mount appears as a synthetic disk whose
        // statfs type is "macfuse"; DiskArbitration reports no volume kind for it (verified on a live mount).
        let kind = mountedFileSystemName.lowercased()
        return kind.contains("fusefs_ntfs") || kind.contains("macfuse")
    }
}
