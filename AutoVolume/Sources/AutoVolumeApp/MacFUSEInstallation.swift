import Foundation
import AppKit
import AutoVolumeShared

/// Downloads the vendor's pinned disk image and installs its signed package.
/// macOS still owns the administrator and extension approval dialogs.
enum MacFUSEInstallation {
    @MainActor
    static func start() async throws {
        let package = try await Task.detached(priority: .userInitiated) { try await preparePackage() }.value
        defer { try? FileManager.default.removeItem(at: package) }
        try await Task.detached(priority: .userInitiated) {
            let quoted = "'" + package.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            // The cached package is owned by the user. Copy it to a new root-only
            // directory and verify those copied bytes before elevation uses it;
            // otherwise another user process could swap it after verification.
            let command = """
            set -e
            pkg_stage=$(/usr/bin/mktemp -d /private/var/tmp/netdisk-macfuse.XXXXXX)
            /bin/chmod 700 "$pkg_stage"
            trap '/bin/rm -rf "$pkg_stage"' EXIT
            /bin/cp \(quoted) "$pkg_stage/Install.pkg"
            /usr/bin/shasum -a 256 "$pkg_stage/Install.pkg" | /usr/bin/grep -q '^\(MacFUSEPackageSource.packageSHA256) '
            /usr/sbin/spctl -a -t install "$pkg_stage/Install.pkg"
            /usr/sbin/installer -pkg "$pkg_stage/Install.pkg" -target /
            """
            let encoded = Data(command.utf8).base64EncodedString()
            let appleScript = "do shell script \"/bin/echo '\(encoded)' | /usr/bin/base64 -D | /bin/sh\" with administrator privileges"
            let result = try ProcessCommandRunner().run(CommandPlan(executable: "/usr/bin/osascript", arguments: ["-e", appleScript]))
            guard result.exitCode == 0 else {
                throw InstallationError.failed(result.stderr.isEmpty ? "macFUSE installation was cancelled or failed" : result.stderr)
            }
        }.value
    }

    private static func preparePackage() async throws -> URL {
        let (download, response) = try await URLSession.shared.download(from: MacFUSEPackageSource.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              MacFUSEPackageSource.isValid(try Data(contentsOf: download)) else {
            throw InstallationError.failed("The official macFUSE download failed verification")
        }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("NetDiskMount-macFUSE-\(UUID().uuidString)")
        let mount = work.appendingPathComponent("image")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let runner = ProcessCommandRunner(timeout: 45)
        var imageAttached = false
        defer {
            var canRemove = !imageAttached
            if imageAttached {
                let detached = try? runner.run(CommandPlan(executable: "/usr/bin/hdiutil", arguments: ["detach", mount.path]))
                canRemove = detached?.exitCode == 0
            }
            if canRemove { try? FileManager.default.removeItem(at: work) }
        }
        let image = work.appendingPathComponent("macfuse.dmg")
        try FileManager.default.moveItem(at: download, to: image)

        let attached = try runner.run(CommandPlan(executable: "/usr/bin/hdiutil", arguments: [
            "attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, image.path
        ]))
        guard attached.exitCode == 0 else { throw InstallationError.failed("Could not open the macFUSE disk image") }
        imageAttached = true

        let source = mount.appendingPathComponent("Install macFUSE.pkg")
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw InstallationError.failed("The verified macFUSE image has no installer package")
        }
        let destinationDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NetDiskMount", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destination = destinationDirectory.appendingPathComponent("Install-macFUSE-\(MacFUSEPackageSource.version).pkg")
        let staged = destinationDirectory.appendingPathComponent(UUID().uuidString + ".pkg")
        try FileManager.default.copyItem(at: source, to: staged)
        let accepted = try runner.run(CommandPlan(executable: "/usr/sbin/spctl", arguments: ["-a", "-t", "install", staged.path]))
        guard accepted.exitCode == 0 else {
            try? FileManager.default.removeItem(at: staged)
            throw InstallationError.failed("macOS did not accept the macFUSE package signature")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: staged, to: destination)
        return destination
    }

    enum InstallationError: LocalizedError {
        case failed(String)
        var errorDescription: String? { if case .failed(let message) = self { return message }; return nil }
    }
}
