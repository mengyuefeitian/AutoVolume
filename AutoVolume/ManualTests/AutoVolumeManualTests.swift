import Foundation
import AutoVolumeShared
import Darwin

enum ManualTestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw ManualTestFailure.failed(message)
    }
}

func testVolumeConfigRoundTripsThroughJSON() throws {
    let config = VolumeConfig(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        name: "Design NAS",
        protocolType: .smb,
        server: "files.example.com",
        remotePath: "design",
        username: "xiaoan",
        mountPoint: "/Volumes/Design",
        checkIntervalSeconds: 300,
        isEnabled: true
    )

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(VolumeConfig.self, from: data)

    try expect(decoded == config, "VolumeConfig JSON round trip failed")
}

func testConfigStoreSaveLoadAndMissingFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = JSONConfigStore(directory: directory)

    let missingVolumes = try store.load()
    try expect(missingVolumes == [], "Missing config should load as an empty array")

    let volume = VolumeConfig(
        name: "NAS",
        protocolType: .smb,
        server: "nas.local",
        remotePath: "team",
        username: "mei",
        mountPoint: "/Volumes/Team",
        checkIntervalSeconds: 120,
        isEnabled: true
    )

    try store.save([volume])
    let loadedVolumes = try store.load()
    try expect(loadedVolumes == [volume], "Saved config did not load back")
}

func testInMemoryCredentialStore() throws {
    let store = InMemoryCredentialStore()
    let id = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    try store.savePassword("secret", for: id)
    let savedPassword = try store.password(for: id)
    try expect(savedPassword == "secret", "Password was not saved")

    try store.deletePassword(for: id)
    let deletedPassword = try store.password(for: id)
    try expect(deletedPassword == nil, "Password was not deleted")
}

func testEncryptedFileCredentialStore() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = EncryptedFileCredentialStore(directory: directory)
    let id = UUID(uuidString: "66666666-6666-6666-6666-666666666666")!

    try store.savePassword("secret", for: id)
    let savedPassword = try store.password(for: id)
    try expect(savedPassword == "secret", "Encrypted password should round trip")

    let databaseURL = directory.appendingPathComponent("credentials.db")
    let databaseText = try String(contentsOf: databaseURL, encoding: .utf8)
    try expect(!databaseText.contains("secret"), "Encrypted credential database must not store plaintext passwords")

    try store.deletePassword(for: id)
    let deletedPassword = try store.password(for: id)
    try expect(deletedPassword == nil, "Encrypted password should delete")
}

func testCommandResultRedactsPasswords() throws {
    let message = "mount_smbfs: mount error: //user:super-secret@example.test/share: No such file or directory"
    let redacted = CommandResult.redacted(message, secrets: ["super-secret"])
    try expect(!redacted.contains("super-secret"), "Command output should redact raw password")
    try expect(redacted.contains("//user:<redacted>@example.test"), "Command output should preserve useful host context")
}

func testSMBDialectPreferences() throws {
    try expect(SMBDialect.smb2.protocolVersionMap == 2, "SMB2 mode should not allow SMB1")
    try expect(SMBDialect.smb2LargeMTU.protocolVersionMap == 6, "SMB2 + Large MTU mode should allow SMB2 through SMB3")
    try expect(SMBDialect.smb3.protocolVersionMap == 6, "Default SMB mode should auto-negotiate SMB2 through SMB3")
    try expect(SMBDialect.smb3.displayName.contains("SMB2-SMB3"), "Default SMB display should make the auto range clear")
}

func testMountPlanning() throws {
    let smb = VolumeConfig(name: "Team", protocolType: .smb, server: "nas.local", remotePath: "team", username: "mei", mountPoint: "/Volumes/Team", checkIntervalSeconds: 60, isEnabled: true)
    let smbPlan = try MountPlanner().mountPlan(for: smb, password: "secret")
    try expect(smbPlan.executable == "/usr/bin/osascript", "SMB mount should use AppleScript")
    try expect(smbPlan.arguments == ["-"], "SMB mount should pass AppleScript through stdin")
    try expect(smbPlan.standardInput?.contains("smb://nas.local/team") == true, "SMB mount script missing URL")

    let smbNested = VolumeConfig(name: "Video", protocolType: .smb, server: "smb://nas.local/ignored", remotePath: "/video/projects", username: "mei", mountPoint: "/Volumes/Video", checkIntervalSeconds: 60, isEnabled: true)
    let smbNestedPlan = try MountPlanner().mountPlan(for: smbNested, password: "secret")
    try expect(smbNestedPlan.standardInput?.contains("smb://nas.local/video/projects") == true, "SMB mount should normalize host and remote subpath")
    let quietSMBPlan = try MountPlanner().mountPlan(for: smbNested, password: "secret", suppressesUserInterface: true)
    try expect(quietSMBPlan.executable == "/sbin/mount_smbfs", "Quiet SMB mount should avoid AppleScript")
    try expect(quietSMBPlan.arguments.contains("nopassprompt,soft"), "Quiet SMB mount should suppress prompts and use a soft mount")
    try expect(quietSMBPlan.arguments.contains("//mei:secret@nas.local/video"), "Quiet SMB mount should mount the share only")
    try expect(MountPlanner().exposedPathTarget(for: smbNested)?.hasSuffix("/projects") == true, "Nested SMB mount should expose the subdirectory")
    try expect(MountPlanner().browsePath(for: smbNested).hasSuffix("/projects"), "Nested SMB Finder path should open the configured subdirectory")
    try expect(MountPlanner().browsePath(for: smb) == "/Volumes/Team", "Non-nested Finder path should open the visible mount point")

    let nfs = VolumeConfig(name: "Exports", protocolType: .nfs, server: "nas.local", remotePath: "/exports/team", username: nil, mountPoint: "/Volumes/Exports", checkIntervalSeconds: 60, isEnabled: true)
    let nfsPlan = try MountPlanner().mountPlan(for: nfs, password: nil)
    try expect(nfsPlan == CommandPlan(executable: "/sbin/mount_nfs", arguments: ["-o", "vers=3,hard,intr,nolocks,noowners,noatime,rsize=1048576,wsize=1048576", "nas.local:/exports/team", "/Volumes/Exports"]), "NFS mount plan mismatch")

    let nfsURLServer = VolumeConfig(name: "NFS Media", protocolType: .nfs, server: "nfs://nas.local/ignored", remotePath: "exports/media", username: nil, mountPoint: "/Volumes/Media", checkIntervalSeconds: 60, isEnabled: true)
    let nfsURLServerPlan = try MountPlanner().mountPlan(for: nfsURLServer, password: nil)
    try expect(nfsURLServerPlan == CommandPlan(executable: "/sbin/mount_nfs", arguments: ["-o", "vers=3,hard,intr,nolocks,noowners,noatime,rsize=1048576,wsize=1048576", "nas.local:/exports/media", "/Volumes/Media"]), "NFS should normalize server and remote subpath")

    let afp = VolumeConfig(name: "AFP Media", protocolType: .afp, server: "afp://nas.local/root", remotePath: "/media/projects", username: "mei", mountPoint: "/Volumes/AFPMedia", checkIntervalSeconds: 60, isEnabled: true)
    let afpPlan = try MountPlanner().mountPlan(for: afp, password: "secret")
    try expect(afpPlan.standardInput?.contains("afp://nas.local/media/projects") == true, "AFP should normalize host and remote subpath")

    let webdav = VolumeConfig(name: "DAV", protocolType: .webdav, server: "dav.example.com", remotePath: "remote.php/dav/files/mei", username: "mei", mountPoint: "/Volumes/DAV", checkIntervalSeconds: 60, isEnabled: true)
    let webdavPlan = try MountPlanner().mountPlan(for: webdav, password: "secret")
    try expect(webdavPlan.executable == "/usr/bin/osascript", "WebDAV mount should use the Finder-compatible AppleScript path")
    try expect(webdavPlan.standardInput?.contains("https://dav.example.com/remote.php/dav/files/mei") == true, "WebDAV mount script missing URL")

    let webdavRoot = VolumeConfig(name: "RootDAV", protocolType: .webdav, server: "https://dav.example.com/base", remotePath: "/", username: "mei", mountPoint: "/Volumes/RootDAV", checkIntervalSeconds: 60, isEnabled: true)
    let webdavRootPlan = try MountPlanner().mountPlan(for: webdavRoot, password: "secret")
    try expect(webdavRootPlan.standardInput?.contains("https://dav.example.com/base") == true, "WebDAV / should mount the server/base root without an extra path level")
    let quietWebDAVPlan = try MountPlanner().mountPlan(for: webdavRoot, password: "secret", suppressesUserInterface: true)
    try expect(quietWebDAVPlan.executable == "/usr/bin/osascript", "WebDAV quiet mount should use Finder-compatible AppleScript")
    try expect(quietWebDAVPlan.arguments == ["-"], "WebDAV AppleScript should be passed through stdin")
    try expect(quietWebDAVPlan.standardInput?.contains("mount volume \"https://dav.example.com/base\"") == true, "WebDAV quiet mount script missing URL")
    try expect(quietWebDAVPlan.standardInput?.contains("as user name \"mei\"") == true, "WebDAV quiet mount script missing username")
    try expect(quietWebDAVPlan.standardInput?.contains("with password \"secret\"") == true, "WebDAV quiet mount script missing password")
    try expect(quietWebDAVPlan.standardInput?.contains("mount_webdav") == false, "WebDAV quiet mount must not use mount_webdav/expect")
    let webdavRootNativeURL = try MountPlanner().remoteURLString(for: webdavRoot)
    try expect(webdavRootNativeURL == "https://dav.example.com/base", "WebDAV native mount URL should preserve the configured server root")
    let isolatedSettingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: isolatedSettingsDirectory) }
    let defaultSettingsPlanner = MountPlanner(settingsStore: JSONAppSettingsStore(directory: isolatedSettingsDirectory))
    try expect(defaultSettingsPlanner.shouldOpenFinderAfterMount(for: webdavRoot), "WebDAV should open Finder after cleanup so the user lands in the real mounted folder")
    try expect(defaultSettingsPlanner.shouldOpenFinderAfterMount(for: smb), "Quiet SMB mount should still reveal the mounted folder")

    let unmountPlan = MountPlanner().unmountPlan(mountPoint: "/Volumes/Team")
    try expect(unmountPlan == CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["unmount", "/Volumes/Team"]), "Unmount plan mismatch")
    let forceUnmountPlan = MountPlanner().forceUnmountPlan(mountPoint: "/Volumes/Team")
    try expect(forceUnmountPlan == CommandPlan(executable: "/sbin/umount", arguments: ["-f", "/Volumes/Team"]), "Force unmount plan mismatch")
    try expect(MountPlanner().unmountTarget(for: smbNested) == MountPlanner().effectiveMountPoint(for: smbNested), "Nested SMB unmount should target the backing mount point")
    let webdavMountOutput = "https://mei@dav.example.com/base on /Volumes/base (webdav, nodev, nosuid, mounted by mei)"
    try expect(MountPlanner().unmountTarget(for: webdavRoot, mountTable: SystemMountTable(mountOutput: webdavMountOutput)) == "/Volumes/base", "WebDAV unmount should target the real mounted path")
    try expect(MountPlanner().healthCheckPath(for: webdavRoot, mountTable: SystemMountTable(mountOutput: webdavMountOutput)) == "/Volumes/base", "WebDAV health check should use the real mounted path")
    try expect(MountPlanner().finderCleanupPaths(for: webdavRoot, resolvedBrowsePath: "/Volumes/base") == ["/Volumes/RootDAV", "/Volumes/base"], "Finder cleanup should include visible and resolved WebDAV paths once")
}

func testConnectivityPlanning() throws {
    let smb = VolumeConfig(name: "Team", protocolType: .smb, server: "smb://nas.local/team", remotePath: "team", username: "mei", mountPoint: "/Volumes/Team", checkIntervalSeconds: 60, isEnabled: true)
    let smbPlan = try ConnectivityTester().testPlan(for: smb, password: "secret")
    try expect(smbPlan == CommandPlan(executable: "/usr/bin/nc", arguments: ["-z", "-G", "5", "nas.local", "445"]), "SMB connectivity plan mismatch")

    let webdav = VolumeConfig(name: "DAV", protocolType: .webdav, server: "https://dav.example.com", remotePath: "remote.php/dav/files/mei", username: "mei", mountPoint: "/Volumes/DAV", checkIntervalSeconds: 60, isEnabled: true)
    let webdavPlan = try ConnectivityTester().testPlan(for: webdav, password: "secret")
    try expect(webdavPlan == CommandPlan(executable: "/usr/bin/curl", arguments: ["--user", "mei:secret", "--fail-with-body", "--silent", "--show-error", "--request", "PROPFIND", "--header", "Depth: 0", "--max-time", "10", "https://dav.example.com/remote.php/dav/files/mei"]), "WebDAV connectivity plan mismatch")

    let webdavBackslash = VolumeConfig(name: "DAVSlash", protocolType: .webdav, server: "https://dav.example.com/base", remotePath: "\\team\\video", username: nil, mountPoint: "/Volumes/DAVSlash", checkIntervalSeconds: 60, isEnabled: true)
    let webdavBackslashPlan = try ConnectivityTester().testPlan(for: webdavBackslash, password: nil)
    try expect(webdavBackslashPlan.arguments.last == "https://dav.example.com/base/team/video", "WebDAV connectivity should normalize backslashes")

    let unauthorized = CommandResult(exitCode: 22, stdout: "<html><title>401 Unauthorized</title></html>", stderr: "curl: (22) The requested URL returned error: 401")
    let unauthorizedCheck = ConnectivityTester().checkResult(for: webdav, result: unauthorized)
    try expect(!unauthorizedCheck.isReachable, "WebDAV 401 should not be treated as reachable")
    try expect(unauthorizedCheck.message?.contains("authentication failed") == true, "WebDAV 401 should produce an authentication message")
    try expect(unauthorizedCheck.messageKey == .errorConnectivityWebDAVUnauthorized, "WebDAV 401 should be keyed as errorConnectivityWebDAVUnauthorized")

    let forbidden = CommandResult(exitCode: 22, stdout: "<html><title>403 Forbidden</title></html>", stderr: "curl: (22) The requested URL returned error: 403")
    let forbiddenCheck = ConnectivityTester().checkResult(for: webdav, result: forbidden)
    try expect(!forbiddenCheck.isReachable, "WebDAV 403 should not be treated as reachable")
    try expect(forbiddenCheck.messageKey == .errorConnectivityWebDAVForbidden, "WebDAV 403 should be keyed as errorConnectivityWebDAVForbidden")

    let notFound = CommandResult(exitCode: 22, stdout: "<html><title>404 Not Found</title></html>", stderr: "curl: (22) The requested URL returned error: 404")
    let notFoundCheck = ConnectivityTester().checkResult(for: webdav, result: notFound)
    try expect(!notFoundCheck.isReachable, "WebDAV 404 should not be treated as reachable")
    try expect(notFoundCheck.messageKey == .errorConnectivityWebDAVNotFound, "WebDAV 404 should be keyed as errorConnectivityWebDAVNotFound")

    let timedOut = CommandResult(exitCode: 124, stdout: "", stderr: "")
    let unreachableCheck = ConnectivityTester().checkResult(for: webdav, result: timedOut)
    try expect(!unreachableCheck.isReachable, "WebDAV exit code 124 should not be treated as reachable")
    try expect(unreachableCheck.messageKey == .errorConnectivityUnreachable, "WebDAV exit code 124 should be keyed as errorConnectivityUnreachable")
    try expect(unreachableCheck.messageArgs == ["WebDAV"], "errorConnectivityUnreachable should carry the protocol display name as its arg")

    let nfs = VolumeConfig(name: "NFS", protocolType: .nfs, server: "nas.local", remotePath: "video", username: nil, mountPoint: "/Volumes/NFS", checkIntervalSeconds: 60, isEnabled: true)
    let nfsCheck = ConnectivityTester().checkResult(for: nfs, result: CommandResult(exitCode: 1, stdout: "", stderr: ""))
    try expect(!nfsCheck.isReachable, "NFS failed probe should not be treated as reachable")
    try expect(nfsCheck.message?.contains("port 2049") == true, "NFS failed probe should mention port 2049")
    try expect(nfsCheck.messageKey == .errorConnectivityNFSUnreachable, "NFS failed probe should be keyed as errorConnectivityNFSUnreachable")
}

/// Important 3 (final review): `AppViewModel.verifyConnectivity` must render a WebDAV
/// connectivity failure through `L10n.t(messageKey:...)`, not just the result's stored English
/// `message` — otherwise every WebDAV connectivity error thrown from `mount`/`testConnection`
/// stayed English no matter what language the user picked. `AppViewModel` itself isn't linked
/// into this shared-lib test binary, so this proves the underlying pieces the fixed call site
/// composes — `ConnectivityTester`'s keyed result plus `L10n.t(_:args:in:)` — actually render
/// non-English table text for a real failure (401 Unauthorized) once resolved in Japanese,
/// matching exactly what `connectivity.messageKey.map { L10n.t($0, args: ...) }` now does.
func testWebDAVUnauthorizedResultRendersInNonEnglishLanguage() throws {
    let webdav = VolumeConfig(name: "DAV", protocolType: .webdav, server: "https://dav.example.com", remotePath: "remote.php/dav/files/mei", username: "mei", mountPoint: "/Volumes/DAV", checkIntervalSeconds: 60, isEnabled: true)
    let unauthorized = CommandResult(exitCode: 22, stdout: "<html><title>401 Unauthorized</title></html>", stderr: "curl: (22) The requested URL returned error: 401")
    let checkResult = ConnectivityTester().checkResult(for: webdav, result: unauthorized)

    guard let messageKey = checkResult.messageKey else {
        throw ManualTestFailure.failed("401 result should carry a messageKey")
    }
    let renderedInJapanese = L10n.t(messageKey, args: checkResult.messageArgs, in: .ja)
    let renderedInEnglish = L10n.t(messageKey, args: checkResult.messageArgs, in: .en)
    try expect(renderedInJapanese != renderedInEnglish, "The Japanese rendering of a keyed WebDAV connectivity error must differ from the English rendering")
    try expect(renderedInJapanese != checkResult.message, "Rendering through the messageKey (not the stored English message) should be language-specific, not the always-English stored message")
}

func testMountExposureCreatesSubdirectoryLink() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let config = VolumeConfig(
        id: UUID(uuidString: "77777777-7777-7777-7777-777777777777")!,
        name: "Tools",
        protocolType: .smb,
        server: "nas.example.test",
        remotePath: "share/tools",
        username: "user",
        mountPoint: directory.appendingPathComponent("Tools").path,
        checkIntervalSeconds: 60,
        isEnabled: true
    )
    let planner = MountPlanner()
    let exposure = MountExposure()

    try exposure.prepare(config: config, planner: planner)
    let target = planner.exposedPathTarget(for: config)!
    try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
    try exposure.expose(config: config, planner: planner)

    let destination = try FileManager.default.destinationOfSymbolicLink(atPath: config.mountPoint)
    try expect(destination == target, "Nested SMB exposure should point the visible mount entry at the configured subdirectory")
}

func testPathHealthProbe() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    try expect(PathHealthProbe(timeout: 1).isResponsive(path: directory.path), "Existing directory should be responsive")
    try expect(!PathHealthProbe(timeout: 1).isResponsive(path: directory.appendingPathComponent("missing").path), "Missing path should be unhealthy")
}

func testAutoVolumeLoggerRetentionAndSizeLimit() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory, retentionInterval: 60, maxBytes: 160)
    let now = Date(timeIntervalSince1970: 1_000)

    logger.write(level: "INFO", message: "old line", date: now.addingTimeInterval(-120))
    logger.write(level: "INFO", message: "new line 1", date: now)
    logger.write(level: "INFO", message: "new line 2 with //user:secret@example.test/share", date: now.addingTimeInterval(1))
    try logger.prune(now: now.addingTimeInterval(2))

    let logText = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(!logText.contains("old line"), "Logger should remove entries older than the retention window")
    try expect(logText.contains("new line"), "Logger should keep recent entries")
    try expect(!logText.contains("secret"), "Logger should redact URL passwords")
    guard let newestIndex = logText.range(of: "new line 2")?.lowerBound,
          let olderIndex = logText.range(of: "new line 1")?.lowerBound else {
        throw ManualTestFailure.failed("Logger output missing recent lines")
    }
    try expect(newestIndex < olderIndex, "Logger should show newest entries first")
    let size = (try FileManager.default.attributesOfItem(atPath: logger.logFileURL.path)[.size] as? NSNumber)?.intValue ?? 0
    try expect(size <= 160, "Logger should keep the file under the configured size limit")
}

/// Issue #3 ("first click on the volume list after a quiet spell freezes the UI for 5-30s"). The
/// Agent's `network-path-changed` loop inflated AutoVolume.log to ~88k lines; the app's first log
/// write after ≥60s of silence ("Opened volume list", on the main thread) ran the retention prune,
/// which parsed every line with ISO8601DateFormatter — ~0.3s per 6000 lines, i.e. ~5s here — and
/// the next clicks were instant only because the 60s throttle skipped the prune. A write must stay
/// cheap however long the log has grown.
func testAutoVolumeLoggerFirstWriteIntoHugeLogStaysFast() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory)

    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = .current
    let now = Date()
    let seededLineCount = 88_000
    var seeded = ""
    seeded.reserveCapacity(seededLineCount * 80)
    for index in 0..<seededLineCount {
        let date = now.addingTimeInterval(-Double(index) * 6)
        seeded += "\(formatter.string(from: date)) [INFO] Agent check mounted for video\n"
    }
    try FileManager.default.createDirectory(at: logger.logDirectoryURL, withIntermediateDirectories: true)
    try Data(seeded.utf8).write(to: logger.logFileURL)

    let start = Date()
    logger.write(level: "INFO", message: "Opened volume list", date: now)
    let elapsed = Date().timeIntervalSince(start)
    print("  first write into \(seededLineCount)-line log: \(elapsed)s")

    try expect(
        elapsed < 0.5,
        "First write() into an \(seededLineCount)-line log took \(elapsed)s — on the main thread this is the multi-second UI freeze from issue #3"
    )
}

/// Retention must drop exactly the expired suffix of a newest-first log — no more, no less — and do it
/// without parsing the in-window lines (that was the cost behind issue #3).
func testAutoVolumeLoggerPruneDropsOnlyExpiredSuffixOfHugeLog() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory, retentionInterval: 3_600)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = .current
    let now = Date()
    // One line per second going back 80,000s: the newest 3,600 are inside the 1h window.
    var seeded = ""
    for index in 0..<80_000 {
        seeded += "\(formatter.string(from: now.addingTimeInterval(-Double(index)))) [INFO] line \(index)\n"
    }
    try FileManager.default.createDirectory(at: logger.logDirectoryURL, withIntermediateDirectories: true)
    try Data(seeded.utf8).write(to: logger.logFileURL)

    let start = Date()
    try logger.prune(now: now)
    let elapsed = Date().timeIntervalSince(start)

    let lines = try String(contentsOf: logger.logFileURL, encoding: .utf8).split(separator: "\n")
    try expect(lines.first?.hasSuffix("line 0") == true, "Newest line must survive pruning, got \(lines.first ?? "nil")")
    try expect(lines.last?.hasSuffix("line 3600") == true || lines.last?.hasSuffix("line 3599") == true,
               "Oldest kept line must sit at the retention boundary, got \(lines.last ?? "nil")")
    try expect(lines.count >= 3_600 && lines.count <= 3_601, "Expected ~3600 in-window lines, got \(lines.count)")
    try expect(elapsed < 1.0, "Pruning 76k expired lines took \(elapsed)s")
}

func testAutoVolumeLoggerPruneKeepsLinesItCannotDate() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory, retentionInterval: 60)
    try FileManager.default.createDirectory(at: logger.logDirectoryURL, withIntermediateDirectories: true)
    try Data("not-a-timestamp stray line\n".utf8).write(to: logger.logFileURL)

    try logger.prune(now: Date())

    let text = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(text.contains("stray line"), "Lines without a parseable timestamp must never be discarded")
}

/// Reproduces the reported "settings takes 3+ seconds to open, main-thread stalls get worse
/// the longer AutoVolume has been running without a restart" bug. `write()` used to re-parse
/// every existing line's ISO8601 timestamp and re-sort the whole file (twice, via a duplicated
/// `pruneLocked` call) on every single log line, so a single call's cost scaled with the total
/// number of lines ever logged rather than staying roughly constant. A fresh install (empty
/// log) never showed this; it only appeared after days of accumulated "Agent check"/stall
/// lines, which is exactly what this test seeds directly into the log file.
func testAutoVolumeLoggerWriteStaysFastAsLogGrowsOverDays() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory)

    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = .current
    let now = Date()
    // Newest-first, one line every 30s reaching back ~2 days — matches how AutoVolume.log
    // actually accumulates ("Agent check mounted" every few minutes, stall warnings, etc.)
    // without the app ever being restarted.
    let seededLineCount = 6000
    let seededLines = (0..<seededLineCount).map { index -> String in
        let date = now.addingTimeInterval(-Double(index) * 30)
        return "\(formatter.string(from: date)) [INFO] Agent check mounted for synology"
    }
    try FileManager.default.createDirectory(at: logger.logDirectoryURL, withIntermediateDirectories: true)
    try Data((seededLines.joined(separator: "\n") + "\n").utf8).write(to: logger.logFileURL)

    let start = Date()
    logger.write(level: "INFO", message: "Opened settings", date: now)
    let elapsed = Date().timeIntervalSince(start)

    // The first write() on a logger always runs one full prune — `lastAutoPruneDate`
    // starts nil — so this call legitimately pays a single O(n) pass over the whole
    // file. That is the price of the 60s throttle, not the regression being guarded
    // against; the regression was paying it on *every* line.
    //
    // The ceiling therefore only needs to bound one pass, and 0.3s sat directly on
    // the measured cost (0.28–0.32s on 6000 lines), so it flipped pass/fail at random
    // on a loaded machine. 1.0s keeps ~3x headroom for a busy disk while still failing
    // loudly on a real regression — re-parsing all of history per line costs orders of
    // magnitude more than this, so the guard is not weakened in any way that matters.
    try expect(
        elapsed < 1.0,
        "A single write() call took \(elapsed)s against a \(seededLineCount)-line log — cost must not scale with total accumulated log history"
    )

    // The throttle itself, checked by behaviour instead of by timing: a prune is cheap now, so a
    // first-vs-second wall-clock ratio no longer says anything. Plant an expired line at the tail
    // after the first write has pruned; a second write inside the 60s window must leave it alone
    // (no prune), and a write after the window must remove it.
    let expiredLine = "\(formatter.string(from: now.addingTimeInterval(-8 * 24 * 3_600))) [INFO] expired marker\n"
    let handle = try FileHandle(forWritingTo: logger.logFileURL)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(expiredLine.utf8))
    try handle.close()

    logger.write(level: "INFO", message: "Opened settings again", date: now.addingTimeInterval(1))
    var text = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(text.contains("expired marker"), "A second write inside the 60s window must not prune — the auto-prune throttle is not holding")

    logger.write(level: "INFO", message: "Opened settings much later", date: now.addingTimeInterval(61))
    text = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(!text.contains("expired marker"), "A write after the 60s window must run the retention prune and drop the expired line")
}

func testServerHostSetDedupesByHostnameAndSkipsDisabled() throws {
    let enabledA = VolumeConfig(name: "A", protocolType: .webdav, server: "https://nas.example.com:5006", remotePath: "a", username: nil, mountPoint: "/tmp/a-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: true)
    let enabledB = VolumeConfig(name: "B", protocolType: .webdav, server: "https://nas.example.com:5006", remotePath: "b", username: nil, mountPoint: "/tmp/b-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: true)
    let disabled = VolumeConfig(name: "C", protocolType: .smb, server: "other.example.com", remotePath: "c", username: nil, mountPoint: "/tmp/c-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: false)
    let smb = VolumeConfig(name: "D", protocolType: .smb, server: "smb.example.com", remotePath: "d", username: nil, mountPoint: "/tmp/d-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: true)

    let hosts = ServerHostSet.hosts(for: [enabledA, enabledB, disabled, smb])

    try expect(hosts == Set(["nas.example.com", "smb.example.com"]), "expected deduped, enabled-only hostnames, got \(hosts)")
}

func testManagedMountPointsUsesBackingDirectoryForSMBWithSubpath() throws {
    let smbWithSubpath = VolumeConfig(name: "Share", protocolType: .smb, server: "nas.local", remotePath: "share/subdir", username: nil, mountPoint: "/tmp/mount-point-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: true)
    let webdav = VolumeConfig(name: "WebDAV", protocolType: .webdav, server: "nas.local", remotePath: "docs", username: nil, mountPoint: "/tmp/webdav-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: true)
    let disabled = VolumeConfig(name: "Off", protocolType: .webdav, server: "nas.local", remotePath: "off", username: nil, mountPoint: "/tmp/off-\(UUID().uuidString)", checkIntervalSeconds: 300, isEnabled: false)

    let planner = MountPlanner()
    let paths = ManagedMountPoints.paths(for: [smbWithSubpath, webdav, disabled], planner: planner)

    try expect(!paths.contains(smbWithSubpath.mountPoint), "SMB-with-subpath's symlink path must not be treated as the real mount point")
    try expect(paths.contains(planner.effectiveMountPoint(for: smbWithSubpath)), "must use the real backing directory for SMB-with-subpath")
    try expect(paths.contains(webdav.mountPoint), "with no live mount table entry, webdav falls back to config.mountPoint (no symlink indirection like SMB-with-subpath has)")
    try expect(paths.count == 2, "disabled volume must be excluded, got \(paths)")
}

func testManagedMountPointsUsesLiveMountTableForWebDAV() throws {
    let webdav = VolumeConfig(name: "home", protocolType: .webdav, server: "https://nas.example.com:5006", remotePath: "home", username: nil, mountPoint: "/Users/xiaoan/Volumes/home", checkIntervalSeconds: 300, isEnabled: true)
    let fakeMountOutput = "https://nas.example.com:5006/home/ on /Volumes/home (webdav, nodev, noexec, nosuid, mounted by xiaoan)\n"
    let mountTable = SystemMountTable(mountOutput: fakeMountOutput)
    let planner = MountPlanner()

    let paths = ManagedMountPoints.paths(for: [webdav], planner: planner, mountTable: mountTable)

    try expect(paths.contains("/Volumes/home"), "should resolve to the live osascript-mounted path from the system mount table, not config.mountPoint")
    try expect(!paths.contains(webdav.mountPoint), "config.mountPoint (\(webdav.mountPoint)) is not where WebDAV actually gets mounted — this is exactly the bug the final review caught")
}

func testAgentEngineDecisions() throws {
    let testMountRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: testMountRoot) }
    let disabled = VolumeConfig(name: "Off", protocolType: .smb, server: "nas.local", remotePath: "off", username: nil, mountPoint: testMountRoot.appendingPathComponent("Off").path, checkIntervalSeconds: 60, isEnabled: false)
    let disabledEngine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: RecordingCommandRunner(), mountPlanner: MountPlanner())
    let disabledStatus = try disabledEngine.check(disabled)
    try expect(disabledStatus == .unmounted, "Disabled volume should be skipped")

    let mounted = VolumeConfig(name: "Team", protocolType: .smb, server: "nas.local", remotePath: "team", username: nil, mountPoint: testMountRoot.appendingPathComponent("Mounted").path, checkIntervalSeconds: 60, isEnabled: true)
    let mountedRunner = RecordingCommandRunner()
    let mountedEngine = AgentEngine(mountState: FakeMountStateProvider(isMounted: true), credentialStore: InMemoryCredentialStore(), commandRunner: mountedRunner, mountPlanner: MountPlanner())
    let mountedStatus = try mountedEngine.check(mounted)
    try expect(mountedStatus == .mounted, "Mounted volume should stay mounted")
    try expect(mountedRunner.plans.isEmpty, "Mounted volume should not run a command")

    let id = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    let unmounted = VolumeConfig(id: id, name: "Team", protocolType: .smb, server: "nas.local", remotePath: "team", username: "mei", mountPoint: testMountRoot.appendingPathComponent("Unmounted").path, checkIntervalSeconds: 60, isEnabled: true)
    let credentials = InMemoryCredentialStore()
    try credentials.savePassword("secret", for: id)
    let unmountedRunner = RecordingCommandRunner(result: CommandResult(exitCode: 0, stdout: "", stderr: ""))
    let unmountedEngine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: credentials, commandRunner: unmountedRunner, mountPlanner: MountPlanner())
    let unmountedStatus = try unmountedEngine.check(unmounted)
    try expect(unmountedStatus == .mounted, "Unmounted volume should mount successfully")
    try expect(unmountedRunner.plans.first?.executable == "/sbin/mount_smbfs", "Agent should use quiet SMB mount")

    let occupiedRunner = SequenceCommandRunner(results: [
        CommandResult(exitCode: 1, stdout: "", stderr: "mount_smbfs: File exists"),
        CommandResult(exitCode: 0, stdout: "", stderr: ""),
        CommandResult(exitCode: 0, stdout: "", stderr: ""),
        CommandResult(exitCode: 0, stdout: "", stderr: "")
    ])
    let occupiedEngine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: credentials, commandRunner: occupiedRunner, mountPlanner: MountPlanner())
    let occupiedStatus = try occupiedEngine.check(unmounted)
    try expect(occupiedStatus == .mounted, "Occupied stale mount point should be unmounted and retried")
    try expect(occupiedRunner.plans.map(\.executable) == ["/sbin/mount_smbfs", "/usr/sbin/diskutil", "/sbin/umount", "/sbin/mount_smbfs"], "Occupied stale mount point recovery command order mismatch")

    let reconnectRunner = SequenceCommandRunner(results: [
        CommandResult(exitCode: 0, stdout: "", stderr: ""),
        CommandResult(exitCode: 0, stdout: "", stderr: ""),
        CommandResult(exitCode: 0, stdout: "", stderr: "")
    ])
    let reconnectEngine = AgentEngine(mountState: FakeMountStateProvider(isMounted: true), credentialStore: credentials, commandRunner: reconnectRunner, mountPlanner: MountPlanner())
    let reconnectStatus = try reconnectEngine.reconnect(unmounted)
    try expect(reconnectStatus == .mounted, "Reconnect should remount after a network outage")
    try expect(reconnectRunner.plans.map(\.executable) == ["/usr/sbin/diskutil", "/sbin/umount", "/sbin/mount_smbfs"], "Reconnect command order mismatch")

}

// MARK: - Stale mounts, agent log spam (issues #1, #2, #3)

/// `FileManager` whose `createDirectory` fails the first `failures` times, the way it does when a dead
/// mount still occupies the mount point ("The file “video” couldn’t be saved in the folder “Volumes”").
final class FlakyCreateDirectoryFileManager: FileManager {
    var remainingFailures: Int
    init(failures: Int) {
        self.remainingFailures = failures
        super.init()
    }
    override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]? = nil) throws {
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }
}

/// Issue #2: after a network blip the SMB mount went stale, the mount point could no longer be prepared,
/// and the agent logged the same createDirectory error every cycle for an hour — until a reboot.
func testAgentEngineClearsDeadMountThatBlocksMountPointPreparation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    let config = VolumeConfig(id: id, name: "video", protocolType: .smb, server: "nas.local", remotePath: "video", username: "mei", mountPoint: root.appendingPathComponent("video").path, checkIntervalSeconds: 300, isEnabled: true)
    let credentials = InMemoryCredentialStore()
    try credentials.savePassword("secret", for: id)
    let runner = RecordingCommandRunner()
    let engine = AgentEngine(
        mountState: FakeMountStateProvider(isMounted: false),
        credentialStore: credentials,
        commandRunner: runner,
        mountPlanner: MountPlanner(),
        mountExposure: MountExposure(fileManager: FlakyCreateDirectoryFileManager(failures: 1)),
        mountTable: SystemMountTable(mountOutput: "//mei@nas.local/video on \(config.mountPoint) (smbfs, nodev, nosuid, mounted by mei)\n")
    )

    let status = try engine.check(config)

    try expect(status == .mounted, "A blocked mount point should be cleared and the volume mounted, got \(status)")
    try expect(runner.plans.map(\.executable) == ["/usr/sbin/diskutil", "/sbin/umount", "/sbin/mount_smbfs"],
               "Expected unmount, force unmount, then mount; got \(runner.plans.map(\.executable))")
}

func testAgentEngineStillReportsAMountPointThatCannotBePreparedEvenAfterUnmount() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    let config = VolumeConfig(id: id, name: "video", protocolType: .smb, server: "nas.local", remotePath: "video", username: "mei", mountPoint: root.appendingPathComponent("video").path, checkIntervalSeconds: 300, isEnabled: true)
    let credentials = InMemoryCredentialStore()
    try credentials.savePassword("secret", for: id)
    let runner = RecordingCommandRunner()
    let engine = AgentEngine(
        mountState: FakeMountStateProvider(isMounted: false),
        credentialStore: credentials,
        commandRunner: runner,
        mountPlanner: MountPlanner(),
        mountExposure: MountExposure(fileManager: FlakyCreateDirectoryFileManager(failures: 2)),
        mountTable: SystemMountTable(mountOutput: "//mei@nas.local/video on \(config.mountPoint) (smbfs, nodev, nosuid, mounted by mei)\n")
    )

    var thrown = false
    do { _ = try engine.check(config) } catch { thrown = true }

    try expect(thrown, "If the mount point is still unusable after clearing it, the error must surface instead of being swallowed")
    try expect(!runner.plans.map(\.executable).contains("/sbin/mount_smbfs"), "No mount should be attempted onto an unusable mount point")
}

/// Issue #2/#3: NWPathMonitor reported ~29,000 "changes" a week on a machine whose network never changed
/// (AWDL / low-latency-WLAN interfaces flap constantly); each one ran a full check and wrote log lines.
func testNetworkPathFilterIgnoresPeerToPeerInterfaceFlapping() throws {
    var filter = NetworkPathChangeFilter()
    let wifi = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi")])
    let wifiWithAwdl = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi"), .init(name: "awdl0", type: "other")])
    let wifiWithLlw = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "llw0", type: "other"), .init(name: "en0", type: "wifi")])

    try expect(filter.shouldTrigger(for: wifi), "The first path update must trigger a check")
    try expect(!filter.shouldTrigger(for: wifiWithAwdl), "AWDL appearing is not a network change")
    try expect(!filter.shouldTrigger(for: wifi), "AWDL disappearing is not a network change")
    try expect(!filter.shouldTrigger(for: wifiWithLlw), "llw0 flapping is not a network change")
    try expect(!filter.shouldTrigger(for: wifi), "an identical update is not a change")
}

func testNetworkPathFilterTriggersOnRealChanges() throws {
    var filter = NetworkPathChangeFilter()
    let wifi = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi")])
    let wifiAndVPN = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi"), .init(name: "utun4", type: "other")])
    let offline = NetworkPathSignature(status: "unsatisfied", interfaces: [])
    let ethernet = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en5", type: "wiredEthernet")])

    _ = filter.shouldTrigger(for: wifi)
    try expect(filter.shouldTrigger(for: wifiAndVPN), "A VPN coming up can make the NAS reachable")
    try expect(filter.shouldTrigger(for: wifi), "VPN going down")
    try expect(filter.shouldTrigger(for: offline), "Going offline")
    try expect(filter.shouldTrigger(for: ethernet), "Coming back on a different interface")
}

func testNetworkPathFilterTreatsInterfaceOrderAsIrrelevant() throws {
    var filter = NetworkPathChangeFilter()
    let a = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi"), .init(name: "en5", type: "wiredEthernet")])
    let b = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en5", type: "wiredEthernet"), .init(name: "en0", type: "wifi")])
    _ = filter.shouldTrigger(for: a)
    try expect(!filter.shouldTrigger(for: b), "The same interfaces in a different order are the same network")
}

/// "Agent check mounted for X" used to be written on every check — 29,000+ lines a week, 6.5MB of log
/// that buried everything useful. Only a change of state is worth a line.
func testStatusTransitionTrackerLogsOnlyChanges() throws {
    var tracker = StatusTransitionTracker()
    let a = UUID()
    let b = UUID()

    try expect(tracker.shouldLog(volumeID: a, state: "mounted"), "first observation is news")
    try expect(!tracker.shouldLog(volumeID: a, state: "mounted"), "unchanged is not")
    try expect(!tracker.shouldLog(volumeID: a, state: "mounted"), "still unchanged")
    try expect(tracker.shouldLog(volumeID: b, state: "mounted"), "volumes are tracked independently")
    try expect(tracker.shouldLog(volumeID: a, state: "failed: boom"), "a failure is news")
    try expect(!tracker.shouldLog(volumeID: a, state: "failed: boom"), "the same failure repeating is not")
    try expect(tracker.shouldLog(volumeID: a, state: "failed: different"), "a different failure is")
    try expect(tracker.shouldLog(volumeID: a, state: "mounted"), "recovery is news")
}

/// Code review finding: the recovery must only unmount what is mounted at the path that could not be
/// prepared. A healthy mount of the same share somewhere else (Finder's /Volumes/foo) belongs to the
/// user and must never be force-ejected because an unrelated createDirectory error happened.
func testAgentEngineDoesNotUnmountAnythingWhenNothingIsMountedAtTheFailingPath() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    let config = VolumeConfig(id: id, name: "video", protocolType: .nfs, server: "192.168.3.106", remotePath: "video", username: nil, mountPoint: root.appendingPathComponent("video").path, checkIntervalSeconds: 300, isEnabled: true)
    let credentials = InMemoryCredentialStore()
    let runner = RecordingCommandRunner()
    let engine = AgentEngine(
        mountState: FakeMountStateProvider(isMounted: false),
        credentialStore: credentials,
        commandRunner: runner,
        mountPlanner: MountPlanner(),
        mountExposure: MountExposure(fileManager: FlakyCreateDirectoryFileManager(failures: 1)),
        mountTable: SystemMountTable(mountOutput: "192.168.3.106:/video on /Volumes/foo (nfs, nodev, nosuid, mounted by andy)\n")
    )

    var thrown = false
    do { _ = try engine.check(config) } catch { thrown = true }

    try expect(thrown, "The preparation error must surface")
    try expect(runner.plans.isEmpty, "Nothing is mounted at the failing path, so nothing may be unmounted — got \(runner.plans.map(\.executable))")
}

/// Code review finding: switching Wi-Fi network / subnet on the same interface is a real change.
func testNetworkPathFilterTriggersWhenTheGatewayChangesOnTheSameInterface() throws {
    var filter = NetworkPathChangeFilter()
    let home = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi")], gateways: ["192.168.3.1"])
    let office = NetworkPathSignature(status: "satisfied", interfaces: [.init(name: "en0", type: "wifi")], gateways: ["10.0.0.1"])
    _ = filter.shouldTrigger(for: home)
    try expect(filter.shouldTrigger(for: office), "A different gateway on the same interface is a different network")
    try expect(!filter.shouldTrigger(for: office), "but repeating it is not news")
}

/// Code review finding: the tracker must also learn about states that are not logged, otherwise a volume
/// that goes mounted → unmounted → mounted never logs the second "mounted".
func testStatusTransitionTrackerNoticesRecoveryAfterUnloggedStates() throws {
    var tracker = StatusTransitionTracker()
    let id = UUID()
    try expect(tracker.shouldLog(volumeID: id, state: "mounted"), "first mount")
    _ = tracker.shouldLog(volumeID: id, state: "unmounted")
    try expect(tracker.shouldLog(volumeID: id, state: "mounted"), "mounting again after an unmount is news")
}

/// Code review finding: when `mount` itself fails, the table must say so once instead of re-running it.
func testSystemMountTableReportsUnreadableTableInsteadOfEmpty() throws {
    let unreadable = SystemMountTable(unavailable: true)
    let config = VolumeConfig(name: "v", protocolType: .smb, server: "nas", remotePath: "share", username: nil, mountPoint: "/Users/x/Volumes/v", checkIntervalSeconds: 300, isEnabled: true)
    try expect(unreadable.entries(matching: config) == nil, "An unreadable mount table must be reported as nil, not as 'nothing mounted'")
    try expect(unreadable.snapshot().entries(matching: config) == nil, "snapshot() of an unreadable table stays unreadable")
}

/// Code review finding: IPv6 literals and bracketed hosts.
func testMountStateHandlesIPv6AndBracketedHosts() throws {
    let nfsOutput = "[fe80::1]:/video on /Users/x/Volumes/video (nfs, nodev, nosuid, mounted by x)\n"
    let nfs = volume(.nfs, server: "[fe80::1]", remote: "video", at: "/Users/x/Volumes/video")
    try expect(mountedState(nfsOutput).isMounted(config: nfs), "A bracketed IPv6 NFS source must be parsed as host fe80::1, not 'fe80'")
    let smbOutput = "//u@[fe80::1]/share on /Users/x/Volumes/share (smbfs, nodev, nosuid, mounted by x)\n"
    let smb = volume(.smb, server: "[fe80::1]", remote: "share", at: "/Users/x/Volumes/share")
    try expect(mountedState(smbOutput).isMounted(config: smb), "A bracketed IPv6 SMB source must match")
}

// MARK: - NFS configuration (user report "nfs及 Jellyfin 问题")

/// Real `showmount -e` output of the Synology NAS in the report: the shares are exported by their FULL
/// path (`/volume1/video`), not by share name.
private let synologyShowmount = """
Exports list on 192.168.3.106:
/volume1/video                      192.168.3.110 192.168.3.5
/volume1/immich-media               192.168.3.0/24
"""

/// The failing stderr from the user's diagnostics: the app sent `/video`, the NAS only exports `/volume1/video`.
private let issueNFSDenied = "mount_nfs: can't mount /video from 192.168.3.106 onto /Users/andy/Volumes/video: Permission denied"

func testNFSQuietMountPlanUsesTheUsersProvenOptions() throws {
    let nfs = VolumeConfig(name: "video", protocolType: .nfs, server: "192.168.3.106", remotePath: "/volume1/video", username: nil, mountPoint: "/Users/andy/Volumes/video", checkIntervalSeconds: 300, isEnabled: true)
    let plan = try MountPlanner().mountPlan(for: nfs, password: nil, suppressesUserInterface: true)
    try expect(plan == CommandPlan(
        executable: "/sbin/mount_nfs",
        arguments: ["-o", "vers=3,hard,intr,nolocks,noowners,noatime,rsize=1048576,wsize=1048576", "192.168.3.106:/volume1/video", "/Users/andy/Volumes/video"]
    ), "NFS quiet mount plan should default to a hard, interruptible NFSv3 mount (no resvport: root only); got \(plan.arguments)")
}

func testNFSExportParsingReadsTheFirstColumnOfShowmount() throws {
    let exports = NFSExportResolver.parseExports(showmountOutput: synologyShowmount)
    try expect(exports == ["/volume1/video", "/volume1/immich-media"], "Expected the two exported paths, got \(exports)")
    try expect(NFSExportResolver.parseExports(showmountOutput: "Exports list on nas:\n").isEmpty, "A server with no exports has an empty list")
    try expect(NFSExportResolver.parseExports(showmountOutput: "").isEmpty, "Empty output parses to nothing")
}

func testNFSResolverFindsTheFullExportPathFromAShareName() throws {
    let exports = ["/volume1/video", "/volume1/immich-media"]
    // What the user had: the SMB share name, which the planner turns into "/video".
    try expect(NFSExportResolver.resolve(requested: "video", exports: exports) == .matched(path: "/volume1/video"), "'video' is the share /volume1/video")
    try expect(NFSExportResolver.resolve(requested: "/video", exports: exports) == .matched(path: "/volume1/video"), "'/video' is the share /volume1/video")
    try expect(NFSExportResolver.resolve(requested: "video/精选电视剧", exports: exports) == .matched(path: "/volume1/video/精选电视剧"), "a subfolder keeps its tail")
    try expect(NFSExportResolver.resolve(requested: "VIDEO", exports: exports) == .matched(path: "/volume1/video"), "matching a name ignores case but returns the server's spelling")
}

func testNFSResolverLeavesCorrectPathsAlone() throws {
    let exports = ["/volume1/video", "/volume1/immich-media"]
    try expect(NFSExportResolver.resolve(requested: "/volume1/video", exports: exports) == .exported(path: "/volume1/video"), "an exported path is used as is")
    try expect(NFSExportResolver.resolve(requested: "/volume1/video/精选电视剧", exports: exports) == .exported(path: "/volume1/video/精选电视剧"), "a folder inside an export is mountable as is")
    try expect(NFSExportResolver.resolve(requested: "/volume1/video/", exports: exports) == .exported(path: "/volume1/video"), "trailing slash is ignored")
}

func testNFSResolverListsExportsWhenNothingMatchesOrItIsAmbiguous() throws {
    let exports = ["/volume1/video", "/volume1/immich-media"]
    try expect(NFSExportResolver.resolve(requested: "music", exports: exports) == .notExported(available: exports), "unknown share lists what the server exports")
    try expect(NFSExportResolver.resolve(requested: "immich", exports: exports) == .notExported(available: exports), "'immich' is not 'immich-media' — no fuzzy guessing")
    try expect(NFSExportResolver.resolve(requested: "video", exports: ["/volume1/video", "/volume2/video"]) == .ambiguous(candidates: ["/volume1/video", "/volume2/video"]), "two shares named video must not be guessed")
    try expect(NFSExportResolver.resolve(requested: "video", exports: []) == .notExported(available: []), "a server exporting nothing")
}

/// The agent mounts unattended, so a misleading failure ("Permission denied") must say what to check.
func testNFSDiagnosisNamesTheExportsWhenThePathIsNotExported() throws {
    let exports = ["/volume1/video", "/volume1/immich-media"]
    let d = NFSMountDiagnostics.diagnose(stderr: issueNFSDenied, requestedPath: "/video", exports: ["/volume1/music"])
    try expect(d?.key == .errorNFSExportNotFound, "a denied path that is not exported is 'export not found', got \(String(describing: d?.key))")
    try expect(d?.args == ["/volume1/music"], "the message lists what the server exports, got \(String(describing: d?.args))")
    let sameNameDifferentPath = NFSMountDiagnostics.diagnose(stderr: issueNFSDenied, requestedPath: "/video", exports: exports)
    try expect(sameNameDifferentPath?.key == .errorNFSExportNotFound, "/video is not exported even though /volume1/video is")
}

func testNFSDiagnosisBlamesTheServerRulesWhenThePathIsExported() throws {
    let denied = "mount_nfs: can't mount /volume1/video from 192.168.3.106 onto /Users/andy/Volumes/video: Permission denied"
    let withList = NFSMountDiagnostics.diagnose(stderr: denied, requestedPath: "/volume1/video", exports: ["/volume1/video"])
    try expect(withList?.key == .errorNFSAccessDenied, "an exported path that is still denied is a client-rule / port problem")
    let noList = NFSMountDiagnostics.diagnose(stderr: issueNFSDenied, requestedPath: "/video", exports: nil)
    try expect(noList?.key == .errorNFSAccessDenied, "without an export list the message covers every cause, got \(String(describing: noList?.key))")
}

func testNFSDiagnosisSeparatesLocalPermissionFromServerPermission() throws {
    // /Volumes is root-owned, and resvport needs root: that is macOS refusing, not the NAS.
    let local = "mount_nfs: can't mount /volume1/video from 192.168.3.106 onto /Volumes/video: Operation not permitted"
    try expect(NFSMountDiagnostics.diagnose(stderr: local, requestedPath: "/volume1/video", exports: ["/volume1/video"])?.key == .errorNFSNotPermitted,
               "'Operation not permitted' is local")
    try expect(NFSMountDiagnostics.diagnose(stderr: "mount_nfs: can't mount /x from nas: RPC: Program not registered", requestedPath: "/x", exports: nil) == nil,
               "unrelated errors keep their raw text")
    try expect(NFSMountDiagnostics.diagnose(stderr: "", requestedPath: "/x", exports: nil) == nil, "no stderr, no diagnosis")
}

func testNFSDiagnosisMessagesExistInEveryLanguage() throws {
    for language in [ResolvedLanguage.zh, .en, .ko, .ja, .ru] {
        let table = L10n.table(language)
        for key in [L10nKey.errorNFSExportNotFound, .errorNFSAccessDenied, .errorNFSNotPermitted, .editorRemotePathHelpNFS, .statusNFSPathCorrected] {
            try expect(!(table[key.rawValue] ?? "").isEmpty, "\(language.rawValue) missing \(key.rawValue)")
        }
    }
    try expect(L10n.t(.errorNFSAccessDenied, args: [], in: .zh).contains("/volume1"), "the Chinese hint names the Synology export form")
    try expect(L10n.t(.errorNFSExportNotFound, args: ["/volume1/video"], in: .en).contains("/volume1/video"), "the export list is interpolated")
}

/// `showmount -e` hung for over a minute against an unreachable host; nothing may wait on it for that long.
func testTimedCommandKillsAProcessThatOutlivesItsTimeout() throws {
    let start = Date()
    let result = TimedCommand.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.4)
    let elapsed = Date().timeIntervalSince(start)
    try expect(result == nil, "a timed-out command reports nil")
    try expect(elapsed < 3, "the process must be killed at the timeout, took \(elapsed)s")
    let ok = TimedCommand.run(executable: "/bin/echo", arguments: ["hi"], timeout: 5)
    try expect(ok?.exitCode == 0 && ok?.stdout == "hi\n", "a fast command returns its output, got \(String(describing: ok))")
}

/// 1.1.0 froze the whole app: ~65 threads sat in `waitUntilExit`, the dispatch pool hit its 64-thread cap,
/// so NSTask could never deliver the exit notification and every waiter hung for good. A burst of commands
/// that all hit their timeout must not hold a pool thread each.
func testTimedCommandBurstDoesNotStarveTheDispatchPool() throws {
    let count = 150
    let done = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var nilResults = 0
    for _ in 0..<count {
        let thread = Thread {
            let r = TimedCommand.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.5)
            lock.lock(); if r == nil { nilResults += 1 }; lock.unlock()
            done.signal()
        }
        thread.stackSize = 256 * 1024
        thread.start()
    }
    var finished = 0
    let deadline = Date().addingTimeInterval(25)
    while finished < count, Date() < deadline {
        if done.wait(timeout: .now() + 1) == .success { finished += 1 }
    }
    try expect(finished == count, "all \(count) timed-out commands must return; only \(finished) did")
    try expect(nilResults == count, "every one reports nil, got \(nilResults)")
    let ok = TimedCommand.run(executable: "/bin/echo", arguments: ["hi"], timeout: 5)
    try expect(ok?.stdout == "hi\n", "the pool still works afterwards")
}

/// A loaded-but-dead Agent made 1.1.0 keep a corpse ("Keeping the running Agent") so nothing intercepted
/// the next disk. Only a job that is actually running counts.
func testLaunchctlPrintStateRecognisesARunningJobOnly() throws {
    let running = "gui/501/com.autovolume.agent = {\n\tactive count = 1\n\tstate = running\n\tprogram = /x\n\tproperties = runatload\n}"
    let exited = "gui/501/com.autovolume.agent = {\n\tstate = not running\n\tprogram = /x\n\tlast terminating signal = Killed: 9\n\tjob state = exited\n}"
    let waiting = "gui/501/com.autovolume.agent = {\n\tstate = waiting\n}"
    try expect(AgentLaunchState.isRunning(launchctlPrint: running), "state = running is running")
    try expect(!AgentLaunchState.isRunning(launchctlPrint: exited), "state = not running is not running")
    try expect(!AgentLaunchState.isRunning(launchctlPrint: waiting), "waiting is not running")
    try expect(!AgentLaunchState.isRunning(launchctlPrint: ""), "no output is not running")
}

/// The agent mounts with nobody watching, so the alert it records is all the user ever sees. For the real
/// failure in the report the raw "Permission denied" gave no hint that the path was the problem.
func testAgentEngineExplainsAnNFSPermissionDenied() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    let config = VolumeConfig(id: id, name: "video", protocolType: .nfs, server: "192.168.3.106", remotePath: "video", username: nil, mountPoint: root.appendingPathComponent("video").path, checkIntervalSeconds: 300, isEnabled: true)
    let runner = SequenceCommandRunner(results: [CommandResult(exitCode: 13, stdout: "", stderr: issueNFSDenied)])
    let engine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: runner, mountPlanner: MountPlanner())

    let status = try engine.check(config)

    guard case .failed(let message, let key, _) = status else {
        throw ManualTestFailure.failed("Expected a failed status, got \(status)")
    }
    try expect(key == L10nKey.errorNFSAccessDenied.rawValue, "The alert should carry the NFS access-denied key, got \(String(describing: key))")
    try expect(message.contains("/volume1/"), "The English message should tell the user what path form NFS needs, got: \(message)")
    try expect(!message.contains("mount_nfs:"), "The raw command output should be replaced by the explanation")
}

func testAgentEngineKeepsRawTextForUnrelatedNFSErrors() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = VolumeConfig(id: UUID(), name: "video", protocolType: .nfs, server: "192.168.3.106", remotePath: "/volume1/video", username: nil, mountPoint: root.appendingPathComponent("video").path, checkIntervalSeconds: 300, isEnabled: true)
    let runner = SequenceCommandRunner(results: [CommandResult(exitCode: 1, stdout: "", stderr: "mount_nfs: can't mount /volume1/video from 192.168.3.106: RPC: Program not registered")])
    let engine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: runner, mountPlanner: MountPlanner())

    let status = try engine.check(config)

    guard case .failed(let message, let key, _) = status else { throw ManualTestFailure.failed("Expected failed, got \(status)") }
    try expect(key == nil && message.contains("Program not registered"), "An error we cannot explain keeps its raw text, got \(message)")
}

/// Code review: "Operation not permitted" does not always mean "wrong mount point location". When the mount
/// point is already inside the user's own folder, telling them to move it there is wrong advice.
func testNFSDiagnosisOnlyBlamesTheMountPointWhenItIsOutsideTheHomeFolder() throws {
    let inHome = "mount_nfs: can't mount /volume1/video from 192.168.3.106 onto /Users/andy/Volumes/video: Operation not permitted"
    try expect(NFSMountDiagnostics.diagnose(stderr: inHome, requestedPath: "/volume1/video", exports: nil, homeDirectory: "/Users/andy") == nil,
               "a mount point inside the home folder is not the problem; keep the raw error")
    let system = "mount_nfs: can't mount /volume1/video from 192.168.3.106 onto /Volumes/video: Operation not permitted"
    try expect(NFSMountDiagnostics.diagnose(stderr: system, requestedPath: "/volume1/video", exports: nil, homeDirectory: "/Users/andy")?.key == .errorNFSNotPermitted,
               "/Volumes is system-owned: say so")
    try expect(NFSMountDiagnostics.diagnose(stderr: "mount_nfs: Operation not permitted", requestedPath: "/x", exports: nil, homeDirectory: "/Users/andy")?.key == .errorNFSNotPermitted,
               "with no mount point in the message, assume the common cause")
}

/// Code review: the export lookup blocks, so on the main thread it must refuse instead of freezing the UI.
func testShowmountListerRefusesToBlockTheMainThread() throws {
    try expect(Thread.isMainThread, "this harness runs on the main thread")
    let start = Date()
    let exports = ShowmountExportLister(timeout: 4).exports(host: "192.0.2.1")
    try expect(exports == nil, "no lookup on the main thread")
    try expect(Date().timeIntervalSince(start) < 0.5, "and it must return immediately")
}

/// Code review: a command that writes more than a pipe buffer (64 KB) must not be mistaken for a hang.
func testTimedCommandHandlesLargeOutput() throws {
    let result = TimedCommand.run(executable: "/bin/sh", arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' a"], timeout: 5)
    try expect(result?.exitCode == 0, "the command finished, got \(String(describing: result))")
    try expect(result?.stdout.count == 300_000, "all output is captured, got \(result?.stdout.count ?? -1) bytes")
}

// MARK: - Mount identity (issues #1, #3)

/// Mount table captured in the issue #3 diagnostics (18:57). The configured NFS volume "video" uses
/// mount point /Users/andy/Volumes/video — which is occupied by an *SMB* mount of the same share.
private let issue3MountOutput = """
//anweining@192.168.3.100/video on /Volumes/video (smbfs, nodev, nosuid, mounted by andy)
//anweining@192.168.3.106/video on /Users/andy/Volumes/video (smbfs, nodev, nosuid, mounted by andy)
//anweining@192.168.3.106/home on /Users/andy/Volumes/home (smbfs, nodev, nosuid, mounted by andy)
//anweining@192.168.3.100/homes on /Volumes/homes (smbfs, nodev, nosuid, mounted by andy)
//anweining@192.168.3.106/homes on /Volumes/homes-1 (smbfs, nodev, nosuid, mounted by andy)
"""

private func mountedState(_ output: String) -> FileSystemMountStateProvider {
    FileSystemMountStateProvider(mountTable: SystemMountTable(mountOutput: output), validatesResponsiveness: false)
}

private func volume(_ protocolType: VolumeProtocol, server: String, remote: String, at mountPoint: String) -> VolumeConfig {
    VolumeConfig(name: "v", protocolType: protocolType, server: server, remotePath: remote, username: "u", mountPoint: mountPoint, checkIntervalSeconds: 300, isEnabled: true)
}

/// Issue #3: "NFS says mount failed but the list shows it mounted". The path is mounted — by SMB.
func testMountStateDoesNotTreatForeignMountAtSamePathAsMounted() throws {
    let nfs = volume(.nfs, server: "192.168.3.106", remote: "video", at: "/Users/andy/Volumes/video")
    let smb = volume(.smb, server: "192.168.3.106", remote: "video", at: "/Users/andy/Volumes/video")
    let state = mountedState(issue3MountOutput)

    try expect(!state.isMounted(config: nfs), "An SMB mount sitting on the NFS volume's mount point must not make the NFS volume look mounted")
    try expect(state.isMounted(config: smb), "The SMB volume really is mounted at its mount point")
}

func testMountStateRequiresTheSameServerNotJustTheSameShareName() throws {
    // 192.168.3.100 also has a "video" share, mounted by Finder at /Volumes/video.
    let state = mountedState(issue3MountOutput)
    let wrongServer = volume(.smb, server: "192.168.3.100", remote: "video", at: "/Users/andy/Volumes/video")
    try expect(!state.isMounted(config: wrongServer), "Same share name on a different server is a different volume")
}

func testMountStateMatchesShareNamesExactly() throws {
    let state = mountedState(issue3MountOutput)
    // "home" must not match "homes", and "homes" must not match "home".
    let home100 = volume(.smb, server: "192.168.3.100", remote: "home", at: "/Volumes/homes")
    try expect(!state.isMounted(config: home100), "'home' must not be satisfied by the 'homes' share")
    let homes106 = volume(.smb, server: "192.168.3.106", remote: "homes", at: "/Volumes/homes-1")
    try expect(state.isMounted(config: homes106), "'homes' on 106 is mounted at /Volumes/homes-1")
    let homes106Elsewhere = volume(.smb, server: "192.168.3.106", remote: "homes", at: "/Users/andy/Volumes/homes")
    try expect(!state.isMounted(config: homes106Elsewhere), "A share mounted somewhere else is not mounted at this volume's mount point")
}

func testMountStateIgnoresShareNameAppearingInTheMountPointPath() throws {
    let output = "//anweining@192.168.3.100/homes on /Users/andy/Volumes/video (smbfs, nodev, nosuid, mounted by andy)\n"
    let video = volume(.smb, server: "192.168.3.100", remote: "video", at: "/Users/andy/Volumes/video")
    try expect(!mountedState(output).isMounted(config: video), "Only the share in the mount *source* counts, not text in the mount point path")
}

func testMountStateDoesNotConfuseHostsThatShareAPrefix() throws {
    let output = "//u@192.168.3.100/video on /Users/andy/Volumes/video (smbfs, nodev, nosuid, mounted by andy)\n"
    let video = volume(.smb, server: "192.168.3.10", remote: "video", at: "/Users/andy/Volumes/video")
    try expect(!mountedState(output).isMounted(config: video), "192.168.3.10 is not 192.168.3.100")
}

func testMountStateNFSMountMatchesByExportPath() throws {
    let output = "192.168.3.106:/video on /Users/andy/Volumes/video (nfs, nodev, nosuid, mounted by andy)\n"
    let nfs = volume(.nfs, server: "192.168.3.106", remote: "video", at: "/Users/andy/Volumes/video")
    let other = volume(.nfs, server: "192.168.3.106", remote: "music", at: "/Users/andy/Volumes/video")
    try expect(mountedState(output).isMounted(config: nfs), "A real NFS mount of the configured export is mounted")
    try expect(!mountedState(output).isMounted(config: other), "A different export is not mounted")
}

func testMountStateWebDAVIsMatchedWhereverTheSystemMountedIt() throws {
    let output = "https://mei@dav.example.com/dav/files on /Volumes/files (webdav, nodev, nosuid, mounted by mei)\n"
    let dav = volume(.webdav, server: "https://dav.example.com", remote: "dav/files", at: "/Users/x/Volumes/files")
    try expect(mountedState(output).isMounted(config: dav), "WebDAV mount points are chosen by the system, so any matching mount counts")
    let otherPath = volume(.webdav, server: "https://dav.example.com", remote: "dav/other", at: "/Users/x/Volumes/files")
    try expect(!mountedState(output).isMounted(config: otherPath), "A different WebDAV path is a different volume")
}

func testMountStateSMBWithSubpathUsesTheBackingMountPoint() throws {
    var zhen = volume(.smb, server: "192.168.3.100", remote: "homes/lixiaozhen/autoprint", at: "/Users/andy/Volumes/zhen")
    zhen.id = UUID(uuidString: "3472E3A1-F4F7-419E-AA48-15417AC9BDAB")!
    let output = "//anweining@192.168.3.100/homes on /Users/andy/Volumes/.AutoVolumeBacking/3472E3A1-F4F7-419E-AA48-15417AC9BDAB (smbfs, nodev, nosuid, mounted by andy)\n"
    try expect(mountedState(output).isMounted(config: zhen), "A subpath SMB volume is mounted at its .AutoVolumeBacking directory, matched by the share (first path component)")
}

func testMountStateEmptySMBRemotePathMatchesAnyShareOnTheServer() throws {
    let output = "//user@nas.example.test/share on /Users/example/Volumes/Router (smbfs, nodev, nosuid, mounted by user)\n"
    let server = volume(.smb, server: "nas.example.test", remote: "", at: "/Users/example/Volumes/Router")
    try expect(mountedState(output).isMounted(config: server), "An empty SMB remote path keeps matching any share on the server")
}

func testSystemMountTableMatchesServerMounts() throws {
    let output = """
    //user@nas.example.test/share on /Volumes/share (smbfs, nodev, nosuid, mounted by user)
    https://mei@example.com/dav/files on /Volumes/DAV (webdav, nodev, nosuid, mounted by xiaoan)
    """
    let smb = VolumeConfig(name: "Router", protocolType: .smb, server: "nas.example.test", remotePath: "", username: "user", mountPoint: "/Users/example/Volumes/", checkIntervalSeconds: 240, isEnabled: true)
    let smbShare = VolumeConfig(name: "RouterShare", protocolType: .smb, server: "smb://nas.example.test", remotePath: "share", username: "user", mountPoint: "/Users/example/Volumes/", checkIntervalSeconds: 240, isEnabled: true)
    let webdav = VolumeConfig(name: "DAV", protocolType: .webdav, server: "https://example.com", remotePath: "dav/files", username: "mei", mountPoint: "/Volumes/DAV", checkIntervalSeconds: 240, isEnabled: true)
    let table = SystemMountTable(mountOutput: output)

    try expect(table.contains(config: smb), "Empty SMB remote path should match an existing server mount")
    try expect(table.contains(config: smbShare), "SMB remote share should match an existing share mount")
    try expect(table.contains(config: webdav), "WebDAV path should match an existing WebDAV mount")
    try expect(table.mountPoint(for: webdav) == "/Volumes/DAV", "WebDAV mounted path should be discoverable from the mount table")
}

func testFinderRevealPlanning() throws {
    let output = """
    https://mei@example.com/video/ on /Volumes/video (webdav, nodev, nosuid, mounted by xiaoan)
    """
    let webdav = VolumeConfig(name: "B", protocolType: .webdav, server: "https://example.com", remotePath: "video", username: "mei", mountPoint: "/Users/example/Volumes/B", checkIntervalSeconds: 60, isEnabled: true)
    let planner = MountPlanner()
    let resolvedPath = planner.resolvedBrowsePath(for: webdav, mountTable: SystemMountTable(mountOutput: output))
    try expect(resolvedPath == "/Volumes/video", "WebDAV Finder reveal should use the real mounted path from the system mount table")

    let revealPlan = planner.finderRevealPlan(for: webdav, resolvedBrowsePath: resolvedPath)
    try expect(revealPlan == CommandPlan(executable: "/usr/bin/open", arguments: ["/Volumes/video"]), "Finder reveal should use open instead of fragile Finder AppleScript")
}

func testCheckScheduler() throws {
    let id = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    var scheduler = CheckScheduler()

    try expect(scheduler.isDue(volumeID: id, interval: 300, now: Date(timeIntervalSince1970: 1_000)), "Unseen volume should be due")
    scheduler.markChecked(volumeID: id, at: Date(timeIntervalSince1970: 1_000))
    try expect(!scheduler.isDue(volumeID: id, interval: 300, now: Date(timeIntervalSince1970: 1_299)), "Volume should not be due before interval")
    try expect(scheduler.isDue(volumeID: id, interval: 300, now: Date(timeIntervalSince1970: 1_300)), "Volume should be due after interval")
}

func testAlertStore() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AlertStore(directory: directory)
    let id = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!

    try store.record(volumeID: id, volumeName: "NAS", message: "Mount failed", date: Date(timeIntervalSince1970: 2_000))
    let alerts = try store.load()
    try expect(alerts == [VolumeAlert(volumeID: id, volumeName: "NAS", message: "Mount failed", date: Date(timeIntervalSince1970: 2_000))], "AlertStore should save alerts")

    try store.resolve(volumeID: id)
    let resolvedAlerts = try store.load()
    try expect(resolvedAlerts == [], "AlertStore should resolve alerts")
}

private struct LegacyVolumeAlert: Codable {
    var volumeID: UUID
    var volumeName: String
    var message: String
    var date: Date
}

func testVolumeAlertDecodesLegacyJSONWithoutKeyFieldsAndLocalizedMessageFallsBackToMessage() throws {
    let legacy = LegacyVolumeAlert(
        volumeID: UUID(uuidString: "55555555-5555-5555-5555-555555555555")!,
        volumeName: "NAS",
        message: "Mount failed",
        date: Date(timeIntervalSince1970: 2_000)
    )
    let data = try JSONEncoder().encode(legacy)
    let decoded = try JSONDecoder().decode(VolumeAlert.self, from: data)
    try expect(decoded.messageKey == nil, "Legacy alert JSON without key fields should decode with a nil messageKey")
    try expect(decoded.messageArgs == nil, "Legacy alert JSON without key fields should decode with nil messageArgs")
    try expect(decoded.localizedMessage == decoded.message, "Without a key, localizedMessage should fall back to the stored message")
}

func testAlertStoreRecordWithKeyLocalizesToEveryLanguageAndStoresEnglishMessage() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AlertStore(directory: directory)
    let id = UUID(uuidString: "66666666-6666-6666-6666-666666666666")!

    try store.record(volumeID: id, volumeName: "MyDisk", key: .alertNTFSInstallFailed, args: ["MyDisk"], date: Date(timeIntervalSince1970: 3_000))
    let alert = try store.load().first!

    try expect(alert.message.contains("MyDisk"), "The stored message should be the English rendering")
    try expect(alert.message == L10n.t(.alertNTFSInstallFailed, args: ["MyDisk"], in: .en), "The stored message should exactly match the English rendering of the key")

    let previousLanguage = L10n.language
    defer { L10n.setLanguage(previousLanguage) }
    for language: AppLanguage in [.chinese, .english, .korean, .japanese, .russian] {
        L10n.setLanguage(language)
        try expect(alert.localizedMessage.contains("MyDisk"), "localizedMessage for \(language) should contain the volume name arg")
    }
}

/// Minor (final review, controller ruling): `localizedMessage`'s doc comment says it falls back
/// to the stored English `message` — but before this fix, a `messageKey` that no longer exists
/// in the English table (e.g. this alert was recorded by a newer app version, then the user
/// downgraded to one that dropped the key) fell through to `L10n.t`, which itself falls back to
/// returning the raw dotted key string, not the stored message. Simulates a downgrade by
/// decoding a `VolumeAlert` whose `messageKey` was never a real key.
func testAlertStoreLocalizedMessageFallsBackToStoredMessageForUnknownKey() throws {
    let alert = VolumeAlert(
        volumeID: UUID(uuidString: "77777777-7777-7777-7777-777777777777")!,
        volumeName: "NAS",
        message: "NTFS drive failed to mount (future app version's wording).",
        date: Date(timeIntervalSince1970: 4_000),
        messageKey: "alert.ntfs.futureFailureModeNotYetInvented",
        messageArgs: ["NAS"]
    )

    try expect(alert.localizedMessage == alert.message, "An unrecognized messageKey (e.g. after downgrading) must fall back to the stored English message, not the raw key string")
    try expect(alert.localizedMessage != "alert.ntfs.futureFailureModeNotYetInvented", "localizedMessage must never leak the raw dotted key into the UI")
}

func testAutoVolumeLoggerWritesLocalTimeZone() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory)
    let date = Date(timeIntervalSince1970: 1_700_000_000)

    logger.write(level: "INFO", message: "tz check", date: date)

    let localFormatter = ISO8601DateFormatter()
    localFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    localFormatter.timeZone = .current
    let expectedPrefix = localFormatter.string(from: date)
    let logText = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(logText.hasPrefix(expectedPrefix), "Logger should write timestamps in the local time zone, expected prefix \(expectedPrefix) in \(logText)")
}

func testAppSettingsStoreDefaultsAndRoundTrip() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = JSONAppSettingsStore(directory: directory)

    let defaults = try store.load()
    try expect(defaults.logLevel == .info, "Default log level should be info")
    try expect(defaults.openFinderAfterMount == true, "Default openFinderAfterMount should be true")

    let settings = AppSettings(logLevel: .error, openFinderAfterMount: false)
    try store.save(settings)
    let loaded = try store.load()
    try expect(loaded == settings, "AppSettingsStore should round-trip saved settings")
}

func testAppSettingsDecodesLegacyJSONWithoutNTFSField() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let legacyJSON = """
    {"logLevel":0,"openFinderAfterMount":true}
    """
    try legacyJSON.write(to: directory.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    let store = JSONAppSettingsStore(directory: directory)

    let settings = try store.load()

    try expect(settings.autoMountNTFSReadWrite == false, "Legacy settings.json without the field should default autoMountNTFSReadWrite to false")
}

func testAppSettingsRoundTripsNTFSSetting() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = JSONAppSettingsStore(directory: directory)

    try store.save(AppSettings(autoMountNTFSReadWrite: true))
    let loaded = try store.load()

    try expect(loaded.autoMountNTFSReadWrite == true, "autoMountNTFSReadWrite did not round trip through JSON")
}

func testAutoVolumeLoggerFiltersByLogLevel() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let settingsStore = JSONAppSettingsStore(directory: directory)
    try settingsStore.save(AppSettings(logLevel: .warning))
    let logger = AutoVolumeLogger(directory: directory, settingsStore: settingsStore)

    logger.info("info message")
    logger.warning("warning message")
    logger.error("error message")

    let logText = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(!logText.contains("info message"), "Logger should suppress messages below the configured level")
    try expect(logText.contains("warning message"), "Logger should keep messages at the configured level")
    try expect(logText.contains("error message"), "Logger should keep messages above the configured level")
}

func testLoggerWritesToNamedFileInGivenDirectoryAndKeepsSettingsElsewhere() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let logs = root.appendingPathComponent("Logs")
    let logger = AutoVolumeLogger(directory: logs, fileName: "NTFS.log", settingsDirectory: root)
    logger.info("NTFS disk appeared bsd=disk4s1")
    try expect(logger.logFileURL.path == logs.appendingPathComponent("NTFS.log").path, "logger must write Logs/NTFS.log")
    let text = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(text.contains("NTFS disk appeared bsd=disk4s1"), "NTFS line missing")
    try expect(!FileManager.default.fileExists(atPath: logs.appendingPathComponent("settings.json").path), "settings must not move into Logs/")
}

func testLegacyLogMigratesIntoLogsDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "old line\n".write(to: root.appendingPathComponent("AutoVolume.log"), atomically: true, encoding: .utf8)
    AutoVolumeLogger.migrateLegacyLogIfNeeded(appSupportDirectory: root)
    try expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("AutoVolume.log").path), "legacy log must be moved")
    let moved = try String(contentsOf: root.appendingPathComponent("Logs/AutoVolume.log"), encoding: .utf8)
    try expect(moved.contains("old line"), "legacy content must survive migration")
}

func testPhaseTimerLogsEachPhaseWithOperationName() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = AutoVolumeLogger(directory: directory)
    let timer = PhaseTimer(operation: "webdav-mount home", logger: logger)
    timer.mark("connectivity")
    timer.mark("mount-command")
    timer.finish(result: "success")
    let log = try String(contentsOf: logger.logFileURL, encoding: .utf8)
    try expect(log.contains("webdav-mount home phase=connectivity ms="), "connectivity phase missing")
    try expect(log.contains("webdav-mount home phase=mount-command ms="), "mount-command phase missing")
    try expect(log.contains("webdav-mount home finished result=success total_ms="), "finish line missing")
}

func testDiagnosticsContextTracksCurrentOperation() throws {
    let context = DiagnosticsContext()
    try expect(context.current == nil, "No operation initially")
    context.begin("webdav-mount home")
    try expect(context.current == "webdav-mount home", "begin sets current")
    context.end()
    try expect(context.current == nil, "end clears current")
}

func testDiagnosticsExporterBundlesLogsAndRedactsSecrets() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let appLog = root.appendingPathComponent("AutoVolume.log")
    try "2026-09-24T10:00:00.000+08:00 [INFO] mount https://user:hunter2@nas/x\n".write(to: appLog, atomically: true, encoding: .utf8)
    let exporter = DiagnosticsExporter(appLogURL: appLog,
                                       helperLogURL: root.appendingPathComponent("missing-helper.log"),
                                       volumesConfigURL: root.appendingPathComponent("missing-volumes.json"),
                                       unifiedLogWindow: nil)
    let zip = try exporter.export(to: root)
    try expect(FileManager.default.fileExists(atPath: zip.path), "zip not created")
    let unzipped = root.appendingPathComponent("out")
    let unzip = Process(); unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    unzip.arguments = ["-x", "-k", zip.path, unzipped.path]; try unzip.run(); unzip.waitUntilExit()
    let files = try FileManager.default.subpathsOfDirectory(atPath: unzipped.path)
    try expect(files.contains { $0.hasSuffix("AutoVolume.log") }, "app log missing from bundle")
    try expect(files.contains { $0.hasSuffix("environment.txt") }, "environment.txt missing")
    let bundledLog = try String(contentsOf: unzipped.appendingPathComponent(files.first { $0.hasSuffix("AutoVolume.log") }!), encoding: .utf8)
    try expect(!bundledLog.contains("hunter2"), "password leaked into diagnostics")
}

/// Reproduces "exported unified.log is always empty": the predicate baked into
/// `writeUnifiedLog` used `BEGINS WITH` (with a space), which `/usr/bin/log show` rejects
/// outright ("Bad predicate") on this machine's macOS version — valid NSPredicate syntax is
/// `BEGINSWITH`, no space. The command failed near-instantly, and because `writeUnifiedLog`
/// never checked the exit status or read stderr, the failure was silently swallowed and an
/// empty `unified.log` got zipped up as if everything had gone fine. This runs the exporter
/// against the real `/usr/bin/log show` (this class only ever calls the real binary — there's
/// no injectable runner for it) with a short window and checks the predicate is at least
/// accepted, rather than asserting on log content, which depends on what happens to be in the
/// system log during the test run.
func testDiagnosticsExporterUnifiedLogPredicateIsAccepted() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let appLog = root.appendingPathComponent("AutoVolume.log")
    try "2026-09-24T10:00:00.000+08:00 [INFO] test\n".write(to: appLog, atomically: true, encoding: .utf8)
    let exporter = DiagnosticsExporter(appLogURL: appLog,
                                       helperLogURL: root.appendingPathComponent("missing-helper.log"),
                                       volumesConfigURL: root.appendingPathComponent("missing-volumes.json"),
                                       unifiedLogWindow: "1m")
    let zip = try exporter.export(to: root)
    let unzipped = root.appendingPathComponent("out")
    let unzip = Process(); unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    unzip.arguments = ["-x", "-k", zip.path, unzipped.path]; try unzip.run(); unzip.waitUntilExit()
    let files = try FileManager.default.subpathsOfDirectory(atPath: unzipped.path)
    guard let unifiedLogPath = files.first(where: { $0.hasSuffix("unified.log") }) else {
        throw ManualTestFailure.failed("unified.log missing from bundle")
    }
    let unifiedLog = try String(contentsOf: unzipped.appendingPathComponent(unifiedLogPath), encoding: .utf8)
    try expect(!unifiedLog.contains("Bad predicate"), "log show rejected the predicate: \(unifiedLog)")
}

func testL10nEveryKeyExistsInAllLanguages() throws {
    for language in [ResolvedLanguage.zh, .en, .ko, .ja, .ru] {
        let table = L10n.table(language)
        for key in L10n.allKeys {
            try expect(!(table[key] ?? "").isEmpty, "\(language.rawValue) missing key \(key)")
        }
    }
}

func testL10nPlaceholdersMatchEnglish() throws {
    let english = L10n.table(.en)
    func placeholders(_ s: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%\\d+\\$@")
        return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { String(s[Range($0.range, in: s)!]) }.sorted()
    }
    for language in [ResolvedLanguage.zh, .ko, .ja, .ru] {
        for (key, value) in L10n.table(language) {
            try expect(placeholders(value) == placeholders(english[key] ?? ""), "\(language.rawValue) placeholder mismatch for \(key)")
        }
    }
}

func testResolvedLanguageFromSystemCodes() throws {
    try expect(ResolvedLanguage.resolve(.system, systemLanguageCode: "zh") == .zh, "zh")
    try expect(ResolvedLanguage.resolve(.system, systemLanguageCode: "ja") == .ja, "ja")
    try expect(ResolvedLanguage.resolve(.system, systemLanguageCode: "ko") == .ko, "ko")
    try expect(ResolvedLanguage.resolve(.system, systemLanguageCode: "ru") == .ru, "ru")
    try expect(ResolvedLanguage.resolve(.system, systemLanguageCode: "de") == .en, "de falls back to en")
    try expect(ResolvedLanguage.resolve(.korean, systemLanguageCode: "zh") == .ko, "explicit choice wins")
}

func testL10nFallsBackToEnglishThenKey() throws {
    try expect(L10n.t(L10nKey(rawValue: "no.such.key"), args: [], in: .ja) == "no.such.key", "unknown key returns key")
    try expect(L10n.t(.settingsLanguage, args: [], in: .zh) == "语言", "zh settings.language")
    try expect(L10n.t(.settingsLanguage, args: [], in: .en) == "Language", "en settings.language")
}

/// Controller ruling: `L10n.t` must never crash when fewer args are supplied than the format
/// has placeholders — `String(format:)` with positional `%n$@` reads directly into the array by
/// index, so short arrays are undefined behavior/a crash, not a graceful no-op. `alert.ntfs.mountFailed`
/// (`%1$@ %2$@` in every table) is used as a real two-placeholder key rather than a throwaway
/// test-only one.
func testL10nPadsMissingPositionalArgsInsteadOfCrashing() throws {
    let oneArgResult = L10n.t(.alertNTFSMountFailed, args: ["MyDisk"], in: .en)
    try expect(oneArgResult.contains("MyDisk"), "Supplying only 1 of 2 positional args should not crash and should still contain the supplied arg")

    // Zero args against a placeholder-bearing key must not leak literal "%1$@"/"%2$@" into the
    // result — it must be fully formatted, with every placeholder replaced by "".
    let englishTemplate = L10n.table(.en)["alert.ntfs.mountFailed"]!
    let expectedZeroArgsResult = englishTemplate
        .replacingOccurrences(of: "%1$@", with: "")
        .replacingOccurrences(of: "%2$@", with: "")
    // Pin the resolved language deterministically via the public `t(_:args:)` overload (what
    // real callers use), rather than relying on the test machine's system locale.
    let previousLanguageForZeroArgsCheck = L10n.language
    L10n.setLanguage(.english)
    let zeroArgsResult = L10n.t(.alertNTFSMountFailed, args: [])
    L10n.setLanguage(previousLanguageForZeroArgsCheck)
    try expect(!zeroArgsResult.isEmpty, "Calling t(_:args:) with zero args against a key that requires args should still return safely, not crash")
    try expect(!zeroArgsResult.contains("%"), "Zero args against a placeholder-bearing key must not leak a literal \"%1$@\"/\"%2$@\" into the result")
    try expect(zeroArgsResult == expectedZeroArgsResult, "Zero args should format the English template with every placeholder replaced by an empty string")

    // A key with NO positional placeholders (`settings.language` — no "%" at all in any table)
    // must return the raw template unchanged when called with zero args.
    let noPlaceholderResult = L10n.t(.settingsLanguage, args: [], in: .en)
    try expect(noPlaceholderResult == "Language", "A key with no placeholders should return its template unchanged with zero args")
}

func testAppSettingsDecodesLegacyJSONWithoutLanguageField() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let legacyJSON = """
    {"logLevel":0,"openFinderAfterMount":true}
    """
    try legacyJSON.write(to: directory.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    let store = JSONAppSettingsStore(directory: directory)

    let settings = try store.load()

    try expect(settings.language == .system, "Settings without a language field should default to .system")
    try expect(settings.languageWasPresent == false, "languageWasPresent should be false when the language key is missing")
}

func testAppSettingsLanguageRoundTripsForEachCase() throws {
    for language in AppLanguage.allCases {
        let settings = AppSettings(language: language)
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)

        try expect(decoded.language == language, "AppSettings.language did not round trip for \(language)")
        try expect(decoded.languageWasPresent == true, "languageWasPresent should be true once a language key was decoded")
    }
}

func testLanguageMigrationMapsLegacyChineseValueWhenLanguageFieldMissing() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let legacyJSON = """
    {"logLevel":0,"openFinderAfterMount":true}
    """
    try legacyJSON.write(to: directory.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    let decodedWithoutLanguage = try JSONAppSettingsStore(directory: directory).load()

    let migrated = LanguageMigration.migrate(settings: decodedWithoutLanguage, legacyValue: "chinese")

    try expect(migrated?.language == .chinese, "Migration should map the legacy \"chinese\" value to AppLanguage.chinese")
}

func testLanguageMigrationReturnsNilWithoutLegacyValue() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let legacyJSON = """
    {"logLevel":0,"openFinderAfterMount":true}
    """
    try legacyJSON.write(to: directory.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    let decodedWithoutLanguage = try JSONAppSettingsStore(directory: directory).load()

    let migrated = LanguageMigration.migrate(settings: decodedWithoutLanguage, legacyValue: nil)

    try expect(migrated == nil, "Migration should return nil when there is no legacy UserDefaults value")
}

func testLanguageMigrationReturnsNilWhenLanguageWasAlreadyPresent() throws {
    let settings = AppSettings(language: .english)

    let migrated = LanguageMigration.migrate(settings: settings, legacyValue: "chinese")

    try expect(migrated == nil, "Migration should return nil once settings.json already has a language field")
}

/// Important 2 (final review): a missing `settings.json` (the case for a user who picked a
/// language in 0.1.52 — before the `language` field existed — but never opened Settings again
/// since upgrading, so no settings.json was ever written) must still let `LanguageMigration`
/// run. Previously `JSONAppSettingsStore.load()` returned a fresh `AppSettings()` for a missing
/// file, which defaults `languageWasPresent` to `true` — the exact same value as a settings.json
/// that legitimately has no legacy language to migrate — so `LanguageMigration.migrate` always
/// bailed out via its `guard !settings.languageWasPresent` for these users.
func testLanguageMigrationRunsWhenSettingsFileIsMissingEntirely() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    // Deliberately do NOT create `directory` or write any settings.json into it — this is the
    // "never opened Settings since upgrading" case, not the "settings.json predates the
    // language field" case (which is covered by testAppSettingsDecodesLegacyJSONWithoutLanguageField).
    let store = JSONAppSettingsStore(directory: directory)

    let loaded = try store.load()
    try expect(loaded.languageWasPresent == false, "Loading with no settings.json at all must still report languageWasPresent == false so migration runs")

    let migrated = LanguageMigration.migrate(settings: loaded, legacyValue: "english")
    try expect(migrated?.language == .english, "Migration should map the legacy \"english\" UserDefaults value to AppLanguage.english even when settings.json never existed")

    try store.save(migrated!)
    let reloaded = try store.load()
    try expect(reloaded.language == .english, "The migrated language must actually be persisted to disk")
}

func testAppSettingsEqualityIgnoresLanguageWasPresent() throws {
    let freshlyConstructed = AppSettings(language: .chinese)
    try expect(freshlyConstructed.languageWasPresent == true, "AppSettings() should default languageWasPresent to true")

    // Loading from a settings.json that already has the language field set gives
    // languageWasPresent == true too, but via a different code path (decode, not init) — same
    // content, different provenance either way. The real regression case is a missing-file load
    // (languageWasPresent == false); equality must ignore the flag in both directions.
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = JSONAppSettingsStore(directory: directory)
    let loadedFromMissingFile = try store.load()

    try expect(loadedFromMissingFile.languageWasPresent == false, "Loading from a missing file should mark languageWasPresent == false")
    try expect(AppSettings() == loadedFromMissingFile, "AppSettings equality must ignore languageWasPresent and compare only actual settings content")
    try expect(freshlyConstructed != loadedFromMissingFile, "Sanity check: settings with a different language must still compare unequal")
}

func testAppSettingsUpdatingPreservesLanguageWhenChangingUnrelatedField() throws {
    let original = AppSettings(logLevel: .info, openFinderAfterMount: true, autoMountNTFSReadWrite: false, language: .chinese)

    let updated = original.updating(logLevel: .error)

    try expect(updated.language == .chinese, "updating(logLevel:) must not reset language back to .system")
    try expect(updated.logLevel == .error, "updating(logLevel:) should apply the requested change")
    try expect(updated.openFinderAfterMount == true, "updating(logLevel:) must not touch unrelated fields")
    try expect(updated.autoMountNTFSReadWrite == false, "updating(logLevel:) must not touch unrelated fields")
}

func testAppSettingsUpdatingCanChangeLanguageDirectly() throws {
    let original = AppSettings(language: .english)

    let updated = original.updating(language: .korean)

    try expect(updated.language == .korean, "updating(language:) should apply the requested language")
    try expect(updated.logLevel == original.logLevel, "updating(language:) must not touch unrelated fields")
}

func testLocalizationFolderCandidatesForEachResolvedLanguage() throws {
    try expect(localizationFolderCandidates(for: .zh) == ["zh_CN"], "zh candidates")
    try expect(localizationFolderCandidates(for: .ja) == ["ja"], "ja candidates")
    try expect(localizationFolderCandidates(for: .ko) == ["ko"], "ko candidates")
    try expect(localizationFolderCandidates(for: .ru) == ["ru"], "ru candidates")
    try expect(localizationFolderCandidates(for: .en) == ["en", "Base"], "en candidates should fall back to Base")
}

private final class ManualClockBox {
    var nanos: UInt64 = 0
}

func testMainThreadPingPongNoStallWhenPongsArrivePromptly() throws {
    let clockBox = ManualClockBox()
    let detector = MainThreadPingPong(thresholdMs: 400, clock: { clockBox.nanos })

    for _ in 0..<5 {
        let tick = detector.tick()
        try expect(tick.stall == nil, "No stall expected while pongs arrive promptly")
        if tick.shouldSendPing {
            clockBox.nanos += 50_000_000 // pong runs 50ms after the ping was sent
            try expect(detector.recordPong() == nil, "A prompt pong must not report a recovery (nothing was ever flagged as stalled)")
        }
        clockBox.nanos += 150_000_000 // advance toward the next tick
    }
}

func testMainThreadPingPongReportsStallOncePastThreshold() throws {
    let clockBox = ManualClockBox()
    let detector = MainThreadPingPong(thresholdMs: 400, clock: { clockBox.nanos })

    let firstTick = detector.tick()
    try expect(firstTick.shouldSendPing, "First tick with no outstanding ping should send one")
    try expect(firstTick.stall == nil, "No stall on the tick that sends the ping")

    // Advance well past the threshold without the pong ever running.
    clockBox.nanos += 900_000_000
    let secondTick = detector.tick()
    try expect(!secondTick.shouldSendPing, "Should not send a second ping while one is outstanding")
    guard let stall = secondTick.stall else {
        throw ManualTestFailure.failed("Expected a stall to be reported once the outstanding ping crossed the threshold")
    }
    try expect(stall.gapMs >= 900, "Stall gap should reflect the elapsed time since the ping was sent, got \(stall.gapMs)")

    // A further tick before the pong arrives must not report the same stall again.
    clockBox.nanos += 100_000_000
    let thirdTick = detector.tick()
    try expect(thirdTick.stall == nil, "Stall should be reported only once until the pong arrives")
}

func testMainThreadPingPongRecoveryDurationMeasuredFromPingSentAt() throws {
    let clockBox = ManualClockBox()
    let detector = MainThreadPingPong(thresholdMs: 400, clock: { clockBox.nanos })

    _ = detector.tick() // sends a ping at t=0
    clockBox.nanos += 900_000_000 // 900ms later, still no pong
    let stallTick = detector.tick()
    try expect(stallTick.stall != nil, "Expected a stall to be reported before recovery")

    clockBox.nanos += 100_000_000 // pong finally runs at t=1000ms
    guard let recovery = detector.recordPong() else {
        throw ManualTestFailure.failed("Expected a recovery event once the pong for a reported stall arrives")
    }
    try expect(recovery.durationMs == 1000, "Recovery duration must be measured from when the ping was sent, got \(recovery.durationMs)")
}

func testMainThreadPingPongLargeTickGapWithoutOutstandingPingIsNotAStall() throws {
    let clockBox = ManualClockBox()
    let detector = MainThreadPingPong(thresholdMs: 400, clock: { clockBox.nanos })

    let firstTick = detector.tick()
    try expect(firstTick.shouldSendPing, "First tick should send a ping")
    clockBox.nanos += 50_000_000
    try expect(detector.recordPong() == nil, "Prompt pong should not report a recovery")

    // Simulate App Nap / timer coalescing: the next tick doesn't fire for a long time,
    // but there is no outstanding ping at that point since the previous one already
    // completed above.
    clockBox.nanos += 5_000_000_000
    let laterTick = detector.tick()
    try expect(laterTick.stall == nil, "A large gap between ticks with no outstanding ping must not be reported as a stall")
    try expect(laterTick.shouldSendPing, "The later tick should still send a fresh ping since none was outstanding")
}

func testMountPlannerShouldOpenFinderAfterMountRespectsSetting() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = VolumeConfig(name: "Team", protocolType: .smb, server: "nas.local", remotePath: "team", username: "mei", mountPoint: "/Volumes/Team", checkIntervalSeconds: 60, isEnabled: true)

    let defaultPlanner = MountPlanner(settingsStore: JSONAppSettingsStore(directory: directory))
    try expect(defaultPlanner.shouldOpenFinderAfterMount(for: config), "Default setting should open Finder after mount")

    let disabledSettingsStore = JSONAppSettingsStore(directory: directory)
    try disabledSettingsStore.save(AppSettings(openFinderAfterMount: false))
    let disabledPlanner = MountPlanner(settingsStore: disabledSettingsStore)
    try expect(!disabledPlanner.shouldOpenFinderAfterMount(for: config), "Disabled setting should not open Finder after mount")
}

func testNTFSDiskClassifierIdentifiesNTFSPersonality() throws {
    try expect(NTFSDiskClassifier.isNTFSFileSystem(personality: "Windows_NTFS") == true, "Windows_NTFS should classify as NTFS")
    try expect(NTFSDiskClassifier.isNTFSFileSystem(personality: "ntfs") == true, "lowercase ntfs should classify as NTFS")
    try expect(NTFSDiskClassifier.isNTFSFileSystem(personality: "Windows_FAT_32") == false, "FAT32 should not classify as NTFS")
    try expect(NTFSDiskClassifier.isNTFSFileSystem(personality: nil) == false, "nil personality should not classify as NTFS")
}

func testNTFSDiskClassifierIgnoresAlreadyMountedByOurDriver() throws {
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "fusefs_ntfs") == true, "fusefs_ntfs mounts should be recognized as already ours")
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "ntfs") == false, "native read-only ntfs mounts are not yet ours")
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: nil) == false, "nil mounted filesystem is not ours")
}

func testNTFSVolumeRoundTripsThroughJSON() throws {
    let volume = NTFSVolume(bsdName: "disk4s1", volumeName: "MY USB", devicePath: "/dev/disk4s1", mountPoint: "/Volumes/MY USB", mountedAt: Date(timeIntervalSince1970: 1_700_000_000), backend: .macFUSELocal, mountSource: "/dev/disk9s1")

    let data = try JSONEncoder().encode(volume)
    let decoded = try JSONDecoder().decode(NTFSVolume.self, from: data)

    try expect(decoded == volume, "NTFSVolume JSON round trip failed")
}

func testNTFSMountedVolumesStoreAddLoadRemove() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = NTFSMountedVolumesStore(directory: directory)

    let missing = try store.load()
    try expect(missing == [], "Missing store should load as empty array")

    let volume = NTFSVolume(bsdName: "disk4s1", volumeName: "USB", devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", mountedAt: Date(timeIntervalSince1970: 1_700_000_000))
    try store.add(volume)
    let loaded = try store.load()
    try expect(loaded == [volume], "Added volume did not load back")

    try store.remove(bsdName: "disk4s1")
    let afterRemove = try store.load()
    try expect(afterRemove == [], "Removed volume should no longer be present")
}

func testNTFSMountedVolumesStoreAddReplacesSameBSDName() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = NTFSMountedVolumesStore(directory: directory)

    let first = NTFSVolume(bsdName: "disk4s1", volumeName: "USB", devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", mountedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let second = NTFSVolume(bsdName: "disk4s1", volumeName: "USB Renamed", devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB Renamed", mountedAt: Date(timeIntervalSince1970: 1_700_000_100))
    try store.add(first)
    try store.add(second)

    let loaded = try store.load()
    try expect(loaded == [second], "Re-adding the same bsdName should replace, not duplicate")
}

func testNTFSHelperRequestRoundTripsThroughJSON() throws {
    let request = NTFSHelperRequest(action: .mount, devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", volumeName: "USB")

    let encoded = try NTFSHelperWireFormat.encode(request)
    let decoded = try NTFSHelperWireFormat.decodeRequest(encoded)

    try expect(decoded == request, "NTFSHelperRequest did not round trip through the wire format")
    try expect(encoded.last == 0x0A, "Encoded request must end with a newline delimiter")
}

func testNTFSHelperResponseRoundTripsThroughJSON() throws {
    let response = NTFSHelperResponse(success: false, message: "mount failed")

    let encoded = try NTFSHelperWireFormat.encode(response)
    let decoded = try NTFSHelperWireFormat.decodeResponse(encoded)

    try expect(decoded == response, "NTFSHelperResponse did not round trip through the wire format")
    try expect(encoded.last == 0x0A, "Encoded response must end with a newline delimiter")
}

func testNTFSHelperResponseRoundTripsRecoveredFromHibernation() throws {
    let response = NTFSHelperResponse(success: true, message: "", recoveredFromHibernation: true)

    let encoded = try NTFSHelperWireFormat.encode(response)
    let decoded = try NTFSHelperWireFormat.decodeResponse(encoded)

    try expect(decoded == response, "NTFSHelperResponse.recoveredFromHibernation did not round trip through the wire format")
    try expect(decoded.recoveredFromHibernation, "Decoded response should preserve recoveredFromHibernation=true")
}

func testNTFSHelperRequestValidatorRejectsMountPointOutsideVolumes() throws {
    let request = NTFSHelperRequest(action: .unmount, mountPoint: "/etc/passwd")

    let error = NTFSHelperRequestValidator.validate(request)

    try expect(error != nil, "A mountPoint outside /Volumes must be rejected")
}

func testNTFSHelperRequestValidatorAcceptsMountPointUnderVolumes() throws {
    let request = NTFSHelperRequest(action: .unmount, mountPoint: "/Volumes/USB")

    let error = NTFSHelperRequestValidator.validate(request)

    try expect(error == nil, "A mountPoint under /Volumes should be accepted, got: \(error ?? "")")
}

func testNTFSHelperRequestValidatorRejectsMountActionWithoutDevicePath() throws {
    let request = NTFSHelperRequest(action: .mount, devicePath: nil, mountPoint: "/Volumes/USB")

    let error = NTFSHelperRequestValidator.validate(request)

    try expect(error != nil, "A mount action without devicePath must be rejected")
}

func testNTFSHelperValidatorRequiresDeviceForInterceptedPreparation() throws {
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        mountPoint: "/Volumes/X")) != nil, "device path required")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/X", expectedMediaRegistryID: 1)) == nil, "valid request")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/tmp/X")) != nil, "must stay under /Volumes")
}

func testNTFSHelperValidatorRequiresDirectChildOfVolumesForInterceptedPreparation() throws {
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/A/B", expectedMediaRegistryID: 1)) != nil,
        "nested folder must be rejected")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/../etc", expectedMediaRegistryID: 1)) != nil,
        "dot-dot name must be rejected")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/A/B", expectedMediaRegistryID: 1)) == nil,
        "mounted-disk preparation keeps its existing rules")
}

func testNTFSHelperDirectChildOfVolumesName() throws {
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/My Disk 1") == "My Disk 1", "plain name")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/A/B") == nil, "nested")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/A/") == nil, "trailing slash")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/") == nil, "empty name")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/.") == nil, "dot")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/..") == nil, "dot-dot")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/tmp/X") == nil, "outside /Volumes")
    try expect(NTFSHelperRequestValidator.directChildNameUnderVolumes("/Volumes/X\u{0}") == nil, "NUL byte")
}

func testNTFSHelperClientPrepareLocalMountGuardsActionBeforeConnecting() throws {
    // No socket exists at this path: an accepted action fails at connect,
    // a rejected one never gets that far.
    let client = NTFSHelperClient(socketPath: "/nonexistent/autovolume-test.sock")
    let rejected = client.prepareLocalMount(NTFSHelperRequest(action: .mount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/X"))
    try expect(rejected.0.message == "invalid local NTFS request" && rejected.1 == nil,
               "non-prepare action must be rejected before connecting")
    let intercepted = client.prepareLocalMount(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/X", expectedMediaRegistryID: 1))
    try expect(intercepted.0.message.hasPrefix("could not connect") && intercepted.1 == nil,
               "intercepted preparation must pass the client action guard")
}

func testNTFSHelperRequestValidatorRejectsLocalPreparationWithoutDevicePath() throws {
    let request = NTFSHelperRequest(action: .prepareLocalMount, mountPoint: "/Volumes/USB")
    try expect(NTFSHelperRequestValidator.validate(request) == "devicePath is required for mount", "Local preparation must require an explicit device")
}

func testNTFSLocalDevicePolicyRejectsUnsafeTargets() throws {
    let externalSlice = NTFSLocalDeviceFacts(
        bsdName: "disk4s1", volumeKind: "ntfs", mediaContent: "Windows_NTFS",
        isInternal: false, isWhole: false, isLeaf: true, isWritable: true,
        isNetwork: false, mountPoint: "/Volumes/Clean")
    try expect(NTFSLocalDevicePolicy.accepts(externalSlice, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/Clean"), "External NTFS slice should pass")
    var unsafe = externalSlice
    unsafe.isInternal = true
    try expect(!NTFSLocalDevicePolicy.accepts(unsafe, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/Clean"), "Internal disk must fail")
    unsafe = externalSlice
    unsafe.isWhole = true
    try expect(!NTFSLocalDevicePolicy.accepts(unsafe, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/Clean"), "Whole disk must fail")
    unsafe = externalSlice
    unsafe.volumeKind = "apfs"
    unsafe.mediaContent = "Apple_APFS"
    try expect(!NTFSLocalDevicePolicy.accepts(unsafe, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/Clean"), "Non-NTFS must fail")
    unsafe = externalSlice
    unsafe.deviceProtocol = "Disk Image"
    try expect(!NTFSLocalDevicePolicy.accepts(unsafe, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/Clean"), "Disk image must fail")
    try expect(!NTFSLocalDevicePolicy.accepts(externalSlice, expectedBSDName: "disk9s1", expectedMountPoint: "/Volumes/Clean"), "Wrong BSD name must fail")
    try expect(!NTFSLocalDevicePolicy.accepts(externalSlice, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/Other"), "Wrong mount point must fail")
}

func testNTFSLocalDevicePolicyAcceptsUnmountedExternalSliceOnly() throws {
    let unmounted = NTFSLocalDeviceFacts(bsdName: "disk4s1", volumeKind: "ntfs", mediaContent: "Windows_NTFS",
        isInternal: false, isWhole: false, isLeaf: true, isWritable: true, isNetwork: false, mountPoint: "")
    try expect(NTFSLocalDevicePolicy.acceptsUnmounted(unmounted, expectedBSDName: "disk4s1"), "unmounted external NTFS slice")
    var mounted = unmounted; mounted.mountPoint = "/Volumes/X"
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(mounted, expectedBSDName: "disk4s1"), "a mounted slice is not the intercepted case")
    var internalDisk = unmounted; internalDisk.isInternal = true
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(internalDisk, expectedBSDName: "disk4s1"), "internal disk (Boot Camp) refused")
    var image = unmounted; image.deviceProtocol = "Disk Image"
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(image, expectedBSDName: "disk4s1"), "disk image refused")
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(unmounted, expectedBSDName: "disk5s1"), "bsd mismatch refused")
    try expect(NTFSLocalDevicePolicy.accepts(mounted, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/X"), "existing mounted path unchanged")
}

func testNTFSLocalMountRunnerUsesInheritedDescriptorAndFSKit() throws {
    let arguments = NTFSLocalMountRunner.arguments(mountPoint: "/Volumes/Clean", volumeName: "Clean")
    try expect(arguments.first == "/dev/fd/3", "NTFS driver must only receive the inherited descriptor")
    try expect(arguments.contains("-obackend=fskit") && arguments.contains("-olocal"), "Local FSKit options are required")
    try expect(arguments.contains("-ostreams_interface=openxattr"),
        "Finder copies need macOS extended attributes stored as NTFS streams")
    try expect(!arguments.contains("-oallow_other"), "Local NTFS mount must not expand access to other users")
}

func testNTFSLocalMountLookupRequiresExactMountPoint() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try expect(NTFSLocalMountRunner.mountEntry(at: "/") != nil,
               "The system root must appear in the cached mount table")
    try expect(NTFSLocalMountRunner.mountEntry(at: folder.path) == nil,
               "An ordinary folder must not inherit its parent volume's mount identity")
}

func testNTFSLocalMountRunnerReportsDriverError() throws {
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("ntfs-driver-error-\(UUID().uuidString)")
    try "#!/bin/sh\necho 'driver probe failure' >&2\nexit 19\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }
    let descriptor = open("/dev/null", O_RDONLY)
    try expect(descriptor >= 0, "Test descriptor must open")
    defer { close(descriptor) }
    let response = NTFSLocalMountRunner.mount(descriptor: descriptor, executable: script.path,
                                              mountPoint: "/Volumes/NTFSTest", volumeName: "NTFSTest",
                                              verifySignature: false)
    try expect(!response.success && response.message.contains("driver probe failure"),
               "A failed driver must report stderr, got \(response.message)")
}

func runLocalMountRunnerWithDriverScript(stderrLine: String, exitCode: Int32) throws -> NTFSHelperResponse {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ntfs-runner-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appendingPathComponent("driver.sh")
    try "#!/bin/sh\necho '\(stderrLine)' >&2\nexit \(exitCode)\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let descriptor = open("/dev/null", O_RDONLY)
    try expect(descriptor >= 0, "Test descriptor must open")
    defer { close(descriptor) }
    return NTFSLocalMountRunner.mount(descriptor: descriptor, executable: script.path,
                                      mountPoint: folder.path, volumeName: "X",
                                      verifySignature: false)
}

func testNTFSLocalMountRunnerFlagsHibernatedDriverExit() throws {
    let response = try runLocalMountRunnerWithDriverScript(
        stderrLine: "The disk contains an unclean file system (0, 0). Windows is hibernated", exitCode: 14)
    try expect(!response.success && response.isHibernated == true,
               "A driver exiting 14 with a hibernation message must be flagged hibernated, got \(response)")
}

func testNTFSLocalMountRunnerDoesNotFlagOpenFailureAsHibernated() throws {
    let response = try runLocalMountRunnerWithDriverScript(
        stderrLine: "Error opening '/dev/disk4s1': Operation not permitted", exitCode: 14)
    try expect(!response.success && response.isHibernated != true,
               "A device-open failure with exit 14 must not be flagged hibernated, got \(response)")
}

func testNTFSHelperResponseDecodesWithoutHibernationField() throws {
    let decoded = try NTFSHelperWireFormat.decodeResponse(
        Data(#"{"success":false,"message":"x","recoveredFromHibernation":false}"#.utf8))
    try expect(decoded.isHibernated == nil, "An older helper response must decode with isHibernated == nil")
}

func testNTFSHelperRequestValidatorAcceptsCheckFullDiskAccessWithoutMountPoint() throws {
    let request = NTFSHelperRequest.checkFullDiskAccess()

    let error = NTFSHelperRequestValidator.validate(request)

    try expect(error == nil, "checkFullDiskAccess has no mountPoint of its own and must not be rejected for lacking one, got: \(error ?? "")")
}

func testNTFSHelperLocalUnmountRequiresRecordedSource() throws {
    let missing = NTFSHelperRequest(action: .unmountLocal, mountPoint: "/Volumes/Clean")
    try expect(NTFSHelperRequestValidator.validate(missing) != nil,
               "Local forced unmount must reject a missing mount source")
    let matching = NTFSHelperRequest(action: .unmountLocal, mountPoint: "/Volumes/Clean",
                                     mountSource: "/dev/disk9s1")
    try expect(NTFSHelperRequestValidator.validate(matching) == nil,
               "A recorded FSKit disk source should be accepted")
    let wrong = NTFSHelperRequest(action: .unmountLocal, mountPoint: "/Volumes/Clean",
                                  mountSource: "/dev/other")
    try expect(NTFSHelperRequestValidator.validate(wrong) != nil,
               "An unrelated source must be rejected")
}

func testNTFSHelperRequestCheckFullDiskAccessRoundTripsThroughJSON() throws {
    let request = NTFSHelperRequest.checkFullDiskAccess()

    let encoded = try NTFSHelperWireFormat.encode(request)
    let decoded = try NTFSHelperWireFormat.decodeRequest(encoded)

    try expect(decoded == request, "checkFullDiskAccess request did not round trip through the wire format")
    try expect(decoded.action == .checkFullDiskAccess, "Decoded action should be .checkFullDiskAccess")
}

func testFullDiskAccessCheckerReportsGrantedWhenHelperSucceeds() throws {
    let client = RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: true))
    let checker = FullDiskAccessChecker(helperClient: client)

    let status = checker.check()

    try expect(status == .granted, "Expected .granted when the helper reports success")
    try expect(client.sentRequests.first?.action == .checkFullDiskAccess, "Checker should send a checkFullDiskAccess request")
}

func testFullDiskAccessCheckerReportsDeniedWithHelperMessage() throws {
    let client = RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: false, message: "Full Disk Access is not granted to com.autovolume.ntfshelper"))
    let checker = FullDiskAccessChecker(helperClient: client)

    let status = checker.check()

    try expect(status == .denied(message: "Full Disk Access is not granted to com.autovolume.ntfshelper"), "Expected .denied with the helper's message, got \(status)")
}

func testFullDiskAccessCheckerReportsNotInstalledWhenHelperUnreachable() throws {
    let client = RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: false, message: "could not connect to NTFSPrivilegedHelper (errno 2)"))
    let checker = FullDiskAccessChecker(helperClient: client)

    let status = checker.check()

    try expect(status == .notInstalled, "A helper that isn't running yet should read as .notInstalled, not .denied, got \(status)")
}

func testNTFSDriverPathsAreUnderPrivilegedHelperTools() throws {
    try expect(NTFSDriverPaths.installDirectory == "/Library/PrivilegedHelperTools/com.autovolume.ntfsdriver", "installDirectory changed unexpectedly")
    try expect(NTFSDriverPaths.ntfs3gExecutablePath == "/Library/PrivilegedHelperTools/com.autovolume.ntfsdriver/ntfs-3g", "ntfs3gExecutablePath changed unexpectedly")
}

func testNTFSMountPlannerUnmountUsesDiskutil() throws {
    let planner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)

    let plan = planner.unmountReadOnlyPlan(mountPoint: "/Volumes/USB")

    try expect(plan.executable == "/usr/sbin/diskutil", "Unmount plan should use diskutil")
    try expect(plan.arguments == ["unmount", "/Volumes/USB"], "Unmount plan arguments did not match")
}

func testNTFSMountPlannerForceUnmountIsRestrictedToOurFUSEMount() throws {
    let planner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)
    let plan = planner.forceUnmountOwnedMountPlan(mountPoint: "/Volumes/Clean")
    try expect(plan.executable == "/sbin/umount", "Fallback should use the system unmount tool")
    try expect(plan.arguments == ["-f", "/Volumes/Clean"], "Fallback arguments changed")
    try expect(NTFSMountPlanner.isOurFUSETMount(fileSystem: "nfs", source: "fuse-t:/Clean"), "FUSE-T mount should be recognized")
    try expect(!NTFSMountPlanner.isOurFUSETMount(fileSystem: "nfs", source: "nas:/video"), "Foreign NFS mount must be excluded")
    try expect(!NTFSMountPlanner.isOurFUSETMount(fileSystem: "apfs", source: "fuse-t:/Clean"), "A different filesystem must be excluded")
}

func testNTFSMountPlannerMountUsesBundledNtfs3g() throws {
    let planner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)

    let plan = planner.mountReadWritePlan(devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", volumeName: nil)

    try expect(plan.executable == NTFSDriverPaths.ntfs3gExecutablePath, "Mount plan should invoke the installed ntfs-3g binary")
    try expect(plan.arguments == ["/dev/disk4s1", "/Volumes/USB", "-olocal", "-oallow_other", "-oauto_xattr", "-onosuid", "-onoexec"], "Mount plan arguments did not match the researched invocation when no volume name is known")
}

/// Reproduces the real-world bug found while testing on macOS 27: without an explicit
/// `-o volname=`, ntfs-3g/FUSE-T names the mount after the mount point's last path component,
/// not the disk's actual name — happening to match today only because DiskArbitration's initial
/// auto-mount path already used the volume's name, not because that's guaranteed. Passing the
/// real volume name explicitly removes that fragile coincidence.
func testNTFSMountPlannerMountSetsVolnameFromVolumeName() throws {
    let planner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)

    let plan = planner.mountReadWritePlan(devicePath: "/dev/disk4s1", mountPoint: "/Volumes/数据", volumeName: "数据")

    try expect(plan.arguments.contains("-ovolname=数据"), "Mount plan should pass the real volume name as -o volname, got \(plan.arguments)")
}

/// A comma in the volume name would otherwise be misread by libfuse's `-o` parser as the start
/// of a second, bogus option (no escape syntax exists for commas within a single `-o` value).
func testNTFSMountPlannerMountSanitizesCommasInVolumeName() throws {
    let planner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)

    let plan = planner.mountReadWritePlan(devicePath: "/dev/disk4s1", mountPoint: "/Volumes/My Drive", volumeName: "My,Drive")

    try expect(plan.arguments.contains("-ovolname=My_Drive"), "Comma in volume name should be sanitized, got \(plan.arguments)")
    try expect(!plan.arguments.contains { $0.contains(",") }, "No argument should contain an unsanitized comma, got \(plan.arguments)")
}

func testNTFSMountPlannerNeverDeletesHibernationFile() throws {
    let planner = NTFSMountPlanner(ntfs3gPath: NTFSDriverPaths.ntfs3gExecutablePath)

    let plan = planner.mountReadWritePlan(devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", volumeName: nil)

    try expect(!plan.arguments.contains("-oremove_hiberfile"), "Read-write mount must never discard the Windows hibernation session, got \(plan.arguments)")
}

/// Exit code 14 is ntfs-3g's documented `NTFS_VOLUME_HIBERNATED` (ntfs-3g.probe(8)) — but only
/// when it actually got far enough to check the volume's hibernation flag. See the type's doc
/// comment for why stderr must also be checked.
func testNTFSMountFailureClassifierRecognizesHibernatedExitCode() throws {
    try expect(NTFSMountFailureClassifier.classify(exitCode: 14, stderr: "Windows is hibernated, refused to mount.") == .hibernated, "Exit code 14 with a genuine hibernation message must classify as hibernated")
}

func testNTFSMountFailureClassifierTreatsOtherExitCodesAsOther() throws {
    try expect(NTFSMountFailureClassifier.classify(exitCode: 0, stderr: "") == .other, "Exit code 0 (success) must not classify as hibernated")
    try expect(NTFSMountFailureClassifier.classify(exitCode: 1, stderr: "") == .other, "An unrelated failure exit code must not classify as hibernated")
    try expect(NTFSMountFailureClassifier.classify(exitCode: 13, stderr: "") == .other, "Exit code 13 (not the documented hibernation code) must not classify as hibernated")
}

/// Reproduces a real, field-observed false positive: ntfs-3g maps a plain device-`open(2)`
/// failure (e.g. `EPERM`) to the same exit code 14 as genuine hibernation, but with stderr
/// starting "Error opening '/dev/diskN': ..." — it never got far enough to read the volume's
/// hibernation flag at all. It must be reported as a device access failure,
/// not as a hibernated volume.
func testNTFSMountFailureClassifierDoesNotTreatDeviceOpenFailureAsHibernated() throws {
    let stderr = "Error opening '/dev/disk4s3': Operation not permitted\nFailed to mount '/dev/disk4s3': Operation not permitted\nThe NTFS partition is in an unsafe state."
    try expect(NTFSMountFailureClassifier.classify(exitCode: 14, stderr: stderr) == .other, "Exit code 14 caused by a device-open failure must not classify as hibernated")
}

func testNTFSDriverInstallerDetectsFUSETInstalledMarker() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let markerPath = directory.appendingPathComponent("uninstall.sh").path
    try "".write(toFile: markerPath, atomically: true, encoding: .utf8)

    let installer = NTFSDriverInstaller(fuseTMarkerPath: markerPath)

    try expect(installer.isFUSETInstalled() == true, "Installer should report FUSE-T installed when the marker file exists")
}

func testNTFSDriverInstallerDetectsFUSETMissingMarker() throws {
    let installer = NTFSDriverInstaller(fuseTMarkerPath: "/tmp/\(UUID().uuidString)/does-not-exist.sh")

    try expect(installer.isFUSETInstalled() == false, "Installer should report FUSE-T not installed when the marker file is missing")
}

func testNTFSDriverInstallerRequiresMacFUSE55ForLocalMount() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let plist = directory.appendingPathComponent("Info.plist")
    let library = directory.appendingPathComponent("libfuse.2.dylib")
    try Data().write(to: library)
    let installer = NTFSDriverInstaller(macFUSEInfoPlistPath: plist.path, macFUSELibraryPath: library.path)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "5.4.0"], format: .xml, options: 0).write(to: plist)
    try expect(!installer.isMacFUSELocalAvailable(), "macFUSE 5.4 lacks the local Finder fix")
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "5.5.0"], format: .xml, options: 0).write(to: plist)
    try expect(installer.isMacFUSELocalAvailable(), "macFUSE 5.5 should allow local mounts")
}

func testNTFSDeviceInventoryIncludesUnmountedExternalNTFS() throws {
    let list: [String: Any] = ["AllDisksAndPartitions": [
        ["DeviceIdentifier": "disk4", "Partitions": [
            ["DeviceIdentifier": "disk4s1", "Content": "Windows_NTFS", "VolumeName": "Backup", "Size": 32_000_000_000],
            ["DeviceIdentifier": "disk4s2", "Content": "Apple_APFS", "VolumeName": "Other", "Size": 1000]
        ]]
    ]]
    let data = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
    let devices = NTFSDeviceInventory.parseList(data) { _ in
        ["BusProtocol": "USB", "MountPoint": "", "WritableVolume": false]
    }
    try expect(devices.count == 1, "Only external NTFS partitions should be shown")
    try expect(devices[0].bsdName == "disk4s1" && devices[0].name == "Backup", "Device identity/name lost")
    try expect(devices[0].capacityBytes == 32_000_000_000 && devices[0].connection == "USB", "Device facts lost")
    try expect(devices[0].mountPoint == nil && !devices[0].isWritable, "Unmounted disk must not be shown as writable")
}

func testNTFSDeviceInventoryDoesNotClaimFUSETMountOwnership() throws {
    let record = NTFSVolume(bsdName: "disk4s1", volumeName: "USB", devicePath: "/dev/disk4s1",
        mountPoint: "/Volumes/USB", mountedAt: Date(), backend: .fuseT, mediaRegistryID: 42)
    try expect(NTFSDeviceInventory.hasUnverifiableFUSETRecord(record, bsdName: "disk4s1", mountPoint: nil),
               "FUSE-T record alone cannot prove a writable mount")
    try expect(!NTFSDeviceInventory.hasUnverifiableFUSETRecord(record, bsdName: "disk9s1", mountPoint: nil),
               "A different disk must not inherit the record")
    try expect(!NTFSDeviceInventory.hasUnverifiableFUSETRecord(record, bsdName: "disk4s1", mountPoint: "/Volumes/USB"),
               "A live mount point has a direct status")
}

func testMacFUSESourceRejectsTamperedDownload() throws {
    try expect(MacFUSEPackageSource.version == "5.5.0", "Installer source version must match supported local backend")
    try expect(MacFUSEPackageSource.url.host == "github.com", "Installer must use official GitHub release")
    try expect(MacFUSEPackageSource.packageSHA256.count == 64, "Privileged installer must pin the extracted package")
    try expect(!MacFUSEPackageSource.isValid(Data("tampered".utf8)), "Changed installer must be rejected")
}

func testNTFSDriverInstallerHelperInstalledMatchesDaemonPlistPresence() throws {
    let installer = NTFSDriverInstaller()

    let matchesRealFilesystemState = installer.isHelperInstalled() == FileManager.default.fileExists(atPath: NTFSHelperSocket.daemonPlistInstallPath)

    try expect(matchesRealFilesystemState, "isHelperInstalled() should reflect whether the daemon plist exists on disk")
}

func testNTFSDriverInstallerTreatsMismatchedBuildStampAsNotInstalled() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stamp = directory.appendingPathComponent("installed-build")
    let plist = directory.appendingPathComponent("daemon.plist")
    let installer = NTFSDriverInstaller(fuseTMarkerPath: "/nonexistent", versionStampPath: stamp.path, daemonPlistPath: plist.path)

    try "49".write(to: stamp, atomically: true, encoding: .utf8)
    try expect(!installer.isHelperInstalled(expectedBuild: "49"), "Matching stamp without daemon plist must not count as installed")

    try "x".write(to: plist, atomically: true, encoding: .utf8)
    try expect(!installer.isHelperInstalled(expectedBuild: "50"), "Stamp 49 must not satisfy expected build 50")
    try expect(installer.isHelperInstalled(expectedBuild: "49"), "Matching stamp plus daemon plist counts as installed")
    try expect(installer.isHelperInstalled(), "Legacy isHelperInstalled() still checks plist presence only")

    try FileManager.default.removeItem(at: stamp)
    try expect(!installer.isHelperInstalled(expectedBuild: "49"), "Missing stamp (pre-0.1.50 install) must trigger reinstall")
}

func testNTFSDriverInstallerInstallPlanWritesBuildStamp() throws {
    let plan = NTFSDriverInstaller().installPlan(
        bundledInstallerPkgPath: "/b/fuse-t.pkg", bundledHelperExecutablePath: "/b/helper",
        bundledDaemonPlistPath: "/b/daemon.plist", bundledNTFS3GPath: "/b/ntfs-3g",
        bundledNTFS3GDylibPath: "/b/libntfs-3g.89.dylib", bundledSharedDylibPath: "/b/libAutoVolumeShared.dylib",
        bundleBuild: "50"
    )
    let script = plan.arguments.joined(separator: " ")
    try expect(script.contains("printf '%s' '50' > '\(NTFSDriverPaths.versionStampPath)'"), "Install plan must write build stamp 50")
}

func testNTFSBundledInstallerPathsResolvesBundleBuildFromAppBundle() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let contentsDir = tempDir.appendingPathComponent("Test.app").appendingPathComponent("Contents")
    let resourcesDir = contentsDir.appendingPathComponent("Resources")
    try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
    let infoPlist: [String: Any] = ["CFBundleVersion": "77"]
    let plistData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
    try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))
    guard let bundle = Bundle(path: resourcesDir.path) else {
        throw ManualTestFailure.failed("Expected to construct a Bundle for the fake Resources directory")
    }

    let paths = NTFSBundledInstallerPaths(bundle: bundle)

    try expect(paths.bundleBuild == "77", "bundleBuild should be read from the app bundle's CFBundleVersion, two path components above Resources")
}

func testNTFSBundledInstallerPathsFallsBackToZeroWhenAppBundleHasNoVersion() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let resourcesDir = tempDir.appendingPathComponent("Test.app").appendingPathComponent("Contents").appendingPathComponent("Resources")
    try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
    guard let bundle = Bundle(path: resourcesDir.path) else {
        throw ManualTestFailure.failed("Expected to construct a Bundle for the fake Resources directory")
    }

    let paths = NTFSBundledInstallerPaths(bundle: bundle)

    try expect(paths.bundleBuild == "0", "bundleBuild should fall back to \"0\" when the resolved app bundle has no CFBundleVersion")
}

func testNTFSDriverInstallerBuildsSingleAdminPrivilegedInstallPlan() throws {
    let installer = NTFSDriverInstaller()

    let plan = installer.installPlan(
        bundledInstallerPkgPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/fuse-t-installer.pkg",
        bundledHelperExecutablePath: "/Applications/AutoVolume.app/Contents/Resources/NTFSPrivilegedHelper",
        bundledDaemonPlistPath: "/Applications/AutoVolume.app/Contents/Resources/com.autovolume.ntfshelper.plist",
        bundledNTFS3GPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/ntfs-3g",
        bundledNTFS3GDylibPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/libntfs-3g.89.dylib",
        bundledSharedDylibPath: "/Applications/AutoVolume.app/Contents/Frameworks/libAutoVolumeShared.dylib"
    )

    try expect(plan.executable == "/usr/bin/osascript", "Install plan should run through osascript for a single admin-privileged prompt")
    try expect(plan.arguments.count == 2 && plan.arguments[0] == "-e", "Install plan should be a single osascript -e invocation")
    let script = plan.arguments[1]
    try expect(script.contains("with administrator privileges"), "Install plan must request administrator privileges")
    try expect(script.contains("installer -pkg"), "Install plan must install the bundled FUSE-T pkg")
    try expect(script.contains(NTFSHelperSocket.helperInstallPath), "Install plan must copy the helper to its install path")
    try expect(script.contains(NTFSHelperSocket.daemonPlistInstallPath), "Install plan must copy the LaunchDaemon plist to its install path")
    try expect(script.contains(NTFSDriverPaths.sharedLibraryPath), "Install plan must copy AutoVolumeShared's dylib next to the driver so the standalone helper can load it")
    try expect(script.contains("libfuse-t.dylib"), "Install plan must link FUSE-T's installed dylib next to ntfs-3g")
    try expect(script.contains("/Library/Application Support/fuse-t/lib/libfuse-t-1.2.7.dylib"), "Install plan must use the exact library shipped by the bundled FUSE-T package")
    try expect(script.contains("codesign --verify --strict"), "Install plan must verify the installed FUSE-T library before linking it into the root driver's search path")
    try expect(script.contains("launchctl bootstrap system"), "Install plan must bootstrap the LaunchDaemon")
    try expect(script.contains("launchctl bootout system"), "Install plan must unload any existing LaunchDaemon registration before bootstrapping, to be idempotent")
    try expect(
        script.range(of: "launchctl bootout")!.lowerBound < script.range(of: "launchctl bootstrap")!.lowerBound,
        "Install plan must bootout the LaunchDaemon before bootstrapping it"
    )

    // Critical 1 (final review): reinstall must not modify live signed binaries in place.
    // The required FUSE-T library must be available before bootout, so a package failure
    // cannot leave the existing helper stopped. Every binary/dylib/plist destination is written atomically via
    // `cp -> .new` then `mv -f` rather than overwritten in place.
    let firstCpRange = script.range(of: "cp '")
    try expect(firstCpRange != nil, "Install plan must copy at least one driver artifact")
    try expect(
        script.range(of: "launchctl bootout")!.lowerBound < firstCpRange!.lowerBound,
        "Install plan must bootout the LaunchDaemon before copying any driver artifact"
    )
    try expect(
        script.contains("|| installer -pkg"),
        "Install plan must install the bundled FUSE-T version when its library is missing"
    )
    try expect(
        script.range(of: "installer -pkg")!.lowerBound < script.range(of: "launchctl bootout")!.lowerBound,
        "Install plan must finish the FUSE-T prerequisite before stopping the existing helper"
    )
    for destination in [
        NTFSDriverPaths.ntfs3gExecutablePath,
        NTFSDriverPaths.ntfs3gDylibPath,
        NTFSDriverPaths.sharedLibraryPath,
        NTFSHelperSocket.helperInstallPath,
        NTFSHelperSocket.daemonPlistInstallPath
    ] {
        try expect(
            script.contains("cp '") && script.contains("'\(destination).new'"),
            "Install plan must copy into a '.new' staging path for \(destination) rather than overwriting it in place"
        )
        try expect(
            script.contains("mv -f '\(destination).new' '\(destination)'"),
            "Install plan must atomically rename the staged '.new' file onto \(destination) via mv -f"
        )
    }
    try expect(
        script.range(of: "launchctl bootstrap system")!.lowerBound < script.range(of: "printf '%s' '0'")!.lowerBound,
        "Install plan must bootstrap the LaunchDaemon before writing the build stamp"
    )
}

func testNTFSDriverInstallerLocalPlanOmitsFUSET() throws {
    let plan = NTFSDriverInstaller().installPlan(
        bundledInstallerPkgPath: "/tmp/fuse-t.pkg",
        bundledHelperExecutablePath: "/tmp/NTFSPrivilegedHelper",
        bundledDaemonPlistPath: "/tmp/com.autovolume.ntfshelper.plist",
        bundledNTFS3GPath: "/tmp/legacy-ntfs-3g",
        bundledNTFS3GDylibPath: "/tmp/legacy-libntfs.dylib",
        bundledSharedDylibPath: "/tmp/libAutoVolumeShared.dylib",
        bundledLocalNTFS3GPath: "/tmp/local-ntfs-3g",
        bundledLocalNTFS3GDylibPath: "/tmp/local-libntfs.dylib",
        requiresFuseT: false)
    let script = plan.arguments.joined(separator: " ")
    try expect(!script.contains("installer -pkg") && !script.contains("libfuse-t.dylib"),
               "macFUSE local backend must not install or link FUSE-T")
    try expect(script.contains(NTFSHelperSocket.helperInstallPath),
               "macFUSE local backend still needs its privileged helper")
    try expect(script.contains(NTFSDriverPaths.localNTFS3GPath) &&
               script.contains(NTFSDriverPaths.localNTFS3GDylibPath),
               "Local driver and library must be installed under root ownership")
}

func testNTFSDriverInstallerIncludesNewsyslogConfWhenProvided() throws {
    let installer = NTFSDriverInstaller()

    let plan = installer.installPlan(
        bundledInstallerPkgPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/fuse-t-installer.pkg",
        bundledHelperExecutablePath: "/Applications/AutoVolume.app/Contents/Resources/NTFSPrivilegedHelper",
        bundledDaemonPlistPath: "/Applications/AutoVolume.app/Contents/Resources/com.autovolume.ntfshelper.plist",
        bundledNTFS3GPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/ntfs-3g",
        bundledNTFS3GDylibPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/libntfs-3g.89.dylib",
        bundledSharedDylibPath: "/Applications/AutoVolume.app/Contents/Frameworks/libAutoVolumeShared.dylib",
        bundledNewsyslogConfPath: "/Applications/AutoVolume.app/Contents/Resources/com.autovolume.ntfshelper.newsyslog.conf"
    )

    let script = plan.arguments[1]
    try expect(
        script.contains(NTFSHelperSocket.newsyslogConfInstallPath),
        "Install plan must copy the bundled newsyslog.d config to its install path when provided"
    )
    try expect(
        script.contains("com.autovolume.ntfshelper.newsyslog.conf"),
        "Install plan must reference the bundled newsyslog.d source file"
    )
}

func testNTFSDriverInstallerOmitsNewsyslogConfWhenNotProvided() throws {
    let installer = NTFSDriverInstaller()

    let plan = installer.installPlan(
        bundledInstallerPkgPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/fuse-t-installer.pkg",
        bundledHelperExecutablePath: "/Applications/AutoVolume.app/Contents/Resources/NTFSPrivilegedHelper",
        bundledDaemonPlistPath: "/Applications/AutoVolume.app/Contents/Resources/com.autovolume.ntfshelper.plist",
        bundledNTFS3GPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/ntfs-3g",
        bundledNTFS3GDylibPath: "/Applications/AutoVolume.app/Contents/Resources/NTFSDriver/libntfs-3g.89.dylib",
        bundledSharedDylibPath: "/Applications/AutoVolume.app/Contents/Frameworks/libAutoVolumeShared.dylib"
    )

    let script = plan.arguments[1]
    try expect(
        !script.contains(NTFSHelperSocket.newsyslogConfInstallPath),
        "Install plan must not reference the newsyslog.d install path when no bundled conf path is given, preserving backward compatibility"
    )
}

func testNTFSHelperClientReturnsFailureWhenSocketMissing() throws {
    let client = NTFSHelperClient(socketPath: "/tmp/\(UUID().uuidString)/does-not-exist.sock")

    let response = client.send(NTFSHelperRequest(action: .unmount, mountPoint: "/Volumes/USB"))

    try expect(response.success == false, "Sending to a non-existent socket should return a failure response, not crash or throw")
}

func testNTFSHelperClientConformsToProtocol() throws {
    let client: NTFSHelperClientProtocol = NTFSHelperClient(socketPath: "/tmp/\(UUID().uuidString)/does-not-exist.sock")

    let response = client.send(NTFSHelperRequest(action: .mount, devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB"))

    try expect(response.success == false, "NTFSHelperClient should be usable through NTFSHelperClientProtocol")
}

func testNTFSRemountDebouncerSuppressesWithinCooldown() throws {
    let debouncer = NTFSRemountDebouncer(cooldown: 30)
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    try expect(debouncer.shouldProcess(bsdName: "disk4s1", now: start) == true, "First occurrence should be processed")
    debouncer.markProcessed(bsdName: "disk4s1", at: start)
    try expect(debouncer.shouldProcess(bsdName: "disk4s1", now: start.addingTimeInterval(5)) == false, "Re-appearance within the cooldown window should be suppressed")
}

func testNTFSRemountDebouncerAllowsAfterCooldownExpires() throws {
    let debouncer = NTFSRemountDebouncer(cooldown: 30)
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    debouncer.markProcessed(bsdName: "disk4s1", at: start)
    try expect(debouncer.shouldProcess(bsdName: "disk4s1", now: start.addingTimeInterval(31)) == true, "Re-appearance after the cooldown window should be processed (e.g. user re-inserted the drive)")
}

func testNTFSRemountDebouncerTracksDevicesIndependently() throws {
    let debouncer = NTFSRemountDebouncer(cooldown: 30)
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    debouncer.markProcessed(bsdName: "disk4s1", at: start)
    try expect(debouncer.shouldProcess(bsdName: "disk5s1", now: start.addingTimeInterval(1)) == true, "A different device should not be suppressed by another device's cooldown")
}

func testNTFSRemountDebouncerClearAllowsImmediateReprocessing() throws {
    let debouncer = NTFSRemountDebouncer(cooldown: 30)
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    debouncer.markProcessed(bsdName: "disk4s1", at: start)
    try expect(debouncer.shouldProcess(bsdName: "disk4s1", now: start.addingTimeInterval(1)) == false, "Sanity check: should still be suppressed within the cooldown window before clearing")

    debouncer.clear(bsdName: "disk4s1")

    try expect(debouncer.shouldProcess(bsdName: "disk4s1", now: start.addingTimeInterval(1)) == true, "After clear, the same device should be processed immediately even within what would have been the cooldown window")
}

func testNTFSAutoMountServiceRecordsOnboardingAlertWhenSettingDisabled() throws {
    let settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let alertsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let volumesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: settingsDirectory)
        try? FileManager.default.removeItem(at: alertsDirectory)
        try? FileManager.default.removeItem(at: volumesDirectory)
    }
    let settingsStore = JSONAppSettingsStore(directory: settingsDirectory)
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: false))
    let commandRunner = RecordingCommandRunner()
    let helperClient = RecordingHelperClient()
    let alertStore = AlertStore(directory: alertsDirectory)
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: "/tmp/\(UUID().uuidString)/missing"),
        helperClient: helperClient,
        mountedVolumesStore: NTFSMountedVolumesStore(directory: volumesDirectory),
        commandRunner: commandRunner,
        alertStore: alertStore,
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1", volumeName: "USB", mountPoint: "/Volumes/USB", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    try expect(commandRunner.plans.isEmpty, "No install commands should run while the setting is disabled")
    try expect(helperClient.sentRequests.isEmpty, "No helper requests should be sent while the setting is disabled")
    let alerts = try alertStore.load()
    try expect(alerts.contains { $0.volumeID == NTFSAutoMountService.onboardingAlertID }, "A one-time onboarding alert should be recorded when an NTFS drive is seen with the setting disabled")
    try expect(
        alerts.contains { $0.messageKey == L10nKey.alertNTFSOnboarding.rawValue && $0.messageArgs == ["USB"] },
        "The onboarding alert should be keyed as alertNTFSOnboarding with the volume name as its arg"
    )
}

func testNTFSAutoMountServiceSkipsWhenAlreadyOwnedByOurDriver() throws {
    let settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: settingsDirectory) }
    let settingsStore = JSONAppSettingsStore(directory: settingsDirectory)
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: true))
    let commandRunner = RecordingCommandRunner()
    let helperClient = RecordingHelperClient()
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: "/tmp/\(UUID().uuidString)/missing"),
        helperClient: helperClient,
        mountedVolumesStore: NTFSMountedVolumesStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        commandRunner: commandRunner,
        alertStore: AlertStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1", volumeName: "USB", mountPoint: "/Volumes/USB", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "fusefs_ntfs")

    try expect(commandRunner.plans.isEmpty, "Disks already mounted by our own driver should not be reprocessed")
    try expect(helperClient.sentRequests.isEmpty, "Disks already mounted by our own driver should not trigger a helper request")
}

func testNTFSAutoMountServiceInstallsDriverThenSendsHelperMountRequest() throws {
    let settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let volumesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let markerDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: settingsDirectory)
        try? FileManager.default.removeItem(at: volumesDirectory)
        try? FileManager.default.removeItem(at: markerDirectory)
    }
    let settingsStore = JSONAppSettingsStore(directory: settingsDirectory)
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: true))
    let markerPath = markerDirectory.appendingPathComponent("uninstall.sh").path
    // marker does not exist yet: installer must run first
    let commandRunner = RecordingCommandRunner()
    let helperClient = RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: true))
    let volumesStore = NTFSMountedVolumesStore(directory: volumesDirectory)
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: markerPath),
        helperClient: helperClient,
        mountedVolumesStore: volumesStore,
        commandRunner: commandRunner,
        alertStore: AlertStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1", volumeName: "USB", mountPoint: "/Volumes/USB", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    try expect(commandRunner.plans.count == 1, "Expected exactly the driver install command; got \(commandRunner.plans.count)")
    try expect(commandRunner.plans[0].executable == "/usr/bin/osascript", "The one command run by the Agent should be the driver install")
    try expect(helperClient.sentRequests.count == 1, "Expected exactly one mount request sent to the helper")
    try expect(helperClient.sentRequests[0] == NTFSHelperRequest(action: .mount, devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", volumeName: "USB"), "Helper request did not match expected mount request")
    let volumes = try volumesStore.load()
    try expect(volumes.contains { $0.bsdName == "disk4s1" }, "The remounted volume should be recorded in NTFSMountedVolumesStore")
}

func testNTFSAutoMountServiceUsesLocalDescriptorWhenSelected() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let marker = base.appendingPathComponent("fuse-t-installed")
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    try Data().write(to: daemon)
    let bundled = NTFSBundledInstallerPaths()
    try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    let helper = RecordingLocalDescriptorClient()
    var launched = false
    var claimed = false
    var released = false
    var macFUSEAvailable = false
    let service = NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: marker.path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: helper, mountedVolumesStore: volumes,
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { macFUSEAvailable },
        localMountRunner: { fd, _, mountPoint, _ in
            launched = fcntl(fd, F_GETFD) >= 0 && mountPoint == "/Volumes/Clean"
            return NTFSHelperResponse(success: true, mountSource: "/dev/disk9s1")
        },
        claimLocalDisk: { name, id in claimed = name == "disk4s1" && id == 42; return claimed },
        releaseLocalDisk: { name in released = name == "disk4s1" },
        diskIdentity: { _ in 42 })
    macFUSEAvailable = true // The dependency was installed after the Agent started.
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "Clean", mountPoint: "/Volumes/Clean",
        filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(helper.prepared?.action == .prepareLocalMount, "Local mode must request descriptor preparation")
    try expect(helper.prepared?.expectedMediaRegistryID == 42,
        "The privileged helper must verify the same physical disk that the Agent claimed")
    try expect(!FileManager.default.fileExists(atPath: marker.path), "Local mode must work without FUSE-T")
    try expect(launched, "Local driver was not launched with the inherited descriptor")
    try expect(claimed && !released, "A live local mount must retain its physical disk claim")
    try expect(fcntl(helper.handedOffDescriptor, F_GETFD) == -1, "Service must close the handed-off descriptor")
    let recorded = try volumes.load()
    try expect(recorded.first?.backend == .macFUSELocal, "Local mount must be recorded with its backend")
    try expect(recorded.first?.mountSource == "/dev/disk9s1", "The local mount source must be recorded")
    service.handleDiskDisappeared(bsdName: "disk9s1")
    try expect(released, "The physical disk claim must be released after the local mount disappears")
}

func testNTFSAutoMountServiceRetriesNewLocalHelperStartup() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let helper = RecordingLocalDescriptorClient()
    helper.failFirstConnection = true
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    let service = NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("fuse-t").path,
            versionStampPath: base.appendingPathComponent("missing-stamp").path,
            daemonPlistPath: base.appendingPathComponent("missing-daemon").path),
        helperClient: helper, mountedVolumesStore: volumes,
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        useLocalFSKit: true,
        localMountRunner: { _, _, _, _ in NTFSHelperResponse(success: true, mountSource: "/dev/disk9s1") },
        diskIdentity: { _ in 42 })
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "Clean", mountPoint: "/Volumes/Clean",
        filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(helper.prepareAttempts == 2,
               "A newly installed local helper should be retried after its socket starts")
    let recorded = try volumes.load()
    try expect(recorded.contains { $0.bsdName == "disk4s1" },
               "Successful retry should record the local mount")
}

func testNTFSAutoMountServiceKeepsClaimWhenDriverStateIsUnknown() throws {
    try checkUncertainLocalDriverKeepsClaim(NTFSLocalMountRunner.unconfirmedMountMessage)
    try checkUncertainLocalDriverKeepsClaim(NTFSLocalMountRunner.timedOutDriverMessage)
}

private func checkUncertainLocalDriverKeepsClaim(_ message: String) throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    try Data().write(to: daemon)
    let bundled = NTFSBundledInstallerPaths()
    try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let commands = RecordingCommandRunner()
    var released = false
    let service = NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("fuse-t").path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: RecordingLocalDescriptorClient(),
        mountedVolumesStore: NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes")),
        commandRunner: commands,
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        useLocalFSKit: true,
        localMountRunner: { _, _, _, _ in
            NTFSHelperResponse(success: false, message: message)
        },
        claimLocalDisk: { _, _ in true },
        releaseLocalDisk: { _ in released = true },
        diskIdentity: { _ in 42 })
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "Clean", mountPoint: "/Volumes/Clean",
        filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(!released, "The claim must remain while the driver might still be running")
    try expect(commands.plans.isEmpty, "The native mount must not restart beside an unconfirmed writer")
}

func testNTFSAutoMountServiceReleasesUnrecordedClaimAfterSyntheticEject() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    let blockedStoreDirectory = base.appendingPathComponent("volumes")
    let recordURL = blockedStoreDirectory.appendingPathComponent("ntfs-volumes.json")
    try Data().write(to: daemon)
    let bundled = NTFSBundledInstallerPaths()
    try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    var source: String? = "/dev/disk9s1"
    var released = false
    let service = NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("fuse-t").path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: RecordingLocalDescriptorClient(),
        mountedVolumesStore: NTFSMountedVolumesStore(directory: blockedStoreDirectory),
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        useLocalFSKit: true,
        localMountRunner: { _, _, _, _ in
            // First save (intent) succeeded. Make only the final update fail.
            try? FileManager.default.removeItem(at: recordURL)
            try? FileManager.default.createDirectory(at: recordURL, withIntermediateDirectories: true)
            return NTFSHelperResponse(success: true, mountSource: "/dev/disk9s1")
        },
        claimLocalDisk: { _, _ in true },
        releaseLocalDisk: { _ in released = true },
        localMountSource: { _ in source },
        diskIdentity: { _ in 42 })
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "Clean", mountPoint: "/Volumes/Clean",
        filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(!released, "Failed record save must not release a live writer's claim")
    service.reconcileInactiveLocalMounts()
    try expect(!released, "Claim must remain while the unrecorded local mount is present")
    source = nil
    service.reconcileInactiveLocalMounts()
    try expect(released, "Synthetic eject must release a claim even when record save failed")
}

func testNTFSAutoMountServiceRequiresRecoveryIntentBeforeDriverStarts() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    let blockedStore = base.appendingPathComponent("blocked-store")
    try Data().write(to: daemon)
    try Data().write(to: blockedStore)
    let bundled = NTFSBundledInstallerPaths()
    try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    var launched = false
    var released = false
    let service = NTFSAutoMountService(settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("fuse-t").path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: RecordingLocalDescriptorClient(),
        mountedVolumesStore: NTFSMountedVolumesStore(directory: blockedStore),
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        useLocalFSKit: true,
        localMountRunner: { _, _, _, _ in launched = true; return NTFSHelperResponse(success: true) },
        claimLocalDisk: { _, _ in true },
        releaseLocalDisk: { _ in released = true },
        diskIdentity: { _ in 42 })
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "Clean", mountPoint: "/Volumes/Clean",
        filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(!launched && released, "Missing recovery record must abort before writer starts")
}

func testNTFSAutoMountServiceContainsUnclaimedRestoredWriter() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk4s1", volumeName: "Clean",
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/Clean", mountedAt: Date(),
        backend: .macFUSELocal, mountSource: "/dev/disk9s1"))
    let helper = RecordingHelperClient()
    var attempts = 0
    var source: String? = "/dev/disk9s1"
    let service = NTFSAutoMountService(helperClient: helper, mountedVolumesStore: volumes,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        claimLocalDisk: { _, _ in attempts += 1; return false },
        localMountSource: { _ in source })
    // The fake helper reports success, but the source is still mounted. Keep
    // its record so the next cycle will retry containment.
    service.restoreClaimsForActiveLocalMounts()
    try expect(attempts == 3, "Claim restoration must retry transient failures")
    try expect(helper.sentRequests.first?.action == .unmountLocal &&
               helper.sentRequests.first?.mountSource == "/dev/disk9s1",
               "Unclaimed writer must be unmounted using its recorded identity")
    let retained = try volumes.load()
    try expect(retained.count == 1, "Failed containment must remain retryable")
    source = nil
    service.reconcileInactiveLocalMounts()
    let cleared = try volumes.load()
    try expect(cleared.isEmpty, "Gone synthetic mount should clear its record")
}

func testNTFSAutoMountServiceContainsSourceMissingIntent() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk4s1", volumeName: "Clean",
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/Clean", mountedAt: Date(),
        backend: .macFUSELocal, mediaRegistryID: 42))
    let helper = RecordingHelperClient()
    let service = NTFSAutoMountService(helperClient: helper, mountedVolumesStore: volumes,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        claimLocalDisk: { _, _ in false },
        localMountSource: { _ in "/dev/disk9s1" },
        diskIdentity: { _ in 42 })
    service.restoreClaimsForActiveLocalMounts()
    try expect(helper.sentRequests.first?.mountSource == "/dev/disk9s1",
        "A source-less intent must contain its observed owned mount when claim recovery fails")
}

func testNTFSAutoMountServiceRejectsReusedBSDName() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk4s1", volumeName: "Old",
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/Old", mountedAt: Date(),
        backend: .macFUSELocal, mediaRegistryID: 42))
    var attemptedClaim = false
    let service = NTFSAutoMountService(mountedVolumesStore: volumes,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        claimLocalDisk: { _, _ in attemptedClaim = true; return true },
        diskIdentity: { _ in 99 })
    service.restoreClaimsForActiveLocalMounts()
    let remaining = try volumes.load()
    try expect(!attemptedClaim && remaining.isEmpty,
        "A recovery intent must not claim a different disk that reused its BSD name")
}

/// A read-write mount refused because Windows left the volume hibernated is not a generic
/// failure: the disk stays available read-only and the user needs to know how to fix it in
/// Windows. The service must record the dedicated hibernation notice instead of a mount failure.
func testNTFSAutoMountServiceRecordsHibernationNoticeInsteadOfFailure() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let settingsStore = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: true))
    let helperClient = RecordingHelperClient(responseToReturn:
        NTFSHelperResponse(success: false, message: "hibernated", isHibernated: true))
    let commandRunner = RecordingCommandRunner()
    let alertStore = AlertStore(directory: base.appendingPathComponent("alerts"))
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("uninstall.sh").path),
        helperClient: helperClient,
        mountedVolumesStore: NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes")),
        commandRunner: commandRunner,
        alertStore: alertStore,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs"))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1", volumeName: "USB", mountPoint: "/Volumes/USB", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    let alerts = try alertStore.load()
    let notice = alerts.first { $0.messageKey == L10nKey.alertNTFSHibernatedReadOnly.rawValue }
    try expect(notice != nil, "Expected a hibernated read-only notice; got \(alerts)")
    try expect(notice?.messageArgs == ["USB"], "Hibernation notice should carry only the volume name, got \(String(describing: notice?.messageArgs))")
    try expect(!alerts.contains { $0.messageKey == L10nKey.alertNTFSMountFailed.rawValue },
               "A hibernated volume must not also record a generic mount failure; got \(alerts)")
    try expect(commandRunner.plans.contains { $0.executable == "/usr/sbin/diskutil" && $0.arguments == ["mount", "disk4s1"] },
               "The native read-only mount must still be restored, got \(commandRunner.plans)")
}

func testNTFSAutoMountServiceLocalPathRecordsHibernationNotice() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    try Data().write(to: daemon)
    let bundled = NTFSBundledInstallerPaths()
    try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let commands = RecordingCommandRunner()
    let alertStore = AlertStore(directory: base.appendingPathComponent("alerts"))
    var released = false
    let service = NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("fuse-t").path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: RecordingLocalDescriptorClient(),
        mountedVolumesStore: NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes")),
        commandRunner: commands,
        alertStore: alertStore,
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        useLocalFSKit: true,
        localMountRunner: { _, _, _, _ in
            NTFSHelperResponse(success: false, message: "Local NTFS driver exited with status 14",
                isHibernated: true)
        },
        claimLocalDisk: { _, _ in true },
        releaseLocalDisk: { _ in released = true },
        diskIdentity: { _ in 42 })
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "Clean", mountPoint: "/Volumes/Clean",
        filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    let alerts = try alertStore.load()
    let notice = alerts.first { $0.messageKey == L10nKey.alertNTFSHibernatedReadOnly.rawValue }
    try expect(notice != nil, "Expected a hibernated read-only notice on the local path; got \(alerts)")
    try expect(notice?.messageArgs == ["Clean"], "Hibernation notice should carry only the volume name, got \(String(describing: notice?.messageArgs))")
    try expect(!alerts.contains { $0.messageKey == L10nKey.alertNTFSMountFailed.rawValue },
               "A hibernated volume must not also record a generic mount failure; got \(alerts)")
    try expect(released, "A hibernated failure must still release the local claim")
    try expect(commands.plans.contains { $0.arguments == ["mount", "disk4s1"] },
               "The native read-only mount must still be restored, got \(commands.plans)")
}

func testNTFSAutoMountServiceDoesNotRecordVolumeWhenHelperMountFails() throws {
    let settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let volumesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: settingsDirectory)
        try? FileManager.default.removeItem(at: volumesDirectory)
    }
    let settingsStore = JSONAppSettingsStore(directory: settingsDirectory)
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: true))
    let helperClient = RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: false, message: "mount failed"))
    let volumesStore = NTFSMountedVolumesStore(directory: volumesDirectory)
    let commandRunner = RecordingCommandRunner()
    let alertStore = AlertStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: "/Library/Application Support/fuse-t/uninstall.sh"),
        helperClient: helperClient,
        mountedVolumesStore: volumesStore,
        commandRunner: commandRunner,
        alertStore: alertStore,
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1", volumeName: "USB", mountPoint: "/Volumes/USB", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    let volumes = try volumesStore.load()
    try expect(volumes.isEmpty, "A failed helper mount must not be recorded as an active NTFS volume")
    try expect(
        commandRunner.plans.last == CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["mount", "disk4s1"]),
        "On mount failure, the drive should be remounted natively read-only via diskutil so it isn't left completely unmounted"
    )
    let alerts = try alertStore.load()
    try expect(
        alerts.contains { $0.message.contains("mount failed") },
        "A failed helper mount should record an alert whose message mentions the failure reason"
    )
    try expect(
        alerts.contains { $0.messageKey == L10nKey.alertNTFSMountFailed.rawValue },
        "A failed helper mount should record an alert keyed as alertNTFSMountFailed"
    )
    try expect(
        alerts.contains { $0.messageArgs == ["USB", "mount failed"] },
        "The alertNTFSMountFailed alert should carry the volume name and raw helper message as args"
    )
}

/// Reproduces a real-world failure loop: once a volume's read-write mount fails, macOS's own
/// DiskArbitration keeps firing description-changed events for it (it re-mounts the volume
/// read-only after our failed attempt, which itself is a description change). Without this
/// guard, `NTFSRemountDebouncer`'s 30s cooldown alone would let every one of those events start
/// a fresh attempt — each one unmounting whatever the user is currently browsing at that path,
/// failing again, and getting remounted read-only — indefinitely, for as long as the disk
/// stays inserted. A failed bsdName must be left alone until it's physically removed and
/// reinserted (`handleDiskDisappeared`), not retried on a timer.
func testNTFSAutoMountServiceDoesNotRetryFailedVolumeUntilDiskDisappears() throws {
    let settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let volumesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let installStateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: settingsDirectory)
        try? FileManager.default.removeItem(at: volumesDirectory)
        try? FileManager.default.removeItem(at: installStateDirectory)
    }
    try FileManager.default.createDirectory(at: installStateDirectory, withIntermediateDirectories: true)
    // Simulate a driver that is already fully installed and up to date, so this test exercises
    // only the mount-retry guard it's named for — not `hasAttemptedInstallThisSession`, a
    // separate, session-wide guard against hammering the (mocked) installer, which is orthogonal
    // to whether a specific bsdName should be retried after physical reinsertion.
    let fuseTMarkerPath = installStateDirectory.appendingPathComponent("uninstall.sh").path
    let daemonPlistPath = installStateDirectory.appendingPathComponent("daemon.plist").path
    let versionStampPath = installStateDirectory.appendingPathComponent("installed-build").path
    try Data().write(to: URL(fileURLWithPath: fuseTMarkerPath))
    try Data().write(to: URL(fileURLWithPath: daemonPlistPath))
    try "1".write(toFile: versionStampPath, atomically: true, encoding: .utf8)
    var bundledInstallerPaths = NTFSBundledInstallerPaths()
    bundledInstallerPaths.bundleBuild = "1"

    let settingsStore = JSONAppSettingsStore(directory: settingsDirectory)
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: true))
    let helperClient = RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: false, message: "mount failed"))
    let volumesStore = NTFSMountedVolumesStore(directory: volumesDirectory)
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: fuseTMarkerPath, versionStampPath: versionStampPath, daemonPlistPath: daemonPlistPath),
        helperClient: helperClient,
        mountedVolumesStore: volumesStore,
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        bundledInstallerPaths: bundledInstallerPaths,
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s3", devicePath: "/dev/disk4s3", volumeName: "数据", mountPoint: "/Volumes/数据", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(helperClient.sentRequests.count == 1, "First attempt should reach the helper")

    // Simulate the OS re-firing description-changed after remounting read-only post-failure —
    // same bsdName, same everything, arriving well past the debouncer's 30s cooldown.
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s3", devicePath: "/dev/disk4s3", volumeName: "数据", mountPoint: "/Volumes/数据", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(helperClient.sentRequests.count == 1, "A bsdName that already failed this session must not be retried automatically")

    // Physically removing and reinserting the disk is the one thing that should re-arm it.
    service.handleDiskDisappeared(bsdName: "disk4s3")
    service.handleDiskEligibleForReadWrite(bsdName: "disk4s3", devicePath: "/dev/disk4s3", volumeName: "数据", mountPoint: "/Volumes/数据", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")
    try expect(helperClient.sentRequests.count == 2, "After the disk disappears and reappears, a fresh attempt should be allowed")
}

func testNTFSAutoMountServiceRecordsAlertAndSkipsHelperWhenInstallFails() throws {
    let settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let volumesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let markerDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let alertsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: settingsDirectory)
        try? FileManager.default.removeItem(at: volumesDirectory)
        try? FileManager.default.removeItem(at: markerDirectory)
        try? FileManager.default.removeItem(at: alertsDirectory)
    }
    let settingsStore = JSONAppSettingsStore(directory: settingsDirectory)
    try settingsStore.save(AppSettings(autoMountNTFSReadWrite: true))
    let markerPath = markerDirectory.appendingPathComponent("uninstall.sh").path
    // marker does not exist: installer must run first, and we simulate a declined admin
    // password prompt (osascript reports this via a non-zero exit code).
    let commandRunner = RecordingCommandRunner(result: CommandResult(exitCode: 1, stdout: "", stderr: "User canceled"))
    let helperClient = RecordingHelperClient()
    let alertStore = AlertStore(directory: alertsDirectory)
    let service = NTFSAutoMountService(
        settingsStore: settingsStore,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: markerPath),
        helperClient: helperClient,
        mountedVolumesStore: NTFSMountedVolumesStore(directory: volumesDirectory),
        commandRunner: commandRunner,
        alertStore: alertStore,
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1", volumeName: "USB", mountPoint: "/Volumes/USB", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    try expect(commandRunner.plans.count == 1, "Only the install command should have run")
    try expect(helperClient.sentRequests.isEmpty, "The helper must not be contacted when the driver install itself failed or was declined")
    let alerts = try alertStore.load()
    try expect(alerts.contains { $0.volumeID == NTFSAutoMountService.onboardingAlertID }, "A failed/declined install should record an onboarding-style alert")
    try expect(
        alerts.contains { $0.messageKey == L10nKey.alertNTFSInstallFailed.rawValue && $0.messageArgs == ["USB"] },
        "The failed-install alert should be keyed as alertNTFSInstallFailed with the volume name as its arg"
    )

    // A second disk (or the same disk reappearing) must not re-run the install command.
    service.handleDiskEligibleForReadWrite(bsdName: "disk5s1", devicePath: "/dev/disk5s1", volumeName: "USB2", mountPoint: "/Volumes/USB2", filesystemPersonality: "Windows_NTFS", mountedFileSystemName: "ntfs")

    try expect(commandRunner.plans.count == 1, "The install command must not be re-run for the remainder of this NTFSAutoMountService instance's lifetime after a failed attempt")
    try expect(helperClient.sentRequests.isEmpty, "Still no helper contact after the second disk, since the driver was never successfully installed")
}

func testNTFSAutoMountServiceUnmountCleansUpHelperAndDebouncerOnEject() throws {
    let volumesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: volumesDirectory) }
    let volumesStore = NTFSMountedVolumesStore(directory: volumesDirectory)
    try volumesStore.add(NTFSVolume(bsdName: "disk4s1", volumeName: "USB", devicePath: "/dev/disk4s1", mountPoint: "/Volumes/USB", mountedAt: Date()))
    let helperClient = RecordingHelperClient()
    let debouncer = NTFSRemountDebouncer(cooldown: 30)
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    debouncer.markProcessed(bsdName: "disk4s1", at: start)
    let service = NTFSAutoMountService(
        settingsStore: JSONAppSettingsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: "/tmp/\(UUID().uuidString)/missing"),
        helperClient: helperClient,
        mountedVolumesStore: volumesStore,
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        debouncer: debouncer,
        logger: AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    )

    service.handleDiskDisappeared(bsdName: "disk4s1")

    try expect(helperClient.sentRequests == [NTFSHelperRequest(action: .unmount, mountPoint: "/Volumes/USB")], "Ejecting a tracked NTFS volume should send a best-effort unmount request to the helper")
    let volumes = try volumesStore.load()
    try expect(volumes.isEmpty, "The ejected volume should be removed from the store")
    try expect(debouncer.shouldProcess(bsdName: "disk4s1", now: start.addingTimeInterval(1)) == true, "Ejecting should clear the debouncer's cooldown so a replug within the window is processed")
}

func testNTFSDriverInstallerBuildsUninstallPlan() throws {
    let installer = NTFSDriverInstaller()

    let plan = installer.uninstallPlan()

    try expect(plan.executable == "/usr/bin/osascript", "Uninstall plan should run through osascript")
    let script = plan.arguments[1]
    try expect(script.contains("with administrator privileges"), "Uninstall plan must request administrator privileges")
    try expect(script.contains("launchctl bootout system"), "Uninstall plan must unload the LaunchDaemon")
    try expect(script.contains(NTFSHelperSocket.helperInstallPath), "Uninstall plan must remove the installed helper binary")
    try expect(script.contains(NTFSDriverPaths.installDirectory), "Uninstall plan must remove the driver install directory")
}

struct FakeMountStateProvider: MountStateProvider {
    let isMounted: Bool
    func isMounted(config: VolumeConfig) -> Bool { isMounted }
}

final class RecordingCommandRunner: CommandRunner {
    var plans: [CommandPlan] = []
    /// Runs as each plan executes, to observe state at that exact moment.
    var onRun: ((CommandPlan) -> Void)?
    let result: CommandResult
    /// Returned in order before falling back to `result`.
    var queuedResults: [CommandResult] = []

    init(result: CommandResult = CommandResult(exitCode: 0, stdout: "", stderr: "")) {
        self.result = result
    }

    func run(_ plan: CommandPlan) throws -> CommandResult {
        plans.append(plan)
        onRun?(plan)
        return queuedResults.isEmpty ? result : queuedResults.removeFirst()
    }
}

final class RecordingHelperClient: NTFSHelperClientProtocol {
    var sentRequests: [NTFSHelperRequest] = []
    private let responseToReturn: NTFSHelperResponse

    init(responseToReturn: NTFSHelperResponse = NTFSHelperResponse(success: true)) {
        self.responseToReturn = responseToReturn
    }

    func send(_ request: NTFSHelperRequest) -> NTFSHelperResponse {
        sentRequests.append(request)
        return responseToReturn
    }
}

final class RecordingLocalDescriptorClient: NTFSHelperClientProtocol {
    var prepared: NTFSHelperRequest?
    var handedOffDescriptor: Int32 = -1
    var failFirstConnection = false
    var prepareAttempts = 0
    var sent: [NTFSHelperRequest] = []
    /// Runs as each request is sent, to observe state at that exact moment.
    var onSend: ((NTFSHelperRequest) -> Void)?
    func send(_ request: NTFSHelperRequest) -> NTFSHelperResponse {
        sent.append(request)
        onSend?(request)
        return NTFSHelperResponse(success: false, message: "unexpected helper request")
    }
    func prepareLocalMount(_ request: NTFSHelperRequest) -> (NTFSHelperResponse, Int32?) {
        prepareAttempts += 1
        if failFirstConnection && prepareAttempts == 1 {
            return (NTFSHelperResponse(success: false,
                message: "could not connect to NTFSPrivilegedHelper (errno 61)"), nil)
        }
        prepared = request
        handedOffDescriptor = open("/dev/null", O_RDONLY)
        return (NTFSHelperResponse(success: handedOffDescriptor >= 0), handedOffDescriptor)
    }
}

final class SequenceCommandRunner: CommandRunner {
    var plans: [CommandPlan] = []
    private var results: [CommandResult]

    init(results: [CommandResult]) {
        self.results = results
    }

    func run(_ plan: CommandPlan) throws -> CommandResult {
        plans.append(plan)
        if results.isEmpty {
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        return results.removeFirst()
    }
}

func testUpdateFeedBasesParsing() throws {
    let text = """
    # comment
    https://a.example.com/AutoVolume/   # primary
    http://insecure.example.com/x
    https://b.example.com/NetDiskMount

    https://a.example.com/AutoVolume
    not a url
    """
    try expect(UpdateFeeds.parseBases(text) == ["https://a.example.com/AutoVolume", "https://b.example.com/NetDiskMount"],
               "Feed bases keep order, drop comments/http/duplicates and trailing slashes")
}

func testUpdateFeedSelection() throws {
    let a = URL(string: "https://a.example.com/appcast.xml")!
    let b = URL(string: "https://b.example.com/appcast.xml")!
    try expect(UpdateFeeds.select(from: [a, b], isServing: { _ in true }) == a, "Primary wins when both are up")
    try expect(UpdateFeeds.select(from: [a, b], isServing: { $0 == b }) == b, "Secondary used when primary is down")
    try expect(UpdateFeeds.select(from: [a, b], isServing: { _ in false }) == a, "Primary returned when all are down")
    try expect(UpdateFeeds.select(from: [], isServing: { _ in true }) == nil, "No feeds yields nil")
    let info: [String: Any] = [UpdateFeeds.infoPlistKey: ["https://a.example.com/appcast.xml", "http://bad.example.com/x", "https://b.example.com/appcast.xml"]]
    try expect(UpdateFeeds.urls(fromInfo: info) == [a, b], "Info.plist feed list skips non-https entries")
    try expect(UpdateFeeds.urls(fromInfo: [:]).isEmpty, "Missing key means no feed list")
}

func testUpdateScheduleChecksDaily() throws {
    try expect(UpdateSchedule.automaticallyChecks, "Automatic update checks must be on")
    try expect(UpdateSchedule.checkInterval == 86400, "Update check interval must be one day")
}

// MARK: - 1.0.3: NFS hard mounts, probe policy, mount point rules

private func nfsVolume(_ options: NFSOptions = NFSOptions(), mountPoint: String = "/Users/andy/Volumes/video") -> VolumeConfig {
    VolumeConfig(name: "video", protocolType: .nfs, server: "192.168.3.106", remotePath: "/volume1/video", username: nil, mountPoint: mountPoint, checkIntervalSeconds: 300, isEnabled: true, nfsOptions: options)
}

func testNFSOptionsDefaultToHardV3AndDecodeFromLegacyJSON() throws {
    try expect(NFSOptions().mode == .hard && NFSOptions().version == .v3, "New NFS volumes are hard + v3")
    let legacy = """
    {"id":"11111111-1111-1111-1111-111111111111","name":"v","protocolType":"nfs","server":"s","remotePath":"/a","mountPoint":"/m","checkIntervalSeconds":300,"isEnabled":true}
    """
    let decoded = try JSONDecoder().decode(VolumeConfig.self, from: Data(legacy.utf8))
    try expect(decoded.nfsOptions == NFSOptions(), "Configs saved before 1.0.3 pick up the hard default")
    let soft = nfsVolume(NFSOptions(mode: .soft, version: .v4_1))
    let round = try JSONDecoder().decode(VolumeConfig.self, from: JSONEncoder().encode(soft))
    try expect(round.nfsOptions == NFSOptions(mode: .soft, version: .v4_1), "NFS options round trip")
}

func testNFSMountPlanFollowsModeAndVersion() throws {
    func options(_ o: NFSOptions) -> String {
        (try? MountPlanner().mountPlan(for: nfsVolume(o), password: nil, suppressesUserInterface: true).arguments[1]) ?? "<error>"
    }
    let tail = "nolocks,noowners,noatime,rsize=1048576,wsize=1048576"
    try expect(options(NFSOptions(mode: .soft, version: .v3)) == "vers=3,soft,\(tail)", "soft has no intr")
    try expect(options(NFSOptions(mode: .hard, version: .v4_1)) == "vers=4.1,hard,intr,\(tail)", "v4.1 is pinned as vers=4.1")
    try expect(options(NFSOptions(mode: .hard, version: .auto)) == "hard,intr,\(tail)", "auto leaves the version to macOS")
}

/// Probe stub: returns the scripted outcomes in order, then the last one forever.
final class ScriptedProbe: PathProbing {
    var outcomes: [PathProbeOutcome]
    init(_ outcomes: [PathProbeOutcome]) { self.outcomes = outcomes }
    func probe(path: String) -> PathProbeOutcome { outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0] }
}

final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

private let nfsMountedOutput = "192.168.3.106:/volume1/video on /Users/andy/Volumes/video (nfs, nodev, nosuid, noowners, noatime, mounted by andy)\n"

private func probingState(_ probe: PathProbing, clock: FakeClock) -> FileSystemMountStateProvider {
    FileSystemMountStateProvider(
        mountTable: SystemMountTable(mountOutput: nfsMountedOutput),
        validatesResponsiveness: true,
        pathProbe: probe,
        now: { clock.now }
    )
}

func testPathHealthProbeDistinguishesTimeoutFromError() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try expect(PathHealthProbe(timeout: 2).probe(path: directory.path) == .responsive, "Existing directory is responsive")
    try expect(PathHealthProbe(timeout: 2).probe(path: directory.appendingPathComponent("gone").path) == .failed, "Missing path fails fast, it is not a timeout")
}

func testHardNFSMountToleratesBriefProbeTimeouts() throws {
    let clock = FakeClock()
    let state = probingState(ScriptedProbe([.timedOut]), clock: clock)
    let nfs = nfsVolume()
    // A router reboot: the hard mount is blocking, not broken. Many checks in the same minute must not
    // tear it down — and the *number* of checks must not matter, only how long it has been silent.
    for _ in 0..<5 {
        let status = state.mountStatus(config: nfs)
        try expect(status.isMounted && !status.isStale, "A first timeout on a hard NFS mount is only observed")
    }
    clock.advance(NFSHealthPolicy.hardTimeoutGrace + 1)
    let status = state.mountStatus(config: nfs)
    try expect(!status.isMounted && status.isStale, "Still silent after the grace period: the mount is declared stale")
}

func testHardNFSTimeoutGraceResetsAfterASuccessfulProbe() throws {
    let clock = FakeClock()
    let probe = ScriptedProbe([.timedOut, .responsive, .timedOut])
    let state = probingState(probe, clock: clock)
    let nfs = nfsVolume()
    _ = state.mountStatus(config: nfs)                       // timedOut, window opens
    clock.advance(NFSHealthPolicy.hardTimeoutGrace - 5)
    _ = state.mountStatus(config: nfs)                       // responsive, window closes
    clock.advance(10)
    let status = state.mountStatus(config: nfs)              // timedOut again: a NEW window
    try expect(status.isMounted, "A recovered mount starts a fresh grace window")
}

func testHardNFSProbeErrorIsStaleImmediately() throws {
    let clock = FakeClock()
    let status = probingState(ScriptedProbe([.failed]), clock: clock).mountStatus(config: nfsVolume())
    try expect(!status.isMounted && status.isStale, "ESTALE-style errors are not worth waiting for")
}

func testSoftNFSAndOtherProtocolsKeepImmediateTimeoutStale() throws {
    let clock = FakeClock()
    let soft = probingState(ScriptedProbe([.timedOut]), clock: clock).mountStatus(config: nfsVolume(NFSOptions(mode: .soft)))
    try expect(!soft.isMounted && soft.isStale, "A timeout on a soft mount is stale at once, as before")
}

func testReconnectKeepsAResponsiveHardNFSMount() throws {
    let runner = RecordingCommandRunner()
    let engine = AgentEngine(mountState: FakeMountStateProvider(isMounted: true), credentialStore: InMemoryCredentialStore(), commandRunner: runner, mountPlanner: MountPlanner())
    let status = try engine.reconnect(nfsVolume())
    try expect(status == .mounted, "A hard NFS mount that still answers needs no reconnect")
    try expect(runner.plans.isEmpty, "Network recovery must not unmount a hard mount that resumes on its own; ran \(runner.plans.map(\.executable))")
}

func testReconnectStillRebuildsSoftNFSAndStaleHardMounts() throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reconnect-\(UUID().uuidString)/video").path
    defer { try? FileManager.default.removeItem(atPath: (scratch as NSString).deletingLastPathComponent) }
    let soft = RecordingCommandRunner()
    _ = try AgentEngine(mountState: FakeMountStateProvider(isMounted: true), credentialStore: InMemoryCredentialStore(), commandRunner: soft, mountPlanner: MountPlanner()).reconnect(nfsVolume(NFSOptions(mode: .soft), mountPoint: scratch))
    try expect(soft.plans.first?.executable == "/usr/sbin/diskutil", "Soft mounts are still rebuilt after an outage")
    let stale = RecordingCommandRunner()
    _ = try AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: stale, mountPlanner: MountPlanner()).reconnect(nfsVolume(mountPoint: scratch))
    try expect(stale.plans.contains { $0.executable == "/sbin/umount" }, "A hard mount that is not healthy is cleared and remounted")
}

func testProcessCommandRunnerTimeoutKillsAHungCommand() throws {
    let started = Date()
    let result = try ProcessCommandRunner(timeout: 1).run(CommandPlan(executable: "/bin/sleep", arguments: ["30"]))
    try expect(Date().timeIntervalSince(started) < 5, "A hung command must be killed at the timeout")
    try expect(result.exitCode == ProcessCommandRunner.timedOutExitCode && result.stderr.contains("timed out"), "Timeout is reported, got \(result)")
    let quick = try ProcessCommandRunner(timeout: 5).run(CommandPlan(executable: "/bin/echo", arguments: ["hi"]))
    try expect(quick.exitCode == 0 && quick.stdout == "hi\n", "Fast commands are unaffected")
}

func testInteractiveAndQuietNFSMountPlansAreIdentical() throws {
    for options in [NFSOptions(), NFSOptions(mode: .soft, version: .auto), NFSOptions(mode: .hard, version: .v4_1)] {
        let nfs = nfsVolume(options)
        let quiet = try MountPlanner().mountPlan(for: nfs, password: nil, suppressesUserInterface: true)
        let interactive = try MountPlanner().mountPlan(for: nfs, password: nil, suppressesUserInterface: false)
        try expect(quiet == interactive, "The user-initiated mount must carry the same hard/intr/version options; got \(interactive.arguments)")
    }
}

func testHardNFSGraceStartsFreshAfterBeingDeclaredStale() throws {
    let clock = FakeClock()
    let state = probingState(ScriptedProbe([.timedOut]), clock: clock)
    let nfs = nfsVolume()
    _ = state.mountStatus(config: nfs)
    clock.advance(NFSHealthPolicy.hardTimeoutGrace + 1)
    try expect(state.mountStatus(config: nfs).isStale, "Declared stale after the grace period")
    // The remounted volume answers slowly once: that must not be held against it with the old timestamp.
    try expect(state.mountStatus(config: nfs).isMounted, "After a stale verdict the next timeout opens a new window")
}

func testMountPointRulesRejectUnstableLocations() throws {
    try expect(MountPointRules.issue(for: "~/mnt/video", homeDirectory: "/Users/andy", mountedPaths: []) == .notAbsolute, "A literal ~ path is not absolute")
    try expect(MountPointRules.issue(for: "mnt/video", homeDirectory: "/Users/andy", mountedPaths: []) == .notAbsolute, "Relative paths are rejected")
    let home = "/Users/andy"
    func issue(_ path: String, mounts: [String] = []) -> MountPointIssue? {
        MountPointRules.issue(for: path, homeDirectory: home, mountedPaths: mounts)
    }
    try expect(issue("/Users/andy/Volumes/video") == nil, "~/Volumes is fine")
    try expect(issue("/Users/andy/mnt/video") == nil, "~/mnt is equally fine")
    try expect(issue("/Volumes/video") == .systemVolumes, "/Volumes is managed by the system")
    try expect(issue("/Volumes") == .systemVolumes, "/Volumes itself too")
    try expect(issue("/Users/andy/Documents/nas") == .protectedFolder, "Documents is privacy-protected")
    try expect(issue("/Users/andy/Desktop/nas") == .protectedFolder, "Desktop is privacy-protected")
    try expect(issue("/Users/andy/Downloads/nas") == .protectedFolder, "Downloads is privacy-protected")
    try expect(issue("/Users/andy/Library/Mobile Documents/com~apple~CloudDocs/nas") == .protectedFolder, "iCloud Drive syncs and is protected")
    try expect(issue("/Users/andy/Volumes/video/inner", mounts: ["/Users/andy/Volumes/video"]) == .insideMount, "Inside another mount")
    try expect(issue("/Users/andy/Volumes/video", mounts: ["/Users/andy/Volumes/video"]) == nil, "The volume's own mount point is not 'inside' itself")
    try expect(issue("/Users/andy/Volumes/videoextra", mounts: ["/Users/andy/Volumes/video"]) == nil, "A sibling with a shared prefix is not inside")
    try expect(issue("/Users/andy/Documentsish/x") == nil, "Prefix match must be on path components")
}

func testStaleOwnNFSMountIsForceUnmountedBeforeAnythingTouchesThePath() throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("stale-\(UUID().uuidString)/video").path
    defer { try? FileManager.default.removeItem(atPath: (scratch as NSString).deletingLastPathComponent) }
    let nfs = nfsVolume(mountPoint: scratch)
    let table = SystemMountTable(mountOutput: "192.168.3.106:/volume1/video on \(scratch) (nfs, nodev, nosuid, mounted by andy)\n")
    let runner = RecordingCommandRunner()
    let engine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: runner, mountPlanner: MountPlanner(), mountTable: table)
    let status = try engine.check(nfs)
    try expect(status == .mounted, "After clearing the dead mount the share is mounted again, got \(status)")
    try expect(runner.plans.map(\.executable) == ["/sbin/umount", "/sbin/mount_nfs"], "A dead NFS mount of this share is force-unmounted first; ran \(runner.plans.map(\.executable))")
    try expect(runner.plans.first?.arguments == ["-f", scratch], "umount -f targets the volume's own mount point")
}

func testStaleNFSMountThatCannotBeClearedIsReportedNotTouched() throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("stuck-\(UUID().uuidString)/video").path
    defer { try? FileManager.default.removeItem(atPath: (scratch as NSString).deletingLastPathComponent) }
    let table = SystemMountTable(mountOutput: "192.168.3.106:/volume1/video on \(scratch) (nfs, nodev, nosuid, mounted by andy)\n")
    let runner = RecordingCommandRunner(result: CommandResult(exitCode: 1, stdout: "", stderr: "umount: busy"))
    let engine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: runner, mountPlanner: MountPlanner(), mountTable: table)
    let status = try engine.check(nfsVolume(mountPoint: scratch))
    if case .failed = status {} else { throw ManualTestFailure.failed("Expected a failure when the dead mount cannot be removed, got \(status)") }
    try expect(!runner.plans.contains { $0.executable == "/sbin/mount_nfs" }, "Do not mount on top of a mount that could not be cleared")
    try expect(!FileManager.default.fileExists(atPath: (scratch as NSString).deletingLastPathComponent), "The path of a possibly hung mount is not touched")
}

func testForeignMountAtTheNFSMountPointIsNotForceUnmounted() throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("foreign-\(UUID().uuidString)/video").path
    defer { try? FileManager.default.removeItem(atPath: (scratch as NSString).deletingLastPathComponent) }
    let table = SystemMountTable(mountOutput: "//u@192.168.3.106/video on \(scratch) (smbfs, nodev, nosuid, mounted by andy)\n")
    let runner = RecordingCommandRunner()
    let engine = AgentEngine(mountState: FakeMountStateProvider(isMounted: false), credentialStore: InMemoryCredentialStore(), commandRunner: runner, mountPlanner: MountPlanner(), mountTable: table)
    _ = try engine.check(nfsVolume(mountPoint: scratch))
    try expect(!runner.plans.contains { $0.executable == "/sbin/umount" }, "Only this volume's own dead mount is cleared up front")
}

func descriptorTransferSocketPair() throws -> [Int32] {
    var sockets = [Int32](repeating: -1, count: 2)
    try expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0, "socketpair failed")
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    for socket in sockets {
        try expect(setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0, "receive timeout setup failed")
        try expect(setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0, "send timeout setup failed")
    }
    return sockets
}

func testNTFSDescriptorTransferRoundTripsOneByteAndOwnedFD() throws {
    let sockets = try descriptorTransferSocketPair()
    defer { sockets.forEach { _ = close($0) } }
    var pipeFDs = [Int32](repeating: -1, count: 2)
    try expect(pipe(&pipeFDs) == 0, "pipe failed")
    defer { _ = close(pipeFDs[1]) }

    try NTFSDescriptorTransfer.send(fd: pipeFDs[0], on: sockets[0])
    _ = close(pipeFDs[0])
    let received = try NTFSDescriptorTransfer.receive(on: sockets[1])
    defer { _ = close(received) }
    var byte: UInt8 = 0x41
    try expect(write(pipeFDs[1], &byte, 1) == 1, "pipe write failed")
    byte = 0
    try expect(read(received, &byte, 1) == 1 && byte == 0x41, "transferred descriptor does not own the pipe")
    var extra: UInt8 = 0
    try expect(recv(sockets[1], &extra, 1, MSG_DONTWAIT) == -1 && errno == EAGAIN, "transfer wrote more than one framing byte")
}

func testNTFSDescriptorTransferRejectsFrameWithoutFD() throws {
    let sockets = try descriptorTransferSocketPair()
    defer { sockets.forEach { _ = close($0) } }
    var frame: UInt8 = 0xFD
    try expect(write(sockets[0], &frame, 1) == 1, "frame write failed")
    do {
        _ = try NTFSDescriptorTransfer.receive(on: sockets[1])
        throw ManualTestFailure.failed("frame without descriptor was accepted")
    } catch is NTFSDescriptorTransfer.Error {
        // Expected protocol failure.
    }
}

func testNTFSDescriptorTransferClosesBothFDsOnMultipleFDFrame() throws {
    let sockets = try descriptorTransferSocketPair()
    defer { sockets.forEach { _ = close($0) } }
    var first = [Int32](repeating: -1, count: 2)
    var second = [Int32](repeating: -1, count: 2)
    try expect(pipe(&first) == 0 && pipe(&second) == 0, "pipe setup failed")
    defer { _ = close(first[0]); _ = close(second[0]) }

    var frame: UInt8 = 0xFD
    var control = [UInt32](repeating: 0, count: 5)
    let written = control.withUnsafeMutableBytes { bytes -> Int in
        let header = bytes.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
        header.pointee.cmsg_len = socklen_t(MemoryLayout<cmsghdr>.size + 2 * MemoryLayout<Int32>.size)
        header.pointee.cmsg_level = SOL_SOCKET
        header.pointee.cmsg_type = SCM_RIGHTS
        bytes.baseAddress!.advanced(by: MemoryLayout<cmsghdr>.size).storeBytes(of: first[1], as: Int32.self)
        bytes.baseAddress!.advanced(by: MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size).storeBytes(of: second[1], as: Int32.self)
        return withUnsafeMutablePointer(to: &frame) { framePointer in
            var vector = iovec(iov_base: framePointer, iov_len: 1)
            return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                var message = msghdr()
                message.msg_iov = vectorPointer
                message.msg_iovlen = 1
                message.msg_control = bytes.baseAddress
                message.msg_controllen = socklen_t(bytes.count)
                return sendmsg(sockets[0], &message, 0)
            }
        }
    }
    _ = close(first[1])
    _ = close(second[1])
    try expect(written == 1, "multi-descriptor frame send failed")
    do {
        _ = try NTFSDescriptorTransfer.receive(on: sockets[1])
        throw ManualTestFailure.failed("multiple descriptors were accepted")
    } catch is NTFSDescriptorTransfer.Error {
        // Expected protocol failure.
    }
    _ = fcntl(first[0], F_SETFL, O_NONBLOCK)
    _ = fcntl(second[0], F_SETFL, O_NONBLOCK)
    var byte: UInt8 = 0
    try expect(read(first[0], &byte, 1) == 0 && read(second[0], &byte, 1) == 0,
               "rejected descriptors remained open")
}

// Sparkle's modal alerts ("You're up to date", errors) open at normal level. The settings and editor
// windows are floating, so they covered the alert's buttons while the app-modal loop blocked every
// other click: the whole app looked frozen. The guard drops floating windows below the alert for
// its lifetime and puts them back afterwards.
private final class FakeLevelledWindow: LevelAdjustableWindow {
    var level: Int
    init(level: Int) { self.level = level }
}

private let fakeNormalLevel = 0
private let fakeFloatingLevel = 3
private let fakeStatusBarLevel = 25

func testModalAlertGuardLowersFloatingWindowsToNormal() throws {
    let settings = FakeLevelledWindow(level: fakeFloatingLevel)
    let levelGuard = ModalAlertWindowLevelGuard<FakeLevelledWindow>(floating: fakeFloatingLevel, normal: fakeNormalLevel)

    levelGuard.lowerFloatingWindows(in: [settings])

    try expect(settings.level == fakeNormalLevel, "A floating window must drop to normal so it cannot cover a modal alert, got \(settings.level)")
}

func testModalAlertGuardRestoresFloatingLevelAfterAlert() throws {
    let settings = FakeLevelledWindow(level: fakeFloatingLevel)
    let levelGuard = ModalAlertWindowLevelGuard<FakeLevelledWindow>(floating: fakeFloatingLevel, normal: fakeNormalLevel)

    levelGuard.lowerFloatingWindows(in: [settings])
    levelGuard.restore()

    try expect(settings.level == fakeFloatingLevel, "The window must float again once the alert is dismissed, got \(settings.level)")
}

func testModalAlertGuardLeavesNonFloatingWindowsUntouched() throws {
    // NSApp.windows also holds the status-item window; dropping it would break the menu bar icon.
    let statusItem = FakeLevelledWindow(level: fakeStatusBarLevel)
    let levelGuard = ModalAlertWindowLevelGuard<FakeLevelledWindow>(floating: fakeFloatingLevel, normal: fakeNormalLevel)

    levelGuard.lowerFloatingWindows(in: [statusItem])
    levelGuard.restore()

    try expect(statusItem.level == fakeStatusBarLevel, "Non-floating windows must keep their level, got \(statusItem.level)")
}

func testModalAlertGuardRestoreIsOneShot() throws {
    // A stale record must not re-float a window that was changed after the alert closed.
    let settings = FakeLevelledWindow(level: fakeFloatingLevel)
    let levelGuard = ModalAlertWindowLevelGuard<FakeLevelledWindow>(floating: fakeFloatingLevel, normal: fakeNormalLevel)

    levelGuard.lowerFloatingWindows(in: [settings])
    levelGuard.restore()
    settings.level = fakeNormalLevel
    levelGuard.restore()

    try expect(settings.level == fakeNormalLevel, "restore() must only apply once per lowering, got \(settings.level)")
}

func testModalAlertGuardDoesNotRetainClosedWindows() throws {
    let levelGuard = ModalAlertWindowLevelGuard<FakeLevelledWindow>(floating: fakeFloatingLevel, normal: fakeNormalLevel)
    weak var released: FakeLevelledWindow?
    do {
        let settings = FakeLevelledWindow(level: fakeFloatingLevel)
        released = settings
        levelGuard.lowerFloatingWindows(in: [settings])
    }

    try expect(released == nil, "The guard must not keep a window alive that was closed during the alert")
    levelGuard.restore()
}

// After a screen wake macOS re-mounted disk4s1 natively ("NTFSTest 1", read-only) while our
// read-write local mount was still alive at /Volumes/NTFSTest. The Agent noticed but left the
// native copy mounted, so Finder showed the same partition twice.
private func makeServiceWithLiveLocalMount(base: URL, commandRunner: RecordingCommandRunner,
                                           helper: RecordingLocalDescriptorClient,
                                           approvalState: NTFSMountApprovalState? = nil) throws -> NTFSAutoMountService {
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk4s1", volumeName: "NTFSTest", devicePath: "/dev/disk4s1",
        mountPoint: "/Volumes/NTFSTest", mountedAt: Date(), backend: .macFUSELocal,
        mountSource: "/dev/disk7s1", mediaRegistryID: 42))
    return NTFSAutoMountService(
        settingsStore: settings, helperClient: helper, mountedVolumesStore: volumes,
        commandRunner: commandRunner,
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { true },
        diskIdentity: { _ in 42 },
        isLiveReadWriteMount: { $0.mountPoint == "/Volumes/NTFSTest" },
        approvalState: approvalState)
}

func testNTFSAutoMountServiceUnmountsNativeDuplicateOfLiveLocalMount() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let commandRunner = RecordingCommandRunner()
    let helper = RecordingLocalDescriptorClient()
    let service = try makeServiceWithLiveLocalMount(base: base, commandRunner: commandRunner, helper: helper)

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest 1",
        filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

    let unmounts = commandRunner.plans.map { [$0.executable] + $0.arguments }
    try expect(unmounts == [["/usr/sbin/diskutil", "unmount", "/Volumes/NTFSTest 1"]],
        "The native read-only duplicate must be unmounted by its own path; got \(unmounts)")
    try expect(helper.prepareAttempts == 0, "A second read-write mount must not be started")
}

func testNTFSAutoMountServiceNeverUnmountsItsOwnLocalMountAsDuplicate() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let commandRunner = RecordingCommandRunner()
    let helper = RecordingLocalDescriptorClient()
    let service = try makeServiceWithLiveLocalMount(base: base, commandRunner: commandRunner, helper: helper)

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest",
        filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

    try expect(commandRunner.plans.isEmpty, "Our own read-write mount point must never be unmounted; got \(commandRunner.plans)")
}

func testNTFSLiveReadWriteMountsRecognizesBothBackends() throws {
    let local = NTFSVolume(bsdName: "disk4s1", volumeName: "A", devicePath: "/dev/disk4s1",
        mountPoint: "/Volumes/A", mountedAt: Date(), backend: .macFUSELocal, mountSource: "/dev/disk7s1", mediaRegistryID: 1)
    let fuseT = NTFSVolume(bsdName: "disk5s1", volumeName: "B", devicePath: "/dev/disk5s1",
        mountPoint: "/Volumes/B", mountedAt: Date())
    let table: [String: (fileSystem: String, source: String, ownerUID: uid_t)] = [
        "/Volumes/A": ("macfuse", "/dev/disk7s1", getuid()),
        "/Volumes/B": ("nfs", "fuse-t:/B", 0)]
    try expect(NTFSLiveReadWriteMounts.isLive(local, mountEntry: { table[$0] }), "live local mount")
    try expect(NTFSLiveReadWriteMounts.isLive(fuseT, mountEntry: { table[$0] }), "live FUSE-T mount")
    try expect(!NTFSLiveReadWriteMounts.isLive(local, mountEntry: { _ in ("msdos", "/dev/disk4s1", getuid()) }), "native mount is not ours")
    try expect(!NTFSLiveReadWriteMounts.isLive(local, mountEntry: { _ in ("macfuse", "/dev/disk9s1", getuid()) }), "other source is not ours")
    try expect(!NTFSLiveReadWriteMounts.isLive(fuseT, mountEntry: { _ in nil }), "unmounted is not live")
}

// The 1.0.28 duplicate fallback only covered the local backend. The same native read-only
// re-mount can appear next to a live FUSE-T mount, so the fallback must cover it too.
func testNTFSAutoMountServiceUnmountsNativeDuplicateOfLiveFUSETMount() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk5s1", volumeName: "NTFSTest", devicePath: "/dev/disk5s1",
        mountPoint: "/Volumes/NTFSTest", mountedAt: Date(), backend: .fuseT))
    let commandRunner = RecordingCommandRunner()
    let helper = RecordingHelperClient()
    let service = NTFSAutoMountService(
        settingsStore: settings, helperClient: helper, mountedVolumesStore: volumes,
        commandRunner: commandRunner,
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { false },
        isLiveReadWriteMount: { $0.mountPoint == "/Volumes/NTFSTest" })

    service.handleDiskEligibleForReadWrite(bsdName: "disk5s1", devicePath: "/dev/disk5s1",
        volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest 1",
        filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

    let unmounts = commandRunner.plans.map { [$0.executable] + $0.arguments }
    try expect(unmounts == [["/usr/sbin/diskutil", "unmount", "/Volumes/NTFSTest 1"]],
        "The native read-only duplicate must be unmounted by its own path; got \(unmounts)")
    try expect(!helper.sentRequests.contains { $0.action == .mount },
        "A second read-write FUSE-T mount must not be started; got \(helper.sentRequests)")
}

func testNTFSDiskClassifierRecognizesBothOfOurBackends() throws {
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "macfuse-local"), "local FSKit disk is ours")
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "MacFUSE"), "case-insensitive")
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "fusefs_ntfs"), "FUSE-T disk is ours")
    try expect(!NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "ntfs"), "native NTFS is not ours")
    try expect(!NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: nil), "unknown kind is not ours")
}

func testNTFSMountPointChooserSanitizesAndAvoidsCollisions() throws {
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "NTFSTest", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/NTFSTest", "plain name")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "NTFSTest", bsdName: "disk4s1",
        isTaken: { $0 == "/Volumes/NTFSTest" }) == "/Volumes/NTFSTest 1", "collision gets a suffix")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "../etc", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/_etc", "no traversal")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "a/b:c", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/a_b_c", "no separators")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "  ", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/disk4s1", "empty falls back to bsd name")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "X", bsdName: "disk4s1", isTaken: { _ in true }) == "/Volumes/X disk4s1", "bounded search")
}

func testNTFSBusyProcessesParsesLsofFieldOutput() throws {
    let parsed = NTFSBusyProcesses.parseLsofFields("p412\ncFinder\nf12\np791\ncCleanMyMac\np412\ncFinder\n")
    try expect(parsed == [NTFSBusyProcess(pid: 412, name: "Finder"), NTFSBusyProcess(pid: 791, name: "CleanMyMac")], "dedups by pid in first-seen order")
    try expect(NTFSBusyProcesses.parseLsofFields("").isEmpty, "empty output")
    let junk = NTFSBusyProcesses.parseLsofFields("pabc\ncGhost\np5\nfcwd\nn/Volumes/X\ncTool\n")
    try expect(junk == [NTFSBusyProcess(pid: 5, name: "Tool")], "bad pid ignored with its command; other fields ignored")
    let invalidPids = NTFSBusyProcesses.parseLsofFields("p-1\ncNeg\np0\ncZero\np3\ncOk\n")
    try expect(invalidPids == [NTFSBusyProcess(pid: 3, name: "Ok")], "non-positive pids ignored")
    let crlf = NTFSBusyProcesses.parseLsofFields("p7\r\ncFinder\r\np8\r\ncTool\r\n")
    try expect(crlf == [NTFSBusyProcess(pid: 7, name: "Finder"), NTFSBusyProcess(pid: 8, name: "Tool")], "CRLF line endings")
    let noName = NTFSBusyProcesses.parseLsofFields("p9\np10\ncNamed\n")
    try expect(noName == [NTFSBusyProcess(pid: 9, name: ""), NTFSBusyProcess(pid: 10, name: "Named")], "missing command keeps pid with empty name")
}

func testNTFSBusyProcessFilterHidesSpotlightAndFSEvents() throws {
    let names = ["mds", "mds_stores", "mdworker_shared", "fseventsd", "Spotlight", "Finder"]
    let input = names.enumerated().map { NTFSBusyProcess(pid: Int32($0.offset + 1), name: $0.element) }
    try expect(NTFSBusyProcesses.userVisible(input) == [NTFSBusyProcess(pid: 6, name: "Finder")], "only Finder remains")
    let truncated = [NTFSBusyProcess(pid: 1, name: "mds_store"), NTFSBusyProcess(pid: 2, name: "Finder")]
    try expect(NTFSBusyProcesses.userVisible(truncated) == [NTFSBusyProcess(pid: 2, name: "Finder")], "lsof-truncated mds_store hidden")
    let lookalikes = ["mdsx", "my_mds", "fseventsd2", "Spotlighter", "xmdworker"].map { NTFSBusyProcess(pid: 1, name: $0) }
    try expect(NTFSBusyProcesses.userVisible(lookalikes) == lookalikes, "exact match except mdworker prefix")
}

func testNTFSBusyProcessesDisplayLinesFoldsOverflow() throws {
    let procs = (0..<10).map { NTFSBusyProcess(pid: Int32(412 + $0), name: $0 == 0 ? "Finder" : "App\($0)") }
    let result = NTFSBusyProcesses.displayLines(procs, limit: 8)
    try expect(result.lines.count == 8, "limited to 8 lines")
    try expect(result.hiddenCount == 2, "two folded")
    try expect(result.lines.first == "Finder (412)", "first line format")
    for limit in [0, -3] {
        let none = NTFSBusyProcesses.displayLines(procs, limit: limit)
        try expect(none.lines.isEmpty && none.hiddenCount == 10, "limit \(limit) hides everything")
    }
    let all = NTFSBusyProcesses.displayLines(Array(procs.prefix(3)))
    try expect(all.lines.count == 3 && all.hiddenCount == 0, "no overflow")
}

func testGracefulUnmountPlanNeverForces() throws {
    let plan = NTFSMountPlanner(ntfs3gPath: "/x").gracefulUnmountPlan(mountPoint: "/Volumes/X")
    try expect(plan.executable == "/usr/sbin/diskutil" && plan.arguments == ["unmount", "/Volumes/X"], "plain diskutil unmount")
    try expect(!plan.arguments.contains("-f") && !plan.arguments.contains("force"), "never forced")
}

func testOpenFilesPlanUsesFieldOutput() throws {
    let plan = NTFSMountPlanner(ntfs3gPath: "/x").openFilesPlan(mountPoint: "/Volumes/X")
    try expect(plan.executable == "/usr/sbin/lsof", "lsof executable")
    try expect(plan.arguments == ["-w", "-b", "+c", "0", "-F", "pc", "/Volumes/X"], "lsof field output")
}

func testHelperValidatorChecksQuitActions() throws {
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .listOpenFiles, mountPoint: "/tmp/x")) != nil, "listOpenFiles outside /Volumes rejected")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .unmountGraceful, mountPoint: "/tmp/x")) != nil, "unmountGraceful outside /Volumes rejected")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .unmountGraceful, mountPoint: "/Volumes/X", mountSource: "/dev/disk7")) != nil, "whole-disk source rejected")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .listOpenFiles, mountPoint: "/Volumes/X", mountSource: "/dev/disk7s1\n")) != nil, "trailing newline source rejected")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .unmountGraceful, mountPoint: "/Volumes/X", mountSource: "/dev/disk7s1")) == nil, "local source accepted")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .listOpenFiles, mountPoint: "/Volumes/X")) == nil, "FUSE-T request without source accepted")
}

func testListOpenFilesResponseNeverReportsUnconfirmedIdle() throws {
    let busy = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: 0, stdout: "p412\ncFinder\nf12\np88\ncmds_stores\n", stderr: ""))
    try expect(busy.success && busy.busyProcesses == [NTFSBusyProcess(pid: 412, name: "Finder"), NTFSBusyProcess(pid: 88, name: "mds_stores")], "exit 0 returns the raw unfiltered list")
    let idle = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: 1, stdout: "", stderr: ""))
    try expect(idle.success && idle.busyProcesses == [], "exit 1 with no output means nothing open")
    let statusError = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: 1, stdout: "", stderr: "lsof: status error on /Volumes/X: Resource temporarily unavailable\n"))
    try expect(!statusError.success && statusError.busyProcesses == nil, "exit 1 with an error is not idle")
    try expect(statusError.message.contains("status error"), "error text kept in message")
    let timedOut = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: ProcessCommandRunner.timedOutExitCode, stdout: "p412\ncFinder\n", stderr: "lsof timed out after 4 seconds"))
    try expect(!timedOut.success, "timeout is not confirmed")
    let emptySuccess = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: 0, stdout: "", stderr: ""))
    try expect(!emptySuccess.success, "exit 0 without any process is unconfirmed (undecodable output)")
    let otherExit = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: 2, stdout: "", stderr: ""))
    try expect(!otherExit.success, "other exit codes are not confirmed")
    let busyOnExitOne = NTFSHelperResponse.listOpenFiles(from: CommandResult(exitCode: 1, stdout: "p412\ncFinder\n", stderr: ""))
    try expect(!busyOnExitOne.success, "exit 1 with output is not idle")
}

/// One-shot local Unix-socket server standing in for the root helper: accepts a
/// single client, reads its request line, writes `chunks` (pausing between them), closes.
func runFakeHelperServer(path: String, chunks: [Data]) throws -> Thread {
    unlink(path)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    guard server >= 0 else { throw ManualTestFailure.failed("socket failed") }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ManualTestFailure.failed("socket path too long") }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        let target = raw.bindMemory(to: CChar.self)
        for index in pathBytes.indices { target[index] = pathBytes[index] }
    }
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bound == 0, listen(server, 1) == 0 else { close(server); throw ManualTestFailure.failed("bind/listen failed") }
    let thread = Thread {
        defer { close(server); unlink(path) }
        let client = accept(server, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var byte: UInt8 = 0
        while read(client, &byte, 1) == 1, byte != 0x0A {}
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { usleep(50_000) }
            var offset = 0
            while offset < chunk.count {
                let written = chunk.withUnsafeBytes { write(client, $0.baseAddress! + offset, chunk.count - offset) }
                guard written > 0 else { return }
                offset += written
            }
        }
    }
    thread.start()
    return thread
}

func testHelperClientDecodesReplyLargerThanOneRead() throws {
    let path = "/tmp/avt-\(getpid())-large.sock"
    let processes = (1...400).map { NTFSBusyProcess(pid: Int32($0), name: "SomeLongProcessName\($0)") }
    let encoded = try NTFSHelperWireFormat.encode(NTFSHelperResponse(success: true, busyProcesses: processes))
    try expect(encoded.count > 8192, "reply is larger than the old 4096-byte single read")
    let middle = encoded.count / 2
    _ = try runFakeHelperServer(path: path, chunks: [encoded.prefix(3000), encoded[3000..<middle], encoded[middle...]])
    let response = NTFSHelperClient(socketPath: path).send(NTFSHelperRequest(action: .listOpenFiles, mountPoint: "/Volumes/X"))
    try expect(response.success, "large reply decoded: \(response.message)")
    try expect(response.busyProcesses == processes, "every busy process survives")
}

func testHelperClientRejectsOversizedReply() throws {
    let path = "/tmp/avt-\(getpid())-huge.sock"
    let huge = Data(repeating: UInt8(ascii: "a"), count: 1_048_576 + 10)
    _ = try runFakeHelperServer(path: path, chunks: [huge])
    let response = NTFSHelperClient(socketPath: path).send(NTFSHelperRequest(action: .listOpenFiles, mountPoint: "/Volumes/X"))
    try expect(!response.success && response.busyProcesses == nil, "reply over 1 MiB is a failed response")
}

func testHelperResponseBusyProcessesRoundTripAndDecodesWithoutField() throws {
    let response = NTFSHelperResponse(success: true, busyProcesses: [NTFSBusyProcess(pid: 7, name: "Finder")])
    let decoded = try NTFSHelperWireFormat.decodeResponse(NTFSHelperWireFormat.encode(response))
    try expect(decoded == response, "round trip")
    let legacy = try NTFSHelperWireFormat.decodeResponse(Data(#"{"success":true,"message":"","recoveredFromHibernation":false}"#.utf8))
    try expect(legacy.busyProcesses == nil, "older helper responses still decode")
}

func readyState() -> NTFSMountApprovalState {
    let state = NTFSMountApprovalState()
    state.setInterceptionReady(true)
    return state
}

func ntfsInput(_ bsd: String = "disk4s1", media: UInt64? = 42) -> NTFSMountApprovalInput {
    NTFSMountApprovalInput(bsdName: bsd, volumeKind: "ntfs", mediaRegistryID: media, isEligibleDevice: true)
}

func testApprovalDissentsAndSchedulesEligibleNTFS() throws {
    let state = readyState()
    try expect(state.decide(ntfsInput()) == .dissent(scheduleMount: true), "eligible NTFS is refused and scheduled")
}

func testApprovalDoesNotScheduleTwiceWhilePending() throws {
    let state = readyState()
    _ = state.decide(ntfsInput())
    try expect(state.decide(ntfsInput()) == .dissent(scheduleMount: false), "pending disk is not scheduled twice")
    state.finishMountAttempt(bsdName: "disk4s1")
    try expect(state.decide(ntfsInput()) == .dissent(scheduleMount: true), "finished attempt can be scheduled again")
}

func testApprovalAllowOnceApprovesExactlyOnce() throws {
    let state = readyState()
    state.allowOnce(bsdName: "disk4s1", mediaRegistryID: 42)
    try expect(state.decide(ntfsInput()) == .approve, "allow-once approves the first mount")
    try expect(state.decide(ntfsInput()) == .dissent(scheduleMount: true), "allow-once is consumed")
}

func testApprovalAllowOnceRequiresSameMedia() throws {
    let state = readyState()
    state.allowOnce(bsdName: "disk4s1", mediaRegistryID: 7)
    try expect(state.decide(ntfsInput(media: 42)) != .approve, "allow-once for other media must not approve")
    try expect(state.decide(ntfsInput(media: 7)) == .approve, "mismatched media keeps the entry for its own media")
}

func testApprovalAllowOnceExpires() throws {
    let state = readyState()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    state.allowOnce(bsdName: "disk4s1", mediaRegistryID: 42, now: t0)
    try expect(state.decide(ntfsInput(), now: t0.addingTimeInterval(61)) != .approve, "expired allow-once must not approve")
}

func testApprovalDiskDisappearedClearsAllowOnce() throws {
    let state = readyState()
    state.allowOnce(bsdName: "disk4s1", mediaRegistryID: 42)
    state.diskDisappeared(bsdName: "disk4s1")
    try expect(state.decide(ntfsInput()) != .approve, "disappearance clears allow-once")

    let pending = readyState()
    _ = pending.decide(ntfsInput())
    pending.diskDisappeared(bsdName: "disk4s1")
    try expect(pending.decide(ntfsInput()) == .dissent(scheduleMount: true), "disappearance clears pending")

    let failed = readyState()
    failed.markFailed("disk4s1")
    failed.diskDisappeared(bsdName: "disk4s1")
    try expect(failed.decide(ntfsInput()) == .dissent(scheduleMount: true), "disappearance clears failed")

    let exiting = readyState()
    exiting.setExiting("disk4s1", true)
    exiting.diskDisappeared(bsdName: "disk4s1")
    try expect(!exiting.isExiting("disk4s1"), "disappearance clears exiting")
}

func testApprovalApprovesOurOwnDriverDisk() throws {
    let state = readyState()
    let input = NTFSMountApprovalInput(bsdName: "disk4s1", volumeKind: "macfuse-local", mediaRegistryID: 42, isEligibleDevice: true)
    try expect(state.decide(input) == .approve, "our own driver's mount is approved")
    let fuseT = NTFSMountApprovalInput(bsdName: "disk4s1", volumeKind: "fusefs_ntfs", mediaRegistryID: 42, isEligibleDevice: true)
    try expect(readyState().decide(fuseT) == .approve, "our FUSE-T mount is approved even though its kind contains ntfs")
    let active = readyState()
    active.setReadWriteActive(["disk4s1"])
    try expect(active.decide(input) == .approve, "our own driver's mount is approved even while read-write active")
}

func testApprovalDissentsWithoutMountWhenReadWriteActive() throws {
    let state = readyState()
    state.setReadWriteActive(["disk4s1"])
    try expect(state.decide(ntfsInput()) == .dissent(scheduleMount: false), "read-write active disk is refused without a new mount")
    let inactive = readyState()
    inactive.setReadWriteActive(["disk4s1"])
    inactive.setSessionActive(false)
    try expect(inactive.decide(ntfsInput()) == .dissent(scheduleMount: false), "read-write active wins over an inactive session")
    let allowed = readyState()
    allowed.setReadWriteActive(["disk4s1"])
    allowed.allowOnce(bsdName: "disk4s1", mediaRegistryID: 42)
    try expect(allowed.decide(ntfsInput()) == .approve, "allow-once wins over read-write active")
}

func testApprovalApprovesWhenSessionInactiveQuittingOrExiting() throws {
    let inactive = readyState()
    inactive.setSessionActive(false)
    try expect(inactive.decide(ntfsInput()) == .approve, "inactive session approves")
    let quitting = readyState()
    quitting.setQuitting(true)
    try expect(quitting.decide(ntfsInput()) == .approve, "quitting approves")
    let exiting = readyState()
    exiting.setExiting("disk4s1", true)
    try expect(exiting.isExiting("disk4s1"), "exiting is recorded")
    try expect(exiting.decide(ntfsInput()) == .approve, "exiting disk approves")
    exiting.setExiting("disk4s1", false)
    try expect(!exiting.isExiting("disk4s1"), "exiting can be cleared")
    try expect(exiting.decide(ntfsInput()) == .dissent(scheduleMount: true), "cleared exiting disk is intercepted again")
}

func testApprovalApprovesWhenNotReadyNonNTFSUnsafeOrFailed() throws {
    try expect(NTFSMountApprovalState().decide(ntfsInput()) == .approve, "not ready approves")
    let msdos = NTFSMountApprovalInput(bsdName: "disk4s1", volumeKind: "msdos", mediaRegistryID: 42, isEligibleDevice: true)
    try expect(readyState().decide(msdos) == .approve, "non-NTFS approves")
    let unknown = NTFSMountApprovalInput(bsdName: "disk4s1", volumeKind: nil, mediaRegistryID: 42, isEligibleDevice: true)
    try expect(readyState().decide(unknown) == .approve, "unknown kind approves")
    let unsafe = NTFSMountApprovalInput(bsdName: "disk4s1", volumeKind: "ntfs", mediaRegistryID: 42, isEligibleDevice: false)
    try expect(readyState().decide(unsafe) == .approve, "ineligible device approves")
    let failed = readyState()
    failed.markFailed("disk4s1")
    try expect(failed.decide(ntfsInput()) == .approve, "failed disk approves")
}

// Task A9: the Agent dissented the system mount, so the service mounts a disk the system never mounted.
private struct InterceptionFixture {
    let base: URL
    let volumes: NTFSMountedVolumesStore
    let alerts: AlertStore
    let helper = RecordingLocalDescriptorClient()
    let commandRunner = RecordingCommandRunner()
    let state = readyState()
}

private func makeInterceptionFixture() throws -> InterceptionFixture {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return InterceptionFixture(base: base,
        volumes: NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes")),
        alerts: AlertStore(directory: base.appendingPathComponent("alerts")))
}

private func makeInterceptionService(_ fixture: InterceptionFixture,
                                     settingOn: Bool = true,
                                     helperInstalled: Bool = true,
                                     fsKitAvailable: Bool = true,
                                     diskIdentity: @escaping (String) -> UInt64? = { _ in 42 },
                                     releaseLocalDisk: @escaping (String) -> Void = { _ in },
                                     isAppSessionActive: @escaping () -> Bool = { true },
                                     runner: @escaping (Int32, String, String, String) -> NTFSHelperResponse = { _, _, _, _ in
                                         NTFSHelperResponse(success: false, message: "unexpected driver launch")
                                     }) throws -> NTFSAutoMountService {
    let base = fixture.base
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    try Data().write(to: daemon)
    let bundled = NTFSBundledInstallerPaths()
    if helperInstalled {
        try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    }
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: settingOn))
    return NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: base.appendingPathComponent("fuse-t").path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: fixture.helper, mountedVolumesStore: fixture.volumes,
        commandRunner: fixture.commandRunner, alertStore: fixture.alerts,
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { fsKitAvailable },
        localMountRunner: runner,
        releaseLocalDisk: releaseLocalDisk,
        diskIdentity: diskIdentity,
        isLiveReadWriteMount: { _ in false },
        approvalState: fixture.state,
        isPathTaken: { _ in false },
        isAppSessionActive: isAppSessionActive,
        sleep: { _ in })
}

func testInterceptedDiskMountsAtChosenPointWithInterceptedAction() throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let service = try makeInterceptionService(fixture, runner: { _, _, _, _ in
        NTFSHelperResponse(success: true, mountSource: "/dev/disk7s1")
    })

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)

    try expect(fixture.helper.prepared?.action == .prepareInterceptedLocalMount, "intercepted disk must use the intercepted helper action")
    try expect(fixture.helper.prepared?.mountPoint == "/Volumes/NTFSTest", "mount point must come from the chooser; got \(String(describing: fixture.helper.prepared?.mountPoint))")
    try expect(fixture.helper.prepared?.devicePath == "/dev/disk4s1", "device path is /dev/<bsd>")
    let recorded = try fixture.volumes.load()
    try expect(recorded.contains { $0.bsdName == "disk4s1" }, "the mount must be recorded")
    try expect(fixture.commandRunner.plans.isEmpty, "no diskutil unmount/mount on the intercepted path; got \(fixture.commandRunner.plans)")
}

func testInterceptedDiskFailureAllowsOnceThenRestoresSystemMount() throws {
    // A volume name nobody has mounted: a live local mount at the chosen path would retain the claim instead.
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let service = try makeInterceptionService(fixture, runner: { _, _, _, _ in
        NTFSHelperResponse(success: false, message: "driver failed")
    })

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "A9NeverMountedVolume", mediaRegistryID: 42)

    let last = fixture.commandRunner.plans.last.map { [$0.executable] + $0.arguments }
    try expect(last == ["/usr/sbin/diskutil", "mount", "disk4s1"], "the system read-only mount must be restored; got \(fixture.commandRunner.plans)")
    try expect(fixture.state.decide(ntfsInput()) == .approve, "the restore mount must have been allowed once")
    try expect(fixture.state.decide(ntfsInput()) == .approve, "a failed disk keeps being approved")
}

func testInterceptedDiskSuccessClearsStaleFailureNotice() throws {
    // A volume name nobody has mounted: a live local mount at the chosen path would retain the claim instead.
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    var shouldFail = true
    let service = try makeInterceptionService(fixture, runner: { _, _, _, _ in
        shouldFail ? NTFSHelperResponse(success: false, message: "hibernated", isHibernated: true)
                   : NTFSHelperResponse(success: true, mountSource: "/dev/disk7s1")
    })

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "A9NeverMountedVolume", mediaRegistryID: 42)
    let noticesAfterFailure = try fixture.alerts.load()
    try expect(!noticesAfterFailure.isEmpty, "the failure must leave a notice")
    shouldFail = false
    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "A9NeverMountedVolume", mediaRegistryID: 42)

    let noticesAfterSuccess = try fixture.alerts.load()
    try expect(noticesAfterSuccess.isEmpty, "a later successful mount must clear the stale notice; got \(noticesAfterSuccess)")
}

func testExistingPathRestoreAlsoAllowsOnce() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let marker = base.appendingPathComponent("fuse-t-installed")
    let daemon = base.appendingPathComponent("helper.plist")
    let stamp = base.appendingPathComponent("installed-build")
    try Data().write(to: marker)
    try Data().write(to: daemon)
    let bundled = NTFSBundledInstallerPaths()
    try bundled.bundleBuild.write(to: stamp, atomically: true, encoding: .utf8)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let state = readyState()
    let commandRunner = RecordingCommandRunner()
    let service = NTFSAutoMountService(
        settingsStore: settings,
        driverInstaller: NTFSDriverInstaller(fuseTMarkerPath: marker.path,
            versionStampPath: stamp.path, daemonPlistPath: daemon.path),
        helperClient: RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: false, message: "fuse-t failed")),
        mountedVolumesStore: NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes")),
        commandRunner: commandRunner,
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        bundledInstallerPaths: bundled,
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { false },
        diskIdentity: { _ in 42 },
        isLiveReadWriteMount: { _ in false },
        approvalState: state)

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest",
        filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

    let last = commandRunner.plans.last.map { [$0.executable] + $0.arguments }
    try expect(last == ["/usr/sbin/diskutil", "mount", "disk4s1"], "FUSE-T failure must restore the system mount; got \(commandRunner.plans)")
    try expect(state.decide(ntfsInput()) == .approve, "the restore mount must be approved")
}

func testRefreshApprovalStateMarksLiveMountActive() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk4s1", volumeName: "NTFSTest", devicePath: "/dev/disk4s1",
        mountPoint: "/Volumes/NTFSTest", mountedAt: Date(), backend: .macFUSELocal,
        mountSource: "/dev/disk7s1", mediaRegistryID: 42))
    let state = readyState()
    let service = NTFSAutoMountService(
        settingsStore: JSONAppSettingsStore(directory: base.appendingPathComponent("settings")),
        helperClient: RecordingLocalDescriptorClient(), mountedVolumesStore: volumes,
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { true },
        diskIdentity: { _ in 42 },
        isLiveReadWriteMount: { $0.mountPoint == "/Volumes/NTFSTest" },
        approvalState: state)

    service.refreshApprovalState()

    try expect(state.decide(ntfsInput()) == .dissent(scheduleMount: false), "a live read-write disk must not be mounted again by the system")
}

func testExitingDiskIsNotRemountedReadWrite() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let settings = JSONAppSettingsStore(directory: base.appendingPathComponent("settings"))
    try settings.save(AppSettings(autoMountNTFSReadWrite: true))
    let state = readyState()
    state.setExiting("disk4s1", true)
    let helper = RecordingLocalDescriptorClient()
    let commandRunner = RecordingCommandRunner()
    let service = NTFSAutoMountService(
        settingsStore: settings, helperClient: helper,
        mountedVolumesStore: NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes")),
        commandRunner: commandRunner,
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { true },
        diskIdentity: { _ in 42 },
        approvalState: state)

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest",
        filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

    try expect(helper.prepareAttempts == 0, "an exiting disk must stay read-only")
    try expect(commandRunner.plans.isEmpty, "an exiting disk must not be touched; got \(commandRunner.plans)")
}

// Each early guard gives the disk back to the system. The restore must be allowed once for this
// exact media, and it must be consumed by that one mount. `refreshApprovalState` turns readiness off
// in these branches, so the test re-arms it to observe the allow-once entry on its own.
private func checkEarlyGuardAllowsOnceAndRestores(_ name: String, mediaRegistryID: UInt64?,
                                                 settingOn: Bool = true, helperInstalled: Bool = true,
                                                 fsKitAvailable: Bool = true) throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let service = try makeInterceptionService(fixture, settingOn: settingOn,
        helperInstalled: helperInstalled, fsKitAvailable: fsKitAvailable)

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: mediaRegistryID)

    let plans = fixture.commandRunner.plans.map { [$0.executable] + $0.arguments }
    try expect(plans == [["/usr/sbin/diskutil", "mount", "disk4s1"]], "\(name): the system mount must be restored; got \(plans)")
    try expect(fixture.helper.prepareAttempts == 0, "\(name): no read-write mount may be attempted")
    fixture.state.setInterceptionReady(true)
    try expect(fixture.state.decide(ntfsInput()) == .approve, "\(name): the restore must be allowed once for media 42")
    try expect(fixture.state.decide(ntfsInput()) == .dissent(scheduleMount: true),
        "\(name): allow-once must be consumed by that one mount, and the disk must not be marked failed")
}

func testInterceptedEarlyGuardsAllowOnceAndRestore() throws {
    try checkEarlyGuardAllowsOnceAndRestores("setting off", mediaRegistryID: 42, settingOn: false)
    try checkEarlyGuardAllowsOnceAndRestores("helper missing", mediaRegistryID: 42, helperInstalled: false)
    try checkEarlyGuardAllowsOnceAndRestores("FSKit unavailable", mediaRegistryID: 42, fsKitAvailable: false)
}

func testRestoreFallsBackToDiskIdentityForAllowOnce() throws {
    try checkEarlyGuardAllowsOnceAndRestores("unknown media", mediaRegistryID: nil, settingOn: false)
}

// The approval callback runs while `diskutil mount` is in flight, with the disk still pending.
// If its media ID differs from the allow-once entry, stale readiness would dissent and leave the disk unmounted.
func testEarlyGuardRestoreIsApprovedEvenWhenMediaDiffers() throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let service = try makeInterceptionService(fixture, settingOn: false)
    try expect(fixture.state.decide(ntfsInput()) == .dissent(scheduleMount: true), "precondition: the disk was intercepted")
    var decisionDuringMount: NTFSMountApprovalDecision?
    fixture.commandRunner.onRun = { _ in decisionDuringMount = fixture.state.decide(ntfsInput(media: 99)) }

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)

    try expect(decisionDuringMount == .approve, "the restore mount must be approved; got \(String(describing: decisionDuringMount))")
}

// A claimed disk cannot be mounted by the system: the claim must be released before `diskutil mount`.
private func checkClaimReleasedBeforeRestore(_ name: String, diskIdentity: @escaping (String) -> UInt64?,
                                             runner: @escaping (Int32, String, String, String) -> NTFSHelperResponse) throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    var plansAtRelease: Int?
    let service = try makeInterceptionService(fixture, diskIdentity: diskIdentity,
        releaseLocalDisk: { _ in if plansAtRelease == nil { plansAtRelease = fixture.commandRunner.plans.count } },
        runner: runner)

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "A9NeverMountedVolume", mediaRegistryID: 42)

    let last = fixture.commandRunner.plans.last.map { [$0.executable] + $0.arguments }
    try expect(last == ["/usr/sbin/diskutil", "mount", "disk4s1"], "\(name): the system mount must be restored; got \(fixture.commandRunner.plans)")
    try expect(plansAtRelease == 0, "\(name): the claim must be released before the restore; released after \(String(describing: plansAtRelease)) plans")
}

func testInterceptedFailureReleasesClaimBeforeRestore() throws {
    try checkClaimReleasedBeforeRestore("driver failure", diskIdentity: { _ in 42 }, runner: { _, _, _, _ in
        NTFSHelperResponse(success: false, message: "driver failed")
    })
    var identityCalls = 0
    try checkClaimReleasedBeforeRestore("media changed during claim", diskIdentity: { _ in
        identityCalls += 1
        return identityCalls == 1 ? 43 : 42
    }, runner: { _, _, _, _ in NTFSHelperResponse(success: false, message: "unexpected driver launch") })
}

func testRefreshApprovalStateComputesInterceptionReadiness() throws {
    let ready = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: ready.base) }
    ready.state.setInterceptionReady(false)
    try makeInterceptionService(ready).refreshApprovalState()
    try expect(ready.state.decide(ntfsInput()) == .dissent(scheduleMount: true), "setting on, FSKit and helper present: interception is ready")

    for (name, settingOn, helperInstalled, fsKitAvailable) in [("setting off", false, true, true),
                                                               ("helper missing", true, false, true),
                                                               ("FSKit unavailable", true, true, false)] {
        let fixture = try makeInterceptionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try makeInterceptionService(fixture, settingOn: settingOn, helperInstalled: helperInstalled,
            fsKitAvailable: fsKitAvailable).refreshApprovalState()
        try expect(fixture.state.decide(ntfsInput()) == .approve, "\(name): interception must not be ready")
    }
}

// MARK: - Task B3: NTFSQuitCoordinator

final class ScriptedQuitHelperClient: NTFSHelperClientProtocol {
    var requests: [NTFSHelperRequest] = []
    /// Keyed by "<action>|<mountPoint>". Missing keys get an idle list / a successful unmount.
    var responses: [String: NTFSHelperResponse] = [:]

    func script(_ action: NTFSHelperAction, _ mountPoint: String, _ response: NTFSHelperResponse) {
        responses["\(action.rawValue)|\(mountPoint)"] = response
    }

    func send(_ request: NTFSHelperRequest) -> NTFSHelperResponse {
        requests.append(request)
        if let response = responses["\(request.action.rawValue)|\(request.mountPoint)"] {
            return response
        }
        return request.action == .listOpenFiles
            ? NTFSHelperResponse(success: true, busyProcesses: [])
            : NTFSHelperResponse(success: true)
    }
}

struct QuitFixture {
    let base: URL
    let store: NTFSMountedVolumesStore
    let helper = ScriptedQuitHelperClient()
    let runner = RecordingCommandRunner()
    let state = readyState()
    static let localDisk = NTFSVolume(bsdName: "disk4s1", volumeName: "A", devicePath: "/dev/disk4s1", mountPoint: "/Volumes/A",
                                      mountedAt: Date(timeIntervalSince1970: 1_700_000_000), backend: .macFUSELocal,
                                      mountSource: "/dev/disk4s1", mediaRegistryID: 42)
    var diskA: NTFSVolume { Self.localDisk }
    let diskB = NTFSVolume(bsdName: "disk5s1", volumeName: "B", devicePath: "/dev/disk5s1", mountPoint: "/Volumes/B",
                           mountedAt: Date(timeIntervalSince1970: 1_700_000_100), backend: .fuseT)

    init(volumes: [NTFSVolume]? = nil) throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = NTFSMountedVolumesStore(directory: base)
        for volume in volumes ?? [diskA, diskB] { try store.add(volume) }
    }
}

final class QuitCallLog {
    var released: [String] = []
    var remounted: [String] = []
}

/// Current IOMedia IDs as the DA callback would see them. disk5s1 is the FUSE-T disk whose record has none;
/// disk4s1 deliberately differs from its recorded 42 so the tests show the recorded ID is preferred.
func quitDiskIdentity(_ bsdName: String) -> UInt64? {
    ["disk4s1": 4242, "disk5s1": 43][bsdName]
}

func makeQuitCoordinator(_ fixture: QuitFixture, _ calls: QuitCallLog,
                         commandRunner: CommandRunner? = nil,
                         isLive: @escaping (NTFSVolume) -> Bool = { _ in true },
                         localMountSource: @escaping (String) -> String? = { _ in nil },
                         diskIdentity: @escaping (String) -> UInt64? = quitDiskIdentity,
                         sleep: @escaping (TimeInterval) -> Void = { _ in }) -> NTFSQuitCoordinator {
    NTFSQuitCoordinator(
        helperClient: fixture.helper,
        mountedVolumesStore: fixture.store,
        commandRunner: commandRunner ?? fixture.runner,
        approvalState: fixture.state,
        releaseLocalDisk: { calls.released.append($0) },
        isLiveReadWriteMount: isLive,
        remountReadWrite: { calls.remounted.append($0.bsdName) },
        logger: AutoVolumeLogger(directory: fixture.base.appendingPathComponent("logs")),
        localMountSource: localMountSource,
        diskIdentity: diskIdentity,
        sleep: sleep)
}

func quitRequestSummary(_ helper: ScriptedQuitHelperClient) -> [String] {
    helper.requests.map { "\($0.action.rawValue) \($0.mountPoint)" }
}

/// With interception ready and no allow-once, only an active quit makes the callback approve.
func isQuittingFlagSet(_ state: NTFSMountApprovalState) -> Bool {
    state.decide(ntfsInput("disk9s1", media: 99)) == .approve
}

func testNTFSQuitCoordinatorReadyUnmountsAndHandsBack() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let calls = QuitCallLog()
    var stateAtHandBack: [String] = []
    fixture.runner.onRun = { plan in
        guard let bsd = plan.arguments.last else { return }
        let recorded = ((try? fixture.store.load()) ?? []).contains { $0.bsdName == bsd }
        stateAtHandBack.append("\(bsd) released=\(calls.released.contains(bsd)) recorded=\(recorded) exiting=\(fixture.state.isExiting(bsd))")
    }

    let outcome = makeQuitCoordinator(fixture, calls).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "two idle disks: ready, got \(outcome)")
    try expect(stateAtHandBack == ["disk4s1 released=true recorded=false exiting=true",
                                   "disk5s1 released=true recorded=false exiting=true"],
               "claim released and record removed before diskutil mount: \(stateAtHandBack)")
    try expect(quitRequestSummary(fixture.helper) == [
        "listOpenFiles /Volumes/A", "listOpenFiles /Volumes/B",
        "unmountGraceful /Volumes/A", "unmountGraceful /Volumes/B"
    ], "preflight both disks before unmounting any: \(quitRequestSummary(fixture.helper))")
    try expect(fixture.helper.requests[0].mountSource == "/dev/disk4s1", "local disk listing carries its mount source")
    try expect(fixture.helper.requests[1].mountSource == nil, "FUSE-T disk listing has no mount source")
    try expect(fixture.helper.requests[2].mountSource == "/dev/disk4s1", "local disk unmount carries its mount source")
    let plans = fixture.runner.plans.map { ([$0.executable] + $0.arguments).joined(separator: " ") }
    try expect(plans.contains("/usr/sbin/diskutil mount disk4s1"), "disk4s1 handed back to the system: \(plans)")
    try expect(plans.contains("/usr/sbin/diskutil mount disk5s1"), "disk5s1 handed back to the system: \(plans)")
    let remaining = try fixture.store.load()
    try expect(remaining.isEmpty, "store records removed")
    try expect(calls.released == ["disk4s1", "disk5s1"], "claims released: \(calls.released)")
    try expect(fixture.state.isExiting("disk4s1") && fixture.state.isExiting("disk5s1"), "handed-back disks stay exiting")
    try expect(isQuittingFlagSet(fixture.state), "ready keeps the quitting flag")
    // Lift quitting and exiting so only the allow-once entries can approve.
    fixture.state.setQuitting(false)
    fixture.state.setExiting("disk4s1", false)
    fixture.state.setExiting("disk5s1", false)
    try expect(fixture.state.decide(ntfsInput("disk4s1", media: 42)) == .approve, "system mount of disk4s1 allowed once")
    try expect(fixture.state.decide(ntfsInput("disk4s1", media: 42)) != .approve, "allow-once is single-use")
    try expect(fixture.state.decide(ntfsInput("disk5s1", media: 99)) != .approve, "allow-once is bound to the recorded media")
    try expect(fixture.state.decide(ntfsInput("disk5s1", media: 43)) == .approve, "system mount of disk5s1 allowed once")
}

func testNTFSQuitCoordinatorBusyTouchesNothing() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let calls = QuitCallLog()
    let finder = NTFSBusyProcess(pid: 412, name: "Finder")
    fixture.helper.script(.listOpenFiles, "/Volumes/B", NTFSHelperResponse(success: true, busyProcesses: [finder]))
    let before = try fixture.store.load()

    let outcome = makeQuitCoordinator(fixture, calls).prepareQuit(reason: .quit)

    try expect(outcome == .busy([NTFSBusyVolume(volumeName: "B", processes: [finder])]), "busy disk B reported, got \(outcome)")
    try expect(!fixture.helper.requests.contains { $0.action == .unmountGraceful }, "no disk is unmounted")
    let after = try fixture.store.load()
    try expect(after == before, "store unchanged")
    try expect(fixture.runner.plans.isEmpty && calls.released.isEmpty, "nothing handed back or released")
    try expect(!fixture.state.isExiting("disk4s1") && !fixture.state.isExiting("disk5s1"), "no disk marked exiting")
    try expect(!isQuittingFlagSet(fixture.state), "busy clears the quitting flag")
}

func testNTFSQuitCoordinatorBusyListsEveryBusyVolume() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let finder = NTFSBusyProcess(pid: 412, name: "Finder")
    let cleaner = NTFSBusyProcess(pid: 791, name: "CleanMyMac")
    fixture.helper.script(.listOpenFiles, "/Volumes/A", NTFSHelperResponse(success: true, busyProcesses: [cleaner]))
    fixture.helper.script(.listOpenFiles, "/Volumes/B", NTFSHelperResponse(success: true,
        busyProcesses: [NTFSBusyProcess(pid: 88, name: "mds_stores"), finder]))

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .update)

    try expect(outcome == .busy([NTFSBusyVolume(volumeName: "A", processes: [cleaner]),
                                 NTFSBusyVolume(volumeName: "B", processes: [finder])]),
               "both busy disks listed, Spotlight hidden, got \(outcome)")
}

func testNTFSQuitCoordinatorIgnoresSpotlightOnly() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    fixture.helper.script(.listOpenFiles, "/Volumes/A", NTFSHelperResponse(success: true,
        busyProcesses: [NTFSBusyProcess(pid: 88, name: "mds_stores")]))

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "Spotlight alone does not block quit, got \(outcome)")
    try expect(quitRequestSummary(fixture.helper).prefix(2) == ["listOpenFiles /Volumes/A", "listOpenFiles /Volumes/B"],
               "the scripted Spotlight listing was consulted: \(quitRequestSummary(fixture.helper))")
}

func testNTFSQuitCoordinatorTreatsListingFailureAsUnconfirmed() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let calls = QuitCallLog()
    fixture.helper.script(.listOpenFiles, "/Volumes/B", NTFSHelperResponse(success: false, message: "lsof failed"))
    let before = try fixture.store.load()

    let outcome = makeQuitCoordinator(fixture, calls).prepareQuit(reason: .quit)

    guard case .unconfirmed = outcome else {
        throw ManualTestFailure.failed("listing failure must be unconfirmed, got \(outcome)")
    }
    try expect(!fixture.helper.requests.contains { $0.action == .unmountGraceful }, "no unmount when unconfirmed")
    let after = try fixture.store.load()
    try expect(after == before, "store unchanged")
    try expect(!fixture.state.isExiting("disk4s1") && !fixture.state.isExiting("disk5s1"), "no disk marked exiting")
    try expect(!isQuittingFlagSet(fixture.state), "unconfirmed clears the quitting flag")
}

func testNTFSQuitCoordinatorTreatsMissingProcessListAsUnconfirmed() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    fixture.helper.script(.listOpenFiles, "/Volumes/A", NTFSHelperResponse(success: true, busyProcesses: nil))

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .quit)

    guard case .unconfirmed = outcome else {
        throw ManualTestFailure.failed("success without a process list must be unconfirmed, got \(outcome)")
    }
    try expect(!fixture.helper.requests.contains { $0.action == .unmountGraceful }, "no unmount when unconfirmed")
    try expect(!isQuittingFlagSet(fixture.state), "unconfirmed clears the quitting flag")
}

func testNTFSQuitCoordinatorUnreadableStoreIsUnconfirmed() throws {
    let fixture = try QuitFixture(volumes: [])
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try FileManager.default.createDirectory(at: fixture.base, withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: fixture.base.appendingPathComponent("ntfs-volumes.json"))

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .appGone)

    guard case .unconfirmed = outcome else {
        throw ManualTestFailure.failed("unreadable store must be unconfirmed, got \(outcome)")
    }
    try expect(fixture.helper.requests.isEmpty, "no helper requests when the store is unreadable")
    try expect(!isQuittingFlagSet(fixture.state), "unconfirmed clears the quitting flag")
}

func testNTFSQuitCoordinatorSkipsVolumesThatAreNotLive() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let coordinator = makeQuitCoordinator(fixture, QuitCallLog(), isLive: { $0.bsdName == "disk4s1" })

    let outcome = coordinator.prepareQuit(reason: .quit)

    try expect(outcome == .ready, "ready, got \(outcome)")
    try expect(quitRequestSummary(fixture.helper) == ["listOpenFiles /Volumes/A", "unmountGraceful /Volumes/A"],
               "only the live mount is processed: \(quitRequestSummary(fixture.helper))")
}

func runQuitRace(_ fixture: QuitFixture, _ calls: QuitCallLog) -> (NTFSQuitCoordinator, NTFSQuitOutcome) {
    fixture.helper.script(.unmountGraceful, "/Volumes/B", NTFSHelperResponse(success: false, message: "Resource busy"))
    let coordinator = makeQuitCoordinator(fixture, calls)
    return (coordinator, coordinator.prepareQuit(reason: .quit))
}

func testNTFSQuitCoordinatorRaceKeepsHandedBackDiskReadOnly() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let calls = QuitCallLog()

    let (_, outcome) = runQuitRace(fixture, calls)

    try expect(outcome == .busy([NTFSBusyVolume(volumeName: "B", processes: [])]), "race reports disk B busy, got \(outcome)")
    try expect(fixture.state.isExiting("disk4s1"), "handed-back disk4s1 stays exiting (read-only)")
    try expect(!fixture.state.isExiting("disk5s1"), "failed disk5s1 is no longer exiting")
    try expect(quitRequestSummary(fixture.helper).last == "listOpenFiles /Volumes/B", "failed disk is listed again")
    let remaining = try fixture.store.load().map(\.bsdName)
    try expect(remaining == ["disk5s1"], "only the handed-back record is removed")
    try expect(calls.released == ["disk4s1"], "only the handed-back claim is released: \(calls.released)")
    try expect(!isQuittingFlagSet(fixture.state), "race clears the quitting flag")
}

func testNTFSQuitCoordinatorRaceReportsRelistedProcesses() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let finder = NTFSBusyProcess(pid: 412, name: "Finder")
    // Disk B only becomes busy after the preflight: the busy list is scripted once disk A is handed back.
    fixture.helper.script(.unmountGraceful, "/Volumes/B", NTFSHelperResponse(success: false, message: "Resource busy"))
    let coordinator = makeQuitCoordinator(fixture, QuitCallLog())
    fixture.runner.onRun = { plan in
        if plan.arguments == ["mount", "disk4s1"] {
            fixture.helper.script(.listOpenFiles, "/Volumes/B", NTFSHelperResponse(success: true,
                busyProcesses: [NTFSBusyProcess(pid: 88, name: "mds_stores"), finder]))
        }
    }

    let outcome = coordinator.prepareQuit(reason: .quit)

    try expect(outcome == .busy([NTFSBusyVolume(volumeName: "B", processes: [finder])]),
               "race reports the re-listed user-visible processes, got \(outcome)")
}

func testNTFSQuitCoordinatorCancelRemountsHandedBackDisks() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let calls = QuitCallLog()
    let (coordinator, _) = runQuitRace(fixture, calls)

    coordinator.cancelQuit()

    try expect(calls.remounted == ["disk4s1"], "handed-back disk remounted read-write: \(calls.remounted)")
    try expect(!fixture.state.isExiting("disk4s1"), "disk4s1 no longer exiting")
    try expect(!isQuittingFlagSet(fixture.state), "cancel clears the quitting flag")
    coordinator.cancelQuit()
    try expect(calls.remounted == ["disk4s1"], "a second cancel remounts nothing")
}

func testNTFSQuitCoordinatorRestoreFailureStillReady() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let failingRunner = RecordingCommandRunner(result: CommandResult(exitCode: 1, stdout: "", stderr: "failed"))
    let coordinator = makeQuitCoordinator(fixture, QuitCallLog(), commandRunner: failingRunner)

    let outcome = coordinator.prepareQuit(reason: .quit)

    try expect(outcome == .ready, "a failed system remount does not fail the quit, got \(outcome)")
    try expect(failingRunner.plans.count == 2 * NTFSSystemMountRestore.maxAttempts,
        "both disks still handed back, each tried \(NTFSSystemMountRestore.maxAttempts) times: \(failingRunner.plans)")
}

func testNTFSQuitCoordinatorNoMountsIsReady() throws {
    let fixture = try QuitFixture(volumes: [])
    defer { try? FileManager.default.removeItem(at: fixture.base) }

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "no mounts: ready, got \(outcome)")
    try expect(fixture.helper.requests.isEmpty && fixture.runner.plans.isEmpty, "no requests and no commands")
}

func testNTFSQuitOutcomeCodableRoundTrip() throws {
    let outcomes: [NTFSQuitOutcome] = [
        .ready,
        .busy([NTFSBusyVolume(volumeName: "B", processes: [NTFSBusyProcess(pid: 412, name: "Finder")])]),
        .unconfirmed("lsof failed")
    ]
    for outcome in outcomes {
        let decoded = try JSONDecoder().decode(NTFSQuitOutcome.self, from: JSONEncoder().encode(outcome))
        try expect(decoded == outcome, "outcome round trip: \(outcome)")
    }
    for reason in [NTFSQuitReason.quit, .update, .appGone] {
        let decoded = try JSONDecoder().decode(NTFSQuitReason.self, from: JSONEncoder().encode(reason))
        try expect(decoded == reason, "reason round trip: \(reason)")
    }
}

func testNTFSMountApprovalRemoveReadWriteActive() throws {
    let state = readyState()
    state.setReadWriteActive(["disk4s1", "disk5s1"])

    state.removeReadWriteActive("disk4s1")

    try expect(state.decide(ntfsInput("disk4s1")) == .dissent(scheduleMount: true), "removed disk is no longer read-write active")
    try expect(state.decide(ntfsInput("disk5s1")) == .dissent(scheduleMount: false), "other disk stays read-write active")
}

func testNTFSQuitCoordinatorHandsBackFUSETDiskWithoutRecordedMedia() throws {
    for (label, identity) in [("current media ID resolved", quitDiskIdentity),
                              ("media ID lookup failed", { (_: String) -> UInt64? in nil })] {
        try checkFUSETHandBackIsApproved(label, diskIdentity: identity)
    }
}

/// With the ID, allow-once approves. Without it, only dropping the read-write mark lets quitting/exiting approve.
func checkFUSETHandBackIsApproved(_ label: String, diskIdentity: @escaping (String) -> UInt64?) throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    // As the service leaves it: both disks marked read-write active, the FUSE-T record without a media ID.
    fixture.state.setReadWriteActive(["disk4s1", "disk5s1"])
    var decisionAtHandBack: NTFSMountApprovalDecision?
    fixture.runner.onRun = { plan in
        if plan.arguments == ["mount", "disk5s1"] {
            decisionAtHandBack = fixture.state.decide(ntfsInput("disk5s1", media: 43))
        }
    }

    let outcome = makeQuitCoordinator(fixture, QuitCallLog(), diskIdentity: diskIdentity).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "\(label): ready, got \(outcome)")
    try expect(decisionAtHandBack == .approve,
               "\(label): FUSE-T system mount is approved when diskutil mount runs, got \(String(describing: decisionAtHandBack))")
}

func testNTFSQuitCoordinatorResolvesMissingLocalMountSource() throws {
    var intentRecord = QuitFixture.localDisk
    intentRecord.mountSource = nil
    let fixture = try QuitFixture(volumes: [intentRecord])
    defer { try? FileManager.default.removeItem(at: fixture.base) }

    let outcome = makeQuitCoordinator(fixture, QuitCallLog(),
        localMountSource: { $0 == "/Volumes/A" ? "/dev/disk4s1" : nil }).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "ready, got \(outcome)")
    try expect(fixture.helper.requests.map(\.mountSource) == ["/dev/disk4s1", "/dev/disk4s1"],
               "listing and unmount carry the live mount source: \(fixture.helper.requests.map(\.mountSource))")
}

func testNTFSQuitCoordinatorUnknownLocalMountSourceIsUnconfirmed() throws {
    var intentRecord = QuitFixture.localDisk
    intentRecord.mountSource = nil
    let fixture = try QuitFixture(volumes: [intentRecord])
    defer { try? FileManager.default.removeItem(at: fixture.base) }

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .quit)

    guard case .unconfirmed = outcome else {
        throw ManualTestFailure.failed("local mount without a source must be unconfirmed, got \(outcome)")
    }
    try expect(fixture.helper.requests.isEmpty, "no helper request without a mount source")
    try expect(!isQuittingFlagSet(fixture.state), "unconfirmed clears the quitting flag")
}

func testNTFSQuitCoordinatorHandsBackDiskWhenUnmountReplyIsLost() throws {
    let fixture = try QuitFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let calls = QuitCallLog()
    // The helper unmounted /Volumes/B but its reply was lost.
    fixture.helper.script(.unmountGraceful, "/Volumes/B", NTFSHelperResponse(success: false, message: "no response from NTFSPrivilegedHelper"))
    let helper = fixture.helper
    let isLive: (NTFSVolume) -> Bool = { volume in
        !helper.requests.contains { $0.action == .unmountGraceful && $0.mountPoint == volume.mountPoint }
    }

    let outcome = makeQuitCoordinator(fixture, calls, isLive: isLive).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "a vanished mount is handed back, got \(outcome)")
    let plans = fixture.runner.plans.map { $0.arguments }
    try expect(plans.contains(["mount", "disk5s1"]), "disk5s1 handed back to the system: \(plans)")
    let remaining = try fixture.store.load()
    try expect(remaining.isEmpty, "record of the vanished mount removed")
    try expect(fixture.state.isExiting("disk5s1") && calls.released == ["disk4s1", "disk5s1"], "disk5s1 released and kept exiting")
}

func makeQuitChannelTestPath() -> String {
    "/tmp/ndm-\(UUID().uuidString.prefix(8)).sock"
}

func testNTFSQuitChannelRoundTrip() throws {
    let path = makeQuitChannelTestPath()
    let expected = NTFSQuitOutcome.busy([
        NTFSBusyVolume(volumeName: "A", processes: [NTFSBusyProcess(pid: 1, name: "Finder")])
    ])
    let receivedLock = NSLock()
    var received: NTFSQuitChannelRequest?
    let server = NTFSQuitChannelServer(path: path) { request in
        receivedLock.lock(); received = request; receivedLock.unlock()
        return expected
    }
    try server.start()
    defer { server.stop(); unlink(path) }

    let outcome = NTFSQuitChannelClient.send(
        NTFSQuitChannelRequest(command: .prepare, reason: .update), path: path, timeout: 5)

    try expect(outcome == expected, "client should get the handler's outcome, got \(String(describing: outcome))")
    receivedLock.lock(); let request = received; receivedLock.unlock()
    try expect(request == NTFSQuitChannelRequest(command: .prepare, reason: .update),
               "handler should receive prepare/update, got \(String(describing: request))")
}

func testNTFSQuitChannelClientReturnsNilQuicklyWhenNoServer() throws {
    let path = makeQuitChannelTestPath()
    let started = Date()
    let outcome = NTFSQuitChannelClient.send(
        NTFSQuitChannelRequest(command: .prepare, reason: .quit), path: path, timeout: 5)
    let elapsed = Date().timeIntervalSince(started)
    try expect(outcome == nil, "no server should give nil")
    try expect(elapsed < 1, "no server should return quickly, took \(elapsed)s")
}

func testNTFSQuitChannelClientTimesOut() throws {
    let path = makeQuitChannelTestPath()
    let server = NTFSQuitChannelServer(path: path) { _ in
        Thread.sleep(forTimeInterval: 2)
        return .ready
    }
    try server.start()
    defer { server.stop(); unlink(path) }

    let started = Date()
    let outcome = NTFSQuitChannelClient.send(
        NTFSQuitChannelRequest(command: .prepare, reason: .quit), path: path, timeout: 0.5)
    let elapsed = Date().timeIntervalSince(started)
    try expect(outcome == nil, "a slow handler should time out to nil")
    try expect(elapsed < 1.5, "timeout should be honoured, took \(elapsed)s")
}

/// Connects a raw Unix socket to `path` for quit-channel tests; nil if the connect fails.
func connectRawQuitChannelSocket(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    guard withRawQuitChannelAddress(path, { connect(fd, $0, $1) }) == 0 else { close(fd); return nil }
    return fd
}

func withRawQuitChannelAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8CString)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        let target = raw.bindMemory(to: CChar.self)
        for index in bytes.indices { target[index] = bytes[index] }
    }
    return withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
}

func writeRawQuitChannelString(_ fd: Int32, _ text: String) -> Bool {
    let bytes = Array(text.utf8)
    return bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == bytes.count
}

/// Records the reasons the handler saw, in order.
final class QuitChannelReasonLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [NTFSQuitReason] = []
    func append(_ reason: NTFSQuitReason) { lock.lock(); values.append(reason); lock.unlock() }
    var reasons: [NTFSQuitReason] { lock.lock(); defer { lock.unlock() }; return values }
}

/// Critical regression: a client that queued while the handler was busy and then left
/// must not kill the process with SIGPIPE, must not run the handler, and must not stop service.
func testNTFSQuitChannelSurvivesClientThatLeftWhileQueued() throws {
    let path = makeQuitChannelTestPath()
    let log = QuitChannelReasonLog()
    let busy = DispatchSemaphore(value: 0)
    let server = NTFSQuitChannelServer(path: path) { request in
        log.append(request.reason)
        if request.reason == .quit {
            busy.signal()
            Thread.sleep(forTimeInterval: 0.5)
        }
        return .ready
    }
    try server.start()
    defer { server.stop(); unlink(path) }

    let firstDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        _ = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                       path: path, timeout: 5)
        firstDone.signal()
    }
    try expect(busy.wait(timeout: .now() + 3) == .success, "first handler should start")

    guard let abandoned = connectRawQuitChannelSocket(path) else {
        throw ManualTestFailure.failed("queued client should connect")
    }
    _ = writeRawQuitChannelString(abandoned, "{\"command\":\"prepare\",\"reason\":\"appGone\"}\n")
    close(abandoned)

    try expect(firstDone.wait(timeout: .now() + 5) == .success, "first client should finish")
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .cancel, reason: .update),
                                             path: path, timeout: 5)
    try expect(outcome == .ready, "server should keep serving, got \(String(describing: outcome))")
    try expect(log.reasons == [.quit, .update],
               "abandoned request must not run the handler, saw \(log.reasons)")
}

/// Binds a socket at `path` and closes it without listening, leaving a stale socket file.
func makeStaleQuitChannelSocket(_ path: String) throws {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    guard fd >= 0, withRawQuitChannelAddress(path, { bind(fd, $0, $1) }) == 0 else {
        throw ManualTestFailure.failed("could not create stale socket at \(path)")
    }
}

func isSocketFile(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK
}

func testNTFSQuitChannelStopReturnsWhileHandlerRuns() throws {
    let path = makeQuitChannelTestPath()
    let entered = DispatchSemaphore(value: 0)
    let server = NTFSQuitChannelServer(path: path) { _ in
        entered.signal()
        Thread.sleep(forTimeInterval: 2)
        return .ready
    }
    try server.start()
    defer { server.stop(); unlink(path) }
    Thread.detachNewThread {
        _ = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                       path: path, timeout: 0.3)
    }
    try expect(entered.wait(timeout: .now() + 3) == .success, "handler should start")

    let started = Date()
    server.stop()
    let elapsed = Date().timeIntervalSince(started)
    try expect(elapsed < 0.5, "stop() must not wait for the handler, took \(elapsed)s")
    try expect(!isSocketFile(path), "stop() should remove the socket file")
}

func testNTFSQuitChannelStopIsIdempotentAndRemovesFile() throws {
    let path = makeQuitChannelTestPath()
    let server = NTFSQuitChannelServer(path: path) { _ in .ready }
    defer { server.stop(); unlink(path) }
    server.stop()
    try server.start()
    try expect(isSocketFile(path), "start() should create the socket file")
    server.stop()
    try expect(!isSocketFile(path), "stop() should remove the socket file")
    server.stop()
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                             path: path, timeout: 1)
    try expect(outcome == nil, "a stopped server should not answer")
}

func testNTFSQuitChannelStartRefusesRegularFile() throws {
    let path = makeQuitChannelTestPath()
    try "keep me".write(toFile: path, atomically: false, encoding: .utf8)
    defer { unlink(path) }
    let server = NTFSQuitChannelServer(path: path) { _ in .ready }
    defer { server.stop() }
    do {
        try server.start()
        throw ManualTestFailure.failed("start() should refuse a regular file at the socket path")
    } catch NTFSQuitChannelError.pathOccupied {
    }
    let content = try? String(contentsOfFile: path, encoding: .utf8)
    try expect(content == "keep me", "regular file must be left alone, got \(String(describing: content))")
}

func testNTFSQuitChannelStartRefusesSymlink() throws {
    let path = makeQuitChannelTestPath()
    // The target is a stale socket we own, so only following the link would make it look removable.
    let target = makeQuitChannelTestPath()
    try makeStaleQuitChannelSocket(target)
    defer { unlink(path); unlink(target) }
    try expect(symlink(target, path) == 0, "symlink setup failed")
    let server = NTFSQuitChannelServer(path: path) { _ in .ready }
    defer { server.stop() }
    do {
        try server.start()
        throw ManualTestFailure.failed("start() should refuse a symlink at the socket path")
    } catch NTFSQuitChannelError.pathOccupied {
    }
    var info = stat()
    try expect(lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK, "symlink must be left alone")
    try expect(isSocketFile(target), "symlink target must be left alone")
}

func testNTFSQuitChannelStartReplacesStaleOwnSocket() throws {
    let path = makeQuitChannelTestPath()
    try makeStaleQuitChannelSocket(path)
    let server = NTFSQuitChannelServer(path: path) { _ in .ready }
    defer { server.stop(); unlink(path) }
    try server.start()
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                             path: path, timeout: 3)
    try expect(outcome == .ready, "server should replace the stale socket, got \(String(describing: outcome))")
}

func testNTFSQuitChannelStartRefusesRunningServer() throws {
    let path = makeQuitChannelTestPath()
    let first = NTFSQuitChannelServer(path: path) { _ in .ready }
    try first.start()
    defer { first.stop(); unlink(path) }
    let second = NTFSQuitChannelServer(path: path) { _ in .unconfirmed("second") }
    defer { second.stop() }
    do {
        try second.start()
        throw ManualTestFailure.failed("start() should refuse a path a running server answers on")
    } catch NTFSQuitChannelError.serverRunning {
    }
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                             path: path, timeout: 3)
    try expect(outcome == .ready, "the first server should keep serving, got \(String(describing: outcome))")
}

func testNTFSQuitChannelClientReturnsNilQuicklyWhenRefused() throws {
    let path = makeQuitChannelTestPath()
    try makeStaleQuitChannelSocket(path)
    defer { unlink(path) }
    let started = Date()
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                             path: path, timeout: 5)
    let elapsed = Date().timeIntervalSince(started)
    try expect(outcome == nil, "refused connection should give nil")
    try expect(elapsed < 1, "refused connection should return quickly, took \(elapsed)s")
}

func testNTFSQuitChannelClientAcceptsInfiniteTimeout() throws {
    let path = makeQuitChannelTestPath()
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                             path: path, timeout: .infinity)
    try expect(outcome == nil, "no server should give nil without trapping")
}

func testNTFSQuitChannelServerSurvivesGarbageRequest() throws {
    let path = makeQuitChannelTestPath()
    let log = QuitChannelReasonLog()
    let server = NTFSQuitChannelServer(path: path) { log.append($0.reason); return .ready }
    try server.start()
    defer { server.stop(); unlink(path) }
    guard let raw = connectRawQuitChannelSocket(path) else { throw ManualTestFailure.failed("connect failed") }
    defer { close(raw) }
    try expect(writeRawQuitChannelString(raw, "not json\n"), "garbage write failed")
    var byte: UInt8 = 0
    try expect(read(raw, &byte, 1) == 0, "garbage request should be closed without a reply")
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .update),
                                             path: path, timeout: 3)
    try expect(outcome == .ready, "server should keep serving after garbage")
    try expect(log.reasons == [.update], "garbage must not reach the handler, saw \(log.reasons)")
}

func testNTFSQuitChannelServerSurvivesOversizedRequest() throws {
    let path = makeQuitChannelTestPath()
    let log = QuitChannelReasonLog()
    let server = NTFSQuitChannelServer(path: path, requestTimeout: 2) { log.append($0.reason); return .ready }
    try server.start()
    defer { server.stop(); unlink(path) }
    guard let raw = connectRawQuitChannelSocket(path) else { throw ManualTestFailure.failed("connect failed") }
    let total = 2 * 1_048_576
    let chunk = [UInt8](repeating: 0x61, count: 65_536)
    var written = 0
    while written < total {
        let count = chunk.withUnsafeBytes { write(raw, $0.baseAddress, $0.count) }
        guard count > 0 else { break }
        written += count
    }
    close(raw)
    try expect(written < total, "server should drop a request over 1 MiB before reading it all")
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .update),
                                             path: path, timeout: 3)
    try expect(outcome == .ready, "server should keep serving after an oversized request")
    try expect(log.reasons == [.update], "oversized request must not reach the handler, saw \(log.reasons)")
}

func testNTFSQuitChannelServerSurvivesRequestWithoutNewline() throws {
    let path = makeQuitChannelTestPath()
    let log = QuitChannelReasonLog()
    let server = NTFSQuitChannelServer(path: path, requestTimeout: 0.3) { log.append($0.reason); return .ready }
    try server.start()
    defer { server.stop(); unlink(path) }
    guard let raw = connectRawQuitChannelSocket(path) else { throw ManualTestFailure.failed("connect failed") }
    defer { close(raw) }
    try expect(writeRawQuitChannelString(raw, "{\"command\":\"prepare\""), "partial write failed")
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .update),
                                             path: path, timeout: 3)
    try expect(outcome == .ready, "a silent client should time out and the server keep serving")
    try expect(log.reasons == [.update], "the unfinished request must not reach the handler, saw \(log.reasons)")
}

/// A server that sends one byte every 0.2 s must not stretch the client past its total timeout.
func testNTFSQuitChannelClientEnforcesTotalDeadline() throws {
    let path = makeQuitChannelTestPath()
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0, withRawQuitChannelAddress(path, { bind(listener, $0, $1) }) == 0,
          listen(listener, 1) == 0 else {
        close(listener)
        throw ManualTestFailure.failed("trickle server setup failed")
    }
    defer { close(listener); unlink(path) }
    Thread.detachNewThread {
        var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 3000) > 0 else { return }
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.2)
            guard writeRawQuitChannelString(client, "{") else { return }
        }
    }
    let started = Date()
    let outcome = NTFSQuitChannelClient.send(NTFSQuitChannelRequest(command: .prepare, reason: .quit),
                                             path: path, timeout: 0.5)
    let elapsed = Date().timeIntervalSince(started)
    try expect(outcome == nil, "a trickling server should give nil")
    try expect(elapsed < 1.0, "client must enforce a total deadline, took \(elapsed)s")
}

func testNTFSQuitChannelMkdirFailureReportsPOSIXError() throws {
    let blocker = makeQuitChannelTestPath()
    try "file".write(toFile: blocker, atomically: false, encoding: .utf8)
    defer { unlink(blocker) }
    let server = NTFSQuitChannelServer(path: blocker + "/x/q.sock") { _ in .ready }
    defer { server.stop() }
    do {
        try server.start()
        throw ManualTestFailure.failed("start() should fail when the parent cannot be created")
    } catch NTFSQuitChannelError.systemCall(let name, let code) {
        try expect(name == "mkdir" && code == ENOTDIR, "expected mkdir/ENOTDIR, got \(name)/\(code)")
    }
}

func testNTFSQuitChannelDefaultPathFitsSocketLimit() throws {
    let path = NTFSQuitChannel.defaultSocketPath
    try expect(path.utf8.count <= 103, "default socket path too long: \(path)")
}

// MARK: - Task B6: quit prompt

func testNTFSQuitPromptNilWhenReady() throws {
    try expect(NTFSQuitPrompt.make(for: .ready, language: .zh) == nil, "A ready outcome must quit without a prompt")
}

func testNTFSQuitPromptBusyListsProcesses() throws {
    let outcome = NTFSQuitOutcome.busy([NTFSBusyVolume(volumeName: "NTFSTest", processes: [
        NTFSBusyProcess(pid: 412, name: "Finder"), NTFSBusyProcess(pid: 791, name: "CleanMyMac")])])
    guard let prompt = NTFSQuitPrompt.make(for: outcome, language: .zh) else {
        throw ManualTestFailure.failed("A busy outcome must produce a prompt")
    }
    try expect(prompt.title == "NTFSTest 正在被使用，暂时不能退出", "title: \(prompt.title)")
    try expect(prompt.message.contains("Finder (412)") && prompt.message.contains("CleanMyMac (791)"), "message: \(prompt.message)")
    try expect(prompt.buttons.map(\.action) == [.retry, .cancel], "buttons: \(prompt.buttons)")
    try expect(prompt.buttons.first?.title == "重试退出", "default button: \(prompt.buttons)")
}

func testNTFSQuitPromptBusyFoldsLongLists() throws {
    let processes = (1...10).map { NTFSBusyProcess(pid: Int32(100 + $0), name: "App\($0)") }
    let prompt = NTFSQuitPrompt.make(for: .busy([NTFSBusyVolume(volumeName: "NTFSTest", processes: processes)]), language: .zh)
    try expect(prompt?.message.contains("还有 2 个") == true, "message: \(prompt?.message ?? "nil")")
    try expect(prompt?.message.contains("App8 (108)") == true && prompt?.message.contains("App9 (109)") == false,
        "Only the first 8 processes are listed: \(prompt?.message ?? "nil")")
}

func testNTFSQuitPromptUnconfirmedOffersQuitAnyway() throws {
    for outcome in [nil, NTFSQuitOutcome.unconfirmed("x")] {
        guard let prompt = NTFSQuitPrompt.make(for: outcome, language: .zh) else {
            throw ManualTestFailure.failed("No answer / unconfirmed must produce a prompt")
        }
        try expect(prompt.buttons.map(\.action) == [.retry, .cancel, .quitAnyway], "buttons for \(String(describing: outcome)): \(prompt.buttons)")
        try expect(prompt.title == "无法确认磁盘是否空闲", "title: \(prompt.title)")
        try expect(prompt.buttons.last?.title == "仍然退出", "quit anyway title: \(prompt.buttons)")
    }
}

// Every holder was filtered out (e.g. only Spotlight) yet the unmount still failed: there is
// nothing the user can stop, so Quit Anyway is offered (controller ruling, spec 6.5).
func testNTFSQuitPromptBusyWithoutProcessesOffersQuitAnyway() throws {
    let volumes = [NTFSBusyVolume(volumeName: "A", processes: []), NTFSBusyVolume(volumeName: "B", processes: [])]
    let prompt = NTFSQuitPrompt.make(for: .busy(volumes), language: .zh)
    try expect(prompt?.title == "A、B 正在被使用，暂时不能退出", "title: \(prompt?.title ?? "nil")")
    try expect(prompt?.message == "未能确定是哪个程序在使用该磁盘。如果选择\"仍然退出\"，磁盘保持读写挂载，不会打断任何传输。",
        "message: \(prompt?.message ?? "nil")")
    try expect(prompt?.buttons.map(\.action) == [.retry, .cancel, .quitAnyway], "buttons: \(String(describing: prompt?.buttons))")
    try expect(prompt?.buttons.first?.title == "重试退出", "default button: \(String(describing: prompt?.buttons))")
}

func testNTFSQuitPromptBusyWithNamedProcessOffersNoQuitAnyway() throws {
    let volumes = [NTFSBusyVolume(volumeName: "A", processes: []),
                   NTFSBusyVolume(volumeName: "B", processes: [NTFSBusyProcess(pid: 9, name: "cp")])]
    let prompt = NTFSQuitPrompt.make(for: .busy(volumes), language: .zh)
    try expect(prompt?.buttons.map(\.action) == [.retry, .cancel], "buttons: \(String(describing: prompt?.buttons))")
    try expect(prompt?.message.contains("cp (9)") == true, "message: \(prompt?.message ?? "nil")")
}

// Where a message quotes the Quit Anyway button, the quote must be the button's own label.
func testNTFSQuitPromptQuotedButtonMatchesLabel() throws {
    for language in [ResolvedLanguage.zh, .ko, .ja, .ru] {
        let label = L10n.t(.quitButtonQuitAnyway, args: [], in: language)
        for outcome in [NTFSQuitOutcome.unconfirmed("x"), .busy([NTFSBusyVolume(volumeName: "A", processes: [])])] {
            let prompt = NTFSQuitPrompt.make(for: outcome, language: language)
            try expect(prompt?.message.contains(label) == true, "\(language) message must quote \(label): \(prompt?.message ?? "nil")")
            try expect(prompt?.buttons.last?.title == label, "\(language) last button: \(String(describing: prompt?.buttons))")
        }
    }
}

func testNTFSQuitApprovalIsOneShotAndExpires() throws {
    var approval = NTFSQuitApproval(window: 10)
    let start = Date(timeIntervalSince1970: 1_000)
    try expect(!approval.consume(now: start), "nothing granted yet")
    approval.grant(now: start)
    try expect(approval.consume(now: start.addingTimeInterval(9)), "granted approval is honoured inside the window")
    try expect(!approval.consume(now: start.addingTimeInterval(9)), "an approval is consumed once")
    approval.grant(now: start)
    try expect(!approval.consume(now: start.addingTimeInterval(10)), "an approval expires at the end of the window")
    try expect(!approval.consume(now: start), "an expired approval is gone, not kept for later")
    approval.grant(now: start)
    approval.clear()
    try expect(!approval.consume(now: start), "a cleared approval is not honoured")
}

func testNTFSQuitPromptTruncatesLongNames() throws {
    let longVolume = String(repeating: "V", count: 60)
    let longProcess = String(repeating: "P", count: 60)
    let prompt = NTFSQuitPrompt.make(for: .busy([NTFSBusyVolume(volumeName: longVolume, processes: [
        NTFSBusyProcess(pid: 7, name: longProcess)])]), language: .en)
    let shortVolume = String(repeating: "V", count: 39) + "…"
    let shortProcess = String(repeating: "P", count: 39) + "…"
    try expect(prompt?.title.hasPrefix(shortVolume + " is in use") == true, "title: \(prompt?.title ?? "nil")")
    try expect(prompt?.message.contains(shortProcess + " (7)") == true, "message: \(prompt?.message ?? "nil")")
    try expect(prompt?.message.contains(String(repeating: "P", count: 40)) == false, "process name must be cut to 40 characters")
    let exact = String(repeating: "E", count: 40)
    let untouched = NTFSQuitPrompt.make(for: .busy([NTFSBusyVolume(volumeName: exact, processes: [])]), language: .en)
    try expect(untouched?.title.hasPrefix(exact + " is in use") == true, "a 40-character name is kept whole: \(untouched?.title ?? "nil")")
}

func testNTFSQuitPromptJoinsMultipleVolumes() throws {
    let volumes = [
        NTFSBusyVolume(volumeName: "A", processes: [NTFSBusyProcess(pid: 1, name: "Finder")]),
        NTFSBusyVolume(volumeName: "B", processes: [NTFSBusyProcess(pid: 1, name: "Finder"), NTFSBusyProcess(pid: 2, name: "cp")])]
    let zh = NTFSQuitPrompt.make(for: .busy(volumes), language: .zh)
    try expect(zh?.title == "A、B 正在被使用，暂时不能退出", "zh title: \(zh?.title ?? "nil")")
    let ja = NTFSQuitPrompt.make(for: .busy(volumes), language: .ja)
    try expect(ja?.title.hasPrefix("A、B") == true, "ja title: \(ja?.title ?? "nil")")
    let en = NTFSQuitPrompt.make(for: .busy(volumes), language: .en)
    try expect(en?.title == "A, B is in use, so NetDiskMount can't quit yet", "en title: \(en?.title ?? "nil")")
    let message = en?.message ?? ""
    try expect(message.components(separatedBy: "Finder (1)").count == 2, "a process holding both disks is listed once: \(message)")
    try expect(message.contains("cp (2)"), "message: \(message)")
}

func testNTFSQuitPreflightTreatsUnreadableStoreAsMaybeLive() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: base.appendingPathComponent("ntfs-volumes.json"))
    let unreadable = NTFSMountedVolumesStore(directory: base)
    try expect(NTFSQuitPreflight.mightHaveLiveMounts(store: unreadable, isLive: { _ in false }),
        "An unreadable store must run the quit flow, not skip it")

    let emptyStore = NTFSMountedVolumesStore(directory: base.appendingPathComponent("empty"))
    try expect(!NTFSQuitPreflight.mightHaveLiveMounts(store: emptyStore, isLive: { _ in true }), "no records means no live mounts")

    let recorded = NTFSMountedVolumesStore(directory: base.appendingPathComponent("recorded"))
    try recorded.add(NTFSVolume(bsdName: "disk4s1", volumeName: "NTFSTest", devicePath: "/dev/disk4s1",
        mountPoint: "/Volumes/NTFSTest", mountedAt: Date()))
    try expect(!NTFSQuitPreflight.mightHaveLiveMounts(store: recorded, isLive: { _ in false }), "a stale record is not live")
    try expect(NTFSQuitPreflight.mightHaveLiveMounts(store: recorded, isLive: { _ in true }), "a live record runs the flow")
}

// MARK: - Final fix wave

// I1: read-write takeover needs an active App session and no quit in progress.
func testApprovalAllowsReadWriteTakeoverOnlyInActiveSessionWithoutQuit() throws {
    try expect(NTFSMountApprovalState().allowsReadWriteTakeover, "a fresh state allows takeover")
    let inactive = NTFSMountApprovalState()
    inactive.setSessionActive(false)
    try expect(!inactive.allowsReadWriteTakeover, "an inactive session forbids takeover")
    let quitting = NTFSMountApprovalState()
    quitting.setQuitting(true)
    try expect(!quitting.allowsReadWriteTakeover, "a quit in progress forbids takeover")
    quitting.setQuitting(false)
    try expect(quitting.allowsReadWriteTakeover, "a cancelled quit allows takeover again")
}

/// A path-2 service with interception settings on and the helper installed, for an ordinary system-mounted disk.
private func makePathTwoService(_ fixture: InterceptionFixture) throws -> NTFSAutoMountService {
    try makeInterceptionService(fixture, runner: { _, _, _, _ in
        NTFSHelperResponse(success: true, mountSource: "/dev/disk7s1")
    })
}

func testPathTwoSkipsTakeoverWhileQuittingOrSessionInactive() throws {
    for (name, configure) in [("quitting", { (state: NTFSMountApprovalState) in state.setQuitting(true) }),
                              ("session inactive", { (state: NTFSMountApprovalState) in state.setSessionActive(false) })] {
        let fixture = try makeInterceptionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        configure(fixture.state)
        let service = try makePathTwoService(fixture)

        service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
            volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest",
            filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

        try expect(fixture.helper.prepareAttempts == 0, "\(name): the read-only disk must not be taken over")
        try expect(fixture.commandRunner.plans.isEmpty, "\(name): nothing may be run; got \(fixture.commandRunner.plans)")
    }
}

func testPathTwoStillRemovesNativeDuplicateWhileQuitting() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let commandRunner = RecordingCommandRunner()
    let state = readyState()
    state.setQuitting(true)
    let service = try makeServiceWithLiveLocalMount(base: base, commandRunner: commandRunner,
        helper: RecordingLocalDescriptorClient(), approvalState: state)

    service.handleDiskEligibleForReadWrite(bsdName: "disk4s1", devicePath: "/dev/disk4s1",
        volumeName: "NTFSTest", mountPoint: "/Volumes/NTFSTest 1",
        filesystemPersonality: "ntfs", mountedFileSystemName: "ntfs")

    let plans = commandRunner.plans.map { [$0.executable] + $0.arguments }
    try expect(plans == [["/usr/sbin/diskutil", "unmount", "/Volumes/NTFSTest 1"]],
        "duplicate cleanup is not a takeover and must still run; got \(plans)")
}

func testInterceptedDiskIsGivenBackWhenSessionInactiveOrQuitting() throws {
    for (name, configure) in [("quitting", { (state: NTFSMountApprovalState) in state.setQuitting(true) }),
                              ("session inactive", { (state: NTFSMountApprovalState) in state.setSessionActive(false) })] {
        let fixture = try makeInterceptionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        configure(fixture.state)
        let service = try makePathTwoService(fixture)

        service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)

        let plans = fixture.commandRunner.plans.map { [$0.executable] + $0.arguments }
        try expect(plans == [["/usr/sbin/diskutil", "mount", "disk4s1"]], "\(name): the system mount must be restored; got \(plans)")
        try expect(fixture.helper.prepareAttempts == 0, "\(name): no read-write mount may be attempted")
        fixture.state.setQuitting(false)
        fixture.state.setSessionActive(true)
        try expect(fixture.state.decide(ntfsInput()) == .approve, "\(name): the restore is allowed once for media 42")
        try expect(fixture.state.decide(ntfsInput()) == .dissent(scheduleMount: true),
            "\(name): the disk must not be marked failed, so a later session intercepts it again")
    }
}

func testInterceptedDiskIsGivenBackWhenAppSessionHasEnded() throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let service = try makeInterceptionService(fixture, isAppSessionActive: { false }, runner: { _, _, _, _ in
        NTFSHelperResponse(success: true, mountSource: "/dev/disk7s1")
    })

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)

    let plans = fixture.commandRunner.plans.map { [$0.executable] + $0.arguments }
    try expect(plans == [["/usr/sbin/diskutil", "mount", "disk4s1"]], "the system mount must be restored; got \(plans)")
    try expect(fixture.helper.prepareAttempts == 0, "no read-write mount may be attempted after the App is gone")
    try expect(!fixture.state.allowsReadWriteTakeover, "the stale session flag is turned off at once")
}

// I2: the Agent's watchdog cancels a quit that has been pending far too long.
func testApprovalQuittingSinceTracksTheStartOfTheQuit() throws {
    let state = NTFSMountApprovalState()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    try expect(!state.isQuittingLongerThan(120, now: t0.addingTimeInterval(1_000)), "not quitting is never too long")
    state.setQuitting(true, now: t0)
    try expect(!state.isQuittingLongerThan(120, now: t0.addingTimeInterval(119)), "119 s is not too long")
    try expect(state.isQuittingLongerThan(120, now: t0.addingTimeInterval(121)), "121 s is too long")
    state.setQuitting(true, now: t0.addingTimeInterval(100))
    try expect(!state.isQuittingLongerThan(120, now: t0.addingTimeInterval(121)),
        "a new prepare (setQuitting(true) again) is a new quit attempt and restarts the clock")
    try expect(state.isQuittingLongerThan(120, now: t0.addingTimeInterval(221)), "the restarted clock runs out too")
    state.setQuitting(false, now: t0.addingTimeInterval(200))
    try expect(!state.isQuittingLongerThan(120, now: t0.addingTimeInterval(1_000)), "clearing the quit clears the clock")
    state.setQuitting(true, now: t0.addingTimeInterval(1_000))
    try expect(!state.isQuittingLongerThan(120, now: t0.addingTimeInterval(1_100)), "a new quit starts a new clock")
}

// I3: rule 3 refuses only the exact media that has our read-write mount.
func testApprovalReadWriteActiveMatchesMedia() throws {
    let same = readyState()
    same.setReadWriteActive(["disk4s1": 42])
    try expect(same.decide(ntfsInput(media: 42)) == .dissent(scheduleMount: false), "same bsd and same media is refused without a new mount")
    let swapped = readyState()
    swapped.setReadWriteActive(["disk4s1": 42])
    try expect(swapped.decide(ntfsInput(media: 99)) == .dissent(scheduleMount: true),
        "a different media on a reused bsd name falls through to normal interception")
    let unrecorded = readyState()
    unrecorded.setReadWriteActive(["disk4s1": nil])
    try expect(unrecorded.decide(ntfsInput(media: 99)) == .dissent(scheduleMount: false), "an unrecorded media ID matches any media")
    let unobserved = readyState()
    unobserved.setReadWriteActive(["disk4s1": 42])
    let noID = NTFSMountApprovalInput(bsdName: "disk4s1", volumeKind: "ntfs", mediaRegistryID: nil, isEligibleDevice: false)
    try expect(unobserved.decide(noID) == .dissent(scheduleMount: false),
        "an unreadable media ID cannot prove a swap, so the live read-write disk is still refused")
    unobserved.removeReadWriteActive("disk4s1")
    try expect(unobserved.decide(ntfsInput(media: 42)) == .dissent(scheduleMount: true), "removal still works by bsd name")
}

func testRefreshApprovalStateRecordsMediaOfLiveMounts() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let commandRunner = RecordingCommandRunner()
    let state = readyState()
    let service = try makeServiceWithLiveLocalMount(base: base, commandRunner: commandRunner,
        helper: RecordingLocalDescriptorClient(), approvalState: state)
    try service.refreshApprovalStateKeepingReadiness(state)

    try expect(state.decide(ntfsInput(media: 42)) == .dissent(scheduleMount: false), "the recorded media is refused")
    try expect(state.decide(ntfsInput(media: 99)) == .dissent(scheduleMount: true), "other media on the same bsd is intercepted")
}

func testRefreshApprovalStateUsesCurrentIdentityForRecordsWithoutMedia() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let volumes = NTFSMountedVolumesStore(directory: base.appendingPathComponent("volumes"))
    try volumes.add(NTFSVolume(bsdName: "disk5s1", volumeName: "B", devicePath: "/dev/disk5s1",
        mountPoint: "/Volumes/B", mountedAt: Date()))
    let state = readyState()
    let service = NTFSAutoMountService(
        settingsStore: JSONAppSettingsStore(directory: base.appendingPathComponent("settings")),
        helperClient: RecordingLocalDescriptorClient(), mountedVolumesStore: volumes,
        commandRunner: RecordingCommandRunner(),
        alertStore: AlertStore(directory: base.appendingPathComponent("alerts")),
        logger: AutoVolumeLogger(directory: base.appendingPathComponent("logs")),
        localFSKitAvailability: { true },
        diskIdentity: { $0 == "disk5s1" ? 43 : nil },
        isLiveReadWriteMount: { _ in true },
        approvalState: state)
    try service.refreshApprovalStateKeepingReadiness(state)

    try expect(state.decide(ntfsInput("disk5s1", media: 43)) == .dissent(scheduleMount: false), "the current media of a FUSE-T record is refused")
    try expect(state.decide(ntfsInput("disk5s1", media: 7)) == .dissent(scheduleMount: true), "other media is intercepted")
}

extension NTFSAutoMountService {
    /// `refreshApprovalState` also recomputes readiness, which these fixtures leave off; re-arm it to see rule 3 alone.
    func refreshApprovalStateKeepingReadiness(_ state: NTFSMountApprovalState) throws {
        refreshApprovalState()
        state.setInterceptionReady(true)
    }
}

// I5: a failed hand-back mount is retried, with allow-once re-armed each time.
final class ThrowingCommandRunner: CommandRunner {
    var plans: [CommandPlan] = []
    func run(_ plan: CommandPlan) throws -> CommandResult {
        plans.append(plan)
        throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "spawn failed"])
    }
}

private func restoreLogger() -> AutoVolumeLogger {
    AutoVolumeLogger(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

private let failedMount = CommandResult(exitCode: 1, stdout: "", stderr: "Volume failed to mount")

func testSystemMountRestoreRetriesUntilSuccess() throws {
    let runner = RecordingCommandRunner()
    runner.queuedResults = [failedMount, failedMount]
    var arms = 0
    var sleeps: [TimeInterval] = []
    var armsBeforeEachRun: [Int] = []
    runner.onRun = { _ in armsBeforeEachRun.append(arms) }

    let restored = NTFSSystemMountRestore.run(bsdName: "disk4s1", armAllowOnce: { arms += 1 },
        commandRunner: runner, sleep: { sleeps.append($0) }, logger: restoreLogger(), failureContext: "test")

    try expect(restored, "the third attempt succeeds")
    try expect(runner.plans.map(\.arguments) == Array(repeating: ["mount", "disk4s1"], count: 3), "three attempts: \(runner.plans)")
    try expect(arms == 3 && armsBeforeEachRun == [1, 2, 3], "allow-once re-armed before every attempt: \(armsBeforeEachRun)")
    try expect(sleeps == [1, 1], "a 1 s pause between attempts only: \(sleeps)")
}

func testSystemMountRestoreStopsAfterThreeFailures() throws {
    let runner = RecordingCommandRunner(result: failedMount)
    var arms = 0
    var sleeps = 0
    let restored = NTFSSystemMountRestore.run(bsdName: "disk4s1", armAllowOnce: { arms += 1 },
        commandRunner: runner, sleep: { _ in sleeps += 1 }, logger: restoreLogger(), failureContext: "test")
    try expect(!restored, "every attempt failed")
    try expect(runner.plans.count == 3 && arms == 3 && sleeps == 2, "stops after three: plans=\(runner.plans.count) arms=\(arms) sleeps=\(sleeps)")

    let throwing = ThrowingCommandRunner()
    let thrown = NTFSSystemMountRestore.run(bsdName: "disk4s1", armAllowOnce: {},
        commandRunner: throwing, sleep: { _ in }, logger: restoreLogger(), failureContext: "test")
    try expect(!thrown && throwing.plans.count == 3, "a throwing runner counts as a failed attempt: \(throwing.plans.count)")

    let first = RecordingCommandRunner()
    var firstSleeps = 0
    _ = NTFSSystemMountRestore.run(bsdName: "disk4s1", armAllowOnce: {},
        commandRunner: first, sleep: { _ in firstSleeps += 1 }, logger: restoreLogger(), failureContext: "test")
    try expect(first.plans.count == 1 && firstSleeps == 0, "success on the first attempt neither retries nor sleeps")
}

func testQuitHandBackRetriesFailedSystemMount() throws {
    let fixture = try QuitFixture(volumes: [QuitFixture.localDisk])
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    fixture.runner.queuedResults = [failedMount, failedMount]

    let outcome = makeQuitCoordinator(fixture, QuitCallLog()).prepareQuit(reason: .quit)

    try expect(outcome == .ready, "ready, got \(outcome)")
    try expect(fixture.runner.plans.map(\.arguments) == Array(repeating: ["mount", "disk4s1"], count: 3),
        "fails twice, then the third attempt hands the disk back: \(fixture.runner.plans)")
}

func testServiceRestoreRetriesFailedSystemMount() throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    fixture.commandRunner.queuedResults = [failedMount, failedMount]
    let service = try makeInterceptionService(fixture, settingOn: false)

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)

    try expect(fixture.commandRunner.plans.map(\.arguments) == Array(repeating: ["mount", "disk4s1"], count: 3),
        "fails twice, then the third attempt restores the system mount: \(fixture.commandRunner.plans)")
    fixture.state.setInterceptionReady(true)
    try expect(fixture.state.decide(ntfsInput()) == .approve, "the last attempt's allow-once is still armed")

    let always = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: always.base) }
    always.commandRunner.queuedResults = Array(repeating: failedMount, count: 5)
    try makeInterceptionService(always, settingOn: false)
        .handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)
    try expect(always.commandRunner.plans.count == 3, "a mount that keeps failing stops after three: \(always.commandRunner.plans.count)")
}

// I4: our leftover mount folder is removed before the disk goes back to the system.
func testFailedLocalMountRemovesFolderBeforeRestore() throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    var plansAtRemoval: Int?
    fixture.helper.onSend = { request in
        if request.action == .removeMountFolder { plansAtRemoval = fixture.commandRunner.plans.count }
    }
    let service = try makeInterceptionService(fixture, runner: { _, _, _, _ in
        NTFSHelperResponse(success: false, message: "driver failed")
    })

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "A9NeverMountedVolume", mediaRegistryID: 42)

    let removals = fixture.helper.sent.filter { $0.action == .removeMountFolder }
    try expect(removals.map(\.mountPoint) == ["/Volumes/A9NeverMountedVolume"], "our folder removal is requested once: \(fixture.helper.sent)")
    try expect(plansAtRemoval == 0, "the folder is removed before diskutil mount; plans before removal: \(String(describing: plansAtRemoval))")
    let last = fixture.commandRunner.plans.last.map { [$0.executable] + $0.arguments }
    try expect(last == ["/usr/sbin/diskutil", "mount", "disk4s1"], "the restore still runs although the removal reply failed")
}

func testSuccessfulLocalMountKeepsItsFolder() throws {
    let fixture = try makeInterceptionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let service = try makeInterceptionService(fixture, runner: { _, _, _, _ in
        NTFSHelperResponse(success: true, mountSource: "/dev/disk7s1")
    })

    service.handleInterceptedDisk(bsdName: "disk4s1", volumeName: "NTFSTest", mediaRegistryID: 42)

    try expect(!fixture.helper.sent.contains { $0.action == .removeMountFolder }, "a live mount's folder is never removed: \(fixture.helper.sent)")
}

func testHelperValidatorChecksRemoveMountFolder() throws {
    func check(_ mountPoint: String) -> String? {
        NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .removeMountFolder, mountPoint: mountPoint))
    }
    try expect(check("/Volumes/NTFSTest") == nil, "a direct child of /Volumes is accepted")
    try expect(check("/Volumes/a/b") != nil, "a nested path is rejected")
    try expect(check("/Volumes/..") != nil, "parent traversal is rejected")
    try expect(check("/Volumes/") != nil, "/Volumes itself is rejected")
    try expect(check("/tmp/x") != nil, "a path outside /Volumes is rejected")
}

// M3: the local unmount source must match the whole string.
func testHelperValidatorUnmountLocalRejectsTrailingNewline() throws {
    let request = NTFSHelperRequest(action: .unmountLocal, mountPoint: "/Volumes/X", mountSource: "/dev/disk7s1\n")
    try expect(NTFSHelperRequestValidator.validate(request) != nil, "a source with a trailing newline is rejected")
    let valid = NTFSHelperRequest(action: .unmountLocal, mountPoint: "/Volumes/X", mountSource: "/dev/disk7s1")
    try expect(NTFSHelperRequestValidator.validate(valid) == nil, "a plain partition source is accepted")
}

// M4: a volume label's control characters and newlines never reach a folder name.
func testNTFSMountPointChooserReplacesControlCharacters() throws {
    func chosen(_ name: String) -> String {
        NTFSMountPointChooser.mountPoint(volumeName: name, bsdName: "disk4s1", isTaken: { _ in false })
    }
    try expect(chosen("a\nb") == "/Volumes/a_b", "an interior newline is replaced: \(chosen("a\nb"))")
    try expect(chosen("x\u{07}y\u{7F}z") == "/Volumes/x_y_z", "BEL and DEL are replaced: \(chosen("x\u{07}y\u{7F}z"))")
    try expect(chosen("t\tab") == "/Volumes/t_ab", "a tab is replaced: \(chosen("t\tab"))")
    try expect(chosen("l\u{2028}s") == "/Volumes/l_s", "a Unicode line separator is replaced: \(chosen("l\u{2028}s"))")
    try expect(chosen("\u{1}\u{2}").hasPrefix("/Volumes/__"), "a control-only label keeps no raw control: \(chosen("\u{1}\u{2}"))")
    try expect(chosen("Fotos 👨‍👩‍👧 2024") == "/Volumes/Fotos 👨‍👩‍👧 2024", "ordinary Unicode, including joiners, is kept")
}

// I6: the unconfirmed message must not blame the background service.
func testNTFSQuitUnconfirmedMessageIsNeutral() throws {
    let english = L10n.t(.quitUnconfirmedMessage, args: [], in: .en)
    try expect(english == "NetDiskMount couldn't confirm whether the NTFS disk is being read or written. If you quit anyway, the disk stays mounted read-write and no transfer is interrupted.",
        "neutral English text: \(english)")
    let chinese = L10n.t(.quitUnconfirmedMessage, args: [], in: .zh)
    try expect(!chinese.contains("没有响应"), "the Chinese text no longer says the service didn't respond: \(chinese)")
}

let tests: [(String, () throws -> Void)] = [
    ("NTFS live read-write mounts recognize both backends", testNTFSLiveReadWriteMountsRecognizesBothBackends),
    ("NTFS service unmounts native duplicate of live FUSE-T mount", testNTFSAutoMountServiceUnmountsNativeDuplicateOfLiveFUSETMount),
    ("NTFS service unmounts native duplicate of live local mount", testNTFSAutoMountServiceUnmountsNativeDuplicateOfLiveLocalMount),
    ("NTFS service never unmounts its own local mount as duplicate", testNTFSAutoMountServiceNeverUnmountsItsOwnLocalMountAsDuplicate),
    ("ModalAlertGuard lowers floating windows to normal", testModalAlertGuardLowersFloatingWindowsToNormal),
    ("ModalAlertGuard restores floating level after alert", testModalAlertGuardRestoresFloatingLevelAfterAlert),
    ("ModalAlertGuard leaves non-floating windows untouched", testModalAlertGuardLeavesNonFloatingWindowsUntouched),
    ("ModalAlertGuard restore is one-shot", testModalAlertGuardRestoreIsOneShot),
    ("ModalAlertGuard does not retain closed windows", testModalAlertGuardDoesNotRetainClosedWindows),
    ("NTFSDescriptorTransfer round trips one frame and owned fd", testNTFSDescriptorTransferRoundTripsOneByteAndOwnedFD),
    ("NTFSDescriptorTransfer rejects frame without fd", testNTFSDescriptorTransferRejectsFrameWithoutFD),
    ("NTFSDescriptorTransfer closes multiple rejected fds", testNTFSDescriptorTransferClosesBothFDsOnMultipleFDFrame),
    ("Interactive and quiet NFS plans are identical", testInteractiveAndQuietNFSMountPlansAreIdentical),
    ("Hard NFS grace starts fresh after stale verdict", testHardNFSGraceStartsFreshAfterBeingDeclaredStale),
    ("Stale own NFS mount is force-unmounted first", testStaleOwnNFSMountIsForceUnmountedBeforeAnythingTouchesThePath),
    ("Uncleared stale NFS mount is reported, not touched", testStaleNFSMountThatCannotBeClearedIsReportedNotTouched),
    ("Foreign mount at NFS mount point is not force-unmounted", testForeignMountAtTheNFSMountPointIsNotForceUnmounted),
    ("NFS options default to hard v3 and decode legacy JSON", testNFSOptionsDefaultToHardV3AndDecodeFromLegacyJSON),
    ("NFS mount plan follows mode and version", testNFSMountPlanFollowsModeAndVersion),
    ("PathHealthProbe distinguishes timeout from error", testPathHealthProbeDistinguishesTimeoutFromError),
    ("Hard NFS tolerates brief probe timeouts", testHardNFSMountToleratesBriefProbeTimeouts),
    ("Hard NFS timeout grace resets after success", testHardNFSTimeoutGraceResetsAfterASuccessfulProbe),
    ("Hard NFS probe error is stale immediately", testHardNFSProbeErrorIsStaleImmediately),
    ("Soft NFS keeps immediate timeout stale", testSoftNFSAndOtherProtocolsKeepImmediateTimeoutStale),
    ("Reconnect keeps a responsive hard NFS mount", testReconnectKeepsAResponsiveHardNFSMount),
    ("Reconnect rebuilds soft and stale hard mounts", testReconnectStillRebuildsSoftNFSAndStaleHardMounts),
    ("ProcessCommandRunner timeout kills hung command", testProcessCommandRunnerTimeoutKillsAHungCommand),
    ("MountPointRules reject unstable locations", testMountPointRulesRejectUnstableLocations),
    ("VolumeConfig JSON round trip", testVolumeConfigRoundTripsThroughJSON),
    ("ConfigStore save/load", testConfigStoreSaveLoadAndMissingFile),
    ("InMemoryCredentialStore", testInMemoryCredentialStore),
    ("EncryptedFileCredentialStore", testEncryptedFileCredentialStore),
    ("CommandResult redaction", testCommandResultRedactsPasswords),
    ("SMB dialect preferences", testSMBDialectPreferences),
    ("MountPlanning", testMountPlanning),
    ("ConnectivityPlanning", testConnectivityPlanning),
    ("WebDAV 401 result renders in non-English language", testWebDAVUnauthorizedResultRendersInNonEnglishLanguage),
    ("MountExposure", testMountExposureCreatesSubdirectoryLink),
    ("PathHealthProbe", testPathHealthProbe),
    ("AutoVolumeLogger", testAutoVolumeLoggerRetentionAndSizeLimit),
    ("AutoVolumeLogger write() stays fast as log grows over days", testAutoVolumeLoggerWriteStaysFastAsLogGrowsOverDays),
    ("AutoVolumeLogger first write into huge log stays fast", testAutoVolumeLoggerFirstWriteIntoHugeLogStaysFast),
    ("AutoVolumeLogger prune drops only expired suffix of huge log", testAutoVolumeLoggerPruneDropsOnlyExpiredSuffixOfHugeLog),
    ("AutoVolumeLogger prune keeps undatable lines", testAutoVolumeLoggerPruneKeepsLinesItCannotDate),
    ("ServerHostSet dedupes by hostname and skips disabled", testServerHostSetDedupesByHostnameAndSkipsDisabled),
    ("AgentEngine decisions", testAgentEngineDecisions),
    ("SystemMountTable", testSystemMountTableMatchesServerMounts),
    ("NFS quiet plan uses proven options", testNFSQuietMountPlanUsesTheUsersProvenOptions),
    ("NFS export parsing", testNFSExportParsingReadsTheFirstColumnOfShowmount),
    ("NFS resolver finds full export path from share name", testNFSResolverFindsTheFullExportPathFromAShareName),
    ("NFS resolver leaves correct paths alone", testNFSResolverLeavesCorrectPathsAlone),
    ("NFS resolver lists exports when unmatched or ambiguous", testNFSResolverListsExportsWhenNothingMatchesOrItIsAmbiguous),
    ("NFS diagnosis names exports when path not exported", testNFSDiagnosisNamesTheExportsWhenThePathIsNotExported),
    ("NFS diagnosis blames server rules when path exported", testNFSDiagnosisBlamesTheServerRulesWhenThePathIsExported),
    ("NFS diagnosis separates local from server permission", testNFSDiagnosisSeparatesLocalPermissionFromServerPermission),
    ("NFS diagnosis messages in every language", testNFSDiagnosisMessagesExistInEveryLanguage),
    ("TimedCommand kills a process past its timeout", testTimedCommandKillsAProcessThatOutlivesItsTimeout),
    ("TimedCommand burst does not starve the dispatch pool", testTimedCommandBurstDoesNotStarveTheDispatchPool),
    ("launchctl print state recognises a running job only", testLaunchctlPrintStateRecognisesARunningJobOnly),
    ("AgentEngine explains an NFS permission denied", testAgentEngineExplainsAnNFSPermissionDenied),
    ("AgentEngine keeps raw text for unrelated NFS errors", testAgentEngineKeepsRawTextForUnrelatedNFSErrors),
    ("NFS diagnosis blames the mount point only outside home", testNFSDiagnosisOnlyBlamesTheMountPointWhenItIsOutsideTheHomeFolder),
    ("Showmount lister refuses the main thread", testShowmountListerRefusesToBlockTheMainThread),
    ("TimedCommand handles large output", testTimedCommandHandlesLargeOutput),
    ("AgentEngine clears a dead mount that blocks mount point preparation", testAgentEngineClearsDeadMountThatBlocksMountPointPreparation),
    ("AgentEngine surfaces an unusable mount point after clearing it", testAgentEngineStillReportsAMountPointThatCannotBePreparedEvenAfterUnmount),
    ("NetworkPathFilter ignores peer-to-peer interface flapping", testNetworkPathFilterIgnoresPeerToPeerInterfaceFlapping),
    ("NetworkPathFilter triggers on real changes", testNetworkPathFilterTriggersOnRealChanges),
    ("NetworkPathFilter ignores interface order", testNetworkPathFilterTreatsInterfaceOrderAsIrrelevant),
    ("StatusTransitionTracker logs only changes", testStatusTransitionTrackerLogsOnlyChanges),
    ("AgentEngine unmounts nothing when nothing is mounted at the failing path", testAgentEngineDoesNotUnmountAnythingWhenNothingIsMountedAtTheFailingPath),
    ("NetworkPathFilter triggers on gateway change", testNetworkPathFilterTriggersWhenTheGatewayChangesOnTheSameInterface),
    ("StatusTransitionTracker notices recovery after unlogged states", testStatusTransitionTrackerNoticesRecoveryAfterUnloggedStates),
    ("SystemMountTable reports unreadable table", testSystemMountTableReportsUnreadableTableInsteadOfEmpty),
    ("MountState handles IPv6 and bracketed hosts", testMountStateHandlesIPv6AndBracketedHosts),
    ("MountState ignores a foreign mount at the same path (NFS vs SMB)", testMountStateDoesNotTreatForeignMountAtSamePathAsMounted),
    ("MountState requires the same server", testMountStateRequiresTheSameServerNotJustTheSameShareName),
    ("MountState matches share names exactly", testMountStateMatchesShareNamesExactly),
    ("MountState ignores share name in mount point path", testMountStateIgnoresShareNameAppearingInTheMountPointPath),
    ("MountState does not confuse hosts sharing a prefix", testMountStateDoesNotConfuseHostsThatShareAPrefix),
    ("MountState NFS matches by export path", testMountStateNFSMountMatchesByExportPath),
    ("MountState WebDAV matched wherever mounted", testMountStateWebDAVIsMatchedWhereverTheSystemMountedIt),
    ("MountState SMB subpath uses backing mount point", testMountStateSMBWithSubpathUsesTheBackingMountPoint),
    ("MountState empty SMB remote path matches any share", testMountStateEmptySMBRemotePathMatchesAnyShareOnTheServer),
    ("FinderRevealPlanning", testFinderRevealPlanning),
    ("CheckScheduler", testCheckScheduler),
    ("AlertStore", testAlertStore),
    ("VolumeAlert decodes legacy JSON without key fields", testVolumeAlertDecodesLegacyJSONWithoutKeyFieldsAndLocalizedMessageFallsBackToMessage),
    ("AlertStore record(key:) localizes to every language and stores English message", testAlertStoreRecordWithKeyLocalizesToEveryLanguageAndStoresEnglishMessage),
    ("AlertStore localizedMessage falls back to stored message for unknown key", testAlertStoreLocalizedMessageFallsBackToStoredMessageForUnknownKey),
    ("AutoVolumeLogger local time zone", testAutoVolumeLoggerWritesLocalTimeZone),
    ("AppSettingsStore", testAppSettingsStoreDefaultsAndRoundTrip),
    ("AppSettings legacy JSON decode", testAppSettingsDecodesLegacyJSONWithoutNTFSField),
    ("AppSettings NTFS setting round trip", testAppSettingsRoundTripsNTFSSetting),
    ("AutoVolumeLogger level filtering", testAutoVolumeLoggerFiltersByLogLevel),
    ("MountPlanner shouldOpenFinderAfterMount", testMountPlannerShouldOpenFinderAfterMountRespectsSetting),
    ("NTFSDiskClassifier NTFS personality", testNTFSDiskClassifierIdentifiesNTFSPersonality),
    ("NTFSDiskClassifier already-mounted filter", testNTFSDiskClassifierIgnoresAlreadyMountedByOurDriver),
    ("NTFSVolume JSON round trip", testNTFSVolumeRoundTripsThroughJSON),
    ("NTFSMountedVolumesStore add/load/remove", testNTFSMountedVolumesStoreAddLoadRemove),
    ("NTFSMountedVolumesStore replaces same bsdName", testNTFSMountedVolumesStoreAddReplacesSameBSDName),
    ("NTFSHelperRequest wire round trip", testNTFSHelperRequestRoundTripsThroughJSON),
    ("NTFSHelperResponse wire round trip", testNTFSHelperResponseRoundTripsThroughJSON),
    ("NTFSHelperResponse wire round trip preserves recoveredFromHibernation", testNTFSHelperResponseRoundTripsRecoveredFromHibernation),
    ("NTFSHelperRequestValidator rejects outside /Volumes", testNTFSHelperRequestValidatorRejectsMountPointOutsideVolumes),
    ("NTFSHelperRequestValidator accepts /Volumes path", testNTFSHelperRequestValidatorAcceptsMountPointUnderVolumes),
    ("NTFSHelperRequestValidator rejects mount without devicePath", testNTFSHelperRequestValidatorRejectsMountActionWithoutDevicePath),
    ("NTFSHelperRequestValidator rejects local preparation without devicePath", testNTFSHelperRequestValidatorRejectsLocalPreparationWithoutDevicePath),
    ("NTFSHelperRequestValidator requires devicePath for intercepted preparation", testNTFSHelperValidatorRequiresDeviceForInterceptedPreparation),
    ("NTFSHelperClient guards prepareLocalMount action before connecting", testNTFSHelperClientPrepareLocalMountGuardsActionBeforeConnecting),
    ("NTFSHelperRequestValidator requires direct child of /Volumes for intercepted preparation", testNTFSHelperValidatorRequiresDirectChildOfVolumesForInterceptedPreparation),
    ("NTFSHelperRequestValidator direct-child-of-/Volumes name", testNTFSHelperDirectChildOfVolumesName),
    ("NTFSLocalDevicePolicy rejects unsafe targets", testNTFSLocalDevicePolicyRejectsUnsafeTargets),
    ("NTFSLocalDevicePolicy accepts unmounted external slice only", testNTFSLocalDevicePolicyAcceptsUnmountedExternalSliceOnly),
    ("NTFSLocalMountRunner uses inherited descriptor and FSKit", testNTFSLocalMountRunnerUsesInheritedDescriptorAndFSKit),
    ("NTFSLocalMount lookup requires exact mount point", testNTFSLocalMountLookupRequiresExactMountPoint),
    ("NTFSLocalMountRunner reports driver error", testNTFSLocalMountRunnerReportsDriverError),
    ("NTFSLocalMountRunner flags hibernated driver exit", testNTFSLocalMountRunnerFlagsHibernatedDriverExit),
    ("NTFSLocalMountRunner does not flag open failure as hibernated", testNTFSLocalMountRunnerDoesNotFlagOpenFailureAsHibernated),
    ("NTFSHelperResponse decodes without hibernation field", testNTFSHelperResponseDecodesWithoutHibernationField),
    ("NTFSHelperRequestValidator accepts checkFullDiskAccess without mountPoint", testNTFSHelperRequestValidatorAcceptsCheckFullDiskAccessWithoutMountPoint),
    ("NTFSHelper local unmount requires recorded source", testNTFSHelperLocalUnmountRequiresRecordedSource),
    ("NTFSHelperRequest checkFullDiskAccess wire round trip", testNTFSHelperRequestCheckFullDiskAccessRoundTripsThroughJSON),
    ("FullDiskAccessChecker reports granted", testFullDiskAccessCheckerReportsGrantedWhenHelperSucceeds),
    ("FullDiskAccessChecker reports denied with helper message", testFullDiskAccessCheckerReportsDeniedWithHelperMessage),
    ("FullDiskAccessChecker reports not installed when helper unreachable", testFullDiskAccessCheckerReportsNotInstalledWhenHelperUnreachable),
    ("NTFSDriverPaths constants", testNTFSDriverPathsAreUnderPrivilegedHelperTools),
    ("NTFSMountPlanner unmount uses diskutil", testNTFSMountPlannerUnmountUsesDiskutil),
    ("NTFSMountPlanner restricts force unmount to own FUSE mount", testNTFSMountPlannerForceUnmountIsRestrictedToOurFUSEMount),
    ("NTFSMountPlanner mount uses bundled ntfs-3g", testNTFSMountPlannerMountUsesBundledNtfs3g),
    ("NTFSMountPlanner mount sets volname from volumeName", testNTFSMountPlannerMountSetsVolnameFromVolumeName),
    ("NTFSMountPlanner mount sanitizes commas in volume name", testNTFSMountPlannerMountSanitizesCommasInVolumeName),
    ("NTFSMountPlanner never deletes Windows hibernation file", testNTFSMountPlannerNeverDeletesHibernationFile),
    ("NTFSMountFailureClassifier recognizes hibernated exit code", testNTFSMountFailureClassifierRecognizesHibernatedExitCode),
    ("NTFSMountFailureClassifier treats other exit codes as other", testNTFSMountFailureClassifierTreatsOtherExitCodesAsOther),
    ("NTFSMountFailureClassifier does not treat device-open failure as hibernated", testNTFSMountFailureClassifierDoesNotTreatDeviceOpenFailureAsHibernated),
    ("NTFSDriverInstaller detects FUSE-T installed marker", testNTFSDriverInstallerDetectsFUSETInstalledMarker),
    ("NTFSDriverInstaller detects FUSE-T missing marker", testNTFSDriverInstallerDetectsFUSETMissingMarker),
    ("NTFSDriverInstaller requires macFUSE 5.5 for local mount", testNTFSDriverInstallerRequiresMacFUSE55ForLocalMount),
    ("NTFS inventory includes unmounted external disk", testNTFSDeviceInventoryIncludesUnmountedExternalNTFS),
    ("NTFS inventory keeps FUSE-T status unverified", testNTFSDeviceInventoryDoesNotClaimFUSETMountOwnership),
    ("macFUSE source rejects changed installer", testMacFUSESourceRejectsTamperedDownload),
    ("NTFSDriverInstaller helper-installed matches daemon plist presence", testNTFSDriverInstallerHelperInstalledMatchesDaemonPlistPresence),
    ("NTFSDriverInstaller treats mismatched build stamp as not installed", testNTFSDriverInstallerTreatsMismatchedBuildStampAsNotInstalled),
    ("NTFSDriverInstaller install plan writes build stamp", testNTFSDriverInstallerInstallPlanWritesBuildStamp),
    ("NTFSBundledInstallerPaths resolves bundleBuild from app bundle", testNTFSBundledInstallerPathsResolvesBundleBuildFromAppBundle),
    ("NTFSBundledInstallerPaths falls back to 0 when app bundle has no version", testNTFSBundledInstallerPathsFallsBackToZeroWhenAppBundleHasNoVersion),
    ("NTFSDriverInstaller builds single admin-privileged install plan", testNTFSDriverInstallerBuildsSingleAdminPrivilegedInstallPlan),
    ("NTFSDriverInstaller local plan omits FUSE-T", testNTFSDriverInstallerLocalPlanOmitsFUSET),
    ("NTFSDriverInstaller includes newsyslog.d conf when provided", testNTFSDriverInstallerIncludesNewsyslogConfWhenProvided),
    ("NTFSDriverInstaller omits newsyslog.d conf when not provided", testNTFSDriverInstallerOmitsNewsyslogConfWhenNotProvided),
    ("NTFSHelperClient returns failure when socket missing", testNTFSHelperClientReturnsFailureWhenSocketMissing),
    ("NTFSHelperClient conforms to NTFSHelperClientProtocol", testNTFSHelperClientConformsToProtocol),
    ("NTFSRemountDebouncer suppresses within cooldown", testNTFSRemountDebouncerSuppressesWithinCooldown),
    ("NTFSRemountDebouncer allows after cooldown", testNTFSRemountDebouncerAllowsAfterCooldownExpires),
    ("NTFSRemountDebouncer tracks devices independently", testNTFSRemountDebouncerTracksDevicesIndependently),
    ("NTFSRemountDebouncer clear allows immediate reprocessing", testNTFSRemountDebouncerClearAllowsImmediateReprocessing),
    ("NTFSAutoMountService onboarding alert when disabled", testNTFSAutoMountServiceRecordsOnboardingAlertWhenSettingDisabled),
    ("NTFSAutoMountService skips already-owned mounts", testNTFSAutoMountServiceSkipsWhenAlreadyOwnedByOurDriver),
    ("NTFSAutoMountService installs driver then sends helper mount request", testNTFSAutoMountServiceInstallsDriverThenSendsHelperMountRequest),
    ("NTFSAutoMountService uses local descriptor when selected", testNTFSAutoMountServiceUsesLocalDescriptorWhenSelected),
    ("NTFSAutoMountService retries new local helper startup", testNTFSAutoMountServiceRetriesNewLocalHelperStartup),
    ("NTFSAutoMountService keeps claim when driver state is unknown", testNTFSAutoMountServiceKeepsClaimWhenDriverStateIsUnknown),
    ("NTFSAutoMountService releases unrecorded claim after eject", testNTFSAutoMountServiceReleasesUnrecordedClaimAfterSyntheticEject),
    ("NTFSAutoMountService requires recovery intent", testNTFSAutoMountServiceRequiresRecoveryIntentBeforeDriverStarts),
    ("NTFSAutoMountService contains unclaimed restored writer", testNTFSAutoMountServiceContainsUnclaimedRestoredWriter),
    ("NTFSAutoMountService contains source-missing intent", testNTFSAutoMountServiceContainsSourceMissingIntent),
    ("NTFSAutoMountService rejects reused BSD name", testNTFSAutoMountServiceRejectsReusedBSDName),
    ("NTFSAutoMountService records hibernation notice instead of failure", testNTFSAutoMountServiceRecordsHibernationNoticeInsteadOfFailure),
    ("NTFSAutoMountService local path records hibernation notice", testNTFSAutoMountServiceLocalPathRecordsHibernationNotice),
    ("NTFSAutoMountService does not record volume when helper mount fails", testNTFSAutoMountServiceDoesNotRecordVolumeWhenHelperMountFails),
    ("NTFSAutoMountService does not retry failed volume until disk disappears", testNTFSAutoMountServiceDoesNotRetryFailedVolumeUntilDiskDisappears),
    ("NTFSAutoMountService records alert and skips helper when install fails", testNTFSAutoMountServiceRecordsAlertAndSkipsHelperWhenInstallFails),
    ("NTFSAutoMountService cleans up helper and debouncer on eject", testNTFSAutoMountServiceUnmountCleansUpHelperAndDebouncerOnEject),
    ("NTFSDriverInstaller builds uninstall plan", testNTFSDriverInstallerBuildsUninstallPlan),
    ("AutoVolumeLogger writes to named file, keeps settings elsewhere", testLoggerWritesToNamedFileInGivenDirectoryAndKeepsSettingsElsewhere),
    ("AutoVolumeLogger migrates legacy log into Logs directory", testLegacyLogMigratesIntoLogsDirectory),
    ("PhaseTimer logs each phase with operation name", testPhaseTimerLogsEachPhaseWithOperationName),
    ("DiagnosticsContext tracks current operation", testDiagnosticsContextTracksCurrentOperation),
    ("DiagnosticsExporter bundles logs and redacts secrets", testDiagnosticsExporterBundlesLogsAndRedactsSecrets),
    ("DiagnosticsExporter unified log predicate is accepted", testDiagnosticsExporterUnifiedLogPredicateIsAccepted),
    ("MainThreadPingPong no stall when pongs arrive promptly", testMainThreadPingPongNoStallWhenPongsArrivePromptly),
    ("MainThreadPingPong reports stall once past threshold", testMainThreadPingPongReportsStallOncePastThreshold),
    ("MainThreadPingPong recovery duration measured from pingSentAt", testMainThreadPingPongRecoveryDurationMeasuredFromPingSentAt),
    ("MainThreadPingPong large tick gap without outstanding ping is not a stall", testMainThreadPingPongLargeTickGapWithoutOutstandingPingIsNotAStall),
    ("UpdateSchedule checks daily", testUpdateScheduleChecksDaily),
    ("Update feed bases parsing", testUpdateFeedBasesParsing),
    ("Update feed selection falls back in order", testUpdateFeedSelection),
    ("L10n every key exists in all languages", testL10nEveryKeyExistsInAllLanguages),
    ("L10n placeholders match English", testL10nPlaceholdersMatchEnglish),
    ("ResolvedLanguage.resolve from system codes", testResolvedLanguageFromSystemCodes),
    ("L10n falls back to English then key", testL10nFallsBackToEnglishThenKey),
    ("L10n pads missing positional args instead of crashing", testL10nPadsMissingPositionalArgsInsteadOfCrashing),
    ("AppSettings decodes legacy JSON without language field", testAppSettingsDecodesLegacyJSONWithoutLanguageField),
    ("AppSettings language round trips for each case", testAppSettingsLanguageRoundTripsForEachCase),
    ("LanguageMigration maps legacy chinese value", testLanguageMigrationMapsLegacyChineseValueWhenLanguageFieldMissing),
    ("LanguageMigration runs when settings.json is missing entirely", testLanguageMigrationRunsWhenSettingsFileIsMissingEntirely),
    ("AppSettings equality ignores languageWasPresent", testAppSettingsEqualityIgnoresLanguageWasPresent),
    ("LanguageMigration returns nil without legacy value", testLanguageMigrationReturnsNilWithoutLegacyValue),
    ("LanguageMigration returns nil when language already present", testLanguageMigrationReturnsNilWhenLanguageWasAlreadyPresent),
    ("AppSettings.updating preserves language when changing unrelated field", testAppSettingsUpdatingPreservesLanguageWhenChangingUnrelatedField),
    ("AppSettings.updating can change language directly", testAppSettingsUpdatingCanChangeLanguageDirectly),
    ("localizationFolderCandidates for each resolved language", testLocalizationFolderCandidatesForEachResolvedLanguage),
    ("ManagedMountPoints uses backing directory for SMB with subpath", testManagedMountPointsUsesBackingDirectoryForSMBWithSubpath),
    ("ManagedMountPoints uses live mount table for WebDAV", testManagedMountPointsUsesLiveMountTableForWebDAV),
    ("NTFSDiskClassifier recognizes both of our backends", testNTFSDiskClassifierRecognizesBothOfOurBackends),
    ("NTFSMountPointChooser sanitizes and avoids collisions", testNTFSMountPointChooserSanitizesAndAvoidsCollisions),
    ("Approval dissents and schedules eligible NTFS", testApprovalDissentsAndSchedulesEligibleNTFS),
    ("Approval does not schedule twice while pending", testApprovalDoesNotScheduleTwiceWhilePending),
    ("Approval allow-once approves exactly once", testApprovalAllowOnceApprovesExactlyOnce),
    ("Approval allow-once requires same media", testApprovalAllowOnceRequiresSameMedia),
    ("Approval allow-once expires", testApprovalAllowOnceExpires),
    ("Approval disk disappeared clears allow-once", testApprovalDiskDisappearedClearsAllowOnce),
    ("Approval approves our own driver disk", testApprovalApprovesOurOwnDriverDisk),
    ("Approval dissents without mount when read-write active", testApprovalDissentsWithoutMountWhenReadWriteActive),
    ("Approval approves when session inactive, quitting or exiting", testApprovalApprovesWhenSessionInactiveQuittingOrExiting),
    ("Approval approves when not ready, non-NTFS, unsafe or failed", testApprovalApprovesWhenNotReadyNonNTFSUnsafeOrFailed),
    ("Intercepted disk mounts at chosen point with intercepted action", testInterceptedDiskMountsAtChosenPointWithInterceptedAction),
    ("Intercepted disk failure allows once then restores system mount", testInterceptedDiskFailureAllowsOnceThenRestoresSystemMount),
    ("Intercepted disk success clears stale failure notice", testInterceptedDiskSuccessClearsStaleFailureNotice),
    ("Existing path restore also allows once", testExistingPathRestoreAlsoAllowsOnce),
    ("Refresh approval state marks live mount active", testRefreshApprovalStateMarksLiveMountActive),
    ("Exiting disk is not remounted read-write", testExitingDiskIsNotRemountedReadWrite),
    ("Intercepted early guards allow once and restore", testInterceptedEarlyGuardsAllowOnceAndRestore),
    ("Restore falls back to disk identity for allow-once", testRestoreFallsBackToDiskIdentityForAllowOnce),
    ("Early guard restore is approved even when media differs", testEarlyGuardRestoreIsApprovedEvenWhenMediaDiffers),
    ("Intercepted failure releases claim before restore", testInterceptedFailureReleasesClaimBeforeRestore),
    ("Refresh approval state computes interception readiness", testRefreshApprovalStateComputesInterceptionReadiness),
    ("NTFS busy processes parse lsof field output", testNTFSBusyProcessesParsesLsofFieldOutput),
    ("NTFS busy process filter hides Spotlight and FSEvents", testNTFSBusyProcessFilterHidesSpotlightAndFSEvents),
    ("NTFS busy processes display lines fold overflow", testNTFSBusyProcessesDisplayLinesFoldsOverflow),
    ("Graceful unmount plan never forces", testGracefulUnmountPlanNeverForces),
    ("Open files plan uses field output", testOpenFilesPlanUsesFieldOutput),
    ("Helper validator checks quit actions", testHelperValidatorChecksQuitActions),
    ("List open files response never reports unconfirmed idle", testListOpenFilesResponseNeverReportsUnconfirmedIdle),
    ("Helper response busy processes round trip", testHelperResponseBusyProcessesRoundTripAndDecodesWithoutField),
    ("Helper client decodes reply larger than one read", testHelperClientDecodesReplyLargerThanOneRead),
    ("Helper client rejects oversized reply", testHelperClientRejectsOversizedReply),
    ("NTFS quit coordinator ready unmounts and hands back", testNTFSQuitCoordinatorReadyUnmountsAndHandsBack),
    ("NTFS quit coordinator busy touches nothing", testNTFSQuitCoordinatorBusyTouchesNothing),
    ("NTFS quit coordinator busy lists every busy volume", testNTFSQuitCoordinatorBusyListsEveryBusyVolume),
    ("NTFS quit coordinator ignores Spotlight only", testNTFSQuitCoordinatorIgnoresSpotlightOnly),
    ("NTFS quit coordinator treats listing failure as unconfirmed", testNTFSQuitCoordinatorTreatsListingFailureAsUnconfirmed),
    ("NTFS quit coordinator treats missing process list as unconfirmed", testNTFSQuitCoordinatorTreatsMissingProcessListAsUnconfirmed),
    ("NTFS quit coordinator unreadable store is unconfirmed", testNTFSQuitCoordinatorUnreadableStoreIsUnconfirmed),
    ("NTFS quit coordinator skips volumes that are not live", testNTFSQuitCoordinatorSkipsVolumesThatAreNotLive),
    ("NTFS quit coordinator race keeps handed-back disk read-only", testNTFSQuitCoordinatorRaceKeepsHandedBackDiskReadOnly),
    ("NTFS quit coordinator race reports re-listed processes", testNTFSQuitCoordinatorRaceReportsRelistedProcesses),
    ("NTFS quit coordinator cancel remounts handed-back disks", testNTFSQuitCoordinatorCancelRemountsHandedBackDisks),
    ("NTFS quit coordinator restore failure still ready", testNTFSQuitCoordinatorRestoreFailureStillReady),
    ("NTFS quit coordinator no mounts is ready", testNTFSQuitCoordinatorNoMountsIsReady),
    ("NTFS quit outcome Codable round trip", testNTFSQuitOutcomeCodableRoundTrip),
    ("NTFS approval removes one read-write active disk", testNTFSMountApprovalRemoveReadWriteActive),
    ("NTFS quit coordinator hands back FUSE-T disk without recorded media", testNTFSQuitCoordinatorHandsBackFUSETDiskWithoutRecordedMedia),
    ("NTFS quit coordinator resolves missing local mount source", testNTFSQuitCoordinatorResolvesMissingLocalMountSource),
    ("NTFS quit coordinator unknown local mount source is unconfirmed", testNTFSQuitCoordinatorUnknownLocalMountSourceIsUnconfirmed),
    ("NTFS quit coordinator hands back disk when unmount reply is lost", testNTFSQuitCoordinatorHandsBackDiskWhenUnmountReplyIsLost),
    ("NTFS quit channel round trip", testNTFSQuitChannelRoundTrip),
    ("NTFS quit channel client returns nil quickly when no server", testNTFSQuitChannelClientReturnsNilQuicklyWhenNoServer),
    ("NTFS quit channel client times out", testNTFSQuitChannelClientTimesOut),
    ("NTFS quit channel default path fits socket limit", testNTFSQuitChannelDefaultPathFitsSocketLimit),
    ("NTFS quit channel survives client that left while queued", testNTFSQuitChannelSurvivesClientThatLeftWhileQueued),
    ("NTFS quit channel stop returns while handler runs", testNTFSQuitChannelStopReturnsWhileHandlerRuns),
    ("NTFS quit channel stop is idempotent and removes file", testNTFSQuitChannelStopIsIdempotentAndRemovesFile),
    ("NTFS quit channel start refuses regular file", testNTFSQuitChannelStartRefusesRegularFile),
    ("NTFS quit channel start refuses symlink", testNTFSQuitChannelStartRefusesSymlink),
    ("NTFS quit channel start replaces stale own socket", testNTFSQuitChannelStartReplacesStaleOwnSocket),
    ("NTFS quit channel start refuses running server", testNTFSQuitChannelStartRefusesRunningServer),
    ("NTFS quit channel client returns nil quickly when refused", testNTFSQuitChannelClientReturnsNilQuicklyWhenRefused),
    ("NTFS quit channel client accepts infinite timeout", testNTFSQuitChannelClientAcceptsInfiniteTimeout),
    ("NTFS quit channel server survives garbage request", testNTFSQuitChannelServerSurvivesGarbageRequest),
    ("NTFS quit channel server survives oversized request", testNTFSQuitChannelServerSurvivesOversizedRequest),
    ("NTFS quit channel server survives request without newline", testNTFSQuitChannelServerSurvivesRequestWithoutNewline),
    ("NTFS quit channel client enforces total deadline", testNTFSQuitChannelClientEnforcesTotalDeadline),
    ("NTFS quit channel mkdir failure reports POSIX error", testNTFSQuitChannelMkdirFailureReportsPOSIXError),
    ("NTFS quit prompt nil when ready", testNTFSQuitPromptNilWhenReady),
    ("NTFS quit prompt busy lists processes", testNTFSQuitPromptBusyListsProcesses),
    ("NTFS quit prompt busy folds long lists", testNTFSQuitPromptBusyFoldsLongLists),
    ("NTFS quit prompt unconfirmed offers quit anyway", testNTFSQuitPromptUnconfirmedOffersQuitAnyway),
    ("NTFS quit prompt busy without processes offers quit anyway", testNTFSQuitPromptBusyWithoutProcessesOffersQuitAnyway),
    ("NTFS quit prompt busy with named process offers no quit anyway", testNTFSQuitPromptBusyWithNamedProcessOffersNoQuitAnyway),
    ("NTFS quit prompt quoted button matches label", testNTFSQuitPromptQuotedButtonMatchesLabel),
    ("NTFS quit approval is one shot and expires", testNTFSQuitApprovalIsOneShotAndExpires),
    ("NTFS quit prompt truncates long names", testNTFSQuitPromptTruncatesLongNames),
    ("NTFS quit prompt joins multiple volumes", testNTFSQuitPromptJoinsMultipleVolumes),
    ("NTFS quit preflight treats unreadable store as maybe live", testNTFSQuitPreflightTreatsUnreadableStoreAsMaybeLive),
    ("final: approval allows takeover only in active session without quit", testApprovalAllowsReadWriteTakeoverOnlyInActiveSessionWithoutQuit),
    ("final: path 2 skips takeover while quitting or session inactive", testPathTwoSkipsTakeoverWhileQuittingOrSessionInactive),
    ("final: path 2 still removes native duplicate while quitting", testPathTwoStillRemovesNativeDuplicateWhileQuitting),
    ("final: intercepted disk given back when session inactive or quitting", testInterceptedDiskIsGivenBackWhenSessionInactiveOrQuitting),
    ("final: intercepted disk given back when App session has ended", testInterceptedDiskIsGivenBackWhenAppSessionHasEnded),
    ("final: approval quittingSince tracks the start of the quit", testApprovalQuittingSinceTracksTheStartOfTheQuit),
    ("final: approval read-write active matches media", testApprovalReadWriteActiveMatchesMedia),
    ("final: refresh approval state records media of live mounts", testRefreshApprovalStateRecordsMediaOfLiveMounts),
    ("final: refresh approval state uses current identity for records without media", testRefreshApprovalStateUsesCurrentIdentityForRecordsWithoutMedia),
    ("final: system mount restore retries until success", testSystemMountRestoreRetriesUntilSuccess),
    ("final: system mount restore stops after three failures", testSystemMountRestoreStopsAfterThreeFailures),
    ("final: quit hand-back retries failed system mount", testQuitHandBackRetriesFailedSystemMount),
    ("final: service restore retries failed system mount", testServiceRestoreRetriesFailedSystemMount),
    ("final: failed local mount removes folder before restore", testFailedLocalMountRemovesFolderBeforeRestore),
    ("final: successful local mount keeps its folder", testSuccessfulLocalMountKeepsItsFolder),
    ("final: helper validator checks removeMountFolder", testHelperValidatorChecksRemoveMountFolder),
    ("final: helper validator unmountLocal rejects trailing newline", testHelperValidatorUnmountLocalRejectsTrailingNewline),
    ("final: mount point chooser replaces control characters", testNTFSMountPointChooserReplacesControlCharacters),
    ("final: quit unconfirmed message is neutral", testNTFSQuitUnconfirmedMessageIsNeutral),
]

do {
    for (name, test) in tests {
        try test()
        print("PASS: \(name)")
    }
    print("All manual tests passed (\(tests.count))")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
