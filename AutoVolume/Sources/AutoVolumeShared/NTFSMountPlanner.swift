import Foundation

public struct NTFSMountPlanner {
    private let ntfs3gPath: String

    public init(ntfs3gPath: String) {
        self.ntfs3gPath = ntfs3gPath
    }

    public func unmountReadOnlyPlan(mountPoint: String) -> CommandPlan {
        CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["unmount", mountPoint])
    }

    /// Disk Arbitration can lose a FUSE-T NFS mount when the physical NTFS device
    /// disappears. This fallback is only used after verifying that the mount is ours.
    public func forceUnmountOwnedMountPlan(mountPoint: String) -> CommandPlan {
        CommandPlan(executable: "/sbin/umount", arguments: ["-f", mountPoint])
    }

    /// Quit-time unmount. It must never force: a busy volume stays mounted so no
    /// in-flight write is cut off. Do not add `-f` or `force` here.
    public func gracefulUnmountPlan(mountPoint: String) -> CommandPlan {
        CommandPlan(executable: "/usr/sbin/diskutil", arguments: ["unmount", mountPoint])
    }

    /// Lists processes with files open on the volume. `-b` avoids kernel calls that can
    /// block on a stuck mount, `-w` drops warnings, and `+c 0` keeps command names
    /// untruncated so the busy-process filter can match names like `mds_stores`.
    public func openFilesPlan(mountPoint: String) -> CommandPlan {
        CommandPlan(executable: "/usr/sbin/lsof", arguments: ["-w", "-b", "+c", "0", "-F", "pc", mountPoint])
    }

    public static func isOurFUSETMount(fileSystem: String, source: String) -> Bool {
        fileSystem == "nfs" && source.hasPrefix("fuse-t:/")
    }

    /// `volumeName` becomes `-o volname=`, so the mount is labeled with the disk's actual name
    /// instead of ntfs-3g/FUSE-T's fallback (the mount point's last path component) — see the
    /// doc comment on `NTFSHelperRequest.volumeName` for why that fallback isn't safe to rely on.
    /// `ntfs-3g`'s `-o volname` value is passed through to the FUSE/NFS-loopback layer as-is; it
    /// isn't shell-interpreted, so no escaping is needed here (matches how `devicePath` and
    /// `mountPoint` are already passed as separate `CommandPlan` arguments, not through a shell).
    ///
    /// A hibernated volume is left read-only; no option here may delete its
    /// Windows session state to force a read-write mount.
    public func mountReadWritePlan(devicePath: String, mountPoint: String, volumeName: String?) -> CommandPlan {
        var arguments = [devicePath, mountPoint, "-olocal", "-oallow_other", "-oauto_xattr", "-onosuid", "-onoexec"]
        // libfuse's `-o` parser splits on commas to separate multiple options within one `-o`
        // argument, with no escape syntax — a comma inside the value itself would be misread as
        // the start of a new (bogus) option. This argument is passed as its own argv element
        // (not through a shell), so nothing else needs escaping; only the comma is unsafe here.
        if let volumeName, !volumeName.isEmpty {
            let sanitized = volumeName.replacingOccurrences(of: ",", with: "_")
            arguments.append("-ovolname=\(sanitized)")
        }
        return CommandPlan(executable: ntfs3gPath, arguments: arguments)
    }
}
