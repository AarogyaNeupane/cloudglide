import Foundation

/// Accept only production releases for the signed Apple Silicon application.
public struct ReleaseUpdate: Sendable {
    public static let automaticPreference = "automaticallyInstallStableReleases"
    public static let latestURL = URL(string: "https://api.github.com/repos/zqkra/cloudglide/releases/latest")!
    public let version: String
    public let imageURL: URL
    public let checksumURL: URL?
    public let digest: String?
    public let byteCount: Int

    public enum Failure: Error, LocalizedError {
        case badMetadata, missingAsset, verification, install
        public var errorDescription: String? {
            switch self {
            case .badMetadata: "Could not read the release information from GitHub."
            case .missingAsset: "The signed Mac download is not available yet. Try again later."
            case .verification: "Cloudglide could not verify this update. The download was discarded."
            case .install: "Cloudglide could not install this update. Check permissions and free space."
            }
        }
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int
            let digest: String?
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    private static func parts(_ text: String) throws -> [Int] {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw Failure.badMetadata }
        return try parts.map {
            guard let n = Int($0), n >= 0, String(n) == $0 else { throw Failure.badMetadata }
            return n
        }
    }

    public static func available(in data: Data, current: String) throws -> Self? {
        guard let info = try? JSONDecoder().decode(Release.self, from: data) else { throw Failure.badMetadata }
        guard !info.draft, !info.prerelease else { return nil }
        let tag = info.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard try parts(current).lexicographicallyPrecedes(parts(version)) else { return nil }
        let name = "Cloudglide-\(version)-macos-arm64.dmg"
        let base = "https://github.com/zqkra/cloudglide/releases/download/\(tag)/"
        func asset(_ filename: String, max: Int) -> Release.Asset? {
            info.assets.first {
                $0.name == filename && $0.browser_download_url == base + filename && (1...max).contains($0.size)
            }
        }
        guard let image = asset(name, max: 256 * 1024 * 1024),
              let url = URL(string: image.browser_download_url) else { throw Failure.missingAsset }
        let checksum = asset(name + ".sha256", max: 4096).flatMap { URL(string: $0.browser_download_url) }
        let hash: String?
        if let digest = image.digest {
            guard digest.hasPrefix("sha256:") else { throw Failure.verification }
            hash = try parseDigest(String(digest.dropFirst(7)))
        } else {
            guard checksum != nil else { throw Failure.missingAsset }
            hash = nil
        }
        return Self(version: version, imageURL: url, checksumURL: checksum, digest: hash, byteCount: image.size)
    }

    public static func parseDigest(_ text: String) throws -> String {
        guard text.utf8.count == 64, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw Failure.verification
        }
        return text.lowercased()
    }
}
