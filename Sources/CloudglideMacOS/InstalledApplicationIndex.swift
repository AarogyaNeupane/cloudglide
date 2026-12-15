import Foundation
import Darwin
import CloudglideCore

/// A local, in-memory index. No app inventory is sent to a model.
public actor InstalledApplicationIndex {
    public static let shared = InstalledApplicationIndex(roots: [
        "/System/Applications",
        "/System/Applications/Utilities",
        "/System/Cryptexes/App/System/Applications",
        "/Applications",
        "/Applications/Utilities",
        NSHomeDirectory() + "/Applications",
        "/System/Library/CoreServices",
        "/System/Library/CoreServices/Applications"
    ].map { URL(fileURLWithPath: $0, isDirectory: true) })

    public struct Application: Hashable, Sendable {
        public let url: URL
        public let bundleID: String
    }

    private struct FileStamp: Equatable, Sendable {
        let seconds: Int
        let nanoseconds: Int
    }

    private struct RootEntry: Sendable {
        let stamp: FileStamp?
        let byName: [String: Set<Application>]
    }

    private struct RefreshSnapshot: Sendable {
        let rootEntries: [RootEntry]
        let byName: [String: Set<Application>]
        let builtAt: ContinuousClock.Instant
    }

    private struct InFlightRefresh {
        let generation: UInt64
        let stamps: [FileStamp?]
        let full: Bool
        let task: Task<RefreshSnapshot, Error>
    }

    private static let refreshTTL: Duration = .seconds(60)
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let excluded = Set(SafetyPolicy().forbiddenBundleIDs.map { $0.lowercased() })
        .union(["dev.cloudglide.desktop", Bundle.main.bundleIdentifier?.lowercased() ?? ""])

    private static let appWrapperRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:(?:la|el|mi|una?|the|my|an?|le|une|mon|ma|die|der|das|eine?|meine?)\s+|l['’]\s*))?(?:app|aplicaci[oó]n|application|anwendung|aplicativo|applicazione)(?:\s+(?:de|of)\s+|\s+d['’]\s*|\s+)"#,
        options: [.caseInsensitive]
    )

    private static let leadingArticleRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:la|el|mi|una?|the|my|an?|le|une|mon|ma|die|der|das|eine?|meine?)\s+|l['’]\s*)"#,
        options: [.caseInsensitive]
    )

    private let roots: [URL]
    private let rootPaths: [String]
    private var rootEntries: [RootEntry] = []
    private var lastBuild: ContinuousClock.Instant?
    private var byName: [String: Set<Application>] = [:]
    private var refreshGeneration: UInt64 = 0
    private var committedGeneration: UInt64 = 0
    private var inFlightRefresh: InFlightRefresh?

    package init(roots: [URL]) {
        self.roots = roots
        self.rootPaths = roots.map(\.path)
    }

    public func warmUp() async {
        try? await refresh()
    }

    public func resolve(_ spokenName: String) async throws -> Application? {
        try Task.checkCancellation()
        guard !spokenName.isEmpty, spokenName.count <= 128,
              spokenName.rangeOfCharacter(from: .controlCharacters) == nil,
              !spokenName.contains(where: { "/\\:".contains($0) }),
              !spokenName.contains("..") else { return nil }
        try await refresh()
        try Task.checkCancellation()

        let name = spokenName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }

        // Try the complete name first. Articles or words like "app" can be part of the real title.
        var candidates: [String] = [name]
        if let withoutWrapper = Self.stripPrefix(Self.appWrapperRegex, from: name) {
            candidates.append(withoutWrapper)
            if let withoutArticle = Self.stripPrefix(Self.leadingArticleRegex, from: withoutWrapper) {
                candidates.append(withoutArticle)
            }
        } else if let withoutArticle = Self.stripPrefix(Self.leadingArticleRegex, from: name) {
            candidates.append(withoutArticle)
        }

        var seenKeys = Set<String>()
        for query in candidates {
            let key = Self.key(query)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            guard let matches = byName[key] else { continue }
            guard matches.count == 1, let match = matches.first,
                  Self.isCurrent(match) else { return nil }
            return match
        }
        return nil
    }

    /// Broader, user-friendly resolution used when an AI model requests an app by common/spoken name
    /// (e.g. "T3 Code" -> "T3 Code (Nightly).app", "Chrome" -> "Google Chrome.app", "VS Code" -> "Visual Studio Code.app").
    /// Preserves strict forbidden-bundle and live on-disk identity checks.
    public func resolveFlexible(_ spokenName: String) async throws -> Application? {
        if let exact = try await resolve(spokenName) {
            return exact
        }
        try Task.checkCancellation()
        guard !spokenName.isEmpty, spokenName.count <= 128,
              spokenName.rangeOfCharacter(from: .controlCharacters) == nil,
              !spokenName.contains(where: { "/\\:".contains($0) }),
              !spokenName.contains("..") else { return nil }
        try await refresh()
        try Task.checkCancellation()

        var raw = spokenName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let withoutWrapper = Self.stripPrefix(Self.appWrapperRegex, from: raw) {
            raw = withoutWrapper
        }
        if let withoutArticle = Self.stripPrefix(Self.leadingArticleRegex, from: raw) {
            raw = withoutArticle
        }
        // Normalize common Spanish/English spoken app abbreviations & phonetic STT forms
        let normalizedSpoken = Self.normalizeSpokenAppAliases(raw)
        if normalizedSpoken != raw, let exactAlias = try await resolve(normalizedSpoken) {
            return exactAlias
        }

        let queryKey = Self.key(normalizedSpoken)
        guard queryKey.count >= 2 else { return nil }

        // 1. Exact match after stripping parenthesized channel suffixes such as "(Nightly)", "(Beta)", "(Canary)"
        var parenMatches = Set<Application>()
        for (indexedKey, apps) in byName {
            if let openParen = indexedKey.firstIndex(of: "("),
               indexedKey.hasSuffix(")") {
                let stripped = String(indexedKey[..<openParen])
                if stripped == queryKey {
                    for app in apps where Self.isCurrent(app) {
                        parenMatches.insert(app)
                    }
                }
            }
        }
        if parenMatches.count == 1, let only = parenMatches.first {
            return only
        }

        // 2. Unique whole-word / token-sequence match against bundle filenames (e.g. "Chrome" -> "Google Chrome", "T3 Code" -> "T3 Code (Nightly)")
        let queryTokens = Self.normalizedTokens(normalizedSpoken)
        guard !queryTokens.isEmpty else { return nil }

        var allApps = Set<Application>()
        for apps in byName.values {
            for app in apps { allApps.insert(app) }
        }

        var tokenMatches = Set<Application>()
        var prefixMatches = Set<Application>()
        for app in allApps {
            let fileBase = app.url.deletingPathExtension().lastPathComponent
            let baseTokens = Self.normalizedTokens(fileBase)
            guard !baseTokens.isEmpty else { continue }
            // Check contiguous token subsequence (e.g. ["t3", "code"] in ["t3", "code", "nightly"], or ["chrome"] in ["google", "chrome"])
            if Self.containsContiguousTokens(baseTokens, subsequence: queryTokens) {
                if Self.isCurrent(app) {
                    tokenMatches.insert(app)
                }
            } else if queryKey.count >= 4 {
                let baseKey = Self.key(fileBase)
                if baseKey.hasPrefix(queryKey) && Self.isCurrent(app) {
                    prefixMatches.insert(app)
                }
            }
        }
        if tokenMatches.count == 1, let only = tokenMatches.first {
            return only
        }
        if tokenMatches.isEmpty, prefixMatches.count == 1, let only = prefixMatches.first {
            return only
        }
        return nil
    }

    private static func normalizeSpokenAppAliases(_ name: String) -> String {
        let lower = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: posixLocale)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch lower {
        case "vs code", "vscode", "code":
            return "Visual Studio Code"
        case "te tres code", "t tres code", "t tres", "te tres", "t3code":
            return "T3 Code"
        case "ajustes", "configuracion", "preferencias", "settings", "system preferences":
            return "System Settings"
        case "chrome":
            return "Google Chrome"
        default:
            return name
        }
    }

    private static func normalizedTokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posixLocale)
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func containsContiguousTokens(_ haystack: [String], subsequence needle: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        for start in 0...(haystack.count - needle.count) {
            if Array(haystack[start..<(start + needle.count)]) == needle {
                return true
            }
        }
        return false
    }

    /// Re-read identity from disk instead of trusting Foundation's cached Bundle.
    static func isCurrent(_ app: Application) -> Bool {
        guard !excluded.contains(app.bundleID.lowercased()),
              let info = identity(at: app.url) else { return false }
        return info["CFBundleIdentifier"] as? String == app.bundleID
    }

    private static func stripPrefix(_ regex: NSRegularExpression, from text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.range.location == 0,
              match.range.length > 0,
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        let rest = String(text[swiftRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    private static func key(_ name: String) -> String {
        let folded = name.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: posixLocale
        )
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .format {
                continue
            }
            switch scalar.value {
            case 0x2018, 0x2019:
                scalars.append("'")
            case 0x2010, 0x2011, 0x2012, 0x2013:
                scalars.append("-")
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func plistFlag(_ value: Any?) -> Bool {
        switch value {
        case let flag as Bool:
            return flag
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes": return true
            default: return false
            }
        default:
            return false
        }
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0 else { return false }
            return (st.st_mode & S_IFMT) == S_IFDIR
        }
    }

    private static func fileStamp(for path: String) -> FileStamp? {
        var st = Darwin.stat()
        let status: Int32 = stat(path, &st)
        guard status == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return FileStamp(seconds: st.st_mtimespec.tv_sec, nanoseconds: st.st_mtimespec.tv_nsec)
    }

    private static func readRegularFileData(at url: URL, maxBytes: Int = 2_000_000) -> Data? {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= off_t(maxBytes) else {
            return nil
        }
        let length = Int(st.st_size)
        if length == 0 { return Data() }

        var data = Data(count: length)
        let readComplete = data.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            var total = 0
            while total < length {
                let n = Darwin.read(fd, base.advanced(by: total), length - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return total == length
        }
        return readComplete ? data : nil
    }

    private static func plist(_ url: URL) -> [String: Any]? {
        guard let data = readRegularFileData(at: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    private static func isCoreServicesRoot(_ directory: URL) -> Bool {
        directory.standardizedFileURL.lastPathComponent == "CoreServices"
    }

    private static func isCoreServicesApplicationsRoot(_ directory: URL) -> Bool {
        let standardized = directory.standardizedFileURL
        return standardized.lastPathComponent == "Applications"
            && standardized.deletingLastPathComponent().lastPathComponent == "CoreServices"
    }

    private static func identity(at url: URL) -> [String: Any]? {
        guard url.pathExtension.lowercased() == "app",
              isRealDirectory(url) else { return nil }

        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        guard isRealDirectory(contents),
              let info = plist(contents.appendingPathComponent("Info.plist", isDirectory: false)),
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
              !excluded.contains(id.lowercased()),
              !plistFlag(info["LSBackgroundOnly"]) else { return nil }

        let packageType = info["CFBundlePackageType"] as? String
        let parent = url.deletingLastPathComponent()

        if isCoreServicesRoot(parent) {
            // CoreServices holds internal system helpers; only its native file manager (FNDR) is launchable.
            guard packageType == "FNDR", !plistFlag(info["LSUIElement"]) else { return nil }
        } else if isCoreServicesApplicationsRoot(parent) {
            guard packageType == "APPL", !plistFlag(info["LSUIElement"]) else { return nil }
        } else {
            guard packageType == "APPL" || packageType == "FNDR" else { return nil }
        }
        return info
    }

    private static func scanBundle(at url: URL) -> (app: Application, keys: [String])? {
        guard let info = identity(at: url),
              let id = info["CFBundleIdentifier"] as? String else { return nil }

        let app = Application(url: url, bundleID: id)
        var rawNames = Set<String>()
        rawNames.reserveCapacity(16)

        func add(_ name: String?) {
            guard let name, !name.isEmpty, name.count <= 128 else { return }
            rawNames.insert(name)
        }
        func addNames(_ entries: [String: Any]) {
            add(entries["CFBundleName"] as? String)
            add(entries["CFBundleDisplayName"] as? String)
        }

        add(url.deletingPathExtension().lastPathComponent)
        addNames(info)

        let resources = url.appendingPathComponent("Contents/Resources", isDirectory: true)
        if isRealDirectory(resources) {
            let loctable = resources.appendingPathComponent("InfoPlist.loctable", isDirectory: false)
            if let table = plist(loctable) {
                for case let entries as [String: Any] in table.values {
                    addNames(entries)
                }
            } else if let folders = try? FileManager.default.contentsOfDirectory(
                at: resources,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                var count = 0
                for folder in folders where folder.pathExtension == "lproj" {
                    guard count < 128 else { break }
                    count += 1
                    guard isRealDirectory(folder) else { continue }
                    if let strings = plist(folder.appendingPathComponent("InfoPlist.strings", isDirectory: false)) {
                        addNames(strings)
                    }
                }
            }
        }

        var keys = Set<String>()
        keys.reserveCapacity(rawNames.count)
        for name in rawNames {
            let folded = key(name)
            if !folded.isEmpty {
                keys.insert(folded)
            }
        }
        guard !keys.isEmpty else { return nil }
        return (app, Array(keys))
    }

    private nonisolated static func buildSnapshot(
        roots: [URL],
        stamps: [FileStamp?],
        existingEntries: [RootEntry],
        indicesToScan: [Int]
    ) async throws -> RefreshSnapshot {
        try Task.checkCancellation()

        var nextEntries: [RootEntry] = existingEntries.count == roots.count
            ? existingEntries
            : Array(repeating: RootEntry(stamp: nil, byName: [:]), count: roots.count)

        var candidates: [(rootIndex: Int, url: URL)] = []
        for index in indicesToScan {
            try Task.checkCancellation()
            nextEntries[index] = RootEntry(stamp: stamps[index], byName: [:])
            guard stamps[index] != nil else { continue }
            let root = roots[index]
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.pathExtension.lowercased() == "app" {
                if isRealDirectory(url) {
                    candidates.append((index, url))
                }
            }
        }

        var perRootMaps: [Int: [String: Set<Application>]] = [:]
        for index in indicesToScan {
            perRootMaps[index] = [:]
        }

        if candidates.count <= 16 {
            for candidate in candidates {
                try Task.checkCancellation()
                guard let scanned = scanBundle(at: candidate.url) else { continue }
                for key in scanned.keys {
                    perRootMaps[candidate.rootIndex, default: [:]][key, default: []].insert(scanned.app)
                }
            }
        } else {
            let workerCount = min(candidates.count, max(ProcessInfo.processInfo.activeProcessorCount, 4))
            let chunkSize = (candidates.count + workerCount - 1) / workerCount
            let batches: [[(rootIndex: Int, url: URL)]] = stride(from: 0, to: candidates.count, by: chunkSize).map { start in
                Array(candidates[start..<min(start + chunkSize, candidates.count)])
            }

            try await withThrowingTaskGroup(of: [(Int, Application, [String])].self) { group in
                for batch in batches {
                    group.addTask {
                        var results: [(Int, Application, [String])] = []
                        results.reserveCapacity(batch.count)
                        for candidate in batch {
                            try Task.checkCancellation()
                            if let scanned = scanBundle(at: candidate.url) {
                                results.append((candidate.rootIndex, scanned.app, scanned.keys))
                            }
                        }
                        return results
                    }
                }
                for try await batchResults in group {
                    try Task.checkCancellation()
                    for (rootIndex, app, keys) in batchResults {
                        for key in keys {
                            perRootMaps[rootIndex, default: [:]][key, default: []].insert(app)
                        }
                    }
                }
            }
        }

        for index in indicesToScan {
            nextEntries[index] = RootEntry(stamp: stamps[index], byName: perRootMaps[index] ?? [:])
        }

        var merged: [String: Set<Application>] = [:]
        for entry in nextEntries {
            for (key, apps) in entry.byName {
                merged[key, default: []].formUnion(apps)
            }
        }
        try Task.checkCancellation()
        return RefreshSnapshot(rootEntries: nextEntries, byName: merged, builtAt: .now)
    }

    private func refresh() async throws {
        try Task.checkCancellation()
        let stamps = rootPaths.map(Self.fileStamp(for:))
        let expired = lastBuild.map { $0.duration(to: .now) >= Self.refreshTTL } ?? true
        if !expired,
           rootEntries.count == roots.count,
           zip(rootEntries, stamps).allSatisfy({ $0.stamp == $1 }) {
            return
        }

        if let existing = inFlightRefresh,
           existing.stamps == stamps,
           (!expired || existing.full) {
            let snapshot = try await existing.task.value
            try Task.checkCancellation()
            commit(snapshot, generation: existing.generation)
            return
        }

        let fullScan = expired || rootEntries.count != roots.count
        let indicesToScan: [Int] = if fullScan {
            Array(roots.indices)
        } else {
            roots.indices.filter { rootEntries[$0].stamp != stamps[$0] }
        }

        refreshGeneration &+= 1
        let generation = refreshGeneration
        let rootsCopy = roots
        let entriesCopy = rootEntries
        let task = Task<RefreshSnapshot, Error> {
            try await Self.buildSnapshot(
                roots: rootsCopy,
                stamps: stamps,
                existingEntries: entriesCopy,
                indicesToScan: indicesToScan
            )
        }
        inFlightRefresh = InFlightRefresh(generation: generation, stamps: stamps, full: fullScan, task: task)

        do {
            let snapshot = try await task.value
            if inFlightRefresh?.generation == generation {
                inFlightRefresh = nil
            }
            commit(snapshot, generation: generation)
            try Task.checkCancellation()
        } catch {
            if inFlightRefresh?.generation == generation {
                inFlightRefresh = nil
            }
            throw error
        }
    }

    private func commit(_ snapshot: RefreshSnapshot, generation: UInt64) {
        guard generation > committedGeneration else { return }
        committedGeneration = generation
        rootEntries = snapshot.rootEntries
        byName = snapshot.byName
        lastBuild = snapshot.builtAt
    }
}
