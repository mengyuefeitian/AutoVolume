import Foundation

public enum NTFSDriverPaths {
    public static let installDirectory = "/Library/PrivilegedHelperTools/com.autovolume.ntfsdriver"
    public static var ntfs3gExecutablePath: String { installDirectory + "/ntfs-3g" }
    public static var ntfs3gDylibPath: String { installDirectory + "/libntfs-3g.89.dylib" }
    public static var fuseTLibraryPath: String { installDirectory + "/libfuse-t.dylib" }
    public static var localInstallDirectory: String { installDirectory + "/macfuse" }
    public static var localNTFS3GPath: String { localInstallDirectory + "/ntfs-3g" }
    public static var localNTFS3GDylibPath: String { localInstallDirectory + "/libntfs-3g.89.dylib" }
    /// `NTFSPrivilegedHelper` links against `AutoVolumeShared`; since it runs standalone
    /// as a LaunchDaemon (not from inside the app bundle), a copy of the shared dylib is
    /// installed alongside the driver so its rpath can resolve it at load time.
    public static var sharedLibraryPath: String { installDirectory + "/libAutoVolumeShared.dylib" }
    /// Stamped with the app bundle's `CFBundleVersion` after each successful install, so a
    /// Sparkle update that replaces `/Applications/AutoVolume.app` (but not this root-owned
    /// directory) can be detected and trigger a reinstall.
    public static var versionStampPath: String { installDirectory + "/installed-build" }
}

public enum NTFSHelperSocket {
    public static let path = "/var/run/com.autovolume.ntfshelper.sock"
    public static let daemonLabel = "com.autovolume.ntfshelper"
    public static let daemonPlistInstallPath = "/Library/LaunchDaemons/com.autovolume.ntfshelper.plist"
    public static let helperInstallPath = "/Library/PrivilegedHelperTools/com.autovolume.ntfshelper"
    /// newsyslog.d rotates the helper's StandardOutPath/StandardErrorPath log so it
    /// doesn't grow unbounded (flagged in Task 7's security review).
    public static let newsyslogConfInstallPath = "/etc/newsyslog.d/com.autovolume.ntfshelper.conf"
}

public enum NTFSHelperAction: String, Codable, Equatable {
    case mount
    case unmount
    case unmountLocal
    case prepareLocalMount
    /// Like `prepareLocalMount`, but for a disk whose system mount the Agent refused:
    /// the device is unmounted and the helper must not run `diskutil unmount`.
    case prepareInterceptedLocalMount
    /// Probes whether this daemon's process has Full Disk Access, independent of any
    /// particular volume — see `checkFullDiskAccess()` in `NTFSPrivilegedHelper/main.swift`.
    case checkFullDiskAccess
    /// Lists processes holding files open on one of our NTFS mounts (quit-time busy check).
    case listOpenFiles
    /// Quit-time unmount of one of our NTFS mounts. Never forced.
    case unmountGraceful
    /// Removes our own empty mount folder after a failed local mount, so the system's read-only
    /// mount gets the plain name instead of "<name> 1". Never unmounts anything.
    case removeMountFolder
}

public struct NTFSHelperRequest: Codable, Equatable {
    public var action: NTFSHelperAction
    public var devicePath: String?
    public var mountPoint: String
    /// The volume's own name (from DiskArbitration), passed through so the helper can pass
    /// `-o volname=` to ntfs-3g. Without it, ntfs-3g/FUSE-T falls back to naming the mount
    /// after the mount point's last path component — which happens to match the volume name
    /// today only because that's what DiskArbitration used to choose the mount point in the
    /// first place, not because it's guaranteed to. `nil` for `.unmount` requests, which don't
    /// need it.
    public var volumeName: String?
    /// The exact FSKit source recorded when this local mount was created.
    public var mountSource: String?
    /// Agent-observed IOMedia identity for the physical partition.
    public var expectedMediaRegistryID: UInt64?

    public init(action: NTFSHelperAction, devicePath: String? = nil, mountPoint: String,
                volumeName: String? = nil, mountSource: String? = nil,
                expectedMediaRegistryID: UInt64? = nil) {
        self.action = action
        self.devicePath = devicePath
        self.mountPoint = mountPoint
        self.volumeName = volumeName
        self.mountSource = mountSource
        self.expectedMediaRegistryID = expectedMediaRegistryID
    }

    public static func checkFullDiskAccess() -> NTFSHelperRequest {
        NTFSHelperRequest(action: .checkFullDiskAccess, mountPoint: "")
    }
}

public struct NTFSHelperResponse: Codable, Equatable {
    public var success: Bool
    public var message: String
    /// Legacy response field retained for decoding older helper messages.
    /// Current helpers never remove a Windows hibernation file automatically.
    public var recoveredFromHibernation: Bool
    /// Identifies a verified local FSKit mount after a successful user-session launch.
    public var mountSource: String?
    /// Set when a failed mount was refused because Windows left the volume
    /// hibernated. Optional so responses from older helpers still decode.
    public var isHibernated: Bool?
    /// Unfiltered `lsof` result for `.listOpenFiles`; nil on failure. The caller
    /// applies `NTFSBusyProcesses.userVisible`.
    public var busyProcesses: [NTFSBusyProcess]?

    public init(success: Bool, message: String = "", recoveredFromHibernation: Bool = false,
                mountSource: String? = nil, isHibernated: Bool? = nil,
                busyProcesses: [NTFSBusyProcess]? = nil) {
        self.success = success
        self.message = message
        self.recoveredFromHibernation = recoveredFromHibernation
        self.mountSource = mountSource
        self.isHibernated = isHibernated
        self.busyProcesses = busyProcesses
    }

    /// Maps an `openFilesPlan` run to a response. `success: false` means "cannot
    /// confirm the volume is idle", which blocks the unmount, so success is only
    /// reported when lsof's answer is unambiguous:
    /// - exit 0 with at least one parsed process: busy, list returned.
    /// - exit 1 with empty stdout and empty stderr: nothing open. (With `-b`, lsof
    ///   also exits 1 with empty stdout for a path it cannot stat, but then prints
    ///   a "status error" on stderr, so stderr must be empty.)
    /// - anything else, including a timeout and exit 0 with nothing parsed (for
    ///   example undecodable output): not confirmed.
    public static func listOpenFiles(from result: CommandResult) -> NTFSHelperResponse {
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode == 0 {
            let processes = NTFSBusyProcesses.parseLsofFields(result.stdout)
            guard !processes.isEmpty else {
                return NTFSHelperResponse(success: false, message: "lsof reported open files but none could be read")
            }
            return NTFSHelperResponse(success: true, busyProcesses: processes)
        }
        if result.exitCode == 1,
           result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           stderr.isEmpty {
            return NTFSHelperResponse(success: true, busyProcesses: [])
        }
        return NTFSHelperResponse(success: false,
            message: stderr.isEmpty ? "lsof exited with code \(result.exitCode)" : stderr)
    }
}

public enum NTFSHelperWireFormat {
    public static func encode(_ request: NTFSHelperRequest) throws -> Data {
        var data = try JSONEncoder().encode(request)
        data.append(0x0A)
        return data
    }

    public static func encode(_ response: NTFSHelperResponse) throws -> Data {
        var data = try JSONEncoder().encode(response)
        data.append(0x0A)
        return data
    }

    public static func decodeRequest(_ data: Data) throws -> NTFSHelperRequest {
        try JSONDecoder().decode(NTFSHelperRequest.self, from: trimmedTrailingNewline(data))
    }

    public static func decodeResponse(_ data: Data) throws -> NTFSHelperResponse {
        try JSONDecoder().decode(NTFSHelperResponse.self, from: trimmedTrailingNewline(data))
    }

    private static func trimmedTrailingNewline(_ data: Data) -> Data {
        guard data.last == 0x0A else { return data }
        return data.dropLast()
    }
}

public enum NTFSHelperRequestValidator {
    /// The single path component of `/Volumes/<name>`, or nil for anything else
    /// (nested paths, empty, `.`/`..`, NUL). The helper creates the intercepted
    /// mount folder relative to a `/Volumes` directory FD with this name, so no
    /// intermediate component can be swapped for a symlink.
    public static func directChildNameUnderVolumes(_ path: String) -> String? {
        let prefix = "/Volumes/"
        guard path.hasPrefix(prefix) else { return nil }
        let name = String(path.dropFirst(prefix.count))
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\u{0}") else { return nil }
        return name
    }

    public static func validate(_ request: NTFSHelperRequest) -> String? {
        // Has no mountPoint of its own — it probes a fixed device, not anything under /Volumes.
        guard request.action != .checkFullDiskAccess else { return nil }
        guard request.mountPoint.hasPrefix("/Volumes/") else {
            return "mountPoint must be under /Volumes"
        }
        if [.mount, .prepareLocalMount, .prepareInterceptedLocalMount].contains(request.action),
           request.devicePath == nil {
            return "devicePath is required for mount"
        }
        if [.prepareInterceptedLocalMount, .removeMountFolder].contains(request.action),
           directChildNameUnderVolumes(request.mountPoint) == nil {
            return "mountPoint must be a folder directly under /Volumes"
        }
        if request.action == .unmountLocal {
            guard let source = request.mountSource, isLocalPartitionSource(source) else {
                return "mountSource is required for local unmount"
            }
        }
        if [.listOpenFiles, .unmountGraceful].contains(request.action),
           let source = request.mountSource, !isLocalPartitionSource(source) {
            return "mountSource must be a /dev/diskNsN partition"
        }
        return nil
    }

    /// Whole-string match, so ICU's `$` cannot accept a trailing newline.
    private static func isLocalPartitionSource(_ source: String) -> Bool {
        guard let range = source.range(of: #"^/dev/disk[0-9]+s[0-9]+$"#, options: .regularExpression) else {
            return false
        }
        return range == source.startIndex..<source.endIndex
    }
}
