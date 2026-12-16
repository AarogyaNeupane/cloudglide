import AppKit
import SwiftUI
import QuartzCore
import CloudglideCore
import CloudglideMacOS

/// Floating borderless panel for the Sirius-inspired Liquid Glass pill & composer.
/// Activates cleanly when the composer opens so keyboard typing works 100%, returns focus to the
/// user's previous app on send or close, and handles collapsed pill dragging natively in AppKit
/// screen coordinates so movement is 120Hz smooth with zero SwiftUI gesture conflicts.
public final class FloatingIslandPanel: NSPanel {
    public var allowKeyFocus: Bool = false
    var canBeginNativeDrag: ((_ event: NSEvent) -> Bool)?
    var onNativeDragBegan: (() -> Void)?
    var onNativeDragMoved: ((_ startOrigin: NSPoint, _ startMouse: NSPoint, _ currentMouse: NSPoint) -> Void)?
    var onNativeDragEnded: (() -> Void)?

    private var pendingDragDownScreen: NSPoint?
    private var pendingDragStartOrigin: NSPoint?
    private static let dragActivationThreshold: CGFloat = 5.0

    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // FloatingIslandWindowController clamps the visible pill geometry directly; bypassing
        // AppKit's default frame clamping lets the transparent top/side padding overhang the
        // menu bar and screen edges so the visible pill can reach right up to the top cleanly.
        frameRect
    }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if event.clickCount == 1, canBeginNativeDrag?(event) == true {
                pendingDragDownScreen = NSEvent.mouseLocation
                pendingDragStartOrigin = frame.origin
            } else {
                pendingDragDownScreen = nil
                pendingDragStartOrigin = nil
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            if let startMouse = pendingDragDownScreen,
               let startOrigin = pendingDragStartOrigin,
               canBeginNativeDrag?(event) == true {
                let currentMouse = NSEvent.mouseLocation
                let dist = hypot(currentMouse.x - startMouse.x, currentMouse.y - startMouse.y)
                if dist < Self.dragActivationThreshold {
                    super.sendEvent(event)
                    return
                }
                pendingDragDownScreen = nil
                pendingDragStartOrigin = nil
                // Cancel any pressed SwiftUI control cleanly without firing its click action.
                if let cancelUp = NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: NSPoint(x: -10_000, y: -10_000),
                    modifierFlags: [],
                    timestamp: event.timestamp,
                    windowNumber: windowNumber,
                    context: nil,
                    eventNumber: event.eventNumber,
                    clickCount: 1,
                    pressure: 0
                ) {
                    super.sendEvent(cancelUp)
                }
                runNativeDragLoop(startOrigin: startOrigin, startMouse: startMouse, initialMouse: currentMouse)
                return
            }
            super.sendEvent(event)

        case .leftMouseUp:
            pendingDragDownScreen = nil
            pendingDragStartOrigin = nil
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }

    private func runNativeDragLoop(startOrigin: NSPoint, startMouse: NSPoint, initialMouse: NSPoint) {
        onNativeDragBegan?()
        onNativeDragMoved?(startOrigin, startMouse, initialMouse)
        while let next = NSApp.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            switch next.type {
            case .leftMouseDragged:
                onNativeDragMoved?(startOrigin, startMouse, NSEvent.mouseLocation)
            case .leftMouseUp:
                onNativeDragEnded?()
                return
            case .keyDown:
                if next.keyCode == 53 { // Escape restores starting origin cleanly
                    setFrameOrigin(startOrigin)
                    onNativeDragEnded?()
                    return
                }
            default:
                break
            }
        }
        onNativeDragEnded?()
    }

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
    private var wasSnappedCenterDuringDrag = false

    private static let panelWidth: CGFloat = 568
    private static let collapsedHeight: CGFloat = 216
    private static let expandedHeight: CGFloat = 368
    // Visual dimensions of the collapsed pill inside the 216pt host panel:
    // 86pt transparent headroom below + 40pt pill + 90pt transparent headroom above.
    // This symmetric buffer lets the Living Constellation bloom cleanly ABOVE or BELOW
    // the pill with zero clipping and zero pixel jump when crossing the top-edge threshold.
    private static let collapsedVisualWidth: CGFloat = 240
    private static let collapsedVisualHeight: CGFloat = 40
    private static let collapsedBottomPadding: CGFloat = 86
    private static let topEdgeFlipThreshold: CGFloat = 96
    private static var collapsedHorizontalInset: CGFloat { (panelWidth - collapsedVisualWidth) / 2 }

    private static let edgePadding: CGFloat = 10
    private static let bottomMargin: CGFloat = 22
    private static let topMargin: CGFloat = 10
    private static let centerSnapThreshold: CGFloat = 18
    private static let verticalSnapThreshold: CGFloat = 14

    public init(vm: CloudglideViewModel) {
        self.vm = vm
        let rootView = FloatingIslandView(vm: vm)
        self.hostingView = NSHostingView(rootView: rootView)

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialHeight = Self.collapsedHeight
        let initialOrigin = Self.resolvedOrigin(
            preset: vm.islandPosition,
            screenFrame: screenFrame,
            expanded: false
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

        panel.canBeginNativeDrag = { [weak self] event in
            guard let self else { return false }
            guard self.vm.pendingConfirmation == nil else { return false }
            if !self.vm.isExpanded { return true }
            // When expanded (Welcome, Settings, Composer), allow smooth 120Hz dragging from
            // the top chrome strip without ever interfering with text selection or scrolling.
            let localY = event.locationInWindow.y
            let nearTopStrip = localY >= (self.panel.frame.height - 62)
            let hitView = self.panel.contentView?.hitTest(event.locationInWindow)
            let isTextEditor = (hitView is NSTextView) || (hitView is NSTextField)
            return nearTopStrip && !isTextEditor
        }
        panel.onNativeDragBegan = { [weak self] in
            self?.handleNativeDragBegan()
        }
        panel.onNativeDragMoved = { [weak self] startOrigin, startMouse, currentMouse in
            self?.handleNativeDragMoved(startOrigin: startOrigin, startMouse: startMouse, currentMouse: currentMouse)
        }
        panel.onNativeDragEnded = { [weak self] in
            self?.handleNativeDragEnded()
        }

        updateNearTopEdge(panelOrigin: initialOrigin, in: screenFrame, expanded: false)

        vm.onExpandStateChanged = { [weak self] expanded in
            self?.updatePanelPresentation(expanded: expanded)
        }
        vm.onIslandPositionPresetChanged = { [weak self] preset in
            self?.applyPositionPreset(preset, animated: true)
        }
        vm.onCenterIslandRequested = { [weak self] in
            self?.centerOnActiveScreen(animated: true)
        }
        vm.onHideIslandRequested = { [weak self] in
            self?.hide()
        }
    }

    public var windowID: CGWindowID {
        CGWindowID(panel.windowNumber)
    }

    public func show() {
        let expanded = vm.isExpanded
        let height = expanded ? Self.expandedHeight : Self.collapsedHeight
        let screenFrame = activeScreenVisibleFrame()
        let origin = Self.resolvedOrigin(
            preset: vm.islandPosition,
            screenFrame: screenFrame,
            expanded: expanded
        )
        updateNearTopEdge(panelOrigin: origin, in: screenFrame, expanded: expanded)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: height)), display: true)
        panel.orderFrontRegardless()
    }

    public func hide() {
        resizeGeneration &+= 1
        panel.resignKey()
        panel.allowKeyFocus = false
        panel.orderOut(nil)
        if let prev = previousApp, !prev.isTerminated {
            prev.activate(options: [])
        }
        previousApp = nil
    }

    public func centerOnActiveScreen(animated: Bool = true) {
        let expanded = vm.isExpanded
        let height = expanded ? Self.expandedHeight : Self.collapsedHeight
        let screenFrame = activeScreenVisibleFrame()
        let origin = Self.resolvedOrigin(
            preset: .bottomCenter,
            screenFrame: screenFrame,
            expanded: expanded
        )
        let target = NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: height))
        updateNearTopEdge(panelOrigin: origin, in: screenFrame, expanded: expanded)
        panel.setFrame(target, display: true, animate: animated)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        panel.orderFrontRegardless()
    }

    private func applyPositionPreset(_ preset: IslandPositionPreset, animated: Bool) {
        let expanded = vm.isExpanded
        let height = expanded ? Self.expandedHeight : Self.collapsedHeight
        let screenFrame = currentPanelScreenVisibleFrame()
        let origin = Self.resolvedOrigin(
            preset: preset,
            screenFrame: screenFrame,
            expanded: expanded
        )
        let target = NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: height))
        updateNearTopEdge(panelOrigin: origin, in: screenFrame, expanded: expanded)
        panel.setFrame(target, display: true, animate: animated)
        if preset == .bottomCenter || preset == .topCenter {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        }
    }

    private func handleNativeDragBegan() {
        wasSnappedCenterDuringDrag = false
        vm.isDraggingIsland = true
        vm.isSnappedToCenter = false
    }

    private func handleNativeDragMoved(startOrigin: NSPoint, startMouse: NSPoint, currentMouse: NSPoint) {
        let screenFrame = NSScreen.screens.first(where: { NSMouseInRect(currentMouse, $0.frame, false) })?.visibleFrame
            ?? currentPanelScreenVisibleFrame()

        var rawX = startOrigin.x + (currentMouse.x - startMouse.x)
        var rawY = startOrigin.y + (currentMouse.y - startMouse.y)

        // Magnetic horizontal center snap for exact alignment
        let centerX = screenFrame.midX - Self.panelWidth / 2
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

        if vm.isExpanded {
            let clamped = Self.clampedExpandedOrigin(NSPoint(x: rawX, y: rawY), in: screenFrame)
            panel.setFrameOrigin(clamped)
            return
        }

        // Gentle magnetic snap to canonical bottom and top resting rails
        let bottomRailY = Self.bottomRailY(in: screenFrame)
        let topRailY = Self.topRailY(in: screenFrame)
        if abs(rawY - bottomRailY) <= Self.verticalSnapThreshold {
            rawY = bottomRailY
        } else if abs(rawY - topRailY) <= Self.verticalSnapThreshold {
            rawY = topRailY
        }

        let clamped = Self.clampedCollapsedOrigin(NSPoint(x: rawX, y: rawY), in: screenFrame)
        updateNearTopEdge(panelOrigin: clamped, in: screenFrame, expanded: false)
        panel.setFrameOrigin(clamped)
    }

    private func updateNearTopEdge(panelOrigin: NSPoint, in screenFrame: NSRect, expanded: Bool) {
        let collapsed = expanded
            ? Self.resolvedOrigin(preset: vm.islandPosition, screenFrame: screenFrame, expanded: false)
            : panelOrigin
        let pillBottomY = collapsed.y + Self.collapsedBottomPadding
        let pillTopY = pillBottomY + Self.collapsedVisualHeight
        let pillMidY = pillBottomY + Self.collapsedVisualHeight / 2
        let nearTop = (screenFrame.maxY - pillTopY) < Self.topEdgeFlipThreshold
        let anchorTop = pillMidY > screenFrame.midY
        // At a side rail, expand the wider transcript inwards without moving the launcher.
        if !vm.isDraggingIsland || vm.isListening || vm.isPushToTalkActive {
            let clearance = Self.edgePadding + FloatingIslandView.voicePreviewWidth / 2
            let center = collapsed.x + Self.panelWidth / 2
            let offset = min(screenFrame.maxX - clearance, max(screenFrame.minX + clearance, center)) - center
            if abs(vm.voicePreviewOffset - offset) > 0.5 || (offset == 0 && vm.voicePreviewOffset != 0) {
                vm.voicePreviewOffset = offset
            }
        }
        if vm.islandNearTopEdge != nearTop {
            vm.islandNearTopEdge = nearTop
        }
        if vm.islandExpandedAnchorTop != anchorTop {
            vm.islandExpandedAnchorTop = anchorTop
        }
    }

    private func handleNativeDragEnded() {
        wasSnappedCenterDuringDrag = false
        vm.isDraggingIsland = false
        vm.isSnappedToCenter = false
        let screenFrame = currentPanelScreenVisibleFrame()
        let origin = panel.frame.origin
        let centerX = screenFrame.midX - Self.panelWidth / 2
        let bottomRailY = Self.bottomRailY(in: screenFrame)
        let topRailY = Self.topRailY(in: screenFrame)

        if vm.isExpanded {
            // Translate expanded panel position back to its equivalent collapsed anchor so
            // collapsing returns smoothly to the exact spot where the user dropped the island.
            let expandedAnchorTop = vm.islandExpandedAnchorTop
            let collapsedY: CGFloat
            if expandedAnchorTop {
                let pillTopY = origin.y + Self.expandedHeight - 6
                collapsedY = pillTopY - Self.collapsedVisualHeight - Self.collapsedBottomPadding
            } else {
                let pillBottomY = origin.y + 6
                collapsedY = pillBottomY - Self.collapsedBottomPadding
            }
            let clamped = Self.clampedCollapsedOrigin(NSPoint(x: origin.x, y: collapsedY), in: screenFrame)
            let bounds = Self.collapsedOriginBounds(in: screenFrame)
            let spanX = max(1, bounds.maxX - bounds.minX)
            let spanY = max(1, bounds.maxY - bounds.minY)
            let xRatio = min(1, max(0, (clamped.x - bounds.minX) / spanX))
            let yRatio = min(1, max(0, (clamped.y - bounds.minY) / spanY))
            vm.islandPosition = .custom
            UserDefaults.standard.set(IslandPositionPreset.custom.rawValue, forKey: "islandPositionPreset")
            UserDefaults.standard.set(Double(xRatio), forKey: "islandCustomXRatio")
            UserDefaults.standard.set(Double(yRatio), forKey: "islandCustomYRatio")
            updateNearTopEdge(panelOrigin: clamped, in: screenFrame, expanded: false)
            return
        }

        defer {
            // Always synchronize edge orientation & voice preview offset (including after Escape cancel).
            updateNearTopEdge(panelOrigin: origin, in: screenFrame, expanded: false)
        }

        if abs(origin.x - centerX) <= 4 && abs(origin.y - bottomRailY) <= 4 {
            vm.islandPosition = .bottomCenter
            UserDefaults.standard.set(IslandPositionPreset.bottomCenter.rawValue, forKey: "islandPositionPreset")
            UserDefaults.standard.removeObject(forKey: "islandCustomXRatio")
            UserDefaults.standard.removeObject(forKey: "islandCustomYRatio")
            return
        }
        if abs(origin.x - centerX) <= 4 && abs(origin.y - topRailY) <= 4 {
            vm.islandPosition = .topCenter
            UserDefaults.standard.set(IslandPositionPreset.topCenter.rawValue, forKey: "islandPositionPreset")
            UserDefaults.standard.removeObject(forKey: "islandCustomXRatio")
            UserDefaults.standard.removeObject(forKey: "islandCustomYRatio")
            return
        }

        let bounds = Self.collapsedOriginBounds(in: screenFrame)
        let spanX = max(1, bounds.maxX - bounds.minX)
        let spanY = max(1, bounds.maxY - bounds.minY)
        let xRatio = min(1, max(0, (origin.x - bounds.minX) / spanX))
        let yRatio = min(1, max(0, (origin.y - bounds.minY) / spanY))
        vm.islandPosition = .custom
        UserDefaults.standard.set(IslandPositionPreset.custom.rawValue, forKey: "islandPositionPreset")
        UserDefaults.standard.set(Double(xRatio), forKey: "islandCustomXRatio")
        UserDefaults.standard.set(Double(yRatio), forKey: "islandCustomYRatio")
    }

    private static func bottomRailY(in screenFrame: NSRect) -> CGFloat {
        screenFrame.minY + bottomMargin - collapsedBottomPadding
    }

    private static func topRailY(in screenFrame: NSRect) -> CGFloat {
        screenFrame.maxY - topMargin - (collapsedBottomPadding + collapsedVisualHeight)
    }

    private static func collapsedOriginBounds(in screenFrame: NSRect) -> (minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat) {
        let minX = screenFrame.minX + edgePadding - collapsedHorizontalInset
        let maxX = max(minX, screenFrame.maxX - edgePadding - (panelWidth - collapsedHorizontalInset))
        let minY = screenFrame.minY + edgePadding - collapsedBottomPadding
        let maxY = max(minY, screenFrame.maxY - edgePadding - (collapsedBottomPadding + collapsedVisualHeight))
        return (minX, maxX, minY, maxY)
    }

    private static func clampedCollapsedOrigin(_ origin: NSPoint, in screenFrame: NSRect) -> NSPoint {
        let b = collapsedOriginBounds(in: screenFrame)
        return NSPoint(
            x: min(b.maxX, max(b.minX, origin.x)),
            y: min(b.maxY, max(b.minY, origin.y))
        )
    }

    private static func clampedExpandedOrigin(_ origin: NSPoint, in screenFrame: NSRect) -> NSPoint {
        let minX = screenFrame.minX + edgePadding
        let maxX = max(minX, screenFrame.maxX - panelWidth - edgePadding)
        let minY = screenFrame.minY + edgePadding
        let maxY = max(minY, screenFrame.maxY - expandedHeight - edgePadding)
        return NSPoint(
            x: min(maxX, max(minX, origin.x)),
            y: min(maxY, max(minY, origin.y))
        )
    }

    private static func resolvedOrigin(
        preset: IslandPositionPreset,
        screenFrame: NSRect,
        expanded: Bool
    ) -> NSPoint {
        let b = collapsedOriginBounds(in: screenFrame)
        let centerX = screenFrame.midX - panelWidth / 2
        let collapsedRaw: NSPoint
        switch preset {
        case .bottomCenter:
            collapsedRaw = NSPoint(x: centerX, y: bottomRailY(in: screenFrame))
        case .bottomLeft:
            collapsedRaw = NSPoint(x: b.minX, y: bottomRailY(in: screenFrame))
        case .bottomRight:
            collapsedRaw = NSPoint(x: b.maxX, y: bottomRailY(in: screenFrame))
        case .topCenter:
            collapsedRaw = NSPoint(x: centerX, y: topRailY(in: screenFrame))
        case .custom:
            if UserDefaults.standard.object(forKey: "islandCustomXRatio") != nil,
               UserDefaults.standard.object(forKey: "islandCustomYRatio") != nil {
                let xRatio = CGFloat(UserDefaults.standard.double(forKey: "islandCustomXRatio"))
                let yRatio = CGFloat(UserDefaults.standard.double(forKey: "islandCustomYRatio"))
                collapsedRaw = NSPoint(
                    x: b.minX + (b.maxX - b.minX) * min(1, max(0, xRatio)),
                    y: b.minY + (b.maxY - b.minY) * min(1, max(0, yRatio))
                )
            } else {
                collapsedRaw = NSPoint(x: centerX, y: bottomRailY(in: screenFrame))
            }
        }
        let collapsed = clampedCollapsedOrigin(collapsedRaw, in: screenFrame)
        guard expanded else { return collapsed }

        let pillBottomY = collapsed.y + collapsedBottomPadding
        let pillTopY = pillBottomY + collapsedVisualHeight
        let pillMidY = pillBottomY + collapsedVisualHeight / 2
        let isUpperHalf = pillMidY > screenFrame.midY
        let expandedY: CGFloat
        if isUpperHalf {
            expandedY = pillTopY - expandedHeight + 6
        } else {
            expandedY = pillBottomY - 6
        }
        return clampedExpandedOrigin(NSPoint(x: collapsed.x, y: expandedY), in: screenFrame)
    }

    private func currentPanelScreenVisibleFrame() -> NSRect {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.minY + Self.collapsedBottomPadding + Self.collapsedVisualHeight / 2)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(center, $0.frame, false) }) {
            return screen.visibleFrame
        }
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
            let origin = Self.resolvedOrigin(preset: vm.islandPosition, screenFrame: screenFrame, expanded: true)
            updateNearTopEdge(panelOrigin: origin, in: screenFrame, expanded: true)
            panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: Self.expandedHeight)), display: true)
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.resignKey()
            panel.allowKeyFocus = false
            // Shrink the transparent host after the morph while restoring the user's saved pill anchor.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.resizeGeneration == generation, !self.vm.isExpanded else { return }
                let screen = self.currentPanelScreenVisibleFrame()
                let origin = Self.resolvedOrigin(preset: self.vm.islandPosition, screenFrame: screen, expanded: false)
                self.updateNearTopEdge(panelOrigin: origin, in: screen, expanded: false)
                self.panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: Self.collapsedHeight)), display: false)
            }
            if panel.isVisible {
                panel.orderFrontRegardless()
            }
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
    private static let idleSize = NSSize(width: 1, height: 1)
    private let panel: OverlayPanel
    private let canvas: AnnotationCanvasView
    private var clearTask: Task<Void, Never>?
    private var activeAnnotationIDs: [String] = []

    public init() {
        // Allocate the window number for capture exclusion without a display-sized backing store.
        let frame = NSRect(origin: .zero, size: Self.idleSize)
        canvas = AnnotationCanvasView(frame: frame)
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
        canvas.onBecameIdle = { [weak self] in self?.orderOutIfIdle() }
        canvas.ink.onBecameIdle = canvas.onBecameIdle
    }

    #if compiler(>=6.2)
    isolated deinit {
        // A running display link can retain the canvas beyond its controller.
        clear()
    }
    #else
    deinit {
        // A running display link can retain the canvas beyond its controller.
        clearTask?.cancel()
        let canvas = self.canvas
        Task { @MainActor in
            canvas.clearVisuals()
            canvas.window?.orderOut(nil)
        }
    }
    #endif

    public var windowID: CGWindowID { CGWindowID(panel.windowNumber) }

    public func clear() {
        clearVisuals(orderOut: true)
    }

    private func clearVisuals(orderOut: Bool) {
        clearTask?.cancel()
        clearTask = nil
        activeAnnotationIDs.removeAll()
        canvas.clearVisuals()
        if orderOut { orderOutIfIdle() }
    }

    private func orderOutIfIdle() {
        guard !canvas.hasActiveVisuals else { return }
        panel.orderOut(nil)
        panel.setFrame(NSRect(origin: panel.frame.origin, size: Self.idleSize), display: false)
        canvas.frame = NSRect(origin: .zero, size: Self.idleSize)
    }

    private func present(on frame: CGRect) {
        // Local ink and in-flight events belong to the previous display.
        if panel.frame != frame {
            clearVisuals(orderOut: false)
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
        canvas.pulse()
        SoundFeedback.shared.playActionClick()
    }

    public func showAnnotations(_ annotations: [ScreenAnnotation], display: DisplayDescriptor, imageSize: (Int, Int)) {
        let capped = Array(annotations.prefix(80))
        if capped.isEmpty {
            clearTask?.cancel()
            clearTask = nil
            activeAnnotationIDs.removeAll()
            canvas.ink.clearDrawing()
            orderOutIfIdle()
            return
        }
        guard imageSize.0 > 0, imageSize.1 > 0 else { return }
        let mapper = CoordinateMapper(primaryDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height)
        let frame = mapper.cgRectToAppKitRect(display.cgBounds)
        present(on: CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height))
        // A batch can contain only malformed or clipped strokes.
        defer { orderOutIfIdle() }

        // Detect incremental streaming append (same prefix of annotation IDs on the same canvas):
        // append ONLY the newly arrived strokes instead of clearing and restarting earlier strokes!
        let incomingIDs = capped.map(\.id)
        let isIncrementalAppend = !activeAnnotationIDs.isEmpty
            && incomingIDs.count >= activeAnnotationIDs.count
            && zip(activeAnnotationIDs, incomingIDs).allSatisfy(==)

        let itemsToDraw: ArraySlice<ScreenAnnotation>
        if isIncrementalAppend {
            if incomingIDs.count == activeAnnotationIDs.count {
                return
            }
            itemsToDraw = capped[activeAnnotationIDs.count...]
        } else {
            canvas.ink.clearDrawing()
            itemsToDraw = capped[...]
        }
        // A duplicate streaming update above must leave the current expiry timer intact.
        clearTask?.cancel()
        clearTask = nil

        func localPoint(_ pixel: Point2D) -> CGPoint {
            let p = mapper.imagePixelToDisplayLocalAppKitPoint(pixel: pixel, imageWidth: imageSize.0,
                                                              imageHeight: imageSize.1, display: display)
            return CGPoint(x: p.x, y: p.y)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in itemsToDraw {
            let rect = item.rect.map {
                let r = mapper.imageRectToDisplayLocalAppKitRect(rect: $0, imageWidth: imageSize.0,
                                                                imageHeight: imageSize.1, display: display)
                return CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            }
            let localPoints = item.points?.map { localPoint($0) } ?? []
            let localStrokes = item.strokes?.map { stroke in stroke.map { localPoint($0) } } ?? []
            canvas.ink.draw(item, rect: rect, point: item.point.map { localPoint($0) }, end: item.toPoint.map { localPoint($0) },
                            points: localPoints, strokes: localStrokes)
        }
        canvas.ink.finishDrawing()
        CATransaction.commit()
        activeAnnotationIDs = canvas.ink.hasDrawing ? incomingIDs : []
        guard canvas.ink.hasDrawing else { return }
        if !isIncrementalAppend {
            SoundFeedback.shared.playAnnotation()
        }
        if let rawTTL = capped.map(\.ttlSeconds).filter(\.isFinite).max(), rawTTL > 0 {
            // Balance annotation duration from NOW so long multi-stroke drawings never vanish
            // while the pencil is still sketching, and stay legible after the final stroke finishes.
            let labelChars = capped.compactMap(\.label).reduce(0) { $0 + $1.count }
            let baseReadTime = 6.5 + Double(max(0, min(6, capped.count - 1))) * 1.2 + Double(labelChars) / 28.0
            let balancedTTL = min(14.0, max(baseReadTime, rawTTL))
            let lifetime = max(balancedTTL, canvas.ink.remainingDrawingDuration + 5.0)
            scheduleDrawingClear(after: lifetime)
        }
    }

    private func scheduleDrawingClear(after seconds: Double) {
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(50)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            clearTask = nil
            activeAnnotationIDs.removeAll()
            canvas.ink.clearDrawing()
            orderOutIfIdle()
        }
    }

    public func guidePointer(to cgPoint: Point2D, label: String?, movesPointer: Bool) {
        guard NSEvent.pressedMouseButtons == 0 else { canvas.hidePointerGuide(); return }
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
        if !canvas.ink.hasDrawing, canvas.target == nil {
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
            present(on: screen.frame)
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
    var onBecameIdle: (() -> Void)?
    var hasActiveVisuals: Bool {
        ink.hasActiveVisuals || target != nil || link != nil || flight != nil ||
            pressStart != nil || fadeStart != nil || !ripples.isEmpty
    }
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
            guard !Task.isCancelled else { return }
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
        hideSystemCursor()
        dismissal?.cancel()
        dismissal = nil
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
            guard let self, !Task.isCancelled else { return }
            dismissal = nil
            if reduced { hidePointerGuide(); return }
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
        guard let target else { hidePointerGuide(); return }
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
                guard let self, let burst, let index = self.ripples.firstIndex(where: { $0 === burst }) else { return }
                self.ripples.remove(at: index)
                burst.removeFromSuperlayer()
                if !self.hasActiveVisuals { self.onBecameIdle?() }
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

    // The controller decides whether to order out or immediately present on another display.
    func clearVisuals() {
        resetPointerGuide()
        ink.clearAnswers()
        ink.clearDrawing()
    }

    func hidePointerGuide() {
        resetPointerGuide()
        if !hasActiveVisuals { onBecameIdle?() }
    }

    private func resetPointerGuide() {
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
        let bursts = ripples
        ripples.removeAll()
        for burst in bursts {
            burst.sublayers?.forEach { $0.removeAllAnimations() }
            burst.removeFromSuperlayer()
        }
    }
}

/// Only this small surface redraws during a flight. Rotation, compression
/// and edge mirroring all use the hotspot as the origin.
@MainActor
private final class AgentCursorView: NSView {
    private static let arrowPath: CGPath = {
        let arrow = CGMutablePath()
        arrow.move(to: .zero)
        arrow.addLine(to: CGPoint(x: 2.4, y: -19.7))
        arrow.addCurve(to: CGPoint(x: 4.3, y: -20.2), control1: CGPoint(x: 2.6, y: -21),
                       control2: CGPoint(x: 3.6, y: -21.1))
        arrow.addLine(to: CGPoint(x: 8.7, y: -14.1))
        arrow.addCurve(to: CGPoint(x: 10.7, y: -12.9), control1: CGPoint(x: 9.2, y: -13.4),
                       control2: CGPoint(x: 9.8, y: -13))
        arrow.addLine(to: CGPoint(x: 17.7, y: -12.1))
        arrow.addCurve(to: CGPoint(x: 18.1, y: -10.2), control1: CGPoint(x: 19, y: -12),
                       control2: CGPoint(x: 19.2, y: -10.8))
        arrow.closeSubpath()
        return arrow
    }()
    private let fill = NSGradient(starting: NSColor(white: 0.29, alpha: 0.98),
                                  ending: NSColor(white: 0.045, alpha: 0.97))
    private var lean: CGFloat = 0
    private var scale: CGFloat = 1
    private var flipX: CGFloat = 1
    private var flipY: CGFloat = 1
    private var needsCursorRedraw = true

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func orient(toward target: CGPoint, in bounds: CGRect) {
        let nextFlipX: CGFloat = target.x > bounds.maxX - 24 ? -1 : 1
        let nextFlipY: CGFloat = target.y < bounds.minY + 26 ? -1 : 1
        if flipX != nextFlipX || flipY != nextFlipY {
            flipX = nextFlipX
            flipY = nextFlipY
            needsCursorRedraw = true
        }
    }

    func update(tip: CGPoint, lean: CGFloat = 0, scale: CGFloat = 1) {
        let nextOrigin = CGPoint(x: tip.x - bounds.midX, y: tip.y - bounds.midY)
        if frame.origin != nextOrigin {
            setFrameOrigin(nextOrigin)
        }
        if needsCursorRedraw || abs(self.lean - lean) > 0.001 || abs(self.scale - scale) > 0.001 {
            self.lean = lean
            self.scale = scale
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        needsCursorRedraw = false
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: bounds.midX, y: bounds.midY)
        ctx.rotate(by: lean)
        ctx.scaleBy(x: flipX * scale, y: flipY * scale)
        let arrow = Self.arrowPath
        ctx.setShadow(offset: CGSize(width: 0, height: -1.4), blur: 2.8,
                      color: NSColor.black.withAlphaComponent(0.52).cgColor)
        NSColor(white: 0.07, alpha: 1).setFill()
        ctx.addPath(arrow)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        if !solid {
            ctx.saveGState()
            ctx.addPath(arrow)
            ctx.clip()
            fill?.draw(in: arrow.boundingBoxOfPath, angle: -70)
            ctx.restoreGState()
        }
        NSColor.white.setStroke()
        ctx.setLineJoin(.round)
        ctx.setLineWidth(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1.8 : 1.25)
        ctx.addPath(arrow)
        ctx.strokePath()
    }
}
