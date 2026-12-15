import AppKit
import SwiftUI
import QuartzCore
import CloudglideCore
import CloudglideMacOS

/// Floating borderless panel for the Sirius-inspired bottom-center Liquid Glass pill & composer.
/// Activates cleanly when the composer opens so keyboard typing works 100%, and returns focus to the
/// user's previous app on send or close.
public final class FloatingIslandPanel: NSPanel {
    public var allowKeyFocus: Bool = false

    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }

    // An accessory app has no Edit menu to route the standard key equivalents.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, let editor = firstResponder as? NSTextView {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "a": editor.selectAll(nil)
                case "c": editor.copy(nil)
                case "v": editor.paste(nil)
                case "x": editor.cut(nil)
                case "z": editor.undoManager?.undo()
                default: return super.performKeyEquivalent(with: event)
                }
                return true
            }
            if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
                editor.undoManager?.redo()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
public final class FloatingIslandWindowController {
    public let panel: FloatingIslandPanel
    private let hostingView: NSHostingView<FloatingIslandView>
    private let vm: CloudglideViewModel
    private var previousApp: NSRunningApplication?
    private var resizeGeneration = 0
    private var dragStartOrigin: NSPoint?
    private var wasSnappedCenterDuringDrag = false

    private static let panelWidth: CGFloat = 568
    private static let collapsedHeight: CGFloat = 152
    private static let expandedHeight: CGFloat = 368
    private static let edgePadding: CGFloat = 14
    private static let bottomMargin: CGFloat = 26
    private static let topMargin: CGFloat = 20
    private static let centerSnapThreshold: CGFloat = 22
    private static let verticalSnapThreshold: CGFloat = 18

    public init(vm: CloudglideViewModel) {
        self.vm = vm
        let rootView = FloatingIslandView(vm: vm)
        self.hostingView = NSHostingView(rootView: rootView)

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialHeight = Self.collapsedHeight
        let initialOrigin = Self.resolvedOrigin(
            preset: vm.islandPosition,
            screenFrame: screenFrame,
            width: Self.panelWidth,
            height: initialHeight
        )

        self.panel = FloatingIslandPanel(
            contentRect: NSRect(origin: initialOrigin, size: NSSize(width: Self.panelWidth, height: initialHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.appearance = NSAppearance(named: .aqua)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        hostingView.sizingOptions = []
        panel.contentView = hostingView

        vm.onExpandStateChanged = { [weak self] expanded in
            self?.updatePanelPresentation(expanded: expanded)
        }
        vm.onIslandPositionPresetChanged = { [weak self] preset in
            self?.applyPositionPreset(preset, animated: true)
        }
        vm.onCenterIslandRequested = { [weak self] in
            self?.centerOnActiveScreen(animated: true)
        }
        vm.onIslandDragBegan = { [weak self] in
            self?.handleDragBegan()
        }
        vm.onIslandDragChanged = { [weak self] translation in
            self?.handleDragChanged(translation)
        }
        vm.onIslandDragEnded = { [weak self] in
            self?.handleDragEnded()
        }
    }

    public var windowID: CGWindowID {
        CGWindowID(panel.windowNumber)
    }

    public func show() {
        let height = vm.isExpanded ? Self.expandedHeight : Self.collapsedHeight
        let screenFrame = activeScreenVisibleFrame()
        let origin = Self.resolvedOrigin(
            preset: vm.islandPosition,
            screenFrame: screenFrame,
            width: Self.panelWidth,
            height: height
        )
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: height)), display: true)
        panel.orderFrontRegardless()
    }

    public func centerOnActiveScreen(animated: Bool = true) {
        let height = vm.isExpanded ? Self.expandedHeight : Self.collapsedHeight
        let screenFrame = activeScreenVisibleFrame()
        let origin = Self.resolvedOrigin(
            preset: .bottomCenter,
            screenFrame: screenFrame,
            width: Self.panelWidth,
            height: height
        )
        let target = NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: height))
        panel.setFrame(target, display: true, animate: animated)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        panel.orderFrontRegardless()
    }

    private func applyPositionPreset(_ preset: IslandPositionPreset, animated: Bool) {
        let height = vm.isExpanded ? Self.expandedHeight : Self.collapsedHeight
        let screenFrame = currentPanelScreenVisibleFrame()
        let origin = Self.resolvedOrigin(
            preset: preset,
            screenFrame: screenFrame,
            width: Self.panelWidth,
            height: height
        )
        let target = NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: height))
        panel.setFrame(target, display: true, animate: animated)
        if preset == .bottomCenter || preset == .topCenter {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        }
    }

    private func handleDragBegan() {
        dragStartOrigin = panel.frame.origin
        wasSnappedCenterDuringDrag = false
        vm.isDraggingIsland = true
        vm.isSnappedToCenter = false
    }

    private func handleDragChanged(_ translation: CGSize) {
        if dragStartOrigin == nil {
            handleDragBegan()
        }
        guard let start = dragStartOrigin else { return }
        let screenFrame = currentPanelScreenVisibleFrame()
        let width = panel.frame.width
        let height = panel.frame.height

        // SwiftUI DragGesture translation has +Y downward; AppKit screen coordinates have +Y upward.
        var rawX = start.x + translation.width
        var rawY = start.y - translation.height

        // Magnetic horizontal center snap for perfectionist alignment
        let centerX = screenFrame.midX - width / 2
        let snappedCenter = abs(rawX - centerX) <= Self.centerSnapThreshold
        if snappedCenter {
            rawX = centerX
            if !wasSnappedCenterDuringDrag {
                wasSnappedCenterDuringDrag = true
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
            }
        } else {
            wasSnappedCenterDuringDrag = false
        }
        if vm.isSnappedToCenter != snappedCenter {
            vm.isSnappedToCenter = snappedCenter
        }

        // Gentle magnetic snap to canonical bottom/top resting rails
        let bottomRailY = screenFrame.minY + Self.bottomMargin
        let topRailY = screenFrame.maxY - height - Self.topMargin
        if abs(rawY - bottomRailY) <= Self.verticalSnapThreshold {
            rawY = bottomRailY
        } else if abs(rawY - topRailY) <= Self.verticalSnapThreshold {
            rawY = topRailY
        }

        let clamped = Self.clampedOrigin(NSPoint(x: rawX, y: rawY), in: screenFrame, width: width, height: height)
        panel.setFrameOrigin(clamped)
    }

    private func handleDragEnded() {
        defer {
            dragStartOrigin = nil
            wasSnappedCenterDuringDrag = false
            vm.isDraggingIsland = false
            vm.isSnappedToCenter = false
        }
        let screenFrame = currentPanelScreenVisibleFrame()
        let frame = panel.frame
        let centerX = screenFrame.midX - frame.width / 2
        let bottomRailY = screenFrame.minY + Self.bottomMargin
        let topRailY = screenFrame.maxY - frame.height - Self.topMargin

        if abs(frame.origin.x - centerX) <= 4 && abs(frame.origin.y - bottomRailY) <= 4 {
            vm.islandPosition = .bottomCenter
            UserDefaults.standard.set(IslandPositionPreset.bottomCenter.rawValue, forKey: "islandPositionPreset")
            UserDefaults.standard.removeObject(forKey: "islandCustomXRatio")
            UserDefaults.standard.removeObject(forKey: "islandCustomYRatio")
            return
        }
        if abs(frame.origin.x - centerX) <= 4 && abs(frame.origin.y - topRailY) <= 4 {
            vm.islandPosition = .topCenter
            UserDefaults.standard.set(IslandPositionPreset.topCenter.rawValue, forKey: "islandPositionPreset")
            UserDefaults.standard.removeObject(forKey: "islandCustomXRatio")
            UserDefaults.standard.removeObject(forKey: "islandCustomYRatio")
            return
        }

        let availW = max(1, screenFrame.width - frame.width - Self.edgePadding * 2)
        let availH = max(1, screenFrame.height - frame.height - Self.edgePadding * 2)
        let xRatio = min(1, max(0, (frame.origin.x - (screenFrame.minX + Self.edgePadding)) / availW))
        let yRatio = min(1, max(0, (frame.origin.y - (screenFrame.minY + Self.edgePadding)) / availH))
        vm.islandPosition = .custom
        UserDefaults.standard.set(IslandPositionPreset.custom.rawValue, forKey: "islandPositionPreset")
        UserDefaults.standard.set(Double(xRatio), forKey: "islandCustomXRatio")
        UserDefaults.standard.set(Double(yRatio), forKey: "islandCustomYRatio")
    }

    private static func resolvedOrigin(
        preset: IslandPositionPreset,
        screenFrame: NSRect,
        width: CGFloat,
        height: CGFloat
    ) -> NSPoint {
        let raw: NSPoint
        switch preset {
        case .bottomCenter:
            raw = NSPoint(x: screenFrame.midX - width / 2, y: screenFrame.minY + bottomMargin)
        case .bottomLeft:
            raw = NSPoint(x: screenFrame.minX + edgePadding, y: screenFrame.minY + bottomMargin)
        case .bottomRight:
            raw = NSPoint(x: screenFrame.maxX - width - edgePadding, y: screenFrame.minY + bottomMargin)
        case .topCenter:
            raw = NSPoint(x: screenFrame.midX - width / 2, y: screenFrame.maxY - height - topMargin)
        case .custom:
            if UserDefaults.standard.object(forKey: "islandCustomXRatio") != nil,
               UserDefaults.standard.object(forKey: "islandCustomYRatio") != nil {
                let xRatio = CGFloat(UserDefaults.standard.double(forKey: "islandCustomXRatio"))
                let yRatio = CGFloat(UserDefaults.standard.double(forKey: "islandCustomYRatio"))
                let availW = max(0, screenFrame.width - width - edgePadding * 2)
                let availH = max(0, screenFrame.height - height - edgePadding * 2)
                raw = NSPoint(
                    x: screenFrame.minX + edgePadding + availW * min(1, max(0, xRatio)),
                    y: screenFrame.minY + edgePadding + availH * min(1, max(0, yRatio))
                )
            } else {
                raw = NSPoint(x: screenFrame.midX - width / 2, y: screenFrame.minY + bottomMargin)
            }
        }
        return clampedOrigin(raw, in: screenFrame, width: width, height: height)
    }

    private static func clampedOrigin(_ origin: NSPoint, in screenFrame: NSRect, width: CGFloat, height: CGFloat) -> NSPoint {
        let minX = screenFrame.minX + edgePadding
        let maxX = max(minX, screenFrame.maxX - width - edgePadding)
        let minY = screenFrame.minY + edgePadding
        let maxY = max(minY, screenFrame.maxY - height - edgePadding)
        return NSPoint(
            x: min(maxX, max(minX, origin.x)),
            y: min(maxY, max(minY, origin.y))
        )
    }

    private func currentPanelScreenVisibleFrame() -> NSRect {
        if let screen = panel.screen {
            return screen.visibleFrame
        }
        return activeScreenVisibleFrame()
    }

    private func activeScreenVisibleFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func updatePanelPresentation(expanded: Bool) {
        resizeGeneration &+= 1
        let generation = resizeGeneration
        let screenFrame = currentPanelScreenVisibleFrame()
        if expanded {
            if panel.allowKeyFocus && panel.isKeyWindow { return }
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
                previousApp = front
            }
            panel.allowKeyFocus = true
            let current = panel.frame
            let deltaH = Self.expandedHeight - current.height
            // If anchored in upper half of screen, expand downward cleanly; otherwise keep bottom anchor.
            let isUpperHalf = current.midY > screenFrame.midY
            let rawOrigin = NSPoint(
                x: current.origin.x,
                y: isUpperHalf ? (current.origin.y - deltaH) : current.origin.y
            )
            let origin = Self.clampedOrigin(rawOrigin, in: screenFrame, width: Self.panelWidth, height: Self.expandedHeight)
            panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: Self.expandedHeight)), display: true)
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.resignKey()
            panel.allowKeyFocus = false
            // Shrink the transparent host after the morph while keeping the user's anchor.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.resizeGeneration == generation, !self.vm.isExpanded else { return }
                let screen = self.currentPanelScreenVisibleFrame()
                let current = self.panel.frame
                let deltaH = current.height - Self.collapsedHeight
                let isUpperHalf = current.midY > screen.midY
                let rawOrigin = NSPoint(
                    x: current.origin.x,
                    y: isUpperHalf ? (current.origin.y + deltaH) : current.origin.y
                )
                let origin = Self.clampedOrigin(rawOrigin, in: screen, width: Self.panelWidth, height: Self.collapsedHeight)
                self.panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: Self.collapsedHeight)), display: false)
            }
            panel.orderFrontRegardless()
            if let prev = previousApp, !prev.isTerminated {
                prev.activate(options: [])
            }
            previousApp = nil
        }
    }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Non-activating, click-through surface in the target display's point space.
@MainActor
public final class AnnotationOverlayController {
    private let panel: OverlayPanel
    private let canvas: AnnotationCanvasView
    private var clearTask: Task<Void, Never>?

    public init() {
        let frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        canvas = AnnotationCanvasView(frame: NSRect(origin: .zero, size: frame.size))
        panel = OverlayPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = canvas
        panel.orderFrontRegardless()
    }

    isolated deinit {
        // A running display link can retain the canvas beyond its controller.
        canvas.hidePointerGuide()
    }

    public var windowID: CGWindowID { CGWindowID(panel.windowNumber) }

    public func clear() {
        clearTask?.cancel()
        clearTask = nil
        canvas.ink.clearAnswer()
        canvas.ink.clearDrawing()
        canvas.hidePointerGuide()
    }

    private func present(on frame: CGRect) {
        // Local ink and in-flight events belong to the previous display.
        if panel.frame != frame {
            clear()
            panel.setFrame(frame, display: false)
            canvas.frame = CGRect(origin: .zero, size: frame.size)
        }
        panel.orderFrontRegardless()
    }

    public func pulse() {
        // Slow verification may outlive the guide. In that case the system
        // pointer is the only available click location.
        if canvas.target == nil, let location = CGEvent(source: nil)?.location {
            guidePointer(to: Point2D(x: location.x, y: location.y), label: nil, movesPointer: false)
        }
        panel.orderFrontRegardless()
        canvas.pulse()
        SoundFeedback.shared.playActionClick()
    }

    public func showAnnotations(_ annotations: [ScreenAnnotation], display: DisplayDescriptor, imageSize: (Int, Int)) {
        clearTask?.cancel()
        let mapper = CoordinateMapper(primaryDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height)
        let frame = mapper.cgRectToAppKitRect(display.cgBounds)
        present(on: CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height))
        canvas.ink.clearDrawing()
        guard imageSize.0 > 0, imageSize.1 > 0 else { return }
        func localPoint(_ pixel: Point2D) -> CGPoint {
            let p = mapper.imagePixelToDisplayLocalAppKitPoint(pixel: pixel, imageWidth: imageSize.0,
                                                              imageHeight: imageSize.1, display: display)
            return CGPoint(x: p.x, y: p.y)
        }
        let items = annotations.prefix(12)
        for item in items {
            let rect = item.rect.map {
                let r = mapper.imageRectToDisplayLocalAppKitRect(rect: $0, imageWidth: imageSize.0,
                                                                imageHeight: imageSize.1, display: display)
                return CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            }
            canvas.ink.draw(item, rect: rect, point: item.point.map(localPoint), end: item.toPoint.map(localPoint),
                            points: item.points?.map(localPoint) ?? [])
        }
        canvas.ink.finishDrawing()
        guard canvas.ink.hasDrawing else { return }
        SoundFeedback.shared.playAnnotation()
        if let rawTTL = items.map(\.ttlSeconds).filter(\.isFinite).max(), rawTTL > 0 {
            // Balance annotation duration: never vanish prematurely after the pencil finishes drawing,
            // scale gently with multiple annotations/labels, and stay synchronized if an answer card appears.
            let labelChars = items.compactMap(\.label).reduce(0) { $0 + $1.count }
            let baseReadTime = 6.5 + Double(max(0, items.count - 1)) * 1.4 + Double(labelChars) / 28.0
            let balancedTTL = min(14.0, max(baseReadTime, rawTTL))
            let lifetime = max(balancedTTL, canvas.ink.drawingDuration + 4.5)
            scheduleDrawingClear(after: lifetime)
        }
    }

    private func scheduleDrawingClear(after seconds: Double) {
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(50)) } catch { return }
            self?.canvas.ink.clearDrawing()
        }
    }

    public func guidePointer(to cgPoint: Point2D, label: String?, movesPointer: Bool) {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard let display = displays.first(where: {
            cgPoint.x >= $0.cgBounds.minX && cgPoint.x < $0.cgBounds.maxX &&
            cgPoint.y >= $0.cgBounds.minY && cgPoint.y < $0.cgBounds.maxY
        }) else { return }

        let mapper = CoordinateMapper(primaryDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height)
        let frame = mapper.cgRectToAppKitRect(display.cgBounds)
        present(on: CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height))
        let target = mapper.cgPointToAppKitPoint(cgPoint)
        canvas.guide(to: panel.convertPoint(fromScreen: CGPoint(x: target.x, y: target.y)),
                     global: cgPoint, displays: displays.map(\.cgBounds), label: label, moving: movesPointer)
    }

    public func showCursorSpeechBubble(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let mouse = NSEvent.mouseLocation
        if !canvas.ink.hasDrawing, canvas.target == nil,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            present(on: screen.frame)
        } else {
            panel.orderFrontRegardless()
        }
        let cardDuration = canvas.ink.write(text, fallback: canvas.target ?? panel.convertPoint(fromScreen: mouse))
        // Keep active annotations visible for at least the full reading duration of the linked answer card.
        if canvas.ink.hasDrawing {
            scheduleDrawingClear(after: max(cardDuration + 0.4, canvas.ink.drawingDuration + 4.5))
        }
    }
}

@MainActor
private final class AnnotationCanvasView: NSView {
    lazy var ink = SpatialInk(host: self)
    private(set) var target: CGPoint?
    private let sprite = AgentCursorView()
    private let eventSource = CGEventSource(stateID: .privateState)
    private var systemCursorHidden = false
    private var cursorDisplay = CGDirectDisplayID()
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var cursorTimeout: Task<Void, Never>?
    private var flight: Flight?
    private var pressStart: CFTimeInterval?
    private var link: CADisplayLink?
    private var dismissal: Task<Void, Never>?
    private var fadeStart: CFTimeInterval?
    private var ripples: [CALayer] = []
    private var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private struct Flight {
        let path: PointerTrajectory
        let destination: Point2D
        let start: CFTimeInterval
        let postsEvents: Bool
        var duration: Double { min(0.48, max(0.14, path.duration)) }

        func sample(_ elapsed: Double) -> Point2D {
            path.position(at: min(1, max(0, elapsed / duration)) * path.duration)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        sprite.isHidden = true
        addSubview(sprite)
        NotificationCenter.default.addObserver(self, selector: #selector(willTerminate(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    // An accessory app can receive success from CGDisplayHideCursor while
    // WindowServer ignores it. Use the optional connection setting once.
    private static let enableBackgroundCursor: Void = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return }
        defer { dlclose(handle) }
        guard let get = dlsym(handle, "_CGSDefaultConnection"),
              let set = dlsym(handle, "CGSSetConnectionProperty") else { return }
        typealias Connection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let id = unsafeBitCast(get, to: Connection.self)()
        _ = unsafeBitCast(set, to: SetProperty.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }()

    private func hideSystemCursor() {
        // A sleeping or disconnected display may stop delivering animation ticks.
        cursorTimeout?.cancel()
        cursorTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.hidePointerGuide()
        }
        guard !systemCursorHidden else { return }
        _ = Self.enableBackgroundCursor
        cursorDisplay = CGMainDisplayID()
        systemCursorHidden = CGDisplayHideCursor(cursorDisplay) == .success
        guard systemCursorHidden else { return }

        // Yield even below the turn cancellation monitor's motion threshold.
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                          .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.yieldToUser(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.yieldToUser(event)
            return event
        }
    }

    private func yieldToUser(_ event: NSEvent) {
        if event.type == .keyDown && event.keyCode != 53 { return }
        if let cg = event.cgEvent {
            if cg.getIntegerValueField(.eventSourceUserData) == MacOSInputController.syntheticEventMarker { return }
            if cg.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) { return }
        }
        hidePointerGuide()
    }

    private func showSystemCursor() {
        cursorTimeout?.cancel()
        cursorTimeout = nil
        guard systemCursorHidden else { return }
        systemCursorHidden = false
        CGDisplayShowCursor(cursorDisplay)
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    func guide(to target: CGPoint, global: Point2D, displays: [Rect2D], label: String?, moving: Bool) {
        guard NSEvent.pressedMouseButtons == 0 else { hidePointerGuide(); return }
        hideSystemCursor()
        dismissal?.cancel()
        fadeStart = nil
        pressStart = nil
        flight = nil
        self.target = target
        sprite.alphaValue = 1
        sprite.isHidden = false
        sprite.orient(toward: target, in: bounds)
        ink.showActivity(label, at: target)

        let mouse = CGEvent(source: nil)?.location ?? CGPoint(x: global.x, y: global.y)
        let start = Point2D(x: mouse.x, y: mouse.y)
        let postsEvents = moving && AXIsProcessTrusted()
        if !reduced, hypot(global.x - start.x, global.y - start.y) > 2,
           let path = PointerTrajectory(start: start, target: global, displays: displays) {
            flight = Flight(path: path, destination: global, start: CACurrentMediaTime(), postsEvents: postsEvents)
            startTicks()
        } else {
            if postsEvents { postMove(global) }
            sprite.update(tip: target)
            settle()
        }
    }

    private func postMove(_ point: Point2D) {
        let location = CGPoint(x: point.x, y: point.y)
        let event = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved,
                            mouseCursorPosition: location, mouseButton: .left)
        event?.setIntegerValueField(.eventSourceUserData, value: MacOSInputController.syntheticEventMarker)
        event?.post(tap: .cghidEventTap)
    }

    private func startTicks() {
        if link == nil {
            let link = displayLink(target: self, selector: #selector(tick))
            self.link = link
            link.add(to: .main, forMode: .common)
        }
        tick()
    }

    private func stopTicks() {
        link?.invalidate()
        link = nil
    }

    private func settle() {
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1600), tolerance: .milliseconds(20)) } catch { return }
            guard let self else { return }
            fadeStart = CACurrentMediaTime()
            startTicks()
        }
        if pressStart == nil { stopTicks() }
    }

    func pulse() {
        guard let target else { return }
        hideSystemCursor()
        // The input controller already delivered the click. Never send a late
        // hover sample after it, even if WindowServer delayed the last frame.
        flight = nil
        fadeStart = nil
        sprite.alphaValue = 1
        ink.activity?.alphaValue = 1
        sprite.update(tip: target)
        pressStart = reduced ? nil : CACurrentMediaTime()
        ripple(at: target)
        settle()
        if pressStart != nil { startTicks() }
    }

    @objc private func tick() {
        guard let target else { stopTicks(); return }
        let now = CACurrentMediaTime()
        if let fadeStart {
            let t = min(1, (now - fadeStart) / 0.22)
            let alpha = 1 - t * t * (3 - 2 * t)
            sprite.alphaValue = alpha
            ink.activity?.alphaValue = alpha
            if t >= 1 { hidePointerGuide() }
            return
        }
        if let flight {
            guard NSEvent.pressedMouseButtons == 0 else { hidePointerGuide(); return }
            let elapsed = reduced ? flight.duration : now - flight.start
            let point = flight.sample(elapsed)
            if flight.postsEvents { postMove(point) }
            let tip = CGPoint(x: target.x + (point.x - flight.destination.x),
                              y: target.y - (point.y - flight.destination.y))
            if elapsed >= flight.duration {
                self.flight = nil
                sprite.update(tip: target)
                settle()
            } else {
                let previous = flight.sample(elapsed - 0.016)
                let lean = 0.13 * tanh((previous.x - point.x + 0.25 * (point.y - previous.y)) / 38)
                sprite.update(tip: tip, lean: lean)
            }
        } else if let pressStart {
            let t = min(1, (now - pressStart) / 0.24)
            let compression = sin(.pi * pow(t, 0.62)) * pow(1 - t, 1.2)
            sprite.update(tip: target, scale: 1 - 0.19 * compression)
            if t >= 1 { self.pressStart = nil; stopTicks() }
        } else {
            stopTicks()
        }
    }

    private func ripple(at point: CGPoint) {
        guard let layer else { return }
        // Each burst has its own fixed origin, independent of subsequent moves.
        let burst = CALayer()
        burst.position = point
        layer.addSublayer(burst)
        ripples.append(burst)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak burst] in
            MainActor.assumeIsolated {
                burst?.removeFromSuperlayer()
                self?.ripples.removeAll { $0 === burst }
            }
        }
        let ring = CAShapeLayer()
        let radius: CGFloat = reduced ? 10 : 21
        ring.path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.cgColor
        ring.lineWidth = 1.4
        ring.shadowColor = NSColor.black.cgColor
        ring.shadowOpacity = 0.55
        ring.shadowOffset = .zero
        ring.shadowRadius = 1.2
        ring.opacity = 0
        burst.addSublayer(ring)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.94
        fade.toValue = 0
        let expand = CABasicAnimation(keyPath: "transform.scale")
        expand.fromValue = 0.28
        expand.toValue = 1
        let group = CAAnimationGroup()
        group.animations = reduced ? [fade] : [expand, fade]
        group.duration = reduced ? 0.18 : 0.36
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(group, forKey: "pulse")
        CATransaction.commit()
    }

    @objc private func willTerminate(_ notification: Notification) {
        hidePointerGuide()
    }

    func hidePointerGuide() {
        dismissal?.cancel()
        dismissal = nil
        stopTicks()
        target = nil
        flight = nil
        pressStart = nil
        fadeStart = nil
        sprite.isHidden = true
        showSystemCursor()
        ink.showActivity(nil, at: .zero)
        ripples.forEach { $0.removeFromSuperlayer() }
        ripples.removeAll()
    }
}

/// Only this small surface redraws during a flight. Rotation, compression
/// and edge mirroring all use the hotspot as the origin.
@MainActor
private final class AgentCursorView: NSView {
    private let fill = NSGradient(starting: NSColor(white: 0.29, alpha: 0.98),
                                  ending: NSColor(white: 0.045, alpha: 0.97))
    private var lean: CGFloat = 0
    private var scale: CGFloat = 1
    private var flipX: CGFloat = 1
    private var flipY: CGFloat = 1

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func orient(toward target: CGPoint, in bounds: CGRect) {
        flipX = target.x > bounds.maxX - 24 ? -1 : 1
        flipY = target.y < bounds.minY + 26 ? -1 : 1
    }

    func update(tip: CGPoint, lean: CGFloat = 0, scale: CGFloat = 1) {
        setFrameOrigin(CGPoint(x: tip.x - bounds.midX, y: tip.y - bounds.midY))
        self.lean = lean
        self.scale = scale
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: bounds.midX, y: bounds.midY)
        ctx.rotate(by: lean)
        ctx.scaleBy(x: flipX * scale, y: flipY * scale)
        let arrow = NSBezierPath()
        arrow.move(to: .zero)
        arrow.line(to: CGPoint(x: 2.4, y: -19.7))
        arrow.curve(to: CGPoint(x: 4.3, y: -20.2), controlPoint1: CGPoint(x: 2.6, y: -21),
                    controlPoint2: CGPoint(x: 3.6, y: -21.1))
        arrow.line(to: CGPoint(x: 8.7, y: -14.1))
        arrow.curve(to: CGPoint(x: 10.7, y: -12.9), controlPoint1: CGPoint(x: 9.2, y: -13.4),
                    controlPoint2: CGPoint(x: 9.8, y: -13))
        arrow.line(to: CGPoint(x: 17.7, y: -12.1))
        arrow.curve(to: CGPoint(x: 18.1, y: -10.2), controlPoint1: CGPoint(x: 19, y: -12),
                    controlPoint2: CGPoint(x: 19.2, y: -10.8))
        arrow.close()
        arrow.lineJoinStyle = .round
        ctx.setShadow(offset: CGSize(width: 0, height: -1.4), blur: 2.8,
                      color: NSColor.black.withAlphaComponent(0.52).cgColor)
        NSColor(white: 0.07, alpha: 1).setFill()
        arrow.fill()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        if !solid { fill?.draw(in: arrow, angle: -70) }
        NSColor.white.setStroke()
        arrow.lineWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1.8 : 1.25
        arrow.stroke()
    }
}
