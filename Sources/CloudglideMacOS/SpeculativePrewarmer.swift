import AppKit
import CloudglideCore
import Darwin

/// Executes the preparation `SpeculationController` requests while the user is still speaking.
/// Lookups never change what is on screen. A hidden launch only happens for an app that is not
/// running, never activates it, and is terminated again if the guess turns out wrong.
public struct SpeculativePrewarmer: SpeculationEffects {
    private let index: InstalledApplicationIndex

    public init(index: InstalledApplicationIndex = .shared) {
        self.index = index
    }

    /// Refreshes the installed-app index (60 s TTL) so the committed launch skips the rescan.
    public func resolveApplication(_ name: String) async -> Bool {
        (try? await index.resolveFlexible(name)) != nil
    }

    /// Resolves through the system resolver, whose cache the browser shares.
    public func resolveHost(_ host: String) async -> Bool {
        guard host.count <= 253,
              host.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil else { return false }
        return await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, "443", &hints, &result)
            if let result { freeaddrinfo(result) }
            return status == 0
        }.value
    }

    public func launchHidden(_ name: String) async -> HiddenLaunchHandle? {
        guard let application = try? await index.resolveFlexible(name),
              Self.mayLaunchHidden(appName: application.url.deletingPathExtension().lastPathComponent, bundleID: application.bundleID),
              NSRunningApplication.runningApplications(withBundleIdentifier: application.bundleID).isEmpty else {
            return nil
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = false
        guard let app = try? await NSWorkspace.shared.openApplication(at: application.url, configuration: config),
              app.bundleIdentifier == application.bundleID else {
            return nil
        }
        return await MainActor.run {
            HiddenLaunchHandle(
                pid: app.processIdentifier,
                bundleID: application.bundleID,
                appName: app.localizedName ?? name
            )
        }
    }

    /// Terminates a speculative launch only while it is still in the background with no window on
    /// screen. Window visibility comes from the window server because `NSRunningApplication.isHidden`
    /// is a cached property that can stay false for an app launched with `hides`.
    public func rollback(_ handle: HiddenLaunchHandle) async -> Bool {
        await MainActor.run {
            guard let app = NSRunningApplication(processIdentifier: handle.pid),
                  app.bundleIdentifier == handle.bundleID,
                  !app.isTerminated,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier != handle.pid,
                  !Self.hasOnScreenWindow(pid: handle.pid) else {
                return false
            }
            return app.terminate()
        }
    }

    @MainActor
    static func hasOnScreenWindow(pid: pid_t) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    }

    package static func mayLaunchHidden(appName: String, bundleID: String) -> Bool {
        !bundleID.isEmpty
            && bundleID != Bundle.main.bundleIdentifier
            && bundleID.lowercased() != "dev.cloudglide.desktop"
            && !AccessibilityService.isForbiddenBundleID(bundleID)
            && !DesktopRequest.isTerminalApp(appName: appName, bundleID: bundleID)
            && !DesktopRequest.isRestrictedSecurityApp(appName: appName, bundleID: bundleID)
    }
}
