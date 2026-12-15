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
        let byParenStrippedName: [String: Set<Application>]
        let byTokenSubsequence: [String: Set<Application>]
        let byBaseKeyPrefix: [String: Set<Application>]
        let baseKeyByApp: [Application: String]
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
    private static let tokenSeparator = "\u{1F}"
    private static let prefixLengths = 4...32
    private static let excluded = Set(SafetyPolicy().forbiddenBundleIDs.map { $0.lowercased() })
        .union(["dev.cloudglide.desktop", Bundle.main.bundleIdentifier?.lowercased() ?? ""])

    private static let spokenAliases: [String: String] = [
        "vs code": "Visual Studio Code",
        "vscode": "Visual Studio Code",
        "code": "Visual Studio Code",
        "te tres code": "T3 Code",
        "t tres code": "T3 Code",
        "t tres": "T3 Code",
        "te tres": "T3 Code",
        "t3code": "T3 Code",
        "ajustes": "System Settings",
        "configuracion": "System Settings",
        "preferencias": "System Settings",
        "settings": "System Settings",
        "system preferences": "System Settings",
        "chrome": "Google Chrome"
    ]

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
    private var byParenStrippedName: [String: Set<Application>] = [:]
    private var byTokenSubsequence: [String: Set<Application>] = [:]
    private var byBaseKeyPrefix: [String: Set<Application>] = [:]
    private var baseKeyByApp: [Application: String] = [:]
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

    private static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && !name.contains(where: { "/\\:".contains($0) })
            && !name.contains("..")
    }

    public func resolve(_ spokenName: String) async throws -> Application? {
        try Task.checkCancellation()
        guard Self.isValidName(spokenName) else { return nil }
        try await refresh()
        try Task.checkCancellation()
        guard let matches = resolveLoaded(spokenName), matches.count == 1,
              let match = matches.first, Self.isCurrent(match) else { return nil }
        return match
    }

    /// Return the first exact candidate set, preserving the precedence of the complete title.
    private func resolveLoaded(_ spokenName: String) -> Set<Application>? {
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
            if let matches = byName[key] { return matches }
        }
        return nil
    }

    /// Only an empty result permits a broader search.
    private enum CurrentMatch {
        case none
        case unique(Application)
        case ambiguous

        var application: Application? {
            guard case .unique(let app) = self else { return nil }
            return app
        }
    }

    private static func currentMatch(
        _ candidates: Set<Application>?,
        where include: (Application) -> Bool = { _ in true }
    ) throws -> CurrentMatch {
        guard let candidates else { return .none }
        var result = CurrentMatch.none
        for app in candidates {
            try Task.checkCancellation()
            guard include(app), isCurrent(app) else { continue }
            guard case .none = result else { return .ambiguous }
            result = .unique(app)
        }
        return result
    }

    /// Broader, user-friendly resolution used when an AI model requests an app by common/spoken name
    /// (e.g. "T3 Code" -> "T3 Code (Nightly).app", "Chrome" -> "Google Chrome.app", "VS Code" -> "Visual Studio Code.app").
    /// Preserves strict forbidden-bundle and live on-disk identity checks.
    public func resolveFlexible(_ spokenName: String) async throws -> Application? {
        try Task.checkCancellation()
        guard Self.isValidName(spokenName) else { return nil }
        try await refresh()
        try Task.checkCancellation()

        let exact = try Self.currentMatch(resolveLoaded(spokenName))
        guard case .none = exact else { return exact.application }

        var raw = spokenName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let withoutWrapper = Self.stripPrefix(Self.appWrapperRegex, from: raw) {
            raw = withoutWrapper
        }
        if let withoutArticle = Self.stripPrefix(Self.leadingArticleRegex, from: raw) {
            raw = withoutArticle
        }
        // Normalize common Spanish/English spoken app abbreviations & phonetic STT forms
        let normalizedSpoken = Self.normalizeSpokenAppAliases(raw)
        if normalizedSpoken != raw {
            let alias = try Self.currentMatch(resolveLoaded(normalizedSpoken))
            guard case .none = alias else { return alias.application }
        }

        let queryKey = Self.key(normalizedSpoken)
        let queryLength = queryKey.count
        guard queryLength >= 2 else { return nil }

        let channel = try Self.currentMatch(byParenStrippedName[queryKey])
        guard case .none = channel else { return channel.application }

        let queryTokens = Self.normalizedTokens(normalizedSpoken)
        guard !queryTokens.isEmpty else { return nil }
        let tokenKey = queryTokens.joined(separator: Self.tokenSeparator)
        let token = try Self.currentMatch(byTokenSubsequence[tokenKey])
        guard case .none = token else { return token.application }

        guard queryLength >= Self.prefixLengths.lowerBound else { return nil }
        let limit = Self.prefixLengths.upperBound
        let prefix = queryLength <= limit ? queryKey : String(queryKey.prefix(limit))
        let match = try Self.currentMatch(byBaseKeyPrefix[prefix]) { app in
            queryLength <= limit || baseKeyByApp[app]?.hasPrefix(queryKey) == true
        }
        return match.application
    }

    private static func normalizeSpokenAppAliases(_ name: String) -> String {
        let lower = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: posixLocale)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return spokenAliases[lower] ?? name
    }

    private static func normalizedTokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posixLocale)
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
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

    package static func normalizedKey(_ name: String) -> String {
        key(name)
    }

    private static func key(_ name: String) -> String {
        // On printable ASCII the POSIX fold only lowercases A-Z, and only space is discarded.
        var bytes: [UInt8] = []
        bytes.reserveCapacity(name.utf8.count)
        for byte in name.utf8 {
            switch byte {
            case 0x20: continue
            case 0x41...0x5A: bytes.append(byte + 0x20)
            case 0x21...0x7E: bytes.append(byte)
            default: return foldedKey(name)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func foldedKey(_ name: String) -> String {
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

        var byParenStrippedName: [String: Set<Application>] = [:]
        var byTokenSubsequence: [String: Set<Application>] = [:]
        var byBaseKeyPrefix: [String: Set<Application>] = [:]
        var baseKeyByApp: [Application: String] = [:]
        for (indexedKey, apps) in merged {
            try Task.checkCancellation()
            if indexedKey.hasSuffix(")"), let openParen = indexedKey.firstIndex(of: "(") {
                let stripped = String(indexedKey[..<openParen])
                byParenStrippedName[stripped, default: []].formUnion(apps)
            }

            // Localized titles can name the same app. Index its filename only once.
            for app in apps where baseKeyByApp[app] == nil {
                try Task.checkCancellation()
                let fileBase = app.url.deletingPathExtension().lastPathComponent
                let baseKey = key(fileBase)
                baseKeyByApp[app] = baseKey

                let tokens = normalizedTokens(fileBase)
                for start in tokens.indices {
                    var sequence = ""
                    for token in tokens[start...] {
                        if !sequence.isEmpty { sequence += tokenSeparator }
                        sequence += token
                        byTokenSubsequence[sequence, default: []].insert(app)
                    }
                }

                let longest = min(baseKey.count, prefixLengths.upperBound)
                guard longest >= prefixLengths.lowerBound else { continue }
                for length in prefixLengths.lowerBound...longest {
                    let prefix = String(baseKey.prefix(length))
                    byBaseKeyPrefix[prefix, default: []].insert(app)
                }
            }
        }
        try Task.checkCancellation()
        return RefreshSnapshot(
            rootEntries: nextEntries,
            byName: merged,
            byParenStrippedName: byParenStrippedName,
            byTokenSubsequence: byTokenSubsequence,
            byBaseKeyPrefix: byBaseKeyPrefix,
            baseKeyByApp: baseKeyByApp,
            builtAt: .now
        )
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
        byParenStrippedName = snapshot.byParenStrippedName
        byTokenSubsequence = snapshot.byTokenSubsequence
        byBaseKeyPrefix = snapshot.byBaseKeyPrefix
        baseKeyByApp = snapshot.baseKeyByApp
        lastBuild = snapshot.builtAt
    }
}
