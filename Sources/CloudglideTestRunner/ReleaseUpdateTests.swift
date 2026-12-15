import Foundation
import CloudglideCore

enum ReleaseUpdateTests {
    private enum Failure: Error { case invalidRelease }
    static func runAll() throws {
        let hash = String(repeating: "a1", count: 32)
        func feed(_ tag: String = "v0.10.0", _ repository: String = "zqkra/cloudglide",
                  prerelease: Bool = false, draft: Bool = false, digest: String? = nil,
                  sidecar: Bool = false) throws -> Data {
            let name = "Cloudglide-0.10.0-macos-arm64.dmg"
            let url = "https://github.com/\(repository)/releases/download/\(tag)/\(name)"
            var image: [String: Any] = ["name": name, "browser_download_url": url, "size": 200]
            image["digest"] = digest
            var assets = [image]
            if sidecar {
                assets.append(["name": name + ".sha256", "browser_download_url": url + ".sha256", "size": 128])
            }
            return try JSONSerialization.data(withJSONObject: [
                "tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": assets
            ])
        }
        let valid = try feed(digest: "sha256:" + hash)
        guard try ReleaseUpdate.available(in: valid, current: "0.9.9")?.digest == hash,
              try ReleaseUpdate.available(in: feed(sidecar: true), current: "0.4.0")?.checksumURL != nil,
              try ReleaseUpdate.available(in: valid, current: "0.10.0") == nil,
              try ReleaseUpdate.available(in: valid, current: "1.0.0") == nil,
              try ReleaseUpdate.available(in: feed(prerelease: true), current: "0.1.0") == nil,
              try ReleaseUpdate.available(in: feed(draft: true), current: "0.1.0") == nil else {
            throw Failure.invalidRelease
        }
        for data in try [feed(), feed("v0.10.0-beta"), feed("v0.10.0", "someone/fork", sidecar: true),
                         feed(digest: "sha256:bad", sidecar: true), feed("v1.0.0", sidecar: true)] {
            do {
                _ = try ReleaseUpdate.available(in: data, current: "0.4.0")
                throw Failure.invalidRelease
            } catch is ReleaseUpdate.Failure {}
        }
    }
}
