import AppKit
import CloudglideCore
import CloudglideMacOS
import CryptoKit

@MainActor
final class ReleaseUpdater: NSObject {
    private var schedule: Task<Void, Never>?
    private var checking = false
    private var manual = false
    private var items: [NSMenuItem] = []

    var canInstallUnattended: () -> Bool = { false }
    var onStatus: ((String, Bool) -> Void)?
    private var deferredCheck: Task<Void, Never>?
    private var automatic: Bool { UserDefaults.standard.bool(forKey: ReleaseUpdate.automaticPreference) }

    func automaticPreferenceChanged(_ enabled: Bool) {
        if enabled { check(initiatedByUser: false) }
    }

    private var idle: Bool {
        let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown,
                                    .otherMouseDown, .scrollWheel, .leftMouseDragged, .rightMouseDragged]
        return automatic && canInstallUnattended() && NSEvent.pressedMouseButtons == 0 &&
            types.allSatisfy { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 120 }
    }

    // Delay only after GitHub has reported an available update. Wait locally until safe,
    // then re-check the latest tag to pick up any newer release or maintainer rollback.
    private func retryWhenReady() {
        deferredCheck?.cancel()
        deferredCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self else { return }
                if automatic ? idle : canInstallUnattended() {
                    check(initiatedByUser: false)
                    return
                }
            }
        }
    }

    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Check for Updates…", action: #selector(checkNow), keyEquivalent: "")
        item.target = self
        items.append(item)
        return item
    }

    func start() {
        guard schedule == nil, Bundle.main.bundleIdentifier == "dev.cloudglide.desktop" else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                self?.check(initiatedByUser: false)
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    @objc func checkNow() { check(initiatedByUser: true) }

    private func check(initiatedByUser: Bool) {
        guard !checking,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return }
        deferredCheck?.cancel()
        deferredCheck = nil
        manual = initiatedByUser
        checking = true
        setTitle("Checking for Updates…")
        Task {
            defer {
                checking = false
                setTitle(manualInstallVersion.map { "Install Cloudglide \($0)…" } ?? "Check for Updates…")
                manual = false
            }
            do {
                let data = try await ReleaseDownload.fetch(ReleaseUpdate.latestURL, limit: 2_000_000)
                guard let update = try ReleaseUpdate.available(in: data, current: version) else {
                    if manual { await alert("You’re up to date", "Cloudglide \(version) is the latest stable release.") }
                    return
                }
                let reminder = "updateLater.\(update.version)"
                if !manual, let date = UserDefaults.standard.object(forKey: reminder) as? Date, date > Date() { return }
                if manual || manualInstallVersion != update.version { manualInstallVersion = nil }
                if manualInstallVersion == update.version { return }
                let unattended = automatic && !manual
                if !manual && (unattended ? !idle : !canInstallUnattended()) {
                    retryWhenReady()
                    return
                }
                if !unattended {
                    let prompt = NSAlert()
                    prompt.messageText = "Cloudglide \(update.version) is available"
                    prompt.informativeText = "Download the update from GitHub, verify it and restart Cloudglide? Save any drafts before continuing."
                    prompt.addButton(withTitle: "Install and Restart")
                    prompt.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
                    if manual { NSApp.activate(ignoringOtherApps: true) }
                    guard await present(prompt) == .alertFirstButtonReturn else {
                        UserDefaults.standard.set(Date().addingTimeInterval(86400), forKey: reminder)
                        return
                    }
                    manual = true
                }
                setTitle("Downloading and Verifying…")
                let target = Bundle.main.bundleURL
                let result = try await ReleaseDownload.prepare(update, target: target)
                switch result {
                case .manual(let image):
                    if unattended {
                        try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
                        manualInstallVersion = update.version
                        return
                    }
                    await reveal(image)
                case .staged(let backup, let image):
                    // Keep the final activity check and atomic exchange in one MainActor turn.
                    // The mount has already been detached. No asynchronous work precedes swap.
                    if unattended && !idle {
                        try? FileManager.default.removeItem(at: backup.deletingLastPathComponent())
                        try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
                        retryWhenReady()
                        return
                    }
                    guard ReleaseDownload.swap(backup, target) else {
                        try? FileManager.default.removeItem(at: backup.deletingLastPathComponent())
                        if unattended {
                            try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
                            manualInstallVersion = update.version
                        } else { await reveal(image) }
                        return
                    }
                    defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
                    let config = NSWorkspace.OpenConfiguration()
                    config.createsNewApplicationInstance = true
                    config.activates = !unattended
                    config.arguments = ["gui", "--after-restart", String(ProcessInfo.processInfo.processIdentifier)]
                    do {
                        _ = try await NSWorkspace.shared.openApplication(at: target, configuration: config)
                    } catch {
                        if ReleaseDownload.swap(target, backup) {
                            try? FileManager.default.removeItem(at: backup.deletingLastPathComponent())
                        }
                        throw ReleaseUpdate.Failure.install
                    }
                    try? FileManager.default.removeItem(at: backup.deletingLastPathComponent())
                    terminateAfterRelaunch()
                }
            } catch {
                if manual {
                    let message = (error as? ReleaseUpdate.Failure)?.errorDescription
                        ?? "Check your connection and try again, or download the latest release from GitHub."
                    await alert("Update unavailable", message)
                }
            }
        }
    }

    private var manualInstallVersion: String?

    private func reveal(_ image: URL) async {
        NSWorkspace.shared.activateFileViewerSelecting([image])
        await alert("Update verified", "Open the disk image in Finder. Quit Cloudglide, then drag Cloudglide to Applications and reopen it.")
    }

    private func setTitle(_ title: String) {
        items.forEach { $0.title = title; $0.isEnabled = !checking }
        onStatus?(title, checking)
    }

    // AppKit may start a nested run loop. Let the current main-queue job return first.
    private func present(_ prompt: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                MainActor.assumeIsolated { continuation.resume(returning: prompt.runModal()) }
            }
        }
    }

    private func alert(_ title: String, _ message: String) async {
        let prompt = NSAlert()
        prompt.messageText = title
        prompt.informativeText = message
        _ = await present(prompt)
    }
}

private final class ReleaseDownload: NSObject, URLSessionTaskDelegate {
    private typealias Failure = ReleaseUpdate.Failure
    private static let developer = #"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "J5T6L3M274""#
    private static let appID = "dev.cloudglide.desktop"
    private static let hosts = ["api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]

    enum Result: Sendable {
        case staged(URL, URL)
        case manual(URL)
    }

    private static func trusted(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host else { return false }
        return hosts.contains(host)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.trusted(request.url) ? request : nil)
    }

    static func fetch(_ url: URL, limit: Int, savingTo destination: URL? = nil) async throws -> Data {
        guard trusted(url) else { throw Failure.verification }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: ReleaseDownload(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Cloudglide-macOS", forHTTPHeaderField: "User-Agent")
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, trusted(http.url),
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
            throw URLError(.badServerResponse)
        }
        if let destination {
            // Preserve the downloaded file and its metadata throughout verification.
            try FileManager.default.moveItem(at: file, to: destination)
            return try Data(contentsOf: destination, options: .mappedIfSafe)
        }
        return try Data(contentsOf: file)
    }

    static func prepare(_ update: ReleaseUpdate, target: URL) async throws -> Result {
        let expected: String
        if let hash = update.digest {
            expected = hash
        } else if let checksum = update.checksumURL {
            let data = try await fetch(checksum, limit: 4096)
            guard let token = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).first else {
                throw Failure.verification
            }
            expected = try ReleaseUpdate.parseDigest(String(token))
        } else { throw Failure.verification }

        let fm = FileManager.default
        let folder = try privateDirectory(in: fm.temporaryDirectory)
        var keepImage = false
        defer { if !keepImage { try? fm.removeItem(at: folder) } }
        let image = folder.appendingPathComponent(update.imageURL.lastPathComponent)
        let data = try await fetch(update.imageURL, limit: update.byteCount, savingTo: image)
        guard data.count == update.byteCount,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected else {
            throw Failure.verification
        }
        try execute("/usr/bin/codesign", ["--verify", "--strict", "-R=" + developer, image.path])
        let mount = folder.appendingPathComponent("volume")
        try execute("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
        defer { detach(mount) }

        let source = mount.appendingPathComponent("Cloudglide.app")
        try verify(source, version: update.version)
        let allowed = ["/Applications/Cloudglide.app", NSHomeDirectory() + "/Applications/Cloudglide.app"]
        let directory = target.deletingLastPathComponent()
        guard allowed.contains(target.path), target.resolvingSymlinksInPath().path == target.path,
              let running = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              (try? verify(target, version: running)) != nil,
              let stage = try? privateDirectory(in: directory) else {
            keepImage = true
            return .manual(image)
        }
        let staged = stage.appendingPathComponent("Cloudglide.app")
        do {
            try fm.copyItem(at: source, to: staged)
            try verify(staged, version: update.version)
            try Task.checkCancellation()
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
        keepImage = true
        return .staged(staged, image)
    }

    private static func privateDirectory(in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(".cloudglide-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func swap(_ first: URL, _ second: URL) -> Bool {
        renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0
    }

    private static func verify(_ bundle: URL, version: String) throws {
        guard try bundle.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw Failure.verification
        }
        try execute("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + developer + " and identifier \"\(appID)\"", bundle.path])
        let data = try Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == appID,
              info["CFBundleShortVersionString"] as? String == version else { throw Failure.verification }
    }

    // A private read-only image can briefly remain busy while Finder inspects it.
    private static func detach(_ mount: URL) {
        for attempt in 0..<3 {
            if (try? execute("/usr/bin/hdiutil", ["detach", mount.path])) != nil { return }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.15) }
        }
        NSLog("Cloudglide could not detach the temporary update volume.")
    }

    private static func execute(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.verification }
    }
}
