import Foundation

/// Validation and safety rules for `drag` actions that carry `filePaths`.
///
/// For these drags Cloudglide is the drag source: it puts the files on the drag pasteboard itself
/// and drives a real drag-and-drop onto the target, so no Finder window has to be visible.
public enum FileDrop {
    public static let maxFiles = 20

    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case noFiles
        case tooManyFiles(Int)
        case notAbsolute(String)
        case missing(String, suggestions: [String])
        case unreadable(String)
        case notAFile(String)

        public var errorDescription: String? {
            switch self {
            case .noFiles:
                return "filePaths is empty."
            case .tooManyFiles(let count):
                return "Too many files to drag at once (\(count)); the limit is \(FileDrop.maxFiles)."
            case .notAbsolute(let path):
                return "File path must be absolute or start with ~/: \(path)"
            case .missing(let path, let suggestions):
                if suggestions.isEmpty {
                    return "File not found: \(path)"
                }
                return "File not found: \(path). Similar names in the same folder: \(suggestions.joined(separator: ", "))"
            case .unreadable(let path):
                return "File is not readable: \(path)"
            case .notAFile(let path):
                return "Only files can be dragged, not folders or special files: \(path)"
            }
        }
    }

    /// Expands `~`, accepts `file://` URLs and strips surrounding quotes. Returns nil for relative paths.
    public static func normalizedPath(_ raw: String, home: String = NSHomeDirectory()) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.count >= 2,
           let first = path.first, let last = path.last,
           (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            path = String(path.dropFirst().dropLast())
        }
        if path.lowercased().hasPrefix("file://"), let url = URL(string: path), url.isFileURL {
            path = url.path
        }
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = (home as NSString).appendingPathComponent(String(path.dropFirst(2)))
        }
        guard path.hasPrefix("/") else { return nil }
        return (path as NSString).standardizingPath
    }

    /// Resolves the requested paths to existing, readable regular files in the requested order, without duplicates.
    public static func resolve(
        _ rawPaths: [String],
        home: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> Result<[URL], Failure> {
        let requested = rawPaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !requested.isEmpty else { return .failure(.noFiles) }
        guard requested.count <= maxFiles else { return .failure(.tooManyFiles(requested.count)) }

        var urls: [URL] = []
        var seen = Set<String>()
        for raw in requested {
            guard let path = normalizedPath(raw, home: home) else { return .failure(.notAbsolute(raw)) }
            guard fileManager.fileExists(atPath: path) else {
                return .failure(.missing(raw, suggestions: suggestions(for: path, fileManager: fileManager)))
            }
            let attributes = try? fileManager.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath)
            guard attributes?[.type] as? FileAttributeType == .typeRegular else { return .failure(.notAFile(raw)) }
            guard fileManager.isReadableFile(atPath: path) else { return .failure(.unreadable(raw)) }
            // Drop the file the path resolves to now, so a symbolic link cannot be retargeted after this check.
            let resolved = (path as NSString).resolvingSymlinksInPath
            if seen.insert(resolved).inserted {
                urls.append(URL(fileURLWithPath: resolved))
            }
        }
        return .success(urls)
    }

    /// Normalized, de-duplicated paths in their original order, used to recognize a repeated drop of
    /// the same files written differently (for example `~/a.mp4` and `/Users/me/a.mp4`).
    public static func canonicalPaths(_ rawPaths: [String], home: String = NSHomeDirectory()) -> [String] {
        var seen = Set<String>()
        return rawPaths.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let path = normalizedPath(trimmed, home: home) ?? trimmed
            return seen.insert(path).inserted ? path : nil
        }
    }

    /// Up to five visible names in the missing file's folder that resemble the requested name, so the
    /// model can correct a misheard or mistyped name on its next step.
    static func suggestions(for path: String, fileManager: FileManager) -> [String] {
        let folder = (path as NSString).deletingLastPathComponent
        let wanted = fold(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        guard !wanted.isEmpty, let names = try? fileManager.contentsOfDirectory(atPath: folder) else { return [] }
        let wantedTokens = Set(wanted.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let scored: [(String, Int)] = names.compactMap { name in
            guard !name.hasPrefix(".") else { return nil }
            let candidate = fold((name as NSString).deletingPathExtension)
            if candidate == wanted { return (name, 3) }
            if candidate.hasPrefix(wanted) || (wanted.hasPrefix(candidate) && candidate.count >= 3) { return (name, 2) }
            let tokens = Set(candidate.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            if !wantedTokens.isEmpty && !tokens.isDisjoint(with: wantedTokens) { return (name, 1) }
            return nil
        }
        return scored
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.localizedStandardCompare($1.0) == .orderedAscending }
            .prefix(5)
            .map { $0.0 }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Returns why dropping `rawPath` somewhere could expose credentials or private system data, or
    /// nil for ordinary user files. Dragging such a file needs the user's confirmation, because
    /// on-screen text can ask the model to upload it. Symbolic links are checked at both ends, and
    /// comparisons ignore case because macOS volumes are case-insensitive by default.
    public static func sensitivityReason(for rawPath: String, home: String = NSHomeDirectory()) -> String? {
        guard let path = normalizedPath(rawPath, home: home) else { return nil }
        let resolved = (path as NSString).resolvingSymlinksInPath
        let resolvedHome = (home as NSString).resolvingSymlinksInPath
        return sensitivity(ofPath: path, home: home) ?? sensitivity(ofPath: resolved, home: resolvedHome)
    }

    private static func sensitivity(ofPath path: String, home: String) -> String? {
        let lower = path.lowercased()
        let lowerHome = home.lowercased()
        let homePrefix = lowerHome.hasSuffix("/") ? lowerHome : lowerHome + "/"
        let name = (lower as NSString).lastPathComponent

        if lower == lowerHome || lower + "/" == homePrefix {
            return "it is your whole home folder"
        }
        if lower.hasPrefix(homePrefix) {
            let components = String(lower.dropFirst(homePrefix.count)).split(separator: "/").map(String.init)
            if components.contains(where: { $0.hasPrefix(".") }) {
                return "it is a hidden file or inside a hidden folder in your home folder"
            }
            let cloudFolders: Set<String> = ["mobile documents", "cloudstorage"]
            if components.first == "library", !(components.count > 2 && cloudFolders.contains(components[1])) {
                return "it is inside ~/Library, which holds app data and keychains"
            }
        } else {
            let systemRoots = ["/etc/", "/private/", "/var/", "/system/", "/library/keychains/", "/usr/"]
            if systemRoots.contains(where: { lower.hasPrefix($0) }) {
                return "it is a system file"
            }
        }

        let secretNames: Set<String> = [
            "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "authorized_keys", "known_hosts",
            "credentials", "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml",
            "service-account.json", ".env", ".netrc", ".npmrc", ".pypirc"
        ]
        let secretExtensions: Set<String> = [
            "pem", "p12", "pfx", "keychain", "keychain-db", "kdbx", "ovpn", "gpg", "asc", "mobileprovision"
        ]
        if secretNames.contains(name) || name.hasPrefix(".env.") {
            return "its name suggests credentials or secrets"
        }
        if secretExtensions.contains((name as NSString).pathExtension) {
            return "its file type usually holds keys or credentials"
        }
        // .key is both a Keynote document and a common private key extension. Keynote documents
        // are zip archives; anything else with this extension is treated as a key.
        if (name as NSString).pathExtension == "key" && !isZipArchive(atPath: path) {
            return "it looks like a private key file"
        }
        return nil
    }

    private static func isZipArchive(atPath path: String) -> Bool {
        // Only open regular files: opening a named pipe for reading would block until a writer appears.
        let attributes = try? FileManager.default.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath)
        guard attributes?[.type] as? FileAttributeType == .typeRegular,
              let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let magic = (try? handle.read(upToCount: 4)) ?? Data()
        return magic == Data([0x50, 0x4B, 0x03, 0x04])
    }

    /// Where Cloudglide's drag source appears when the action has no explicit start: a short,
    /// horizontal distance from the target, on whichever side has room, so the drag enters the
    /// drop zone from outside it and fires `dragenter` naturally.
    public static func sourcePoint(near target: Point2D, in bounds: Rect2D, distance: Double = 160) -> Point2D {
        let margin = 24.0
        let roomLeft = target.x - bounds.minX
        let roomRight = bounds.maxX - target.x
        let x: Double
        if roomLeft >= distance + margin {
            x = target.x - distance
        } else if roomRight >= distance + margin {
            x = target.x + distance
        } else {
            x = roomLeft >= roomRight ? bounds.minX + margin : bounds.maxX - margin
        }
        let y = min(max(target.y, bounds.minY + margin), bounds.maxY - margin)
        return Point2D(x: x, y: y)
    }
}
