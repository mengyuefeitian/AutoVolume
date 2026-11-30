import Darwin
import DiskArbitration
import Foundation
import AutoVolumeShared
import Security

/// Bind authorization to the socket peer's *running code*, not its mutable
/// pathname. The Security framework's guest lookup consumes the audit token.
func isSignedNTFSAgentPeer(socket: Int32) -> Bool {
    var token = audit_token_t()
    var tokenSize = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
          tokenSize == MemoryLayout<audit_token_t>.size else { return false }
    let auditData = withUnsafeBytes(of: &token) { Data($0) }
    let attributes = [kSecGuestAttributeAudit as String: auditData] as CFDictionary
    var peer: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &peer) == errSecSuccess,
          let peer, SecCodeCheckValidity(peer, SecCSFlags(), nil) == errSecSuccess else { return false }
    var own: SecCode?
    guard SecCodeCopySelf(SecCSFlags(), &own) == errSecSuccess,
          let own, SecCodeCheckValidity(own, SecCSFlags(), nil) == errSecSuccess else { return false }
    var peerInfo: CFDictionary?
    var ownInfo: CFDictionary?
    var peerStatic: SecStaticCode?
    var ownStatic: SecStaticCode?
    guard SecCodeCopyStaticCode(peer, SecCSFlags(), &peerStatic) == errSecSuccess,
          SecCodeCopyStaticCode(own, SecCSFlags(), &ownStatic) == errSecSuccess,
          let peerStatic, let ownStatic,
          SecCodeCopySigningInformation(peerStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &peerInfo) == errSecSuccess,
          SecCodeCopySigningInformation(ownStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &ownInfo) == errSecSuccess,
          let peerInfo = peerInfo as? [String: Any],
          let ownInfo = ownInfo as? [String: Any],
          peerInfo[kSecCodeInfoIdentifier as String] as? String == "NetDiskMountAgent",
          let flags = (peerInfo[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value,
          flags & 0x10000 != 0, // CS_RUNTIME (Security/CSCommon.h)
          let peerCertificate = (peerInfo[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
          let ownCertificate = (ownInfo[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first else { return false }
    return SecCertificateCopyData(peerCertificate) as Data == SecCertificateCopyData(ownCertificate) as Data
}

struct NTFSLocalSnapshot: Equatable {
    let facts: NTFSLocalDeviceFacts
    let major: Int
    let minor: Int
    let mediaSize: Int64
    let devicePath: String
    let mediaUUID: String
    let mediaRegistryID: UInt64

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.facts.bsdName == rhs.facts.bsdName &&
        lhs.facts.volumeKind == rhs.facts.volumeKind &&
        lhs.facts.mediaContent == rhs.facts.mediaContent &&
        lhs.facts.deviceProtocol == rhs.facts.deviceProtocol &&
        lhs.facts.isInternal == rhs.facts.isInternal &&
        lhs.facts.isWhole == rhs.facts.isWhole &&
        lhs.facts.isLeaf == rhs.facts.isLeaf &&
        lhs.facts.isWritable == rhs.facts.isWritable &&
        lhs.facts.isNetwork == rhs.facts.isNetwork &&
        lhs.major == rhs.major && lhs.minor == rhs.minor &&
        lhs.mediaSize == rhs.mediaSize && lhs.devicePath == rhs.devicePath &&
        lhs.mediaUUID == rhs.mediaUUID &&
        lhs.mediaRegistryID == rhs.mediaRegistryID
    }
}

func localSnapshot(bsdName: String) -> NTFSLocalSnapshot? {
    guard let session = DASessionCreate(kCFAllocatorDefault),
          let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
          let description = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
    func string(_ key: CFString) -> String { description[key as String] as? String ?? "" }
    func bool(_ key: CFString) -> Bool? { description[key as String] as? Bool }
    func number(_ key: CFString) -> Int64? { (description[key as String] as? NSNumber)?.int64Value }
    guard let mediaRegistryID = NTFSPhysicalIdentity.registryID(for: bsdName),
          let internalDevice = bool(kDADiskDescriptionDeviceInternalKey),
          let whole = bool(kDADiskDescriptionMediaWholeKey),
          let leaf = bool(kDADiskDescriptionMediaLeafKey),
          let writable = bool(kDADiskDescriptionMediaWritableKey),
          let network = bool(kDADiskDescriptionVolumeNetworkKey),
          let major = number(kDADiskDescriptionMediaBSDMajorKey),
          let minor = number(kDADiskDescriptionMediaBSDMinorKey),
          let size = number(kDADiskDescriptionMediaSizeKey) else { return nil }
    let mountedPath = (description[kDADiskDescriptionVolumePathKey as String] as? URL)?.path ?? ""
    let facts = NTFSLocalDeviceFacts(
        bsdName: bsdName,
        volumeKind: string(kDADiskDescriptionVolumeKindKey),
        mediaContent: string(kDADiskDescriptionMediaContentKey),
        deviceProtocol: string(kDADiskDescriptionDeviceProtocolKey),
        isInternal: internalDevice,
        isWhole: whole,
        isLeaf: leaf,
        isWritable: writable,
        isNetwork: network,
        mountPoint: mountedPath
    )
    return NTFSLocalSnapshot(
        facts: facts, major: Int(major), minor: Int(minor), mediaSize: size,
        devicePath: string(kDADiskDescriptionDevicePathKey),
        mediaUUID: String(describing: description[kDADiskDescriptionMediaUUIDKey as String] ?? ""),
        mediaRegistryID: mediaRegistryID
    )
}

/// Opens only the validated external NTFS slice; the caller must close the FD.
/// The device is re-identified after unmount and again after opening so a reused
/// BSD name cannot silently redirect a mount to another disk.
func prepareLocalNTFSDescriptor(devicePath: String, mountPoint: String, userID: uid_t,
                                expectedMediaRegistryID: UInt64,
                                commandRunner: CommandRunner) throws -> Int32 {
    let bsdName = String(devicePath.dropFirst("/dev/".count))
    guard let before = localSnapshot(bsdName: bsdName),
          before.mediaRegistryID == expectedMediaRegistryID,
          NTFSLocalDevicePolicy.accepts(before.facts, expectedBSDName: bsdName,
                                        expectedMountPoint: mountPoint) else {
        throw NSError(domain: "NetDiskMount.NTFS", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Not an external mounted NTFS partition"])
    }
    let unmount = try commandRunner.run(CommandPlan(executable: "/usr/sbin/diskutil",
                                                     arguments: ["unmount", devicePath]))
    guard unmount.exitCode == 0, !isStillAMountPoint(mountPoint) else {
        throw NSError(domain: "NetDiskMount.NTFS", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Could not unmount the system NTFS volume"])
    }
    var after: NTFSLocalSnapshot?
    for _ in 0..<20 {
        if let candidate = localSnapshot(bsdName: bsdName),
           before == candidate, candidate.facts.mountPoint.isEmpty {
            after = candidate
            break
        }
        usleep(100_000)
    }
    guard after != nil else {
        throw NSError(domain: "NetDiskMount.NTFS", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "NTFS device changed during preparation"])
    }

    // The raw character device rejects some unaligned NTFS metadata reads.
    // The block device supplies the same partition through buffered I/O.
    let partitionPath = "/dev/" + bsdName
    var node = stat()
    guard lstat(partitionPath, &node) == 0,
          (node.st_mode & mode_t(S_IFMT)) == mode_t(S_IFBLK) else {
        throw NSError(domain: "NetDiskMount.NTFS", code: 4,
                      userInfo: [NSLocalizedDescriptionKey: "Raw NTFS device is unavailable"])
    }
    let fd = open(partitionPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
        throw NSError(domain: "NetDiskMount.NTFS", code: 5,
                      userInfo: [NSLocalizedDescriptionKey: "Could not open raw NTFS device (errno \(errno))"])
    }
    do {
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_rdev == node.st_rdev,
              opened.st_ino == node.st_ino,
              let final = localSnapshot(bsdName: bsdName), final == before,
              final.facts.mountPoint.isEmpty else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "NTFS device identity changed after opening"])
        }
        if lstat(mountPoint, &node) != 0 {
            guard errno == ENOENT, mkdir(mountPoint, 0o700) == 0,
                  lstat(mountPoint, &node) == 0 else {
                throw NSError(domain: "NetDiskMount.NTFS", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "Could not prepare NTFS mount folder"])
            }
        } else {
            guard (node.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                throw NSError(domain: "NetDiskMount.NTFS", code: 8,
                              userInfo: [NSLocalizedDescriptionKey: "NTFS mount folder is not a directory"])
            }
        }
        let directoryFD = open(mountPoint, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "Could not open NTFS mount folder safely"])
        }
        defer { close(directoryFD) }
        var checkedDirectory = stat()
        guard let account = getpwuid(userID),
              fstat(directoryFD, &checkedDirectory) == 0,
              checkedDirectory.st_dev == node.st_dev,
              checkedDirectory.st_ino == node.st_ino,
              (checkedDirectory.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              fchown(directoryFD, userID, account.pointee.pw_gid) == 0,
              fchmod(directoryFD, 0o700) == 0 else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Could not grant access to NTFS mount folder"])
        }
        return fd
    } catch {
        close(fd)
        throw error
    }
}
