import Foundation

/// Facts supplied by Disk Arbitration immediately before a privileged NTFS
/// device is opened. Missing facts must be represented conservatively.
public struct NTFSLocalDeviceFacts {
    public var bsdName: String
    public var volumeKind: String
    public var mediaContent: String
    public var deviceProtocol: String
    public var isInternal: Bool
    public var isWhole: Bool
    public var isLeaf: Bool
    public var isWritable: Bool
    public var isNetwork: Bool
    public var mountPoint: String

    public init(bsdName: String, volumeKind: String, mediaContent: String,
                deviceProtocol: String = "USB",
                isInternal: Bool, isWhole: Bool, isLeaf: Bool, isWritable: Bool,
                isNetwork: Bool, mountPoint: String) {
        self.bsdName = bsdName
        self.volumeKind = volumeKind
        self.mediaContent = mediaContent
        self.deviceProtocol = deviceProtocol
        self.isInternal = isInternal
        self.isWhole = isWhole
        self.isLeaf = isLeaf
        self.isWritable = isWritable
        self.isNetwork = isNetwork
        self.mountPoint = mountPoint
    }
}

public enum NTFSLocalDevicePolicy {
    /// True when the device is an external, writable, local NTFS partition slice.
    /// Deliberately ignores the mount point: callers decide what mount state they accept.
    public static func isEligibleExternalNTFSSlice(_ facts: NTFSLocalDeviceFacts) -> Bool {
        let slicePattern = #"^disk[0-9]+s[0-9]+$"#
        guard let range = facts.bsdName.range(of: slicePattern, options: .regularExpression),
              range == facts.bsdName.startIndex..<facts.bsdName.endIndex,
              !facts.isInternal, !facts.isWhole, facts.isLeaf,
              facts.isWritable, !facts.isNetwork else { return false }
        let deviceProtocol = facts.deviceProtocol.lowercased()
        guard !deviceProtocol.isEmpty,
              !deviceProtocol.contains("disk image"),
              !deviceProtocol.contains("virtual") else { return false }
        return facts.volumeKind.lowercased() == "ntfs" || facts.mediaContent == "Windows_NTFS"
    }

    /// Accepts a slice that is already mounted at `expectedMountPoint`.
    public static func accepts(_ facts: NTFSLocalDeviceFacts,
                               expectedBSDName: String,
                               expectedMountPoint: String) -> Bool {
        facts.bsdName == expectedBSDName
            && facts.mountPoint == expectedMountPoint
            && isEligibleExternalNTFSSlice(facts)
    }

    /// Accepts a slice the system has not mounted (the intercepted case).
    public static func acceptsUnmounted(_ facts: NTFSLocalDeviceFacts,
                                        expectedBSDName: String) -> Bool {
        facts.bsdName == expectedBSDName
            && facts.mountPoint.isEmpty
            && isEligibleExternalNTFSSlice(facts)
    }
}
