import Darwin
import Foundation

public enum NTFSLocalMountRunner {
    public static let unkillableDriverMessage = "Local NTFS driver could not be stopped"
    public static let unconfirmedMountMessage = "Local NTFS driver state is unconfirmed"
    public static let timedOutDriverMessage = "Local NTFS driver timed out"
    public static func arguments(mountPoint: String, volumeName: String) -> [String] {
        let safeName = volumeName.replacingOccurrences(of: ",", with: "_")
        return ["/dev/fd/3", mountPoint, "-olocal", "-obackend=fskit",
                "-oauto_xattr", "-ostreams_interface=openxattr",
                "-onosuid", "-onoexec", "-ovolname=\(safeName)"]
    }

    /// Starts the FSKit file system from the logged-in user's Agent, with only
    /// descriptor 3 inherited. The caller retains and closes its descriptor.
    public static func mount(descriptor: Int32, executable: String,
                             mountPoint: String, volumeName: String,
                             verifySignature: Bool = true) -> NTFSHelperResponse {
        if verifySignature && !isSignedByCurrentAgent(executable) {
            return NTFSHelperResponse(success: false, message: "Local NTFS driver signature is invalid")
        }
        let inherited = fcntl(descriptor, F_DUPFD_CLOEXEC, 10)
        guard inherited >= 0 else {
            return NTFSHelperResponse(success: false, message: "Could not duplicate NTFS device descriptor")
        }
        defer { close(inherited) }
        var errorPipe: [Int32] = [0, 0]
        guard errorPipe.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
            return NTFSHelperResponse(success: false, message: "Could not capture local NTFS driver errors")
        }
        let errorRead = errorPipe[0]
        let errorWrite = errorPipe[1]
        defer { close(errorRead) }
        var writeOpen = true
        defer { if writeOpen { close(errorWrite) } }
        _ = fcntl(errorRead, F_SETFL, fcntl(errorRead, F_GETFL) | O_NONBLOCK)
        var driverError: [UInt8] = []
        func drainDriverError() {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(errorRead, $0.baseAddress, $0.count) }
                if count > 0 {
                    let available = max(0, 8192 - driverError.count)
                    driverError.append(contentsOf: buffer.prefix(min(available, count)))
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        func failure(_ message: String, exitCode: Int32? = nil) -> NTFSHelperResponse {
            drainDriverError()
            let details = String(decoding: driverError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isHibernated = exitCode.map {
                NTFSMountFailureClassifier.classify(exitCode: $0, stderr: details) == .hibernated
            }
            return NTFSHelperResponse(success: false,
                                      message: details.isEmpty ? message : "\(message): \(details)",
                                      isHibernated: isHibernated)
        }
        var actions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            return NTFSHelperResponse(success: false, message: "Could not prepare NTFS process")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_adddup2(&actions, errorWrite, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, errorRead) == 0,
              posix_spawn_file_actions_addclose(&actions, errorWrite) == 0,
              posix_spawn_file_actions_adddup2(&actions, inherited, 3) == 0,
              posix_spawn_file_actions_addclose(&actions, inherited) == 0 else {
            return NTFSHelperResponse(success: false, message: "Could not transfer NTFS device descriptor")
        }

        let strings = [executable] + arguments(mountPoint: mountPoint, volumeName: volumeName)
        var argv = strings.map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv { if let pointer { free(pointer) } } }
        // This driver must disable library validation to load macFUSE's vendor
        // library. Do not inherit DYLD_* or other caller-controlled loader vars
        // while handing it a writable raw-disk descriptor.
        let environmentStrings: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin",
                                            "HOME=\(NSHomeDirectory())", "USER=\(NSUserName())"]
        var environment: [UnsafeMutablePointer<CChar>?] = environmentStrings.map { value in
            value.withCString { strdup($0) }
        }
        environment.append(nil)
        defer { for pointer in environment { if let pointer { free(pointer) } } }
        var pid: pid_t = 0
        let spawnError = argv.withUnsafeMutableBufferPointer { buffer in
            environment.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(&pid, executable, &actions, nil, buffer.baseAddress, envBuffer.baseAddress)
            }
        }
        close(errorWrite)
        writeOpen = false
        guard spawnError == 0 else {
            return NTFSHelperResponse(success: false, message: "Could not start local NTFS driver (\(spawnError))")
        }

        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(20)
        var didExit = false
        while Date() < deadline {
            drainDriverError()
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                let exitedNormally = (status & 0x7f) == 0
                let exitCode = (status >> 8) & 0xff
                guard exitedNormally, exitCode == 0 else {
                    return failure("Local NTFS driver exited with status \(status)",
                                   exitCode: exitedNormally ? exitCode : nil)
                }
                didExit = true
                break
            }
            if result < 0 {
                if errno == EINTR { continue }
                return failure(unconfirmedMountMessage)
            }
            usleep(100_000)
        }
        if !didExit {
            kill(pid, SIGTERM)
            let terminateDeadline = Date().addingTimeInterval(2)
            while Date() < terminateDeadline {
                if waitpid(pid, &status, WNOHANG) == pid { didExit = true; break }
                usleep(100_000)
            }
            if !didExit {
                kill(pid, SIGKILL)
                let killDeadline = Date().addingTimeInterval(2)
                while Date() < killDeadline {
                    if waitpid(pid, &status, WNOHANG) == pid { didExit = true; break }
                    usleep(100_000)
                }
            }
            if !didExit {
                return failure(unkillableDriverMessage)
            }
            return failure(timedOutDriverMessage)
        }
        for _ in 0..<50 {
            if var mounted = mountEntry(at: mountPoint) {
                let kind = withUnsafeBytes(of: &mounted.f_fstypename) {
                    String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
                }
                if kind == "macfuse", mounted.f_flags & UInt32(MNT_LOCAL) != 0,
                   let source = localMountSource(at: mountPoint, ownedBy: getuid()) {
                    guard mounted.f_flags & UInt32(MNT_RDONLY) == 0 else {
                        return NTFSHelperResponse(success: false, message: "Local NTFS volume mounted read-only")
                    }
                    return NTFSHelperResponse(success: true, mountSource: source)
                }
            }
            usleep(200_000)
        }
        return failure(unconfirmedMountMessage)
    }

    public static func isLocalFSKitMount(at mountPoint: String) -> Bool {
        guard var mounted = mountEntry(at: mountPoint) else { return false }
        let kind = withUnsafeBytes(of: &mounted.f_fstypename) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        return kind == "macfuse" && mounted.f_flags & UInt32(MNT_LOCAL) != 0
    }

    public static func localMountSource(at mountPoint: String, ownedBy userID: uid_t) -> String? {
        guard var mounted = mountEntry(at: mountPoint) else { return nil }
        let kind = withUnsafeBytes(of: mounted.f_fstypename) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        guard kind == "macfuse", mounted.f_flags & UInt32(MNT_LOCAL) != 0,
              mounted.f_owner == userID else { return nil }
        let source = withUnsafeBytes(of: mounted.f_mntfromname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        guard source.range(of: #"^/dev/disk[0-9]+s[0-9]+$"#,
                           options: .regularExpression) != nil else { return nil }
        return source
    }

    /// MNT_NOWAIT reads cached kernel mount information without asking an
    /// unplugged FUSE volume to answer a statfs request.
    public static func mountEntry(at mountPoint: String) -> statfs? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count >= 0 else { return nil }
        let empty = statfs()
        var entries = Array(repeating: empty, count: Int(count) + 8)
        let actual = entries.withUnsafeMutableBufferPointer { buffer in
            getfsstat(buffer.baseAddress, Int32(buffer.count * MemoryLayout<statfs>.size), MNT_NOWAIT)
        }
        guard actual >= 0 else { return nil }
        let wanted = comparableMountPoint(mountPoint)
        return entries.prefix(Int(actual)).first { candidate in
            var entry = candidate
            let point = withUnsafeBytes(of: entry.f_mntonname) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
            return comparableMountPoint(point) == wanted
        }
    }

    private static func comparableMountPoint(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).path
    }

    private static func isSignedByCurrentAgent(_ executable: String) -> Bool {
        guard executable == NTFSDriverPaths.localNTFS3GPath,
              isRootOwnedSafeFile(executable),
              isRootOwnedSafeFile(NTFSDriverPaths.localNTFS3GDylibPath),
              isRootOwnedSafeDirectory("/Library/PrivilegedHelperTools"),
              isRootOwnedSafeDirectory(NTFSDriverPaths.installDirectory),
              isRootOwnedSafeDirectory(NTFSDriverPaths.localInstallDirectory) else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(getpid(), &path, UInt32(path.count)) > 0 else { return false }
        let verifier = ProcessCommandRunner(timeout: 5)
        let ownSignature = try? verifier.run(CommandPlan(
            executable: "/usr/bin/codesign",
            arguments: ["--display", "--requirements", "-", String(cString: path)]))
        let signatureText = (ownSignature?.stdout ?? "") + (ownSignature?.stderr ?? "")
        guard let ownSignature, ownSignature.exitCode == 0,
              let start = signatureText.range(of: "certificate leaf = H\"")?.upperBound else { return false }
        guard let end = signatureText[start...].firstIndex(of: "\"") else { return false }
        let fingerprint = String(signatureText[start..<end])
        guard fingerprint.count == 40, fingerprint.allSatisfy({ $0.isHexDigit }) else { return false }
        let requirement = "=identifier \"ntfs-3g\" and certificate leaf = H\"\(fingerprint)\""
        let verified = try? verifier.run(CommandPlan(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "-R", requirement, executable]))
        guard verified?.exitCode == 0 else { return false }
        let details = try? verifier.run(CommandPlan(
            executable: "/usr/bin/codesign",
            arguments: ["--display", "--verbose=2", executable]))
        return details?.exitCode == 0 &&
            ((details?.stderr.contains("(runtime)") == true) || (details?.stdout.contains("(runtime)") == true))
    }

    private static func isRootOwnedSafeFile(_ path: String) -> Bool {
        var file = stat()
        return lstat(path, &file) == 0 &&
            (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) &&
            file.st_uid == 0 && file.st_mode & 0o022 == 0
    }

    private static func isRootOwnedSafeDirectory(_ path: String) -> Bool {
        var directory = stat()
        return lstat(path, &directory) == 0 &&
            (directory.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) &&
            directory.st_uid == 0 && directory.st_mode & 0o022 == 0
    }
}
