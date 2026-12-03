import Darwin
import Foundation
import AutoVolumeShared

enum LaunchAgentInstaller {
    private static let label = "com.autovolume.agent"

    static func installAndStart(bundle: Bundle = .main) {
        guard let agentURL = bundle.url(forResource: "NetDiskMountAgent", withExtension: nil) else {
            return
        }

        let fileManager = FileManager.default
        guard let launchAgentsDirectory = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("LaunchAgents", isDirectory: true) else {
            return
        }

        do {
            try fileManager.createDirectory(at: launchAgentsDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "\(getpid())\n".write(to: sessionURL, atomically: true, encoding: .utf8)
            let plistURL = launchAgentsDirectory.appendingPathComponent("\(label).plist")
            try plist(agentPath: agentURL.path).write(to: plistURL, atomically: true, encoding: .utf8)
            restartAgent(plistURL: plistURL)
        } catch {
            AutoVolumeLogger.shared.error("LaunchAgent install error: \(error.localizedDescription)")
            fputs("NetDiskMount LaunchAgent install error: \(error)\n", stderr)
        }
    }

    static func stop() {
        // The Agent may be holding a DA claim for a live local NTFS mount.
        // Mark the app session inactive and let its periodic check stop itself
        // only after every such mount has been ejected.
        AutoVolumeLogger.shared.info("NetDiskMount session ended; Agent will stop after local NTFS mounts are gone")
        try? FileManager.default.removeItem(at: sessionURL)
    }

    private static func plist(agentPath: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(xmlEscaped(agentPath))</string>
                <string>--session-file</string>
                <string>\(xmlEscaped(sessionURL.path))</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>StandardOutPath</key>
            <string>/dev/null</string>
            <key>StandardErrorPath</key>
            <string>/dev/null</string>
        </dict>
        </plist>
        """
    }

    private static func restartAgent(plistURL: URL) {
        let domain = "gui/\(getuid())"
        if (hasActiveLocalNTFSMount() || hasLiveClaimMarker()), agentIsRunning() {
            AutoVolumeLogger.shared.info("Keeping the running Agent while a local NTFS disk is mounted")
            return
        }
        _ = runLaunchctl(arguments: ["bootout", "\(domain)/\(label)"])
        _ = runLaunchctl(arguments: ["bootout", domain, plistURL.path])
        _ = runLaunchctl(arguments: ["bootstrap", domain, plistURL.path])
        _ = runLaunchctl(arguments: ["enable", "\(domain)/\(label)"])
    }

    private static func agentIsRunning() -> Bool {
        guard let result = TimedCommand.run(
            executable: "/bin/launchctl", arguments: ["print", "gui/\(getuid())/\(label)"], timeout: 5),
              result.exitCode == 0 else { return false }
        return AgentLaunchState.isRunning(launchctlPrint: result.stdout)
    }

    /// The Agent has no KeepAlive and can be killed mid-session; without it nothing intercepts the next
    /// disk. Called periodically while the App runs.
    static func reviveAgentIfDead() {
        guard !agentIsRunning() else { return }
        AutoVolumeLogger.shared.info("The Agent is not running; starting it")
        installAndStart()
    }

    private static func hasActiveLocalNTFSMount() -> Bool {
        guard let volumes = try? NTFSMountedVolumesStore().load() else { return false }
        return volumes.contains { volume in
            guard volume.backend == .macFUSELocal else { return false }
            let source = NTFSLocalMountRunner.localMountSource(
                at: volume.mountPoint, ownedBy: getuid())
            return source != nil && (volume.mountSource == nil || source == volume.mountSource)
        }
    }

    private static func hasLiveClaimMarker() -> Bool {
        let marker = sessionURL.deletingLastPathComponent()
            .appendingPathComponent("active-ntfs-claim")
        guard let contents = try? String(contentsOf: marker, encoding: .utf8),
              let pid = Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0 else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return String(cString: path).hasSuffix("/Contents/Resources/NetDiskMountAgent")
    }

    private static var sessionURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("AutoVolume", isDirectory: true)
            .appendingPathComponent("agent.session")
    }

    private static func runLaunchctl(arguments: [String]) -> Bool {
        TimedCommand.run(executable: "/bin/launchctl", arguments: arguments, timeout: 10)?.exitCode == 0
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
