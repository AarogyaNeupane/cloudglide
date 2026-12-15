import AppKit

/// Leave the current main-queue job before entering AppKit's termination loop.
/// Otherwise a .terminateLater delegate can block its own MainActor cleanup.
public func terminateAfterRelaunch() {
    RunLoop.main.perform {
        MainActor.assumeIsolated { NSApp.terminate(nil) }
    }
}
