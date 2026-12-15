import AppKit

/// Exercise the same asynchronous shutdown contract as the app in an isolated process.
@MainActor
private final class ProbeDelegate: NSObject, NSApplicationDelegate {
    private var didCleanUp = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            terminateAfterRelaunch()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            didCleanUp = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        precondition(didCleanUp, "App exited before cleanup finished")
    }
}

@main
enum RelaunchProbe {
    @MainActor static func main() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            fatalError("AppKit did not complete shutdown after relaunch")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let delegate = ProbeDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
