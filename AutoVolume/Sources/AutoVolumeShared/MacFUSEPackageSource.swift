import Foundation
import CryptoKit

/// Pin the vendor's official installer image. Change the version and digest
/// together after verifying the digest against the release's checksum file.
public enum MacFUSEPackageSource {
    public static let version = "5.5.0"
    public static let url = URL(string: "https://github.com/macfuse/macfuse/releases/download/macfuse-5.5.0/macfuse-5.5.0.dmg")!
    public static let sha256 = "92c21ef2db4199bcf5bddc8e6efb57b23ecb9715f74ab38cba2c77ab226d3830"
    public static let packageSHA256 = "5acf9e30bab227707de8d15eb28472a0cc9ed45709846b3e067d283294dc7f9e"

    public static func isValid(_ data: Data) -> Bool {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined() == sha256
    }
}
