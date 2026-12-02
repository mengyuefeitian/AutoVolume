import Foundation

/// Chooses the `/Volumes/<name>` folder for a disk we mount ourselves, before the
/// system has created its own mount point. Avoids collisions with existing entries.
public enum NTFSMountPointChooser {
    private static let maxNumberedSuffix = 99

    public static func mountPoint(volumeName: String, bsdName: String, isTaken: (String) -> Bool) -> String {
        let name = sanitizedName(volumeName) ?? bsdName
        let base = "/Volumes/\(name)"
        if !isTaken(base) { return base }
        for suffix in 1...maxNumberedSuffix {
            let candidate = "\(base) \(suffix)"
            if !isTaken(candidate) { return candidate }
        }
        return "\(base) \(bsdName)"
    }

    private static func sanitizedName(_ volumeName: String) -> String? {
        let trimmed = volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
        // Per scalar, so "\r\n" (one Character) is caught too. Controls and newlines would otherwise
        // end up in a folder name and in log lines; format characters such as emoji joiners are kept.
        var replaced = String.UnicodeScalarView()
        for scalar in trimmed.unicodeScalars {
            let isUnsafe = scalar == "/" || scalar == ":"
                || scalar.properties.generalCategory == .control
                || CharacterSet.newlines.contains(scalar)
            replaced.append(isUnsafe ? "_" : scalar)
        }
        let withoutLeadingDots = String(String(replaced).drop(while: { $0 == "." }))
        return withoutLeadingDots.isEmpty ? nil : withoutLeadingDots
    }
}
