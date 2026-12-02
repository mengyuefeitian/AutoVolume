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
///
/// `deviceIsMounted == false` is the intercepted path: the Agent refused the
/// system's mount, so the disk must already be unmounted and is never unmounted
/// here, and the mount folder must not be a mount point and must be empty.
func prepareLocalNTFSDescriptor(devicePath: String, mountPoint: String, userID: uid_t,
                                expectedMediaRegistryID: UInt64,
                                commandRunner: CommandRunner,
                                deviceIsMounted: Bool) throws -> Int32 {
    let bsdName = String(devicePath.dropFirst("/dev/".count))
    guard let before = localSnapshot(bsdName: bsdName),
          before.mediaRegistryID == expectedMediaRegistryID else {
        throw NSError(domain: "NetDiskMount.NTFS", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Not an external mounted NTFS partition"])
    }
    if deviceIsMounted {
        guard NTFSLocalDevicePolicy.accepts(before.facts, expectedBSDName: bsdName,
                                            expectedMountPoint: mountPoint) else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Not an external mounted NTFS partition"])
        }
        try unmountSystemNTFSVolume(devicePath: devicePath, mountPoint: mountPoint,
                                    bsdName: bsdName, before: before, commandRunner: commandRunner)
    } else {
        guard NTFSLocalDevicePolicy.acceptsUnmounted(before.facts, expectedBSDName: bsdName) else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Not an external unmounted NTFS partition"])
        }
        guard NTFSHelperRequestValidator.directChildNameUnderVolumes(mountPoint) != nil else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: "NTFS mount folder must be directly under /Volumes"])
        }
        guard !isStillAMountPoint(mountPoint) else {
            throw NSError(domain: "NetDiskMount.NTFS", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "NTFS mount folder is already a mount point"])
        }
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
        let directoryFD = try deviceIsMounted
            ? openMountFolderByPath(mountPoint)
            : openInterceptedMountFolder(mountPoint)
        defer { close(directoryFD) }
        guard let account = getpwuid(userID),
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

/// Runs `diskutil unmount` on the system's mount and waits until the same
/// device reports no mount point.
private func unmountSystemNTFSVolume(devicePath: String, mountPoint: String, bsdName: String,
                                     before: NTFSLocalSnapshot,
                                     commandRunner: CommandRunner) throws {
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
}

/// The mounted-disk path's folder handling, unchanged: the folder is the
/// system's own former mount point, created if `diskutil` removed it.
/// Returns a verified directory FD the caller must close.
private func openMountFolderByPath(_ mountPoint: String) throws -> Int32 {
    var node = stat()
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
    var checkedDirectory = stat()
    guard fstat(directoryFD, &checkedDirectory) == 0,
          checkedDirectory.st_dev == node.st_dev,
          checkedDirectory.st_ino == node.st_ino,
          (checkedDirectory.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
        close(directoryFD)
        throw NSError(domain: "NetDiskMount.NTFS", code: 10,
                      userInfo: [NSLocalizedDescriptionKey: "Could not grant access to NTFS mount folder"])
    }
    return directoryFD
}

/// The intercepted path's folder handling. Every step is relative to an FD for
/// `/Volumes` itself, with a single-component name, so no path component can be
/// swapped for a symlink. The opened folder must sit on the same device as
/// `/Volumes` (a mount root would not) and must be empty. Returns a verified
/// directory FD the caller must close.
private func openInterceptedMountFolder(_ mountPoint: String) throws -> Int32 {
    func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "NetDiskMount.NTFS", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
    guard let name = NTFSHelperRequestValidator.directChildNameUnderVolumes(mountPoint) else {
        throw failure(14, "NTFS mount folder must be directly under /Volumes")
    }
    let volumesFD = open("/Volumes", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard volumesFD >= 0 else { throw failure(7, "Could not prepare NTFS mount folder") }
    defer { close(volumesFD) }
    var volumes = stat()
    guard fstat(volumesFD, &volumes) == 0 else { throw failure(7, "Could not prepare NTFS mount folder") }

    var node = stat()
    if fstatat(volumesFD, name, &node, AT_SYMLINK_NOFOLLOW) != 0 {
        guard errno == ENOENT, mkdirat(volumesFD, name, 0o700) == 0,
              fstatat(volumesFD, name, &node, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw failure(7, "Could not prepare NTFS mount folder")
        }
    }
    guard (node.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
        throw failure(8, "NTFS mount folder is not a directory")
    }
    let directoryFD = openat(volumesFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directoryFD >= 0 else { throw failure(9, "Could not open NTFS mount folder safely") }
    do {
        var checkedDirectory = stat()
        guard fstat(directoryFD, &checkedDirectory) == 0,
              checkedDirectory.st_dev == node.st_dev,
              checkedDirectory.st_ino == node.st_ino,
              (checkedDirectory.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw failure(10, "Could not grant access to NTFS mount folder")
        }
        // A volume mounted on the folder shows its root here, on another device.
        guard checkedDirectory.st_dev == volumes.st_dev else {
            throw failure(12, "NTFS mount folder is already a mount point")
        }
        // Checked on the verified FD (not by path) and before the folder is handed
        // to the user, so a pre-existing folder with content is never chowned.
        guard try isEmptyDirectory(directoryFD) else {
            throw failure(11, "NTFS mount folder is not empty")
        }
        return directoryFD
    } catch {
        close(directoryFD)
        throw error
    }
}

/// Reads the directory through a close-on-exec duplicate of `directoryFD`, so the
/// check applies to the already-verified directory and not to whatever the path
/// names now. A read failure throws (code 13) rather than counting as empty.
private func isEmptyDirectory(_ directoryFD: Int32) throws -> Bool {
    let readError = NSError(domain: "NetDiskMount.NTFS", code: 13,
                            userInfo: [NSLocalizedDescriptionKey: "Could not read NTFS mount folder"])
    let duplicate = fcntl(directoryFD, F_DUPFD_CLOEXEC, 0)
    guard duplicate >= 0 else { throw readError }
    guard let directory = fdopendir(duplicate) else {
        close(duplicate)
        throw readError
    }
    defer { closedir(directory) }
    rewinddir(directory)
    while true {
        errno = 0
        guard let entry = readdir(directory) else {
            guard errno == 0 else { throw readError }
            return true
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
            String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name != "." && name != ".." { return false }
    }
}
