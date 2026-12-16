import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import Carbon
import CloudglideCore

public enum InputControlError: Error, LocalizedError, Sendable, Equatable {
    case accessibilityDenied
    case blockedBySafetyPolicy(String)
    case invalidParameters(String)
    case appLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is required to control mouse and keyboard. Enable Cloudglide in System Settings > Privacy & Security > Accessibility."
        case .blockedBySafetyPolicy(let reason):
            return reason
        case .invalidParameters(let msg):
            return "Invalid action parameters: \(msg)"
        case .appLaunchFailed(let app):
            return "Could not open or focus application: \(app)"
        }
    }
}

extension InstalledApplicationIndex.Application {
    package init(unverifiedURL: URL, bundleID: String) {
        self.init(url: unverifiedURL, bundleID: bundleID)
    }
}

/// Real macOS mouse, keyboard, and application controller using CoreGraphics CGEvent synthesis.
/// Every synthetic event is tagged with `syntheticEventMarker` so PhysicalInputMonitor can distinguish
/// Cloudglide's actions from real human mouse/keyboard input.
public actor MacOSInputController: DesktopToolExecutor {
    /// "CGLD" in ASCII hex, stamped on kCGEventSourceUserData.
    public static let syntheticEventMarker: Int64 = 0x43474C44

    private let ledger = InputStateLedger()
    private let eventSource: CGEventSource?
    /// The drag source of a file drop in progress. An interrupted drop is cancelled with Escape
    /// before the button is released, so the release cannot complete it.
    private var activeFileDragSource: FileDragSource?
    /// Set when held inputs are released while a file drop is in progress, including before its
    /// press, so the drop stops instead of pressing after the user interrupted.
    private var fileDropAbortRequested = false
    private var fileDropInProgress = false

    public init() {
        let src = CGEventSource(stateID: .privateState)
        src?.userData = Self.syntheticEventMarker
        self.eventSource = src
    }

    public func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
        try Task.checkCancellation()
        let t0 = MonotonicClock.nowMs()

        switch action.kind {
        case .wait:
            let ms = UInt64(max(10, min(action.durationMs ?? 250, 5_000)))
            try await Task.sleep(nanoseconds: ms * 1_000_000)
            return ActionOutcome(actionID: action.id, kind: .wait, succeeded: true, detail: "Waited \(ms) ms", durationMs: MonotonicClock.nowMs() - t0)

        case .openApp:
            guard let name = action.appName, !name.isEmpty else {
                throw InputControlError.invalidParameters("openApp requires appName")
            }
            if let url = URL(string: name),
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" || scheme == "x-apple.systempreferences" {
                let opened = await MainActor.run { NSWorkspace.shared.open(url) }
                guard opened else { throw InputControlError.appLaunchFailed(name) }
                try await Task.sleep(nanoseconds: 350_000_000)
                return ActionOutcome(actionID: action.id, kind: .openApp, succeeded: true, detail: "Opened URL \(name)", durationMs: MonotonicClock.nowMs() - t0)
            }
            if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "spotlight" {
                try await pressKeyChord(key: "space", modifiers: ["cmd"])
                try await Task.sleep(nanoseconds: 200_000_000)
                return ActionOutcome(actionID: action.id, kind: .openApp, succeeded: true, detail: "Opened Spotlight", durationMs: MonotonicClock.nowMs() - t0)
            }
            try await openApplication(named: name)
            return ActionOutcome(actionID: action.id, kind: .openApp, succeeded: true, detail: "Opened \(name)", durationMs: MonotonicClock.nowMs() - t0)

        case .focusApp:
            guard let name = action.appName, !name.isEmpty else {
                throw InputControlError.invalidParameters("focusApp requires appName")
            }
            try await openApplication(named: name)
            return ActionOutcome(actionID: action.id, kind: .focusApp, succeeded: true, detail: "Focused \(name)", durationMs: MonotonicClock.nowMs() - t0)

        case .click, .doubleClick, .rightClick, .move, .drag, .drawPath, .scroll, .typeText, .pressKey:
            guard AXIsProcessTrusted() else {
                throw InputControlError.accessibilityDenied
            }
            return try await executeCGAction(action, frame: frame, mapper: mapper, startedAtMs: t0)

        case .systemNotify:
            let message = action.text ?? action.reason
            let title = action.appName ?? "Cloudglide"
            sendSystemNotification(title: title, message: message)
            return ActionOutcome(actionID: action.id, kind: .systemNotify, succeeded: true, detail: "Sent macOS system notification: \(message)", durationMs: MonotonicClock.nowMs() - t0)

        case .annotate, .clearAnnotations, .finish:
            return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "Handled by coordinator", durationMs: MonotonicClock.nowMs() - t0)
        }
    }

    public func releaseAllHeldInputs() async {
        if fileDropInProgress { fileDropAbortRequested = true }
        await releaseAllHeldInputs(at: nil)
    }

    private func releaseAllHeldInputs(at position: CGPoint?) async {
        let plan = await ledger.drainReleasePlan()
        guard !plan.isEmpty else { return }

        let releasePos = position ?? CGEvent(source: nil)?.location ?? .zero
        if let source = activeFileDragSource, !plan.mouseButtonsToRelease.isEmpty,
           await MainActor.run(body: { source.phase == .dragging }) {
            for keyDown in [true, false] {
                if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: 53, keyDown: keyDown) {
                    ev.flags = []
                    ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    ev.post(tap: .cghidEventTap)
                }
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        for btn in plan.mouseButtonsToRelease {
            let upType: CGEventType = btn == "right" ? .rightMouseUp : .leftMouseUp
            let cgBtn: CGMouseButton = btn == "right" ? .right : .left
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: releasePos, mouseButton: cgBtn) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                ev.post(tap: .cghidEventTap)
            }
        }
        for key in plan.keysToRelease {
            if let code = Self.keyCode(for: key),
               let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                ev.flags = []
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                ev.post(tap: .cghidEventTap)
            }
        }
        for mod in plan.modifiersToRelease {
            if let code = Self.modifierKeyCode(for: mod),
               let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                ev.flags = []
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - CoreGraphics Action Execution

    package static func evaluateLiveExecutionGuard(
        frontmostBundleID: String?,
        frontmostAppName: String?,
        secureEventInputEnabled: Bool,
        requiresKeyboard: Bool
    ) -> InputControlError? {
        if let bundleID = frontmostBundleID, AccessibilityService.isForbiddenBundleID(bundleID) {
            let appName = frontmostAppName.flatMap { $0.isEmpty ? nil : $0 } ?? bundleID
            return .blockedBySafetyPolicy("Blocked input to protected credential/security app (\(appName)).")
        }
        if requiresKeyboard && secureEventInputEnabled {
            return .blockedBySafetyPolicy("Blocked keyboard input while macOS Secure Input (password field) is active.")
        }
        return nil
    }

    private func guardLiveExecutionTarget(requiresKeyboard: Bool) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let error = Self.evaluateLiveExecutionGuard(
            frontmostBundleID: frontmost?.bundleIdentifier,
            frontmostAppName: frontmost?.localizedName,
            secureEventInputEnabled: requiresKeyboard && IsSecureEventInputEnabled(),
            requiresKeyboard: requiresKeyboard
        ) {
            await releaseAllHeldInputs()
            throw error
        }
    }

    private func executeCGAction(_ action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper, startedAtMs t0: Double) async throws -> ActionOutcome {
        switch action.kind {
        case .move:
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            postMouse(type: .mouseMoved, at: pt, button: .left)
            return ActionOutcome(actionID: action.id, kind: .move, succeeded: true, detail: "Moved pointer to (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .click:
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await performClick(at: pt, button: .left, clicks: 1)
            return ActionOutcome(actionID: action.id, kind: .click, succeeded: true, detail: "Clicked (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .doubleClick:
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await performClick(at: pt, button: .left, clicks: 2)
            return ActionOutcome(actionID: action.id, kind: .doubleClick, succeeded: true, detail: "Double-clicked (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .rightClick:
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await performClick(at: pt, button: .right, clicks: 1)
            return ActionOutcome(actionID: action.id, kind: .rightClick, succeeded: true, detail: "Right-clicked (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .drag:
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            if action.isFileDrop {
                return try await executeFileDrop(action, frame: frame, mapper: mapper, startedAtMs: t0)
            }
            let strokes = action.resolvedStrokes
            let hasMultiPointPath = (action.points?.count ?? 0) >= 3 || (action.strokes?.isEmpty == false)
            if hasMultiPointPath && !strokes.isEmpty {
                return try await executeStrokePath(actionID: action.id, strokes: strokes, kind: .drag, frame: frame, mapper: mapper, startedAtMs: t0)
            }
            let start = try resolvePoint(x: action.x, y: action.y, frame: frame, mapper: mapper)
            let end = try resolvePoint(x: action.toX, y: action.toY, frame: frame, mapper: mapper)
            let steps = DragGesturePlanner.plan(
                from: Point2D(x: start.x, y: start.y),
                to: Point2D(x: end.x, y: end.y),
                bounds: frame.display.cgBounds
            )
            let dragPasteboardBefore = await MainActor.run { NSPasteboard(name: .drag).changeCount }
            try await performDragGesture(steps)
            let startedSession = await MainActor.run { NSPasteboard(name: .drag).changeCount } != dragPasteboardBefore
            let sessionNote = startedSession ? "; a drag-and-drop session started" : ""
            return ActionOutcome(actionID: action.id, kind: .drag, succeeded: true, detail: "Dragged (\(Int(start.x)),\(Int(start.y))) -> (\(Int(end.x)),\(Int(end.y)))\(sessionNote)", durationMs: MonotonicClock.nowMs() - t0)

        case .drawPath:
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            let strokes = action.resolvedStrokes
            guard !strokes.isEmpty else {
                throw InputControlError.invalidParameters("drawPath requires points or strokes")
            }
            return try await executeStrokePath(actionID: action.id, strokes: strokes, kind: .drawPath, frame: frame, mapper: mapper, startedAtMs: t0)

        case .scroll:
            if let x = action.x, let y = action.y {
                let pt = try resolvePoint(x: x, y: y, frame: frame, mapper: mapper)
                postMouse(type: .mouseMoved, at: pt, button: .left)
            }
            var scrollFlags: CGEventFlags = []
            for mod in action.modifiers ?? [] {
                switch mod.lowercased() {
                case "cmd", "command", "super", "meta": scrollFlags.insert(.maskCommand)
                case "shift": scrollFlags.insert(.maskShift)
                case "opt", "option", "alt": scrollFlags.insert(.maskAlternate)
                case "ctrl", "control": scrollFlags.insert(.maskControl)
                default: break
                }
            }
            let totalDY = Int32(action.deltaY ?? -360)
            let totalDX = Int32(action.deltaX ?? 0)
            let steps = scrollFlags.isEmpty
                ? max(1, min(8, Int(max(abs(totalDY), abs(totalDX)) / 60)))
                : max(6, min(12, Int(max(abs(totalDY), abs(totalDX)) / 20)))
            let stepDY = totalDY / Int32(steps)
            let stepDX = totalDX / Int32(steps)
            for i in 0..<steps {
                try Task.checkCancellation()
                let dy = (i == steps - 1) ? (totalDY - stepDY * Int32(steps - 1)) : stepDY
                let dx = (i == steps - 1) ? (totalDX - stepDX * Int32(steps - 1)) : stepDX
                if let ev = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                    if !scrollFlags.isEmpty {
                        ev.flags = scrollFlags
                    }
                    ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    ev.post(tap: .cghidEventTap)
                }
                if i + 1 < steps {
                    try await Task.sleep(nanoseconds: 16_000_000)
                }
            }
            return ActionOutcome(actionID: action.id, kind: .scroll, succeeded: true, detail: "Scrolled dx=\(totalDX) dy=\(totalDY)", durationMs: MonotonicClock.nowMs() - t0)

        case .typeText:
            try await guardLiveExecutionTarget(requiresKeyboard: true)
            guard let text = action.text, !text.isEmpty else {
                throw InputControlError.invalidParameters("typeText requires non-empty text")
            }
            try await typeUnicodeString(text)
            return ActionOutcome(actionID: action.id, kind: .typeText, succeeded: true, detail: "Typed \(text.count) chars", durationMs: MonotonicClock.nowMs() - t0)

        case .pressKey:
            try await guardLiveExecutionTarget(requiresKeyboard: true)
            guard let key = action.key, !key.isEmpty else {
                throw InputControlError.invalidParameters("pressKey requires key")
            }
            try await pressKeyChord(key: key, modifiers: action.modifiers ?? [])
            let modStr = (action.modifiers ?? []).isEmpty ? "" : (action.modifiers ?? []).joined(separator: "+") + "+"
            return ActionOutcome(actionID: action.id, kind: .pressKey, succeeded: true, detail: "Pressed \(modStr)\(key)", durationMs: MonotonicClock.nowMs() - t0)

        default:
            return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "No-op", durationMs: MonotonicClock.nowMs() - t0)
        }
    }

    private func executeStrokePath(
        actionID: String,
        strokes rawStrokes: [[Point2D]],
        kind: DesktopActionKind,
        frame: ScreenFrame,
        mapper: CoordinateMapper,
        startedAtMs t0: Double
    ) async throws -> ActionOutcome {
        let displayBounds = frame.display.cgBounds
        var totalSamples = 0
        var drawnStrokes = 0

        for (strokeIdx, imagePoints) in rawStrokes.enumerated() {
            guard !imagePoints.isEmpty else { continue }
            let screenWaypoints = imagePoints.map { pt in
                mapper.imagePixelToCGScreenPoint(
                    pixel: pt,
                    imageWidth: frame.imageWidth,
                    imageHeight: frame.imageHeight,
                    display: frame.display
                )
            }
            let smoothSamples = StrokeTrajectory.resample(
                points: screenWaypoints,
                spacing: 5.5,
                maxSamples: 220,
                bounds: displayBounds
            )
            guard let firstSample = smoothSamples.first, let lastSample = smoothSamples.last else { continue }

            let startCG = CGPoint(x: firstSample.x, y: firstSample.y)
            let endCG = CGPoint(x: lastSample.x, y: lastSample.y)

            try Task.checkCancellation()
            postMouse(type: .mouseMoved, at: startCG, button: .left)
            try await Task.sleep(nanoseconds: 24_000_000)
            try Task.checkCancellation()
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            await ledger.markMouseDown("left")
            if Task.isCancelled {
                await ledger.markMouseUp("left")
                throw CancellationError()
            }

            var lastPoint = startCG
            postMouse(type: .leftMouseDown, at: startCG, button: .left)
            do {
                try await Task.sleep(nanoseconds: 16_000_000)
                // Pace drag samples around ~160 Hz so web canvases (tldraw, Excalidraw, Figma)
                // coalesce smooth pointermove events without dropping segments.
                let stepNs: UInt64 = smoothSamples.count > 120 ? 4_500_000 : 6_000_000
                for sample in smoothSamples.dropFirst() {
                    try Task.checkCancellation()
                    let cur = CGPoint(x: sample.x, y: sample.y)
                    lastPoint = cur
                    postMouse(type: .leftMouseDragged, at: cur, button: .left)
                    try await Task.sleep(nanoseconds: stepNs)
                }
                try await Task.sleep(nanoseconds: 16_000_000)
            } catch {
                await releaseAllHeldInputs(at: lastPoint)
                throw error
            }

            if await ledger.hasHeldInputs() {
                postMouse(type: .leftMouseUp, at: endCG, button: .left)
                await ledger.markMouseUp("left")
            }

            drawnStrokes += 1
            totalSamples += smoothSamples.count

            // Brief pause between strokes so canvases commit each shape cleanly before starting the next.
            if strokeIdx + 1 < rawStrokes.count {
                try await Task.sleep(nanoseconds: 42_000_000)
            }
        }

        return ActionOutcome(
            actionID: actionID,
            kind: kind,
            succeeded: drawnStrokes > 0,
            detail: "Drew \(drawnStrokes) stroke(s) (\(totalSamples) spline samples)",
            durationMs: MonotonicClock.nowMs() - t0
        )
    }

    // MARK: - Drag and Drop

    private enum DragPickupError: Error {
        case sourceNotVisible
        case notPressed
        case sessionDidNotStart
    }

    /// Posts a planned press-drag-release gesture. `checkpoint` runs after the last step of each phase
    /// and may throw to abort; the button is always released on any error or cancellation.
    private func performDragGesture(_ steps: [DragGestureStep], checkpoint: ((DragGesturePhase) async throws -> Void)? = nil) async throws {
        var lastPoint: CGPoint?
        var pressed = false
        do {
            for (index, step) in steps.enumerated() {
                try Task.checkCancellation()
                if fileDropInProgress && fileDropAbortRequested { throw CancellationError() }
                let point = CGPoint(x: step.point.x, y: step.point.y)
                switch step.event {
                case .move:
                    postPointer(type: .mouseMoved, at: point, previous: lastPoint)
                case .down:
                    try await guardLiveExecutionTarget(requiresKeyboard: false)
                    await ledger.markMouseDown("left")
                    if Task.isCancelled || (fileDropInProgress && fileDropAbortRequested) {
                        await ledger.markMouseUp("left")
                        throw CancellationError()
                    }
                    pressed = true
                    postMouse(type: .leftMouseDown, at: point, button: .left)
                case .drag:
                    postPointer(type: .leftMouseDragged, at: point, previous: lastPoint)
                case .up:
                    if await ledger.hasHeldInputs() {
                        postMouse(type: .leftMouseUp, at: point, button: .left)
                        await ledger.markMouseUp("left")
                    }
                    pressed = false
                }
                lastPoint = point
                if step.pauseAfterMs > 0 {
                    try await Task.sleep(nanoseconds: UInt64(step.pauseAfterMs * 1_000_000))
                }
                if let checkpoint, index + 1 < steps.count, steps[index + 1].phase != step.phase {
                    try await checkpoint(step.phase)
                }
            }
        } catch {
            if pressed {
                await releaseAllHeldInputs(at: lastPoint)
            }
            throw error
        }
    }

    /// Like `postMouse`, with motion deltas filled in. Some drag sources and canvases read deltas
    /// rather than absolute positions, and synthetic events otherwise report zero motion.
    private func postPointer(type: CGEventType, at point: CGPoint, previous: CGPoint?) {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        if let previous {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - previous.x).rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - previous.y).rounded()))
        }
        ev.setIntegerValueField(.mouseEventClickState, value: 1)
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        ev.post(tap: .cghidEventTap)
    }

    /// Drops files from known paths onto `toX`/`toY` with Cloudglide as the drag source.
    private func executeFileDrop(_ action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper, startedAtMs t0: Double) async throws -> ActionOutcome {
        func failure(_ detail: String, nothingDropped: Bool = true) -> ActionOutcome {
            ActionOutcome(actionID: action.id, kind: .drag, succeeded: false, detail: detail, durationMs: MonotonicClock.nowMs() - t0, safeToReplan: nothingDropped)
        }

        // Mark the drop before the first suspension so an interruption at any later point stops it.
        fileDropInProgress = true
        fileDropAbortRequested = false
        defer {
            fileDropInProgress = false
            fileDropAbortRequested = false
        }

        let urls: [URL]
        switch FileDrop.resolve(action.filePaths ?? []) {
        case .success(let resolved): urls = resolved
        case .failure(let error): return failure(error.localizedDescription)
        }
        let target = try resolvePoint(x: action.toX, y: action.toY, frame: frame, mapper: mapper)
        let bounds = frame.display.cgBounds
        let start: CGPoint
        if action.x != nil, action.y != nil {
            start = try resolvePoint(x: action.x, y: action.y, frame: frame, mapper: mapper)
        } else {
            let point = FileDrop.sourcePoint(near: Point2D(x: target.x, y: target.y), in: bounds)
            start = CGPoint(x: point.x, y: point.y)
        }

        let targetIsBrowser = Self.isWebBrowserWindow(at: target)
        let titleBefore = targetIsBrowser ? Self.windowTitle(at: target) : nil
        let names = urls.map(\.lastPathComponent)
        let label = names.count == 1 ? names[0] : "\(names.count) files (\(names.prefix(3).joined(separator: ", "))\(names.count > 3 ? ", ..." : ""))"
        let source = await MainActor.run { FileDragSource(fileURLs: urls, center: start) }
        await MainActor.run { source.show() }
        activeFileDragSource = source
        defer { activeFileDragSource = nil }

        do {
            guard try await waitForWindowOnScreen(source, at: start) else { throw DragPickupError.sourceNotVisible }
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            let steps = DragGesturePlanner.plan(from: Point2D(x: start.x, y: start.y), to: Point2D(x: target.x, y: target.y), bounds: bounds)
            try await performDragGesture(steps, checkpoint: { phase in
                switch phase {
                case .press:
                    // The press must have reached the drag source before anything moves with the button down.
                    guard try await Self.poll(timeoutMs: 250, { await MainActor.run { source.phase != .idle } }) else {
                        throw DragPickupError.notPressed
                    }
                case .lift:
                    let started = try await Self.poll(timeoutMs: 900) {
                        await MainActor.run {
                            if case .idle = source.phase { return false }
                            if case .pressed = source.phase { return false }
                            return true
                        }
                    }
                    guard started else { throw DragPickupError.sessionDidNotStart }
                default:
                    break
                }
            })
        } catch let error as DragPickupError {
            await MainActor.run { source.close() }
            switch error {
            case .sourceNotVisible:
                return failure("Could not pick up \(label): another window covers the spot where Cloudglide shows the file. Nothing was pressed or dropped.")
            case .notPressed:
                // The press went to whatever else was there, so the screen may have changed.
                return failure("Could not pick up \(label): the press did not reach Cloudglide's drag source, so another window may have received a click. Nothing was dropped. Check the screen before retrying.", nothingDropped: false)
            case .sessionDidNotStart:
                return failure("Could not start dragging \(label). Nothing was dropped.")
            }
        } catch {
            await MainActor.run { source.close() }
            throw error
        }

        var operation: NSDragOperation?
        let deadline = MonotonicClock.nowMs() + 2_500
        while MonotonicClock.nowMs() < deadline, !Task.isCancelled {
            if case .ended(let op) = await MainActor.run(body: { source.phase }) {
                operation = op
                break
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        await MainActor.run { source.close() }
        try Task.checkCancellation()

        let at = "(\(Int(target.x)),\(Int(target.y)))"
        guard let operation else {
            return failure("Dropped \(label) at \(at), but the drop did not finish. Check the screen before retrying.", nothingDropped: false)
        }
        if operation.isEmpty {
            return failure("The target at \(at) rejected \(label); nothing was uploaded. Make sure the drop zone is visible (open the upload dialog first) or use the site's file picker.")
        }
        var note = "Check the screen to confirm the upload started"
        if targetIsBrowser {
            switch try await openedDroppedFileInstead(at: target, titleBefore: titleBefore, names: names) {
            case .fileURL(let opened):
                return failure("The browser opened \(opened) in the window instead of uploading it, because the page did not accept the drop at \(at). Go back (cmd+[), make sure the upload drop zone is visible, and drop onto it, or use the site's file picker.")
            case .title(let opened):
                note = "The window title now shows \(opened), so the browser may have opened the file instead of uploading it. Check the screen; if the file is open in the tab, go back (cmd+[) and drop onto the visible upload area"
            case nil:
                break
            }
        }
        return ActionOutcome(
            actionID: action.id,
            kind: .drag,
            succeeded: true,
            detail: "Dropped \(label) at \(at); the target accepted the drop. \(note)",
            durationMs: MonotonicClock.nowMs() - t0
        )
    }

    private enum OpenedFileEvidence {
        /// The web area now shows the dropped file's file:// URL.
        case fileURL(String)
        /// Only the window title changed to the file's name; an app could also do that after a successful import.
        case title(String)
    }

    /// A browser that receives a file drop its page did not accept opens the file itself. Detects that
    /// so the outcome does not report an upload that never happened.
    private func openedDroppedFileInstead(at point: CGPoint, titleBefore: String?, names: [String]) async throws -> OpenedFileEvidence? {
        let deadline = MonotonicClock.nowMs() + 800
        var titleMatch: String?
        repeat {
            if let url = Self.webAreaURL(at: point) {
                if url.isFileURL, let name = names.first(where: { $0 == url.lastPathComponent }) {
                    return .fileURL(name)
                }
            } else if let title = Self.windowTitle(at: point), title != titleBefore,
                      let name = names.first(where: { title.hasPrefix($0) }) {
                titleMatch = name
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        } while MonotonicClock.nowMs() < deadline
        return titleMatch.map { .title($0) }
    }

    /// True when the app that owns the window under `point` is registered to open https URLs.
    private static func isWebBrowserWindow(at point: CGPoint) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef, AXUIElementGetPid(hit, &pid) == .success,
              let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL?.standardizedFileURL,
              let probe = URL(string: "https://example.com") else { return false }
        return NSWorkspace.shared.urlsForApplications(toOpen: probe).contains { $0.standardizedFileURL == bundleURL }
    }

    /// URL of the web page under a CoreGraphics global point, from the nearest AXWebArea ancestor.
    private static func webAreaURL(at point: CGPoint) -> URL? {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              var element = hitRef else { return nil }
        for _ in 0..<40 {
            AXUIElementSetMessagingTimeout(element, 0.25)
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
            if (roleRef as? String) == "AXWebArea" {
                var urlRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlRef) == .success else { return nil }
                if let url = urlRef as? URL { return url }
                if let text = urlRef as? String { return URL(string: text) }
                return nil
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() else { return nil }
            element = parentRef as! AXUIElement
        }
        return nil
    }

    /// Title of the window under a CoreGraphics global point, read through Accessibility.
    private static func windowTitle(at point: CGPoint) -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.25)
        var window = hit
        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(hit, kAXWindowAttribute as CFString, &windowRef) == .success,
           let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() {
            window = windowRef as! AXUIElement
        } else {
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &roleRef)
            guard (roleRef as? String) == (kAXWindowRole as String) else { return nil }
        }
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
        return titleRef as? String
    }

    /// Waits until the drag source window is the frontmost window under `point` that belongs to another
    /// process or to the source itself, so the synthetic press lands on it. Returns false on timeout.
    private func waitForWindowOnScreen(_ source: FileDragSource, at point: CGPoint) async throws -> Bool {
        let windowNumber = await MainActor.run { source.windowNumber }
        let ownPID = Int(getpid())
        let deadline = MonotonicClock.nowMs() + 600
        while MonotonicClock.nowMs() < deadline {
            try Task.checkCancellation()
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            // The list is ordered front to back. Cloudglide's own overlays ignore mouse events, so skip them.
            let front = list.first { info in
                guard let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary), bounds.contains(point) else { return false }
                let number = info[kCGWindowNumber as String] as? Int
                let owner = info[kCGWindowOwnerPID as String] as? Int
                let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
                return number == windowNumber || (owner != ownPID && alpha > 0.01)
            }
            if (front?[kCGWindowNumber as String] as? Int) == windowNumber {
                try await Task.sleep(nanoseconds: 30_000_000)
                return true
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        return false
    }

    private static func poll(timeoutMs: Double, _ condition: () async -> Bool) async throws -> Bool {
        let deadline = MonotonicClock.nowMs() + timeoutMs
        while true {
            if await condition() { return true }
            if MonotonicClock.nowMs() > deadline { return false }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func resolvePoint(x: Double?, y: Double?, frame: ScreenFrame, mapper: CoordinateMapper) throws -> CGPoint {
        guard let x, let y else {
            throw InputControlError.invalidParameters("Missing x/y coordinates")
        }
        let mapped = mapper.imagePixelToCGScreenPoint(
            pixel: Point2D(x: x, y: y),
            imageWidth: frame.imageWidth,
            imageHeight: frame.imageHeight,
            display: frame.display
        )
        return CGPoint(x: mapped.x, y: mapped.y)
    }

    private func performClick(at point: CGPoint, button: CGMouseButton, clicks: Int) async throws {
        let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        let btnName = button == .right ? "right" : "left"

        try Task.checkCancellation()
        postMouse(type: .mouseMoved, at: point, button: button)
        try await Task.sleep(nanoseconds: 22_000_000)

        for c in 1...clicks {
            try Task.checkCancellation()
            try await guardLiveExecutionTarget(requiresKeyboard: false)
            await ledger.markMouseDown(btnName)
            if Task.isCancelled {
                await ledger.markMouseUp(btnName)
                throw CancellationError()
            }
            postMouse(type: downType, at: point, button: button, clickCount: c)
            do {
                try await Task.sleep(nanoseconds: 34_000_000)
            } catch {
                await releaseAllHeldInputs(at: point)
                throw error
            }
            if await ledger.hasHeldInputs() {
                postMouse(type: upType, at: point, button: button, clickCount: c)
                await ledger.markMouseUp(btnName)
            }
            if c < clicks {
                try await Task.sleep(nanoseconds: 35_000_000)
            }
        }
        if button == .left && clicks == 1 {
            try await Task.sleep(nanoseconds: 40_000_000)
            _ = AccessibilityService.assistNativeMenuOrPopupIfClosed(at: point)
        }
    }

    private func postMouse(type: CGEventType, at point: CGPoint, button: CGMouseButton, clickCount: Int = 1) {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        ev.post(tap: .cghidEventTap)
    }

    package enum TypingChunk: Sendable, Equatable {
        case newline
        case tab
        case utf16([UniChar])
    }

    /// Some apps only consume the first grapheme of a Unicode event, including embedded terminals.
    package static func typingMaxUnitsPerChunk(forBundleID bundleID: String) -> Int {
        1
    }

    /// The batching limit is soft for a single grapheme. Only the 20-unit event capacity is hard.
    package static func chunkUnicodeUTF16Runs(_ text: String, maxUnitsPerChunk: Int = 1) -> [TypingChunk] {
        let eventLimit = 20
        let limit = max(1, min(maxUnitsPerChunk, eventLimit))
        var chunks: [TypingChunk] = []
        var run: [UniChar] = []

        func flush() {
            guard !run.isEmpty else { return }
            chunks.append(.utf16(run))
            run = []
        }

        func append(_ units: some Collection<UniChar>) {
            if run.count + units.count > limit { flush() }
            run.append(contentsOf: units)
        }

        for character in text {
            switch character {
            case "\n", "\r\n":
                flush()
                chunks.append(.newline)
            case "\t":
                flush()
                chunks.append(.tab)
            default:
                if character.utf16.count <= eventLimit {
                    append(character.utf16)
                } else {
                    // Split only between scalars so a surrogate pair always travels together.
                    flush()
                    for scalar in character.unicodeScalars { append(scalar.utf16) }
                }
            }
        }
        flush()
        return chunks
    }

    /// Post Unicode directly so ñ, URLs and punctuation survive non-US input sources.
    private func typeUnicodeString(_ text: String) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication
        try await guardLiveExecutionTarget(requiresKeyboard: true)
        guard let target = frontmost?.processIdentifier else { throw CancellationError() }
        let maxUnits = Self.typingMaxUnitsPerChunk(forBundleID: frontmost?.bundleIdentifier ?? "")
        for chunk in Self.chunkUnicodeUTF16Runs(text, maxUnitsPerChunk: maxUnits) {
            try Task.checkCancellation()
            try await guardLiveExecutionTarget(requiresKeyboard: true)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target else { throw CancellationError() }
            switch chunk {
            case .newline:
                try await pressKeyChord(key: "return", modifiers: [])
            case .tab:
                try await pressKeyChord(key: "tab", modifiers: [])
            case .utf16(let units):
                guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) else {
                    throw InputControlError.invalidParameters("Could not type text.")
                }
                for event in [down, up] {
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    event.post(tap: .cghidEventTap)
                }
            }
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    private func sendSystemNotification(title: String, message: String) {
        let escapedTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedMsg = message.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", "display notification \"\(escapedMsg)\" with title \"\(escapedTitle)\""]
        proc.standardInput = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    private func pressKeyChord(key rawKey: String, modifiers rawModifiers: [String]) async throws {
        let (key, modifiers) = Self.parseKeyChord(key: rawKey, modifiers: rawModifiers)
        guard let code = Self.keyCode(for: key) else {
            throw InputControlError.invalidParameters("Unsupported key name: \(rawKey)")
        }
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd", "command", "super", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }

        try Task.checkCancellation()
        try await guardLiveExecutionTarget(requiresKeyboard: true)
        await ledger.markKeyDown(key)
        for mod in modifiers { await ledger.markModifierDown(mod) }
        if Task.isCancelled {
            await ledger.markKeyUp(key)
            for mod in modifiers { await ledger.markModifierUp(mod) }
            throw CancellationError()
        }

        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            down.post(tap: .cghidEventTap)
        }
        do {
            try await Task.sleep(nanoseconds: 25_000_000)
        } catch {
            await releaseAllHeldInputs()
            throw error
        }
        if await ledger.hasHeldInputs() {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                up.flags = flags
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                up.post(tap: .cghidEventTap)
            }
            await ledger.markKeyUp(key)
            for mod in modifiers { await ledger.markModifierUp(mod) }
        }

        // Allow newly created windows/tabs (e.g. Cmd+N / Cmd+T) to become key before subsequent typing in the same batch
        if flags.contains(.maskCommand) && ["n", "t", "o"].contains(key.lowercased()) {
            try await Task.sleep(nanoseconds: 280_000_000)
        }
    }

    private static func hasVisibleWindow(for pid: pid_t) -> Bool {
        guard pid > 0,
              let windows = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
              ) as? [[String: Any]] else { return false }
        return windows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0 > 0.01 else {
                return false
            }
            if let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
               let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                return bounds.width >= 30 && bounds.height >= 30
            }
            return true
        }
    }

    /// Focuses a verified running app or asks NSWorkspace to open it if it needs a window.
    public func launchVerifiedApplication(_ application: InstalledApplicationIndex.Application) async throws -> NSRunningApplication {
        try Task.checkCancellation()
        if AccessibilityService.isForbiddenBundleID(application.bundleID) {
            let appName = application.url.deletingPathExtension().lastPathComponent
            throw InputControlError.blockedBySafetyPolicy("Blocked launching or focusing protected credential/security app (\(appName)).")
        }
        let name = application.url.lastPathComponent
        guard InstalledApplicationIndex.isCurrent(application) else {
            throw InputControlError.appLaunchFailed(name)
        }
        // Only the PID crosses actors because NSRunningApplication isn't Sendable in the macOS 14 SDK.
        let existingPID = try await MainActor.run { () throws -> pid_t? in
            try Task.checkCancellation()
            guard let existing = NSRunningApplication.runningApplications(withBundleIdentifier: application.bundleID).first,
                  !existing.isTerminated, existing.bundleIdentifier == application.bundleID else { return nil }
            _ = existing.unhide()
            _ = existing.activate(options: [.activateAllWindows])
            return existing.processIdentifier
        }
        if let existingPID, let existing = NSRunningApplication(processIdentifier: existingPID),
           existing.bundleIdentifier == application.bundleID {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .milliseconds(120))
            while !existing.isTerminated {
                try Task.checkCancellation()
                if existing.isActive && Self.hasVisibleWindow(for: existing.processIdentifier) { return existing }
                let now = clock.now
                guard now < deadline else { break }
                try await clock.sleep(until: min(now.advanced(by: .milliseconds(15)), deadline))
            }
        }
        try Task.checkCancellation()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: application.url, configuration: config)
        try Task.checkCancellation()
        guard app.bundleIdentifier == application.bundleID else { throw InputControlError.appLaunchFailed(name) }
        if app.isActive { return app }
        for _ in 0..<120 {
            try await Task.sleep(for: .milliseconds(20))
            try Task.checkCancellation()
            if app.isActive { return app }
        }
        throw InputControlError.appLaunchFailed(name)
    }

    private func openApplication(named name: String) async throws {
        let probe = DesktopAction(kind: .openApp, appName: name)
        let assessment = SafetyPolicy().assess(action: probe, targetApp: name, bundleID: "")
        if assessment.tier == .forbidden {
            throw InputControlError.blockedBySafetyPolicy(assessment.reason)
        }
        if let app = try await InstalledApplicationIndex.shared.resolveFlexible(name) {
            _ = try await launchVerifiedApplication(app)
            return
        }
        // Fallback: match currently running regular GUI applications (handles apps outside standard /Applications roots)
        if let runningApp = findRunningRegularApp(matching: name),
           let bundleURL = runningApp.bundleURL,
           let bundleID = runningApp.bundleIdentifier,
           !AccessibilityService.isForbiddenBundleID(bundleID),
           bundleID.lowercased() != "dev.cloudglide.desktop" {
            let target = InstalledApplicationIndex.Application(unverifiedURL: bundleURL, bundleID: bundleID)
            if InstalledApplicationIndex.isCurrent(target) {
                _ = try await launchVerifiedApplication(target)
                return
            }
            _ = await MainActor.run {
                runningApp.unhide()
                runningApp.activate(options: [.activateAllWindows])
            }
            try await Task.sleep(for: .milliseconds(200))
            return
        }
        throw InputControlError.appLaunchFailed(name)
    }

    private func findRunningRegularApp(matching query: String) -> NSRunningApplication? {
        let foldedQuery = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTokens = foldedQuery.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !queryTokens.isEmpty else { return nil }

        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  let bid = app.bundleIdentifier,
                  !AccessibilityService.isForbiddenBundleID(bid),
                  bid.lowercased() != "dev.cloudglide.desktop" else { return false }
            let locName = (app.localizedName ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            let tokens = locName.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            guard queryTokens.count <= tokens.count else { return false }
            for i in 0...(tokens.count - queryTokens.count) {
                if Array(tokens[i..<(i + queryTokens.count)]) == queryTokens {
                    return true
                }
            }
            return false
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    // MARK: - macOS Virtual Keycode Map

    public static func modifierKeyCode(for name: String) -> CGKeyCode? {
        switch name.lowercased() {
        case "cmd", "command", "super", "meta": return 55
        case "shift": return 56
        case "opt", "option", "alt": return 58
        case "ctrl", "control": return 59
        default: return nil
        }
    }

    public static func parseKeyChord(key rawKey: String, modifiers rawModifiers: [String]) -> (key: String, modifiers: [String]) {
        var mods = rawModifiers
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "+" {
            return ("plus", mods)
        }
        if trimmed.contains("+") {
            let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count >= 2 {
                let prefix = parts.dropLast()
                let allModifiers = prefix.allSatisfy { modifierKeyCode(for: $0) != nil }
                if allModifiers, let finalKey = parts.last, !finalKey.isEmpty {
                    mods.append(contentsOf: prefix)
                    return (finalKey, mods)
                }
            }
        }
        return (trimmed.isEmpty ? rawKey : trimmed, mods)
    }

    public static func keyCode(for name: String) -> CGKeyCode? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        if name == " " { return 49 }
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "equal": 24, "equals": 24, "plus": 24,
            "9": 25, "7": 26, "-": 27, "minus": 27, "dash": 27, "8": 28,
            "0": 29, "]": 30, "bracketright": 30, "o": 31, "u": 32, "[": 33, "bracketleft": 33,
            "i": 34, "p": 35, "return": 36, "enter": 36, "kpenter": 36,
            "l": 37, "j": 38, "'": 39, "quote": 39, "k": 40, ";": 41, "semicolon": 41,
            "\\": 42, "backslash": 42, ",": 43, "comma": 43,
            "/": 44, "slash": 44, "n": 45, "m": 46, ".": 47, "period": 47, "dot": 47,
            "tab": 48, "space": 49, "spacebar": 49, "`": 50, "grave": 50, "tilde": 50, "backquote": 50,
            "backspace": 51, "delete": 51, "del": 51, "back": 51,
            "escape": 53, "esc": 53, "fn": 63, "globe": 63,
            "left": 123, "arrowleft": 123, "leftarrow": 123,
            "right": 124, "arrowright": 124, "rightarrow": 124,
            "down": 125, "arrowdown": 125, "downarrow": 125,
            "up": 126, "arrowup": 126, "uparrow": 126,
            "home": 115, "pageup": 116, "pgup": 116,
            "forwarddelete": 117, "fwddelete": 117,
            "end": 119, "pagedown": 121, "pgdn": 121,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
            "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
        ]
        return map[normalized]
    }
}
