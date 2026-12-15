import AppKit

// Disposable test target only. The evaluator runs separately from Cloudglide.
// Layout and names are chosen at launch. A second press is a distinct failure.
@main @MainActor
final class ControlFixture: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                                  styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
    private let status = NSTextField(labelWithString: "Ready")
    private var count = 0

    static func main() {
        let app = NSApplication.shared
        let owner = ControlFixture()
        app.setActivationPolicy(.regular)
        app.delegate = owner
        withExtendedLifetime(owner) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = Array(CommandLine.arguments.dropFirst().prefix(6))
        let labels = arguments.count == 6 ? arguments : ["Mint", "Amber", "Indigo", "Opal", "Ochre", "Slate"]
        window.title = "Palette"
        window.isReleasedWhenClosed = false
        window.center()
        status.font = .systemFont(ofSize: 22, weight: .semibold)
        status.frame = CGRect(x: 32, y: 224, width: 490, height: 36)
        window.contentView?.addSubview(status)
        for (index, label) in labels.shuffled().enumerated() {
            let button = NSButton(title: label, target: self, action: #selector(selectColor(_:)))
            button.bezelStyle = .regularSquare
            button.frame = CGRect(x: 32 + (index % 3) * 169, y: 118 - (index / 3) * 78, width: 156, height: 65)
            window.contentView?.addSubview(button)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func selectColor(_ sender: NSButton) {
        count += 1
        status.stringValue = "Selected " + sender.title + " · " + String(count)
    }
}
