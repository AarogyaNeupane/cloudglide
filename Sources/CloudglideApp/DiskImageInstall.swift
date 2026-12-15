import AppKit

/// Opening a disk image only mounts it. Offer an install before onboarding
/// so permissions and login setup belong to the copy that will be kept.
@MainActor
enum DiskImageInstall {
    static func openInstalledCopyIfRequested() -> Bool {
        let source = Bundle.main.bundleURL
        guard source.lastPathComponent == "Cloudglide.app",
              source.path.hasPrefix("/Volumes/") || source.path.contains("/AppTranslocation/"),
              (try? source.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true else {
            return false
        }
        let fm = FileManager.default
        let destination = URL(fileURLWithPath: "/Applications/Cloudglide.app", isDirectory: true)
        let exists = fm.fileExists(atPath: destination.path)
        let alert = NSAlert()
        alert.messageText = exists ? "Cloudglide is already in Applications" : "Install Cloudglide in Applications?"
        alert.informativeText = exists
            ? "To replace an older version, quit Cloudglide and drag this copy into Applications in Finder."
            : "Keep Cloudglide on this Mac after you eject the disk image."
        alert.addButton(withTitle: exists ? "Open Installed Copy" : "Install and Open")
        alert.addButton(withTitle: "Run Once")
        alert.addButton(withTitle: "Cancel")
        NSApplication.shared.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertSecondButtonReturn: return false
        case .alertFirstButtonReturn: break
        default: return true
        }
        do {
            if !exists {
                let folder = destination.deletingLastPathComponent()
                    .appendingPathComponent(".cloudglide-install-" + UUID().uuidString)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: folder) }
                let stage = folder.appendingPathComponent(source.lastPathComponent)
                try fm.copyItem(at: source, to: stage)
                try fm.moveItem(at: stage, to: destination)
            }
            guard Bundle(url: destination)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.cloudglide.desktop")
                .first(where: { $0.bundleURL?.standardizedFileURL == destination.standardizedFileURL }) {
                running.activate()
                return true
            }
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launch.arguments = ["-n", destination.path, "--args", "--after-restart",
                                String(ProcessInfo.processInfo.processIdentifier)]
            try launch.run()
            launch.waitUntilExit()
            guard launch.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
            return true
        } catch {
            let failure = NSAlert()
            failure.messageText = "Could not open Cloudglide in Applications"
            failure.informativeText = "Drag Cloudglide to Applications in Finder, then open it there."
            failure.runModal()
            return true
        }
    }
}
