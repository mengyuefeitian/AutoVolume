import Foundation
import Darwin

/// Decides whether a recorded NTFS volume is still our live read-write mount, for both
/// backends. One shared answer keeps the duplicate-mount fallback, interception and quit
/// paths from disagreeing about which mounts are ours.
public enum NTFSLiveReadWriteMounts {
    public typealias MountEntry = (fileSystem: String, source: String, ownerUID: uid_t)

    public static func isLive(
        _ volume: NTFSVolume,
        mountEntry: (String) -> MountEntry? = NTFSLiveReadWriteMounts.systemMountEntry
    ) -> Bool {
        guard let entry = mountEntry(volume.mountPoint) else { return false }
        // Records saved before local FSKit support have no backend; those used FUSE-T.
        switch volume.backend ?? .fuseT {
        case .macFUSELocal:
            return entry.fileSystem == "macfuse" && entry.ownerUID == getuid() &&
                (volume.mountSource == nil || entry.source == volume.mountSource)
        case .fuseT:
            return NTFSMountPlanner.isOurFUSETMount(fileSystem: entry.fileSystem, source: entry.source)
        }
    }

    public static func systemMountEntry(_ path: String) -> MountEntry? {
        guard let mounted = NTFSLocalMountRunner.mountEntry(at: path) else { return nil }
        let fileSystem = withUnsafeBytes(of: mounted.f_fstypename) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        let source = withUnsafeBytes(of: mounted.f_mntfromname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        return (fileSystem, source, mounted.f_owner)
    }

    public static func current(store: NTFSMountedVolumesStore = NTFSMountedVolumesStore()) -> [NTFSVolume] {
        ((try? store.load()) ?? []).filter { isLive($0) }
    }
}
