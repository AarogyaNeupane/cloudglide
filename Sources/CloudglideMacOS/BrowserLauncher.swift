import Foundation
import AppKit
import CoreGraphics
import UniformTypeIdentifiers
import CloudglideCore

public enum BrowserLaunchError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    case noBrowserAvailable
    case launchFailed(browser: String, reason: String)
    case unexpectedApplication(expected: String, actual: String)
    case browserTerminated(browser: String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Could not build a valid YouTube URL."
        case .noBrowserAvailable:
            return "No valid web browser was found on macOS."
        case .launchFailed(let browser, let reason):
            return "Could not open YouTube in \(browser): \(reason)"
        case .unexpectedApplication(let expected, let actual):
            return "macOS opened \"\(actual)\" instead of the selected browser (\"\(expected)\")."
        case .browserTerminated(let browser):
            return "\(browser) closed before finishing launch."
        }
    }
}

public struct BrowserCandidate: Equatable, Sendable {
    public let bundleIdentifier: String
    public let bundleURL: URL
    public let displayName: String
    public let isDefault: Bool

    public init(
        bundleIdentifier: String,
        bundleURL: URL,
        displayName: String,
        isDefault: Bool = false
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.displayName = displayName
        self.isDefault = isDefault
    }
}

public struct RunningBrowserSnapshot: Equatable, Sendable {
    public let processIdentifier: pid_t
    public let bundleIdentifier: String?
    public let bundleURL: URL?
    public let localizedName: String?
    public let isActive: Bool
    public let isHidden: Bool
    public let isRegularActivationPolicy: Bool
    public let isTerminated: Bool
    public let isFinishedLaunching: Bool
    public let launchDate: Date?

    public init(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        bundleURL: URL?,
        localizedName: String?,
        isActive: Bool,
        isHidden: Bool,
        isRegularActivationPolicy: Bool,
        isTerminated: Bool,
        isFinishedLaunching: Bool = true,
        launchDate: Date? = nil
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.localizedName = localizedName
        self.isActive = isActive
        self.isHidden = isHidden
        self.isRegularActivationPolicy = isRegularActivationPolicy
        self.isTerminated = isTerminated
        self.isFinishedLaunching = isFinishedLaunching
        self.launchDate = launchDate
    }
}

public enum BrowserSelectionReason: Equatable, Sendable {
    case activeBrowser
    case recentOpenBrowser
    case systemDefaultBrowser
    case registeredFallbackBrowser
}

public struct BrowserSelection: Equatable, Sendable {
    public let candidate: BrowserCandidate
    public let runningProcessIdentifier: pid_t?
    public let reason: BrowserSelectionReason

    public init(
        candidate: BrowserCandidate,
        runningProcessIdentifier: pid_t?,
        reason: BrowserSelectionReason
    ) {
        self.candidate = candidate
        self.runningProcessIdentifier = runningProcessIdentifier
        self.reason = reason
    }
}

@MainActor
public protocol BrowserLaunchEnvironment {
    var selfBundleIdentifier: String? { get }
    var forbiddenBundleIdentifiers: Set<String> { get }
    func discoverValidBrowsers(for targetURL: URL) -> [BrowserCandidate]
    func runningApplications() -> [RunningBrowserSnapshot]
    func frontmostProcessIdentifier() -> pid_t?
    func onScreenLayerZeroWindowOwnerPIDs() -> [pid_t]
    func allSpacesLayerZeroWindowOwnerPIDs() -> [pid_t]
    func activationOrderByPID() -> [pid_t: UInt64]
    func open(url: URL, withApplicationAt applicationURL: URL) async throws -> RunningBrowserSnapshot
    func runningApplication(processIdentifier: pid_t) -> RunningBrowserSnapshot?
    func activate(processIdentifier: pid_t)
    func recordActivation(processIdentifier: pid_t)
}

@MainActor
private final class BrowserActivationTracker {
    static let shared = BrowserActivationTracker()

    private var sequence: UInt64 = 0
    private var orderByPID: [pid_t: UInt64] = [:]
    private var activateObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    private init() {}

    func startIfNeeded() {
        guard activateObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter

        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.activationPolicy == .regular,
           !frontmost.isTerminated {
            record(processIdentifier: frontmost.processIdentifier)
        }

        activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            let isRegular = app.activationPolicy == .regular
            let isTerminated = app.isTerminated
            MainActor.assumeIsolated {
                guard isRegular, !isTerminated else { return }
                self?.record(processIdentifier: pid)
            }
        }

        terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                _ = self?.orderByPID.removeValue(forKey: pid)
            }
        }
    }

    func record(processIdentifier: pid_t) {
        guard processIdentifier > 0 else { return }
        sequence &+= 1
        orderByPID[processIdentifier] = sequence
    }

    func snapshot() -> [pid_t: UInt64] {
        orderByPID
    }
}

@MainActor
private final class LiveBrowserLaunchEnvironment: BrowserLaunchEnvironment {
    static let shared = LiveBrowserLaunchEnvironment()

    private static let httpsProbeURL = URL(string: "https://example.com")!
    private static let httpProbeURL = URL(string: "http://example.com")!

    var selfBundleIdentifier: String? {
        Bundle.main.bundleIdentifier
    }

    var forbiddenBundleIdentifiers: Set<String> {
        SafetyPolicy().forbiddenBundleIDs
    }

    func discoverValidBrowsers(for targetURL: URL) -> [BrowserCandidate] {
        BrowserActivationTracker.shared.startIfNeeded()

        let workspace = NSWorkspace.shared
        let defaultURL = workspace.urlForApplication(toOpen: Self.httpsProbeURL)
            ?? workspace.urlForApplication(toOpen: targetURL)
        let normalizedDefaultPath = defaultURL.map(BrowserLauncher.normalizedPath(for:))

        let httpsURLs = workspace.urlsForApplications(toOpen: Self.httpsProbeURL)
        let httpPathSet = Set(workspace.urlsForApplications(toOpen: Self.httpProbeURL).map(BrowserLauncher.normalizedPath(for:)))
        let htmlPathSet = Set(workspace.urlsForApplications(toOpen: .html).map(BrowserLauncher.normalizedPath(for:)))

        var allCandidateURLs = httpsURLs
        if let defaultURL, !allCandidateURLs.contains(where: { BrowserLauncher.normalizedPath(for: $0) == normalizedDefaultPath }) {
            allCandidateURLs.insert(defaultURL, at: 0)
        }

        var bestByBundleID: [String: BrowserCandidate] = [:]
        var orderedBundleIDs: [String] = []

        for appURL in allCandidateURLs {
            let normalizedPath = BrowserLauncher.normalizedPath(for: appURL)
            guard FileManager.default.fileExists(atPath: appURL.path) else { continue }
            guard let bundle = Bundle(url: appURL),
                  let bundleID = bundle.bundleIdentifier,
                  !bundleID.isEmpty else {
                continue
            }

            let isDefault = (normalizedDefaultPath != nil && normalizedPath == normalizedDefaultPath)
            let handlesHTTPS = httpsURLs.contains { BrowserLauncher.normalizedPath(for: $0) == normalizedPath }
            let handlesHTTP = httpPathSet.contains(normalizedPath)
            let handlesHTML = htmlPathSet.contains(normalizedPath)
            let category = bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String
            let displayName = BrowserLauncher.bundleDisplayName(for: bundle, fallbackURL: appURL)

            guard BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: appURL,
                bundleIdentifier: bundleID,
                displayName: displayName,
                handlesHTTP: handlesHTTP,
                handlesHTTPS: handlesHTTPS,
                handlesHTML: handlesHTML,
                category: category,
                isDefault: isDefault,
                selfBundleID: selfBundleIdentifier,
                forbiddenBundleIDs: forbiddenBundleIdentifiers
            ) else {
                continue
            }

            let candidate = BrowserCandidate(
                bundleIdentifier: bundleID,
                bundleURL: appURL,
                displayName: displayName,
                isDefault: isDefault
            )
            let key = bundleID.lowercased()
            if let existing = bestByBundleID[key] {
                if BrowserLauncher.shouldPreferCandidate(candidate, over: existing) {
                    bestByBundleID[key] = candidate
                }
            } else {
                bestByBundleID[key] = candidate
                orderedBundleIDs.append(key)
            }
        }

        return orderedBundleIDs.compactMap { bestByBundleID[$0] }
    }

    func runningApplications() -> [RunningBrowserSnapshot] {
        NSWorkspace.shared.runningApplications.map(Self.snapshot(from:))
    }

    func frontmostProcessIdentifier() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func onScreenLayerZeroWindowOwnerPIDs() -> [pid_t] {
        Self.layerZeroWindowOwnerPIDs(options: [.optionOnScreenOnly, .excludeDesktopElements])
    }

    func allSpacesLayerZeroWindowOwnerPIDs() -> [pid_t] {
        Self.layerZeroWindowOwnerPIDs(options: [.excludeDesktopElements])
    }

    func activationOrderByPID() -> [pid_t: UInt64] {
        BrowserActivationTracker.shared.startIfNeeded()
        return BrowserActivationTracker.shared.snapshot()
    }

    func open(url: URL, withApplicationAt applicationURL: URL) async throws -> RunningBrowserSnapshot {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        config.addsToRecentItems = false

        let running = try await NSWorkspace.shared.open([url], withApplicationAt: applicationURL, configuration: config)
        return Self.snapshot(from: running)
    }

    func runningApplication(processIdentifier: pid_t) -> RunningBrowserSnapshot? {
        guard let app = NSRunningApplication(processIdentifier: processIdentifier) else { return nil }
        return Self.snapshot(from: app)
    }

    func activate(processIdentifier: pid_t) {
        _ = NSRunningApplication(processIdentifier: processIdentifier)?.activate()
    }

    func recordActivation(processIdentifier: pid_t) {
        BrowserActivationTracker.shared.startIfNeeded()
        BrowserActivationTracker.shared.record(processIdentifier: processIdentifier)
    }

    private nonisolated static func snapshot(from app: NSRunningApplication) -> RunningBrowserSnapshot {
        RunningBrowserSnapshot(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier,
            bundleURL: app.bundleURL,
            localizedName: app.localizedName,
            isActive: app.isActive,
            isHidden: app.isHidden,
            isRegularActivationPolicy: app.activationPolicy == .regular,
            isTerminated: app.isTerminated,
            isFinishedLaunching: app.isFinishedLaunching,
            launchDate: app.launchDate
        )
    }

    /// Reads only window layer and owner PID from WindowServer in front-to-back order.
    /// Never reads window titles or any personal data.
    private static func layerZeroWindowOwnerPIDs(options: CGWindowListOption) -> [pid_t] {
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var ordered: [pid_t] = []
        var seen = Set<pid_t>()
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid > 0,
                  !seen.contains(pid) else {
                continue
            }
            seen.insert(pid)
            ordered.append(pid)
        }
        return ordered
    }
}

/// Low-latency, zero-model YouTube launcher targeting the user's real web browser via NSWorkspace and LaunchServices.
@MainActor
public enum BrowserLauncher {
    private static let browserIdentityHints: [String] = [
        "browser", "safari", "firefox", "chrome", "chromium", "webkit",
        "opera", "vivaldi", "brave", "edge", "arc", "zen", "orion",
        "dia", "torbrowser", "librewolf", "waterfox", "mullvad", "duckduckgo"
    ]

    private static let automatedBrowserTokens: [String] = [
        "for.testing", "webdriver", "playwright", "puppeteer", "chromedriver", "geckodriver"
    ]

    /// Starts observing workspace application activations to refine recent-browser tracking.
    public static func startTrackingActivations() {
        BrowserActivationTracker.shared.startIfNeeded()
    }

    /// Opens YouTube (or a YouTube search) in the active browser, otherwise the most recently used open browser,
    /// otherwise macOS's default browser. Uses NSWorkspace/LaunchServices only (no shell, AppleScript, or keystrokes).
    public static func openYouTube(query: String) async throws -> String {
        try await openYouTube(query: query, environment: LiveBrowserLaunchEnvironment.shared)
    }

    public static func openYouTube(
        query: String,
        environment: some BrowserLaunchEnvironment
    ) async throws -> String {
        try Task.checkCancellation()

        let cleanedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = LocalIntent.youtubeURL(query: cleanedQuery)
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "www.youtube.com" else {
            throw BrowserLaunchError.invalidURL
        }

        let handlers = environment.discoverValidBrowsers(for: url)
        let runningApps = environment.runningApplications()
        let frontmostPID = environment.frontmostProcessIdentifier()
        let onScreenPIDs = environment.onScreenLayerZeroWindowOwnerPIDs()
        let allSpacesPIDs = environment.allSpacesLayerZeroWindowOwnerPIDs()
        let activationOrder = environment.activationOrderByPID()

        guard let selection = selectBrowser(
            handlers: handlers,
            runningApps: runningApps,
            frontmostPID: frontmostPID,
            onScreenWindowPIDs: onScreenPIDs,
            allWindowPIDs: allSpacesPIDs,
            activationOrder: activationOrder,
            selfBundleID: environment.selfBundleIdentifier,
            forbiddenBundleIDs: environment.forbiddenBundleIdentifiers
        ) else {
            throw BrowserLaunchError.noBrowserAvailable
        }

        try Task.checkCancellation()

        let opened: RunningBrowserSnapshot
        do {
            opened = try await environment.open(url: url, withApplicationAt: selection.candidate.bundleURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BrowserLaunchError.launchFailed(
                browser: selection.candidate.displayName,
                reason: error.localizedDescription
            )
        }

        try Task.checkCancellation()

        guard opened.processIdentifier > 0, !opened.isTerminated else {
            throw BrowserLaunchError.browserTerminated(browser: selection.candidate.displayName)
        }
        guard matches(running: opened, candidate: selection.candidate) else {
            let actualName = opened.localizedName ?? opened.bundleIdentifier ?? "unknown"
            throw BrowserLaunchError.unexpectedApplication(
                expected: selection.candidate.displayName,
                actual: actualName
            )
        }

        let wasAlreadyRunning = (selection.runningProcessIdentifier != nil)
        let maxPollAttempts = wasAlreadyRunning ? 12 : 40
        let pollIntervalMs = wasAlreadyRunning ? 25 : 30

        var verified = opened
        if !verified.isActive && environment.frontmostProcessIdentifier() != verified.processIdentifier {
            environment.activate(processIdentifier: verified.processIdentifier)
            for _ in 0..<maxPollAttempts {
                try Task.checkCancellation()
                if let current = environment.runningApplication(processIdentifier: verified.processIdentifier) {
                    verified = current
                    if current.isTerminated {
                        throw BrowserLaunchError.browserTerminated(browser: selection.candidate.displayName)
                    }
                    if current.isActive || environment.frontmostProcessIdentifier() == current.processIdentifier {
                        break
                    }
                } else {
                    throw BrowserLaunchError.browserTerminated(browser: selection.candidate.displayName)
                }
                try await Task.sleep(for: .milliseconds(pollIntervalMs))
            }
        }

        try Task.checkCancellation()
        if let finalCheck = environment.runningApplication(processIdentifier: verified.processIdentifier) {
            guard !finalCheck.isTerminated else {
                throw BrowserLaunchError.browserTerminated(browser: selection.candidate.displayName)
            }
            verified = finalCheck
        }

        environment.recordActivation(processIdentifier: verified.processIdentifier)

        let resolvedName: String
        if let localized = verified.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !localized.isEmpty {
            resolvedName = localized
        } else {
            resolvedName = selection.candidate.displayName
        }

        if cleanedQuery.isEmpty {
            return "Opened YouTube in \(resolvedName)."
        }
        return "Opened YouTube search for \"\(cleanedQuery)\" in \(resolvedName)."
    }

    /// Pure browser priority selection:
    /// 1. Active web browser
    /// 2. Most recently used open web browser
    /// 3. macOS default web browser (or registered fallback)
    public static func selectBrowser(
        handlers: [BrowserCandidate],
        runningApps: [RunningBrowserSnapshot],
        frontmostPID: pid_t?,
        onScreenWindowPIDs: [pid_t],
        allWindowPIDs: [pid_t],
        activationOrder: [pid_t: UInt64],
        selfBundleID: String?,
        forbiddenBundleIDs: Set<String>
    ) -> BrowserSelection? {
        let selfLower = selfBundleID?.lowercased()
        let forbiddenLower = Set(forbiddenBundleIDs.map { $0.lowercased() })

        let eligibleHandlers = handlers.filter { candidate in
            let lower = candidate.bundleIdentifier.lowercased()
            return lower != selfLower && !forbiddenLower.contains(lower)
        }
        guard !eligibleHandlers.isEmpty else { return nil }

        struct OpenBrowser {
            let app: RunningBrowserSnapshot
            let candidate: BrowserCandidate
        }

        var openBrowsers: [OpenBrowser] = []
        for app in runningApps where app.isRegularActivationPolicy && !app.isTerminated && app.processIdentifier > 0 {
            if let appID = app.bundleIdentifier?.lowercased() {
                if appID == selfLower || forbiddenLower.contains(appID) { continue }
            }
            guard let handler = eligibleHandlers.first(where: { matches(running: app, candidate: $0) }) else {
                continue
            }
            // Prefer the running app's bundle URL so we target the exact running instance on disk.
            let targetURL = app.bundleURL ?? handler.bundleURL
            let displayName = (app.localizedName?.isEmpty == false ? app.localizedName! : handler.displayName)
            let resolvedCandidate = BrowserCandidate(
                bundleIdentifier: handler.bundleIdentifier,
                bundleURL: targetURL,
                displayName: displayName,
                isDefault: handler.isDefault
            )
            openBrowsers.append(OpenBrowser(app: app, candidate: resolvedCandidate))
        }

        // Priority 1: Active / frontmost web browser.
        if let active = openBrowsers.first(where: {
            $0.app.isActive || (frontmostPID != nil && $0.app.processIdentifier == frontmostPID)
        }) {
            return BrowserSelection(
                candidate: active.candidate,
                runningProcessIdentifier: active.app.processIdentifier,
                reason: .activeBrowser
            )
        }

        // Priority 2: Most recently used open web browser.
        if !openBrowsers.isEmpty {
            let onScreenRank = Dictionary(uniqueKeysWithValues: onScreenWindowPIDs.enumerated().map { ($0.element, $0.offset) })
            let allSpacesRank = Dictionary(uniqueKeysWithValues: allWindowPIDs.enumerated().map { ($0.element, $0.offset) })

            let ranked = openBrowsers.sorted { lhs, rhs in
                let lhsAct = activationOrder[lhs.app.processIdentifier]
                let rhsAct = activationOrder[rhs.app.processIdentifier]
                if lhsAct != rhsAct {
                    switch (lhsAct, rhsAct) {
                    case let (l?, r?): return l > r
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): break
                    }
                }

                let lhsOn = onScreenRank[lhs.app.processIdentifier]
                let rhsOn = onScreenRank[rhs.app.processIdentifier]
                if lhsOn != rhsOn {
                    switch (lhsOn, rhsOn) {
                    case let (l?, r?): return l < r
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): break
                    }
                }

                let lhsAny = allSpacesRank[lhs.app.processIdentifier]
                let rhsAny = allSpacesRank[rhs.app.processIdentifier]
                if lhsAny != rhsAny {
                    switch (lhsAny, rhsAny) {
                    case let (l?, r?): return l < r
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): break
                    }
                }

                if lhs.app.isHidden != rhs.app.isHidden {
                    return !lhs.app.isHidden
                }
                if lhs.candidate.isDefault != rhs.candidate.isDefault {
                    return lhs.candidate.isDefault
                }
                if lhs.app.launchDate != rhs.app.launchDate {
                    switch (lhs.app.launchDate, rhs.app.launchDate) {
                    case let (l?, r?): return l > r
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): break
                    }
                }
                return lhs.candidate.bundleIdentifier.lowercased() < rhs.candidate.bundleIdentifier.lowercased()
            }

            if let bestOpen = ranked.first {
                return BrowserSelection(
                    candidate: bestOpen.candidate,
                    runningProcessIdentifier: bestOpen.app.processIdentifier,
                    reason: .recentOpenBrowser
                )
            }
        }

        // Priority 3: macOS default browser (or first valid registered browser fallback).
        if let defaultCandidate = eligibleHandlers.first(where: \.isDefault) {
            return BrowserSelection(
                candidate: defaultCandidate,
                runningProcessIdentifier: nil,
                reason: .systemDefaultBrowser
            )
        }

        if let fallback = eligibleHandlers.first {
            return BrowserSelection(
                candidate: fallback,
                runningProcessIdentifier: nil,
                reason: .registeredFallbackBrowser
            )
        }

        return nil
    }

    /// General LaunchServices-based validation of a web browser bundle.
    public static func isValidWebBrowserHandler(
        bundleURL: URL,
        bundleIdentifier: String,
        displayName: String,
        handlesHTTP: Bool,
        handlesHTTPS: Bool,
        handlesHTML: Bool,
        category: String?,
        isDefault: Bool,
        selfBundleID: String?,
        forbiddenBundleIDs: Set<String>
    ) -> Bool {
        guard bundleURL.pathExtension.lowercased() == "app" else { return false }

        let lowerID = bundleIdentifier.lowercased()
        guard !lowerID.isEmpty else { return false }
        if lowerID == selfBundleID?.lowercased() { return false }
        if forbiddenBundleIDs.contains(where: { $0.lowercased() == lowerID }) { return false }

        let pathComponents = bundleURL.standardizedFileURL.pathComponents.map { $0.lowercased() }
        if pathComponents.contains(".trash") { return false }

        // Always trust the user's explicitly configured macOS default web browser (unless trashed/forbidden/self).
        if isDefault {
            return true
        }

        guard handlesHTTPS && handlesHTTP && handlesHTML else { return false }

        // Exclude cache, temporary, build, or hidden-directory automation binaries.
        if pathComponents.contains(where: { $0.hasPrefix(".") && $0 != "." }) {
            return false
        }
        let lowerPath = bundleURL.standardizedFileURL.path.lowercased()
        let disallowedPathFragments = [
            "/library/caches/", "/caches/", "/tmp/", "/private/tmp/",
            "/var/folders/", "/node_modules/", "/deriveddata/"
        ]
        if disallowedPathFragments.contains(where: { lowerPath.contains($0) }) {
            return false
        }
        if automatedBrowserTokens.contains(where: { lowerID.contains($0) }) {
            return false
        }

        // Developer tools (such as IDEs with embedded web previews) sometimes register http/https.
        // Only treat developer-tools bundles as web browsers if their identity clearly indicates a browser
        // (for example Firefox Developer Edition or Safari Technology Preview).
        if category?.lowercased() == "public.app-category.developer-tools" {
            let lowerName = displayName.lowercased()
            let looksLikeBrowser = browserIdentityHints.contains {
                lowerID.contains($0) || lowerName.contains($0)
            }
            if !looksLikeBrowser {
                return false
            }
        }

        return true
    }

    static func matches(running: RunningBrowserSnapshot, candidate: BrowserCandidate) -> Bool {
        if let runningID = running.bundleIdentifier, !runningID.isEmpty {
            if runningID.lowercased() == candidate.bundleIdentifier.lowercased() {
                return true
            }
            // If both carry bundle IDs and they differ, treat them as distinct apps.
            return false
        }
        if let runningURL = running.bundleURL {
            return normalizedPath(for: runningURL) == normalizedPath(for: candidate.bundleURL)
        }
        return false
    }

    static func normalizedPath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func bundleDisplayName(for bundle: Bundle, fallbackURL: URL) -> String {
        if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !display.isEmpty {
            return display
        }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return fallbackURL.deletingPathExtension().lastPathComponent
    }

    static func shouldPreferCandidate(_ candidate: BrowserCandidate, over existing: BrowserCandidate) -> Bool {
        if candidate.isDefault != existing.isDefault {
            return candidate.isDefault
        }
        return installLocationPriority(candidate.bundleURL) < installLocationPriority(existing.bundleURL)
    }

    private static func installLocationPriority(_ url: URL) -> Int {
        let path = url.standardizedFileURL.path
        if path.hasPrefix("/Applications/") { return 0 }
        if path.hasPrefix("/System/") { return 1 }
        if path.hasPrefix(NSHomeDirectory() + "/Applications/") { return 2 }
        return 3
    }
}
