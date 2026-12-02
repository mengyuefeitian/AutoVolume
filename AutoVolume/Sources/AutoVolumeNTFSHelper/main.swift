import Foundation
import Darwin
import SystemConfiguration
import AutoVolumeShared

/// Minimal audit-trail logging. Matches the simplicity of this project's existing
/// logging (plain `fputs` to stderr, no logging dependency). `stderr` is redirected
/// to a durable log file via `StandardErrorPath` in the LaunchDaemon plist.
func log(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("[\(timestamp)] NTFSPrivilegedHelper: \(message)\n", stderr)
}

// Writing to a socket whose peer has already closed its end raises SIGPIPE, whose
// default disposition terminates the process. Ignore it so `write()` instead
// reports the failure via its return value/errno, keeping the daemon alive.
signal(SIGPIPE, SIG_IGN)

let socketPath = NTFSHelperSocket.path
unlink(socketPath)

let serverSocket = socket(AF_UNIX, SOCK_STREAM, 0)
guard serverSocket >= 0 else {
    fputs("NTFSPrivilegedHelper: failed to create socket (errno \(errno))\n", stderr)
    exit(1)
}

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8CString)
withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
    let buffer = rawBuffer.bindMemory(to: CChar.self)
    for index in 0..<min(pathBytes.count, buffer.count) {
        buffer[index] = pathBytes[index]
    }
}

let addrSize = socklen_t(MemoryLayout<sockaddr_un>.size)
let bindResult = withUnsafePointer(to: &addr) { pointer -> Int32 in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
        bind(serverSocket, sockaddrPointer, addrSize)
    }
}
guard bindResult == 0 else {
    fputs("NTFSPrivilegedHelper: bind failed (errno \(errno))\n", stderr)
    exit(1)
}
chmod(socketPath, 0o666)
guard listen(serverSocket, 8) == 0 else {
    fputs("NTFSPrivilegedHelper: listen failed (errno \(errno))\n", stderr)
    exit(1)
}
log("listening on \(socketPath)")

let mountPlanner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)
let commandRunner = ProcessCommandRunner(timeout: 30)
/// Short, separate bound for the quit-time busy check: the client waits at most
/// 60 seconds for any reply, and an lsof that cannot finish means "not confirmed idle".
let openFilesRunner = ProcessCommandRunner(timeout: 4)

// Tracks every mount point currently served by our ntfs-3g processes so the `log stream`
// subprocess below (started after the first successful mount) can be stopped once the
// last one is unmounted, instead of leaking a stream process forever.
var mountedNTFSMountPoints: Set<String> = []
var ntfsLogStreamProcess: Process?

/// ntfs-3g daemonizes after a successful mount, so its own runtime I/O errors (e.g. a
/// failed copy) never reach this helper's stdout/stderr — they only go to the unified
/// log, tagged with the ntfs-3g process name. The same is true of FUSE-T's user-space
/// NFS server, which ntfs-3g itself talks to. Streaming both into this helper's stderr
/// (already redirected to /var/log/com.autovolume.ntfshelper.log, rotated by newsyslog)
/// means a `diagnostics export` on the user's machine captures them without anyone
/// needing to run Console.app.
///
/// The predicate below could not be verified against a live FUSE-T NFS server process in
/// this environment (no NTFS disk was available to mount), so it intentionally casts a
/// wider net than "go-nfsv4" alone: ntfs-3g plus anything with "fuse" or "nfs" in its
/// process name.
let ntfsLogStreamPredicate = #"process == "ntfs-3g" OR process CONTAINS[c] "fuse" OR process CONTAINS[c] "nfs""#

/// True if `path` is still an actual mount point for something (any filesystem), false
/// if the path is gone entirely or is no longer where anything is mounted. Used because
/// `diskutil unmount` reliably fails once the underlying device has already vanished
/// (e.g. a physical eject that beat the agent's unmount request there), which must not
/// be treated as "the unmount failed, leave it tracked forever".
func isStillAMountPoint(_ path: String) -> Bool {
    NTFSLocalMountRunner.mountEntry(at: path) != nil
}

/// Only a mount created by this helper may receive the forced-unmount fallback.
/// A path under /Volumes alone is not proof of ownership.
func isOurFUSETMountPoint(_ path: String) -> Bool {
    mountedNTFSMountPoints.contains(path) && isFUSETMountByStatfs(path)
}

/// statfs-only FUSE-T ownership check. It survives a helper restart (unlike
/// `mountedNTFSMountPoints`), so the quit-time actions use it. It must never gate
/// a forced unmount on its own.
func isFUSETMountByStatfs(_ path: String) -> Bool {
    guard var mounted = NTFSLocalMountRunner.mountEntry(at: path) else { return false }
    let source = withUnsafeBytes(of: mounted.f_mntfromname) {
        String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
    }
    let fileSystem = withUnsafeBytes(of: mounted.f_fstypename) {
        String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
    }
    return NTFSMountPlanner.isOurFUSETMount(fileSystem: fileSystem, source: source)
}

func isOwnedLocalFSKitMountPoint(_ path: String, userID: uid_t, source: String) -> Bool {
    guard var mounted = NTFSLocalMountRunner.mountEntry(at: path) else { return false }
    let kind = withUnsafeBytes(of: mounted.f_fstypename) {
        String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
    }
    let mountedSource = withUnsafeBytes(of: mounted.f_mntfromname) {
        String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
    }
    return kind == "macfuse" && mountedSource == source && mounted.f_owner == userID &&
        mounted.f_flags & UInt32(MNT_LOCAL) != 0
}

/// Full Disk Access is checked by opening a raw disk device node — the exact class of
/// resource whose denial caused the real-world bug this exists to catch: `ntfs-3g` opening
/// `/dev/diskN` inside this same process got EPERM despite running as root, because TCC gates
/// raw disk access independently of Unix permissions. `/dev/rdisk0` (the boot volume's raw
/// device) always exists, so a plain open/close here — no data is read — mirrors that check
/// without needing any disk actually inserted.
func checkFullDiskAccess() -> NTFSHelperResponse {
    let probePath = "/dev/rdisk0"
    let fileDescriptor = open(probePath, O_RDONLY)
    guard fileDescriptor >= 0 else {
        let capturedErrno = errno
        let message = capturedErrno == EPERM
            ? "Full Disk Access is not granted to \(NTFSHelperSocket.daemonLabel)"
            : "failed to open \(probePath): \(String(cString: strerror(capturedErrno)))"
        return NTFSHelperResponse(success: false, message: message)
    }
    close(fileDescriptor)
    return NTFSHelperResponse(success: true)
}

func startNTFSLogStreamIfNeeded() {
    if let existing = ntfsLogStreamProcess {
        if existing.isRunning { return }
        // The stream process died on its own (e.g. killed externally); treat it as
        // stopped so a subsequent mount restarts it instead of silently doing nothing.
        ntfsLogStreamProcess = nil
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    process.arguments = ["stream", "--style", "compact", "--predicate", ntfsLogStreamPredicate]
    process.standardOutput = FileHandle.standardError
    process.standardError = FileHandle.standardError
    do {
        try process.run()
        ntfsLogStreamProcess = process
        log("started log stream for NTFS/FUSE-T processes (pid \(process.processIdentifier))")
    } catch {
        log("failed to start log stream: \(error.localizedDescription)")
    }
}

func stopNTFSLogStreamIfRunning() {
    guard let process = ntfsLogStreamProcess else { return }
    process.terminate()
    ntfsLogStreamProcess = nil
    log("stopped log stream (no NTFS volumes remain mounted)")
}

func peerUID(of fileDescriptor: Int32) -> uid_t? {
    var credential = xucred()
    var credentialSize = socklen_t(MemoryLayout<xucred>.size)
    guard getsockopt(fileDescriptor, 0, LOCAL_PEERCRED, &credential, &credentialSize) == 0 else { return nil }
    return credential.cr_uid
}

/// The UID of the currently logged-in console (GUI-session) user, or `nil` if it
/// can't be determined (e.g. no one is logged in at the console).
func consoleUserUID() -> uid_t? {
    var uid: uid_t = 0
    guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil else { return nil }
    return uid
}

/// Sets a receive/send timeout on an accepted client socket so a client that
/// connects and then sends nothing (or reads nothing) cannot wedge this
/// single-threaded daemon forever and starve every subsequent connection.
func setSocketTimeouts(_ fileDescriptor: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fileDescriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

func respond(_ response: NTFSHelperResponse, on clientSocket: Int32) {
    guard let encoded = try? NTFSHelperWireFormat.encode(response) else { return }
    encoded.withUnsafeBytes { buffer in
        _ = write(clientSocket, buffer.baseAddress, buffer.count)
    }
}

/// Defense-in-depth check on top of `NTFSHelperRequestValidator.validate(_:)`.
///
/// The validator only checks that `mountPoint` has the string *prefix* `/Volumes/` —
/// it does not canonicalize the path. `"/Volumes/../etc/passwd".hasPrefix("/Volumes/")`
/// is `true` in Swift, so a malicious or buggy caller could get a path outside
/// `/Volumes` past that check. Since this process runs as root and is the one that
/// actually acts on the path (passing it to `diskutil unmount` / `ntfs-3g` as the
/// mount point), it must not trust the validator's prefix check alone. We
/// canonicalize the path here and re-verify the *canonicalized* result is still
/// confined to `/Volumes/` before it is used for anything.
func canonicalizedMountPointUnderVolumes(_ rawMountPoint: String) -> String? {
    // `standardizedFileURL` only does lexical normalization (collapsing "..",
    // "." etc.) — it does not resolve symlinks. A symlink physically located
    // under /Volumes could still lexically stand for a path outside it, so also
    // resolve symlinks and re-check the result. (Low severity in practice: /Volumes
    // itself is root-owned 0755, so planting such a symlink already requires root —
    // but this check is cheap, so we do it anyway.)
    let standardized = URL(fileURLWithPath: rawMountPoint).standardizedFileURL.path
    guard standardized.hasPrefix("/Volumes/"), standardized != "/Volumes/" else { return nil }
    let resolved = URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
    guard resolved.hasPrefix("/Volumes/"), resolved != "/Volumes/" else { return nil }
    return standardized
}

/// Defense-in-depth check on `devicePath`: `NTFSHelperRequestValidator` only checks
/// that a mount request has a non-nil `devicePath`, it never inspects its content.
/// Since `devicePath` is fed directly to `ntfs-3g` as an argument by a root process,
/// require it to look like a BSD disk device node (`/dev/diskNsN`, optionally with
/// a trailing partition/slice suffix) before acting on it, rather than trusting an
/// arbitrary caller-supplied string.
func isPlausibleDiskDevicePath(_ devicePath: String) -> Bool {
    let pattern = #"^/dev/disk[0-9]+(s[0-9]+)?$"#
    // ICU's `$` can match immediately before a trailing line terminator rather than
    // strictly at the end of the string (e.g. "/dev/disk4\n" could satisfy a naive
    // `$`-anchored match). Not exploitable downstream today (ntfs-3g just fails on a
    // bad path), but require the match to span the *entire* string so this can't
    // silently regress if the caller/wire format ever changes.
    guard let range = devicePath.range(of: pattern, options: .regularExpression) else { return false }
    return range == devicePath.startIndex..<devicePath.endIndex
}

/// Never reports idle unless lsof confirmed it; see `NTFSHelperResponse.listOpenFiles(from:)`.
func listOpenFiles(mountPoint: String) -> NTFSHelperResponse {
    let result: CommandResult
    do {
        result = try openFilesRunner.run(mountPlanner.openFilesPlan(mountPoint: mountPoint))
    } catch {
        log("lsof for \(mountPoint) could not run: \(error.localizedDescription)")
        return NTFSHelperResponse(success: false, message: error.localizedDescription)
    }
    let response = NTFSHelperResponse.listOpenFiles(from: result)
    log("lsof \(mountPoint): exitCode=\(result.exitCode) confirmed=\(response.success) processes=\(response.busyProcesses?.count ?? -1)")
    return response
}

/// Removes a mount folder this helper created for `userID`, and nothing else. Every check is made
/// relative to an FD for `/Volumes` with a single-component name, so no path component can be
/// swapped for a symlink, and the final component is never followed:
/// - a direct child of `/Volumes` (`directChildNameUnderVolumes`),
/// - a real directory (`AT_SYMLINK_NOFOLLOW`), owned by `userID`, mode exactly 0700 (how this helper
///   creates it; FUSE-T folders are root-owned 0755 and are never touched),
/// - on the same device as `/Volumes`: a mounted volume shows its own root on another device,
/// - empty: `unlinkat(AT_REMOVEDIR)` refuses a non-empty directory or a mount point (EBUSY).
/// Never unmounts or forces anything. Returns true when the folder is gone afterwards.
@discardableResult
func removeOwnedEmptyMountFolder(_ mountPoint: String, userID: uid_t) -> Bool {
    guard let name = NTFSHelperRequestValidator.directChildNameUnderVolumes(mountPoint) else { return false }
    let volumesFD = open("/Volumes", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard volumesFD >= 0 else { return false }
    defer { close(volumesFD) }
    var volumes = stat()
    guard fstat(volumesFD, &volumes) == 0 else { return false }
    var folder = stat()
    guard fstatat(volumesFD, name, &folder, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
    guard (folder.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
          folder.st_uid == userID,
          folder.st_mode & 0o777 == 0o700,
          folder.st_dev == volumes.st_dev else {
        log("kept mount folder \(mountPoint): not an empty folder of ours")
        return false
    }
    guard unlinkat(volumesFD, name, AT_REMOVEDIR) == 0 else {
        let removeErrno = errno
        if removeErrno == ENOENT { return true }
        log("kept mount folder \(mountPoint): \(String(cString: strerror(removeErrno)))")
        return false
    }
    log("removed mount folder \(mountPoint)")
    return true
}

/// Quit-time unmount: one plain `diskutil unmount`. There is deliberately no forced
/// fallback here; a busy volume must stay mounted. On success our own empty folder is removed,
/// so the system's read-only mount of the disk gets the plain name, not "<name> 1".
func unmountGracefully(mountPoint: String, userID: uid_t) -> NTFSHelperResponse {
    let result: CommandResult
    do {
        result = try commandRunner.run(mountPlanner.gracefulUnmountPlan(mountPoint: mountPoint))
    } catch {
        log("graceful unmount of \(mountPoint) could not run: \(error.localizedDescription)")
        return NTFSHelperResponse(success: false, message: error.localizedDescription)
    }
    let success = result.exitCode == 0 || !isStillAMountPoint(mountPoint)
    log("graceful unmount \(mountPoint): \(success ? "success" : "failed (\(result.stderr))") exitCode=\(result.exitCode)")
    if success, mountedNTFSMountPoints.remove(mountPoint) != nil, mountedNTFSMountPoints.isEmpty {
        stopNTFSLogStreamIfRunning()
    }
    if success {
        removeOwnedEmptyMountFolder(mountPoint, userID: userID)
    }
    return NTFSHelperResponse(success: success, message: success ? "" : result.stderr)
}

func handle(clientSocket: Int32) {
    defer { close(clientSocket) }
    setSocketTimeouts(clientSocket, seconds: 5)

    guard let uid = peerUID(of: clientSocket) else {
        log("rejected connection: unable to read peer credentials")
        respond(NTFSHelperResponse(success: false, message: "unauthorized"), on: clientSocket)
        return
    }

    // Positive allowlist: only the currently logged-in console (GUI-session) user
    // may issue mount/unmount requests. `uid != 0` alone (the prior check) let any
    // local non-root process on the machine — not just the AutoVolume app — drive
    // this root-owned daemon, since the socket is world-accessible (chmod 0666).
    //
    // At the login window (no one signed in yet), `SCDynamicStoreCopyConsoleUser`
    // does not return nil — it returns "loginwindow" with uid 0. Explicitly exclude
    // that (`consoleUID != 0`) so this case is treated the same as "console user
    // can't be determined" rather than degenerating into "peer must be uid 0",
    // which would silently readmit the very root-peer case the original check
    // existed to reject.
    guard let consoleUID = consoleUserUID(), consoleUID != 0, uid == consoleUID else {
        log("rejected connection from uid \(uid): does not match console user")
        respond(NTFSHelperResponse(success: false, message: "unauthorized"), on: clientSocket)
        return
    }

    var buffer = [UInt8](repeating: 0, count: 4096)
    let bytesRead = read(clientSocket, &buffer, buffer.count)
    guard bytesRead > 0 else {
        log("closed connection from uid \(uid): no data received (timeout or empty read)")
        return
    }
    let requestData = Data(buffer[0..<bytesRead])

    do {
        let request = try NTFSHelperWireFormat.decodeRequest(requestData)
        if let validationError = NTFSHelperRequestValidator.validate(request) {
            log("rejected \(request.action) request for \(request.mountPoint): \(validationError)")
            respond(NTFSHelperResponse(success: false, message: validationError), on: clientSocket)
            return
        }

        // Has no mountPoint of its own (it probes a fixed raw disk device, not anything under
        // /Volumes), so it must be handled before the canonicalization gate below, which every
        // other action needs.
        if request.action == .checkFullDiskAccess {
            respond(checkFullDiskAccess(), on: clientSocket)
            return
        }

        guard let mountPoint = canonicalizedMountPointUnderVolumes(request.mountPoint) else {
            log("rejected \(request.action) request: mountPoint \(request.mountPoint) does not canonicalize under /Volumes")
            respond(NTFSHelperResponse(success: false, message: "mountPoint must canonicalize to a path under /Volumes"), on: clientSocket)
            return
        }

        switch request.action {
        case .prepareLocalMount, .prepareInterceptedLocalMount:
            guard isSignedNTFSAgentPeer(socket: clientSocket),
                  let devicePath = request.devicePath,
                  let expectedMediaRegistryID = request.expectedMediaRegistryID,
                  isPlausibleDiskDevicePath(devicePath),
                  consoleUserUID() == uid else {
                log("rejected local NTFS preparation (\(request.action)): unsigned peer, invalid device or changed session")
                respond(NTFSHelperResponse(success: false, message: "unauthorized local NTFS request"), on: clientSocket)
                return
            }
            do {
                let descriptor = try prepareLocalNTFSDescriptor(
                    devicePath: devicePath, mountPoint: mountPoint, userID: uid,
                    expectedMediaRegistryID: expectedMediaRegistryID,
                    commandRunner: commandRunner,
                    deviceIsMounted: request.action == .prepareLocalMount)
                defer { close(descriptor) }
                respond(NTFSHelperResponse(success: true), on: clientSocket)
                try NTFSDescriptorTransfer.send(fd: descriptor, on: clientSocket)
                log("prepared local NTFS descriptor (\(request.action)) for \(devicePath) -> \(mountPoint)")
            } catch {
                log("local NTFS preparation (\(request.action)) failed for \(devicePath): \(error.localizedDescription)")
                if !isStillAMountPoint(mountPoint) {
                    removeOwnedEmptyMountFolder(mountPoint, userID: uid)
                }
                respond(NTFSHelperResponse(success: false, message: error.localizedDescription), on: clientSocket)
            }
        case .mount:
            guard let devicePath = request.devicePath else {
                log("rejected mount request for \(mountPoint): devicePath missing")
                respond(NTFSHelperResponse(success: false, message: "devicePath is required for mount"), on: clientSocket)
                return
            }
            guard isPlausibleDiskDevicePath(devicePath) else {
                log("rejected mount request for \(mountPoint): devicePath \(devicePath) is not a plausible disk device")
                respond(NTFSHelperResponse(success: false, message: "devicePath must be a /dev/diskN device node"), on: clientSocket)
                return
            }
            // Timed and logged (unlike the retry's own pre-mount unmount below) because this is
            // the very first thing this action does, and it was found to be the actual source
            // of multi-second mount delays that had no visibility at all before this — the only
            // logged step in this whole path used to be the ntfs-3g invocation itself, which is
            // consistently fast (under 1s), leaving whatever preceded it as an unexplained gap.
            let preMountUnmountStart = DispatchTime.now().uptimeNanoseconds
            let preMountUnmountResult = try? commandRunner.run(mountPlanner.unmountReadOnlyPlan(mountPoint: mountPoint))
            let preMountUnmountDurationMs = (DispatchTime.now().uptimeNanoseconds - preMountUnmountStart) / 1_000_000
            log("pre-mount unmount \(mountPoint): exitCode=\(preMountUnmountResult?.exitCode ?? -1) stderr=\(preMountUnmountResult?.stderr ?? "n/a") duration_ms=\(preMountUnmountDurationMs)")
            // `diskutil unmount` removes the mount point directory itself once nothing is
            // mounted there anymore — ntfs-3g needs it to already exist. Without this, ntfs-3g
            // (which forks and daemonizes) can hand back exit code 0 from its parent process
            // while the actual mount silently never happens in the child, because the target
            // directory it just tried to `chdir`/mount onto doesn't exist.
            try? FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            let mountPlan = mountPlanner.mountReadWritePlan(devicePath: devicePath, mountPoint: mountPoint, volumeName: request.volumeName)
            let mountStart = DispatchTime.now().uptimeNanoseconds
            var mountResult = try commandRunner.run(mountPlan)
            let mountDurationMs = (DispatchTime.now().uptimeNanoseconds - mountStart) / 1_000_000
            log("ntfs-3g args=\(mountPlan.arguments) exitCode=\(mountResult.exitCode) stdout=\(mountResult.stdout) stderr=\(mountResult.stderr) duration_ms=\(mountDurationMs)")

            let isHibernated = NTFSMountFailureClassifier.classify(
                exitCode: mountResult.exitCode, stderr: mountResult.stderr) == .hibernated
            if isHibernated {
                // Never discard a Windows hibernation session without the user's
                // explicit decision. The caller restores the system's read-only
                // mount after this failed read-write attempt.
                log("ntfs-3g refused hibernated NTFS volume \(devicePath); keeping it read-only")
            }

            // ntfs-3g forks and daemonizes: its own process exiting 0 only means the parent
            // handed off to the child cleanly, not that the child actually established the
            // mount (observed in the field: exit 0 with no mount at all, when the target
            // directory was missing). Poll `isStillAMountPoint` briefly rather than trusting
            // the exit code alone — the real mount, when it happens, is established well
            // within this window in every observed case.
            var success = mountResult.exitCode == 0
            if success {
                success = false
                for _ in 0..<10 {
                    if isStillAMountPoint(mountPoint) {
                        success = true
                        break
                    }
                    usleep(200_000)
                }
                if !success {
                    log("ntfs-3g exited 0 for \(devicePath) -> \(mountPoint) but the mount never actually appeared")
                    mountResult.stderr = "ntfs-3g reported success but the mount never appeared at \(mountPoint)"
                }
            }
            log("mount \(devicePath) -> \(mountPoint): \(success ? "success" : "failed (\(mountResult.stderr))")")
            if success {
                mountedNTFSMountPoints.insert(mountPoint)
                startNTFSLogStreamIfNeeded()
            } else {
                // We created this directory above (line 263/279) expecting ntfs-3g to mount onto
                // it; if that never happened, leaving it behind means the next attempt's
                // `diskutil unmount` at the same path has nothing to unmount, so it's skipped,
                // and macOS's `diskutil mount` fallback then lands the read-only remount at
                // "<name> 1" instead of reusing this path. `rmdir` is a no-op if something is
                // actually mounted there (non-empty/busy), so this is safe either way.
                rmdir(mountPoint)
            }
            respond(NTFSHelperResponse(success: success, message: mountResult.stderr,
                                       isHibernated: success ? nil : isHibernated), on: clientSocket)
        case .unmountLocal:
            guard isSignedNTFSAgentPeer(socket: clientSocket) else {
                respond(NTFSHelperResponse(success: false, message: "unauthorized local NTFS unmount"), on: clientSocket)
                return
            }
            guard let source = request.mountSource,
                  isOwnedLocalFSKitMountPoint(mountPoint, userID: uid, source: source) else {
                respond(NTFSHelperResponse(success: !isStillAMountPoint(mountPoint),
                    message: "not an owned local FSKit mount"), on: clientSocket)
                return
            }
            let result = try commandRunner.run(mountPlanner.forceUnmountOwnedMountPlan(mountPoint: mountPoint))
            respond(NTFSHelperResponse(success: result.exitCode == 0 || !isStillAMountPoint(mountPoint),
                message: result.stderr), on: clientSocket)
        case .listOpenFiles, .unmountGraceful:
            guard isSignedNTFSAgentPeer(socket: clientSocket), consoleUserUID() == uid else {
                log("rejected \(request.action) for \(mountPoint): unsigned peer or changed session")
                respond(NTFSHelperResponse(success: false, message: "unauthorized local NTFS request"), on: clientSocket)
                return
            }
            let isOwned: Bool
            if let source = request.mountSource {
                isOwned = isOwnedLocalFSKitMountPoint(mountPoint, userID: uid, source: source)
            } else {
                isOwned = isFUSETMountByStatfs(mountPoint)
            }
            guard isOwned else {
                log("rejected \(request.action) for \(mountPoint): not one of our NTFS mounts")
                respond(NTFSHelperResponse(success: false, message: "not one of our NTFS mounts"), on: clientSocket)
                return
            }
            if request.action == .listOpenFiles {
                respond(listOpenFiles(mountPoint: mountPoint), on: clientSocket)
            } else {
                respond(unmountGracefully(mountPoint: mountPoint, userID: uid), on: clientSocket)
            }
        case .removeMountFolder:
            // Same authorization as the quit-time actions. Only an empty folder of ours that is not a
            // mount point can go; anything else is left alone and reported as a failure.
            guard isSignedNTFSAgentPeer(socket: clientSocket), consoleUserUID() == uid else {
                log("rejected \(request.action) for \(mountPoint): unsigned peer or changed session")
                respond(NTFSHelperResponse(success: false, message: "unauthorized local NTFS request"), on: clientSocket)
                return
            }
            guard !isStillAMountPoint(mountPoint) else {
                log("kept mount folder \(mountPoint): something is mounted there")
                respond(NTFSHelperResponse(success: false, message: "mount folder is in use"), on: clientSocket)
                return
            }
            let removed = removeOwnedEmptyMountFolder(mountPoint, userID: uid)
            respond(NTFSHelperResponse(success: removed, message: removed ? "" : "mount folder was kept"), on: clientSocket)
        case .unmount:
            let unmountStart = DispatchTime.now().uptimeNanoseconds
            var result = try commandRunner.run(mountPlanner.unmountReadOnlyPlan(mountPoint: mountPoint))
            if result.exitCode != 0 && isOurFUSETMountPoint(mountPoint) {
                let fallback = try commandRunner.run(mountPlanner.forceUnmountOwnedMountPlan(mountPoint: mountPoint))
                log("forced unmount of owned FUSE-T mount \(mountPoint): exitCode=\(fallback.exitCode) stderr=\(fallback.stderr)")
                result = fallback
            }
            let unmountDurationMs = (DispatchTime.now().uptimeNanoseconds - unmountStart) / 1_000_000
            let success = result.exitCode == 0 || !isStillAMountPoint(mountPoint)
            // On a normal eject, the disk is already gone by the time the agent's
            // unmount request arrives, so `diskutil unmount` predictably fails here —
            // that must not be treated as "still mounted, keep tracking it forever".
            // Fall back to checking whether the path is actually a mount point anymore.
            let stillTracked = !success
            log("unmount \(mountPoint): \(success ? "success" : (stillTracked ? "failed (\(result.stderr))" : "already gone (\(result.stderr))")) exitCode=\(result.exitCode) duration_ms=\(unmountDurationMs)")
            if !stillTracked {
                mountedNTFSMountPoints.remove(mountPoint)
                if mountedNTFSMountPoints.isEmpty {
                    stopNTFSLogStreamIfRunning()
                }
                removeOwnedEmptyMountFolder(mountPoint, userID: uid)
            }
            respond(NTFSHelperResponse(success: success, message: result.stderr), on: clientSocket)
        case .checkFullDiskAccess:
            // Already handled above, before the mountPoint canonicalization gate — this action
            // has no mountPoint of its own, so it never reaches this switch in practice.
            respond(checkFullDiskAccess(), on: clientSocket)
        }
    } catch {
        log("error handling request: \(error.localizedDescription)")
        respond(NTFSHelperResponse(success: false, message: error.localizedDescription), on: clientSocket)
    }
}

while true {
    let clientSocket = accept(serverSocket, nil, nil)
    guard clientSocket >= 0 else {
        log("accept failed (errno \(errno)), pausing briefly before retrying")
        usleep(100_000)
        continue
    }
    handle(clientSocket: clientSocket)
}
