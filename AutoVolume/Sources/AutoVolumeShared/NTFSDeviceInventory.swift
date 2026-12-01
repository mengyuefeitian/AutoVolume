import Foundation
import Darwin

/// A live snapshot of an attached external NTFS partition, including disks that
/// macOS has not mounted. A saved mount record alone cannot provide this view.
public struct NTFSDevice: Identifiable, Equatable {
    public var id: String { bsdName }
    public let bsdName: String
    public let name: String
    public let capacityBytes: Int64
    public let connection: String
    public let mountPoint: String?
    public let isWritable: Bool
    public let usedBytes: Int64?
    /// FUSE-T's NFS source has no backing-disk identity. A saved record may
    /// indicate activity, but cannot prove that this partition owns that mount.
    public let mountStateUnknown: Bool
}

public enum NTFSDeviceInventory {
    public static func hasUnverifiableFUSETRecord(_ record: NTFSVolume?, bsdName: String, mountPoint: String?) -> Bool {
        guard mountPoint == nil, let record else { return false }
        return record.backend == .fuseT && record.bsdName == bsdName
    }

    /// `diskutil list -plist external physical` limits discovery to physical
    /// external media. Parse the resulting XML independently of the subprocess
    /// so fixtures can cover unmounted and mixed-format devices.
    public static func parseList(_ data: Data, info: (String) -> [String: Any]?) -> [NTFSDevice] {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let disks = plist["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }
        return disks.flatMap { disk -> [NTFSDevice] in
            guard let partitions = disk["Partitions"] as? [[String: Any]] else { return [] }
            return partitions.compactMap { partition -> NTFSDevice? in
                guard (partition["Content"] as? String)?.lowercased() == "windows_ntfs",
                      let bsd = partition["DeviceIdentifier"] as? String,
                      bsd.range(of: #"^disk[0-9]+s[0-9]+$"#, options: .regularExpression) != nil else { return nil }
                let detail = info(bsd) ?? [:]
                let name = (partition["VolumeName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (detail["VolumeName"] as? String) ?? bsd
                let size = (partition["Size"] as? NSNumber)?.int64Value ?? 0
                let path = (detail["MountPoint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return NTFSDevice(
                    bsdName: bsd, name: name, capacityBytes: size,
                    connection: (detail["BusProtocol"] as? String) ?? "—",
                    mountPoint: path,
                    isWritable: path != nil && (detail["WritableVolume"] as? Bool == true),
                    usedBytes: nil, mountStateUnknown: false
                )
            }
        }
    }

    /// Run off the main actor: diskutil can pause while a device is failing.
    public static func discover(mountedRecords: [NTFSVolume] = []) -> [NTFSDevice] {
        guard let listing = TimedCommand.run(executable: "/usr/sbin/diskutil", arguments: ["list", "-plist", "external", "physical"], timeout: 8),
              listing.exitCode == 0 else { return [] }
        let devices = parseList(Data(listing.stdout.utf8)) { bsd in
            guard let result = TimedCommand.run(executable: "/usr/sbin/diskutil", arguments: ["info", "-plist", bsd], timeout: 5),
                  result.exitCode == 0 else { return nil }
            return try? PropertyListSerialization.propertyList(from: Data(result.stdout.utf8), format: nil) as? [String: Any]
        }
        return devices.map { device in
            let owned = mountedRecords.first { $0.bsdName == device.bsdName }
            let registryID = NTFSPhysicalIdentity.registryID(for: device.bsdName)
            let ownedPath = owned.flatMap { record -> String? in
                guard record.backend == .macFUSELocal,
                      let source = record.mountSource,
                      NTFSLocalMountRunner.localMountSource(at: record.mountPoint, ownedBy: getuid()) == source,
                      registryID == record.mediaRegistryID else { return nil }
                return record.mountPoint
            }
            let mountPoint = ownedPath ?? device.mountPoint
            var usedBytes: Int64?
            if let mountPoint,
               let usage = TimedCommand.run(executable: "/bin/df", arguments: ["-kP", mountPoint], timeout: 3),
               usage.exitCode == 0,
               let line = usage.stdout.split(separator: "\n").last {
                let columns = line.split(whereSeparator: \.isWhitespace)
                if columns.count >= 4, let blocks = Int64(columns[2]) { usedBytes = blocks * 1024 }
            }
            return NTFSDevice(bsdName: device.bsdName, name: device.name,
                capacityBytes: device.capacityBytes, connection: device.connection,
                mountPoint: mountPoint, isWritable: ownedPath != nil || device.isWritable,
                usedBytes: usedBytes,
                mountStateUnknown: hasUnverifiableFUSETRecord(owned, bsdName: device.bsdName, mountPoint: mountPoint))
        }
    }
}
