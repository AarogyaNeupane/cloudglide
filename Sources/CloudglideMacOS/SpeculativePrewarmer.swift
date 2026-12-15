import CloudglideCore
import Darwin
import Foundation

/// Executes the preparation `SpeculationController` requests while the user is still speaking.
/// Both steps are lookups: nothing on screen, in focus or in the process list changes.
public struct SpeculativePrewarmer: SpeculationEffects {
    private let index: InstalledApplicationIndex

    public init(index: InstalledApplicationIndex = .shared) {
        self.index = index
    }

    /// Refreshes the installed-app index (60 s TTL) so the committed launch skips the rescan.
    public func resolveApplication(_ name: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        return (try? await index.resolveFlexible(name)) != nil
    }

    /// Resolves through the system resolver, whose cache the browser shares. Cancellation reaches
    /// the blocking worker, which checks it immediately before the query.
    public func resolveHost(_ host: String) async -> Bool {
        guard Self.isPlainHostname(host), !Task.isCancelled else { return false }
        let worker = Task.detached(priority: .utility) { () -> Bool in
            guard !Task.isCancelled else { return false }
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, "443", &hints, &result)
            if let result { freeaddrinfo(result) }
            return status == 0
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    package static func isPlainHostname(_ host: String) -> Bool {
        host.count <= 253 && host.range(of: #"^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$"#, options: .regularExpression) != nil
    }
}
