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
    public static func accepts(_ facts: NTFSLocalDeviceFacts,
                               expectedBSDName: String,
                               expectedMountPoint: String) -> Bool {
        let slicePattern = #"^disk[0-9]+s[0-9]+$"#
        guard facts.bsdName == expectedBSDName,
              let range = facts.bsdName.range(of: slicePattern, options: .regularExpression),
              range == facts.bsdName.startIndex..<facts.bsdName.endIndex,
              facts.mountPoint == expectedMountPoint,
              !facts.isInternal, !facts.isWhole, facts.isLeaf,
              facts.isWritable, !facts.isNetwork else { return false }
        let deviceProtocol = facts.deviceProtocol.lowercased()
        guard !deviceProtocol.isEmpty,
              !deviceProtocol.contains("disk image"),
              !deviceProtocol.contains("virtual") else { return false }
        return facts.volumeKind.lowercased() == "ntfs" || facts.mediaContent == "Windows_NTFS"
    }
}
