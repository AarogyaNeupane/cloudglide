import AppKit
import CloudglideCore

/// A small borderless panel that acts as the drag source for file drops.
///
/// Cloudglide shows the panel under the pointer, presses on it with synthetic events, and starts a
/// real `NSDraggingSession` with the files' URLs on the drag pasteboard when the first drag event
/// arrives. From then on the drop behaves exactly like a drag from Finder: browsers receive
/// `public.file-url` items and fire `dragenter`, `dragover` and `drop` with the files attached.
/// Because the session belongs to Cloudglide, it also reports whether the destination accepted
/// the drop.
@MainActor
final class FileDragSource: NSObject, NSDraggingSource {
    enum Phase: Equatable {
        case idle
        case pressed
        case dragging
        case ended(NSDragOperation)
    }

    private(set) var phase: Phase = .idle
    private let fileURLs: [URL]
    private let panel: NSPanel
    private static let side: CGFloat = 56

    /// - Parameter center: CoreGraphics global point (top-left origin) where the panel is centered.
    init(fileURLs: [URL], center: CGPoint) {
        self.fileURLs = fileURLs
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let origin = NSPoint(x: center.x - Self.side / 2, y: primaryHeight - center.y - Self.side / 2)
        panel = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: Self.side, height: Self.side)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.setAccessibilityElement(false)

        let view = FileDragSourceView(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        view.icon = Self.icon(for: fileURLs)
        view.onPress = { [weak self] in self?.handlePress() }
        view.onDrag = { [weak self] event, view in self?.beginSession(with: event, from: view) }
        panel.contentView = view
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }

    /// The panel's window number, used to confirm the window server has it on screen.
    var windowNumber: Int { panel.windowNumber }

    private func handlePress() {
        if phase == .idle { phase = .pressed }
    }

    private func beginSession(with event: NSEvent, from view: NSView) {
        guard phase == .idle || phase == .pressed else { return }
        let size = NSSize(width: 48, height: 48)
        let items: [NSDraggingItem] = fileURLs.enumerated().map { index, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let shift = CGFloat(min(index, 4)) * 4
            let frame = NSRect(
                x: view.bounds.midX - size.width / 2 + shift,
                y: view.bounds.midY - size.height / 2 - shift,
                width: size.width,
                height: size.height
            )
            let image = NSWorkspace.shared.icon(forFile: url.path)
            image.size = size
            item.setDraggingFrame(frame, contents: image)
            return item
        }
        let session = view.beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .pile
        phase = .dragging
    }

    // MARK: NSDraggingSource

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Copy and link are what browsers and upload targets use. Move is never offered, so a drop
        // onto a Finder folder copies the file instead of moving the user's original.
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        phase = .dragging
        // The drag image now follows the pointer. Hide the source tile and let events pass through it.
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        phase = .ended(operation)
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    private static func icon(for urls: [URL]) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: urls.first?.path ?? "/")
        image.size = NSSize(width: 44, height: 44)
        return image
    }
}

@MainActor
private final class FileDragSourceView: NSView {
    var icon: NSImage?
    var onPress: (() -> Void)?
    var onDrag: ((NSEvent, NSView) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        guard let icon else { return }
        let rect = NSRect(x: bounds.midX - 22, y: bounds.midY - 22, width: 44, height: 44)
        icon.draw(in: rect)
    }

    override func mouseDown(with event: NSEvent) {
        onPress?()
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(event, self)
    }
}
