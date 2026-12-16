import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import CloudglideCore

public enum AccessibleDesktopError: Error, LocalizedError, Sendable {
    case uncertainOutcome(String)

    public var errorDescription: String? {
        switch self {
        case .uncertainOutcome(let message):
            return message
        }
    }
}

/// App-agnostic Accessibility desktop executor for direct voice/text instructions (English and Spanish).
/// Uses only the focused window's Accessibility tree (no screenshots, no LLM, no per-app recipes).
/// Returns `nil` only before emitting input when an instruction is not direct, ambiguous, risky, or not matched.
/// Once a desktop input has been emitted, unverifiable outcomes throw `AccessibleDesktopError` instead of returning `nil`.
public enum AccessibleDesktop {
    private static let fallbackDwellBeforeClickMs: UInt64 = 215
    private static let samePointDistanceThresholdPt: Double = 2.0
    private static let arrivalDistanceTolerancePt: Double = 2.0
    private static let minSchedulingSlackMs: UInt64 = 24
    private static let schedulingMarginMs: UInt64 = 8
    private static let arrivalSettlePollMinMs: UInt64 = 8
    private static let arrivalSettlePollMaxMs: UInt64 = 16
    private static let preSnapshotRecheckThresholdMs: Double = 35.0

    @MainActor
    public static func performIfRecognized(
        _ text: String,
        input: MacOSInputController,
        safety: SafetyPolicy = SafetyPolicy(),
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String? {
        try Task.checkCancellation()

        guard AXIsProcessTrusted() else { return nil }
        guard let request = DesktopRequest.parse(text) else { return nil }
        if safety.mode == .observeOnly {
            switch request {
            case .click, .typeText, .shortcut, .findInPage:
                return nil
            case .point, .scroll:
                break
            }
        }
        guard let app = captureFrontmostApp() else { return nil }

        // Never operate on Cloudglide itself or on credential/security prompts.
        if app.pid == ProcessInfo.processInfo.processIdentifier { return nil }
        if let ownBundle = Bundle.main.bundleIdentifier, !ownBundle.isEmpty, app.bundleID == ownBundle {
            return nil
        }

        if DesktopRequest.isRestrictedSecurityApp(appName: app.appName, bundleID: app.bundleID) {
            return nil
        }

        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                switch request {
                case .point(let target, let hint, let moveCursor):
                    return try await performPointOrClick(
                        userText: text,
                        target: target,
                        hint: hint,
                        shouldClick: false,
                        moveCursor: moveCursor,
                        app: app,
                        safety: safety,
                        input: input,
                        onMove: onMove,
                        onClick: onClick
                    )

                case .click(let target, let hint):
                    return try await performPointOrClick(
                        userText: text,
                        target: target,
                        hint: hint,
                        shouldClick: true,
                        moveCursor: false,
                        app: app,
                        safety: safety,
                        input: input,
                        onMove: onMove,
                        onClick: onClick
                    )

                case .typeText(let payload):
                    return try await performTypeText(
                        payload: payload,
                        app: app,
                        safety: safety,
                        input: input,
                        onMove: onMove
                    )

                case .scroll(let direction, let amount):
                    return try await performScroll(
                        direction: direction,
                        amount: amount,
                        app: app,
                        safety: safety,
                        input: input,
                        onMove: onMove
                    )

                case .shortcut(let kind):
                    return try await performShortcut(
                        kind: kind,
                        app: app,
                        safety: safety,
                        input: input
                    )

                case .findInPage(let query):
                    return try await performFindInPage(
                        query: query,
                        app: app,
                        safety: safety,
                        input: input
                    )
                }
            } catch is CancellationError {
                await input.releaseAllHeldInputs()
                throw CancellationError()
            } catch let error as AccessibleDesktopError {
                await input.releaseAllHeldInputs()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            } catch {
                await input.releaseAllHeldInputs()
                if Task.isCancelled {
                    throw CancellationError()
                }
                return nil
            }
        } onCancel: {
            Task {
                await input.releaseAllHeldInputs()
            }
        }
    }

    // MARK: - Point & Click

    @MainActor
    private static func performPointOrClick(
        userText: String,
        target: String,
        hint: DesktopRequest.ControlHint,
        shouldClick: Bool,
        moveCursor: Bool,
        app: FocusedAppInfo,
        safety: SafetyPolicy,
        input: MacOSInputController,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String? {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard !displays.isEmpty else { return nil }

        // Heavy AX tree traversal runs off the MainActor with bounded nodes, depth, and time.
        let searchResult = try await runOffMain {
            try await AXInspector.findControl(
                in: app,
                query: target,
                hint: hint,
                requireActionable: shouldClick,
                displays: displays
            )
        }
        try Task.checkCancellation()

        guard let match = searchResult.bestMatch, !searchResult.isAmbiguous else {
            return nil
        }

        // Review safety before moving pointer or interacting.
        let combinedReason = ([userText, match.displayName, match.role, match.windowTitle] + match.allLabels)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let probeAction = DesktopAction(
            kind: shouldClick ? .click : .move,
            x: match.targetPoint.x,
            y: match.targetPoint.y,
            reason: combinedReason
        )
        let assessment = safety.assess(action: probeAction, targetApp: app.appName, bundleID: app.bundleID)
        if assessment.tier == .forbidden || assessment.tier == .consequential {
            return nil
        }

        if shouldClick {
            if DesktopRequest.riskyClickReason(
                userText: userText,
                controlLabels: match.allLabels,
                windowTitle: match.windowTitle,
                dialogTexts: searchResult.dialogTexts,
                windowRole: searchResult.windowRole,
                windowSubrole: searchResult.windowSubrole
            ) != nil {
                return nil
            }
            if DesktopRequest.isCredentialField(
                role: match.role,
                subrole: match.subrole,
                labels: match.allLabels,
                value: match.value
            ) {
                return nil
            }
        }

        // Pointing without explicit cursor movement: revalidate and highlight via onMove without emitting CGEvent move.
        if !shouldClick && !moveCursor {
            guard let front = captureFrontmostApp(), front.pid == app.pid else {
                return nil
            }
            let revalidation = try await runOffMain {
                try AXInspector.revalidateTarget(
                    match,
                    expectedApp: app,
                    displays: displays,
                    forClick: false
                )
            }
            try Task.checkCancellation()
            guard let fresh = revalidation, fresh.isValid else {
                return nil
            }
            guard let currentApp = captureFrontmostApp(), currentApp.pid == app.pid else {
                return nil
            }
            onMove(fresh.point, "Pointing at \(match.displayName)")
            return "Pointed at \"\(match.displayName)\"."
        }

        let actionLabel = shouldClick ? "Clicking \(match.displayName)" : "Moving cursor to \(match.displayName)"
        let arrivalPlan = planPointerArrivalWait(target: match.targetPoint, fallbackDisplays: displays)
        let activeDisplays = arrivalPlan.displays
        onMove(match.targetPoint, actionLabel)
        let moveDispatchedAtMs = MonotonicClock.nowMs()

        // Wait adaptively for the pointer trajectory to finish visibly before acting.
        let focusMaintained = try await waitForPointerArrival(
            plan: arrivalPlan,
            dispatchedAtMs: moveDispatchedAtMs,
            expectedApp: app
        )
        guard focusMaintained else {
            return nil
        }

        // Revalidate focus, element identity, geometry, hit-test, and safety off-main.
        guard var fresh = try await revalidateAndAssessTarget(
            match: match,
            userText: userText,
            app: app,
            safety: safety,
            displays: activeDisplays,
            forClick: shouldClick
        ) else {
            return nil
        }

        if !shouldClick {
            let moveDisplays = ScreenCaptureService.enumerateDisplays()
            let effectiveDisplays = moveDisplays.isEmpty ? activeDisplays : moveDisplays
            guard let ctx = makeSyntheticContext(for: fresh.point, app: app, displays: effectiveDisplays) else {
                return nil
            }
            guard let frontBeforeMove = captureFrontmostApp(), frontBeforeMove.pid == app.pid else {
                return nil
            }
            let moveUncertain = AccessibleDesktopError.uncertainOutcome(
                "Moved the cursor toward \"\(match.displayName)\", but could not confirm its position."
            )
            let moveAction = DesktopAction(
                kind: .move,
                x: ctx.pixelPoint.x,
                y: ctx.pixelPoint.y,
                reason: "Move cursor to \(match.displayName)"
            )
            let outcome: ActionOutcome
            do {
                outcome = try await input.execute(action: moveAction, frame: ctx.frame, mapper: ctx.mapper)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw moveUncertain
            }
            try Task.checkCancellation()
            guard outcome.succeeded else {
                throw moveUncertain
            }

            // Bounded wait for WindowServer to reflect the synthetic mouse move.
            for delayMs in [UInt64(25), 45, 80, 120] {
                try await Task.sleep(for: .milliseconds(delayMs))
                try Task.checkCancellation()
                guard let currentApp = captureFrontmostApp(), currentApp.pid == app.pid else {
                    throw moveUncertain
                }
                if let cursor = CGEvent(source: nil)?.location,
                   hypot(cursor.x - fresh.point.x, cursor.y - fresh.point.y) <= 8.0 {
                    return "Moved the cursor to \"\(match.displayName)\"."
                }
            }
            throw moveUncertain
        }

        // Never click or dispatch AXPress on a control occluded by another window or another control of the same PID.
        guard fresh.hitTestMatchesTarget else {
            return nil
        }

        // Capture pre-click observable AX snapshot for post-action verification.
        let preSnapshotStartMs = MonotonicClock.nowMs()
        let preState = try await runOffMain {
            AXInspector.capturePostClickSnapshot(target: match.element, app: app)
        }
        try Task.checkCancellation()
        let preSnapshotElapsedMs = MonotonicClock.nowMs() - preSnapshotStartMs

        let currentDisplays = ScreenCaptureService.enumerateDisplays()
        let dispatchDisplays = currentDisplays.isEmpty ? activeDisplays : currentDisplays

        // Recheck target immediately before dispatch if slow pre-snapshot IPC could stale it.
        if !preSnapshotElapsedMs.isFinite || preSnapshotElapsedMs >= preSnapshotRecheckThresholdMs {
            guard let rechecked = try await revalidateAndAssessTarget(
                match: match,
                userText: userText,
                app: app,
                safety: safety,
                displays: dispatchDisplays,
                forClick: true
            ), rechecked.hitTestMatchesTarget else {
                return nil
            }
            fresh = rechecked
        }

        guard let ctx = makeSyntheticContext(for: fresh.point, app: app, displays: dispatchDisplays) else {
            return nil
        }
        guard let frontBeforeClick = captureFrontmostApp(), frontBeforeClick.pid == app.pid else {
            return nil
        }

        let clickUncertain = AccessibleDesktopError.uncertainOutcome(
            "Clicked \"\(match.displayName)\", but could not confirm the outcome."
        )
        let clickAction = DesktopAction(
            kind: .click,
            x: ctx.pixelPoint.x,
            y: ctx.pixelPoint.y,
            reason: combinedReason
        )
        let outcome: ActionOutcome
        do {
            outcome = try await input.execute(action: clickAction, frame: ctx.frame, mapper: ctx.mapper)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw clickUncertain
        }
        try Task.checkCancellation()
        guard outcome.succeeded else {
            throw clickUncertain
        }
        onClick()

        // Bounded wait for observable AX state change; never send a duplicate AXPress or return nil after click.
        for delayMs in [UInt64(110), 150, 220] {
            try await Task.sleep(for: .milliseconds(delayMs))
            try Task.checkCancellation()

            let postState: AXPostClickSnapshot
            do {
                postState = try await runOffMain {
                    AXInspector.capturePostClickSnapshot(target: match.element, app: app)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw clickUncertain
            }
            try Task.checkCancellation()

            if postState.differs(from: preState) {
                return "Clicked \"\(match.displayName)\"."
            }
        }

        throw clickUncertain
    }

    // MARK: - Dictation (Type Text Without Submitting)

    @MainActor
    private static func performTypeText(
        payload: String,
        app: FocusedAppInfo,
        safety: SafetyPolicy,
        input: MacOSInputController,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void
    ) async throws -> String? {
        guard !payload.isEmpty, !payload.contains(where: \.isNewline) else { return nil }
        if DesktopRequest.isTerminalApp(appName: app.appName, bundleID: app.bundleID) {
            return nil
        }

        let typeAction = DesktopAction(kind: .typeText, text: payload, reason: "Dictate into focused editable field")
        let assessment = safety.assess(action: typeAction, targetApp: app.appName, bundleID: app.bundleID)
        if assessment.tier == .forbidden || assessment.tier == .consequential {
            return nil
        }

        let displays = ScreenCaptureService.enumerateDisplays()
        guard !displays.isEmpty else { return nil }

        // Inspect focused element off-main: must be editable, non-credential, non-terminal.
        let focusedInfo = try await runOffMain {
            AXInspector.inspectFocusedEditableElement(app: app, displays: displays)
        }
        try Task.checkCancellation()

        guard let field = focusedInfo, field.isEditable, !field.isCredential, !field.isTerminalContext else {
            return nil
        }

        if let center = field.centerPoint {
            onMove(center, "Typing")
        }

        guard let ctx = makeSyntheticContext(for: field.centerPoint ?? displays[0].cgBounds.center, app: app, displays: displays) else {
            return nil
        }

        // Re-check frontmost app immediately before typing.
        guard let currentApp = captureFrontmostApp(), currentApp.pid == app.pid else {
            return nil
        }

        let typeUncertain = AccessibleDesktopError.uncertainOutcome(
            "Sent text, but could not confirm it was typed."
        )
        let outcome: ActionOutcome
        do {
            outcome = try await input.execute(action: typeAction, frame: ctx.frame, mapper: ctx.mapper)
        } catch is CancellationError {
            if Task.isCancelled { throw CancellationError() }
            throw typeUncertain
        } catch {
            throw typeUncertain
        }
        try Task.checkCancellation()
        guard outcome.succeeded else {
            throw typeUncertain
        }

        let preview = payload.count > 48 ? String(payload.prefix(45)) + "..." : payload
        for delayMs in [UInt64(80), 140, 200] {
            try await Task.sleep(for: .milliseconds(delayMs))
            try Task.checkCancellation()

            guard let afterApp = captureFrontmostApp(), afterApp.pid == app.pid else {
                throw typeUncertain
            }

            let verified: Bool
            do {
                verified = try await runOffMain {
                    AXInspector.verifyTextTyped(expectedText: payload, before: field, app: app)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw typeUncertain
            }
            try Task.checkCancellation()
            if verified {
                return "Typed \"\(preview)\"."
            }
        }

        throw typeUncertain
    }

    // MARK: - Scrolling

    @MainActor
    private static func performScroll(
        direction: DesktopRequest.ScrollDirection,
        amount: Int,
        app: FocusedAppInfo,
        safety: SafetyPolicy,
        input: MacOSInputController,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void
    ) async throws -> String? {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard !displays.isEmpty else { return nil }

        let (totalDX, totalDY): (Double, Double) = {
            let mag = Double(amount)
            switch direction {
            case .down: return (0, -mag)
            case .up: return (0, mag)
            case .right: return (-mag, 0)
            case .left: return (mag, 0)
            }
        }()

        let probeAction = DesktopAction(
            kind: .scroll,
            deltaX: totalDX,
            deltaY: totalDY,
            reason: "Scroll \(direction.rawValue)"
        )
        let assessment = safety.assess(action: probeAction, targetApp: app.appName, bundleID: app.bundleID)
        if assessment.tier == .forbidden || assessment.tier == .consequential {
            return nil
        }

        let scrollContext = try await runOffMain {
            try await AXInspector.findScrollContext(app: app, displays: displays)
        }
        try Task.checkCancellation()

        guard let scrollTarget = scrollContext else { return nil }

        let statusLabel: String
        switch direction {
        case .down: statusLabel = "Scrolling down"
        case .up: statusLabel = "Scrolling up"
        case .left: statusLabel = "Scrolling left"
        case .right: statusLabel = "Scrolling right"
        }
        onMove(scrollTarget.point, statusLabel)

        guard let ctx = makeSyntheticContext(for: scrollTarget.point, app: app, displays: displays) else {
            return nil
        }

        // Dispatch scroll in 3 smooth cancellable steps using marked CGEvents.
        let scrollUncertain = AccessibleDesktopError.uncertainOutcome(
            "Sent scroll input, but could not confirm the view moved."
        )
        let steps = 3
        let stepDX = totalDX / Double(steps)
        let stepDY = totalDY / Double(steps)
        var emittedInput = false

        for step in 0..<steps {
            try Task.checkCancellation()
            guard let front = captureFrontmostApp(), front.pid == app.pid else {
                if emittedInput {
                    throw scrollUncertain
                }
                return nil
            }
            let stepAction = DesktopAction(
                kind: .scroll,
                x: step == 0 ? ctx.pixelPoint.x : nil,
                y: step == 0 ? ctx.pixelPoint.y : nil,
                deltaX: stepDX,
                deltaY: stepDY,
                reason: "Scroll \(direction.rawValue)"
            )
            emittedInput = true
            let outcome: ActionOutcome
            do {
                outcome = try await input.execute(action: stepAction, frame: ctx.frame, mapper: ctx.mapper)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw scrollUncertain
            }
            guard outcome.succeeded else {
                throw scrollUncertain
            }
            if step + 1 < steps {
                try await Task.sleep(for: .milliseconds(22))
            }
        }

        for delayMs in [UInt64(90), 140, 200] {
            try await Task.sleep(for: .milliseconds(delayMs))
            try Task.checkCancellation()

            guard let afterApp = captureFrontmostApp(), afterApp.pid == app.pid else {
                throw scrollUncertain
            }

            let verification: AXScrollVerification
            do {
                verification = try await runOffMain {
                    AXInspector.verifyScroll(before: scrollTarget, direction: direction, app: app)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw scrollUncertain
            }
            try Task.checkCancellation()

            switch verification {
            case .moved:
                switch direction {
                case .down: return "Scrolled down."
                case .up: return "Scrolled up."
                case .left: return "Scrolled left."
                case .right: return "Scrolled right."
                }
            case .alreadyAtBoundary:
                switch direction {
                case .down: return "Already at the bottom."
                case .up: return "Already at the top."
                case .left: return "Already at the left edge."
                case .right: return "Already at the right edge."
                }
            case .unverified:
                continue
            }
        }

        throw scrollUncertain
    }

    // MARK: - Everyday Shortcuts

    @MainActor
    private static func performShortcut(
        kind: DesktopRequest.ShortcutKind,
        app: FocusedAppInfo,
        safety: SafetyPolicy,
        input: MacOSInputController
    ) async throws -> String? {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard !displays.isEmpty else { return nil }

        if kind == .zoomIn || kind == .zoomOut {
            let zoomDelta: Double = (kind == .zoomIn) ? 180 : -180
            let zoomDescription = (kind == .zoomIn) ? "Zoom in (scroll)" : "Zoom out (scroll)"
            let zoomAction = DesktopAction(
                kind: .scroll,
                deltaX: 0,
                deltaY: zoomDelta,
                modifiers: ["cmd"],
                reason: zoomDescription
            )
            let zoomAssessment = safety.assess(action: zoomAction, targetApp: app.appName, bundleID: app.bundleID)
            if zoomAssessment.tier == .forbidden || zoomAssessment.tier == .consequential {
                return nil
            }
            let targetPoint = CGEvent(source: nil).map { Point2D(x: $0.location.x, y: $0.location.y) } ?? displays[0].cgBounds.center
            guard let ctx = makeSyntheticContext(for: targetPoint, app: app, displays: displays) else {
                return nil
            }
            guard let currentApp = captureFrontmostApp(), currentApp.pid == app.pid else {
                return nil
            }
            let outcome = try await input.execute(action: zoomAction, frame: ctx.frame, mapper: ctx.mapper)
            try Task.checkCancellation()
            guard outcome.succeeded else { return nil }
            return kind == .zoomIn ? "Zoomed in." : "Zoomed out."
        }

        let (key, modifiers, description): (String, [String], String) = {
            switch kind {
            case .copy: return ("c", ["cmd"], "Copy selection")
            case .selectAll: return ("a", ["cmd"], "Select all")
            case .nextTab: return ("tab", ["ctrl"], "Next tab")
            case .previousTab: return ("tab", ["ctrl", "shift"], "Previous tab")
            case .newTab: return ("t", ["cmd"], "New tab")
            case .closeTab: return ("w", ["cmd"], "Close tab")
            case .reload: return ("r", ["cmd"], "Reload page")
            case .addressBar: return ("l", ["cmd"], "Focus address bar")
            case .goBack: return ("[", ["cmd"], "Go back")
            case .goForward: return ("]", ["cmd"], "Go forward")
            case .save: return ("s", ["cmd"], "Save")
            case .zoomIn: return ("=", ["cmd"], "Zoom in")
            case .zoomOut: return ("-", ["cmd"], "Zoom out")
            case .tabKey: return ("tab", [], "Tab")
            case .shiftTabKey: return ("tab", ["shift"], "Shift+Tab")
            case .escape: return ("escape", [], "Escape")
            case .undo: return ("z", ["cmd"], "Undo")
            case .redo: return ("z", ["cmd", "shift"], "Redo")
            case .find: return ("f", ["cmd"], "Find")
            }
        }()

        let action = DesktopAction(kind: .pressKey, key: key, modifiers: modifiers, reason: description)
        let assessment = safety.assess(action: action, targetApp: app.appName, bundleID: app.bundleID)
        if assessment.tier == .forbidden || assessment.tier == .consequential {
            return nil
        }

        // Extra safety for mutating or credential-sensitive shortcuts.
        let isTerminal = DesktopRequest.isTerminalApp(appName: app.appName, bundleID: app.bundleID)
        if (kind == .undo || kind == .redo || kind == .tabKey || kind == .shiftTabKey || kind == .closeTab || kind == .save) && isTerminal {
            return nil
        }
        if (kind == .undo || kind == .redo || kind == .closeTab || kind == .save) && safety.consequentialBundleIDs.contains(app.bundleID) {
            return nil
        }

        let prePasteboardCount = NSPasteboard.general.changeCount
        let preSnapshot = try await runOffMain {
            AXInspector.captureShortcutSnapshot(app: app)
        }
        try Task.checkCancellation()
        guard preSnapshot.hasSafetyContext else { return nil }

        // Never copy from, select inside, or mutate credential fields or embedded terminals.
        if preSnapshot.focusedIsCredential && (kind == .copy || kind == .selectAll || kind == .undo || kind == .redo || kind == .tabKey || kind == .shiftTabKey) {
            return nil
        }
        if preSnapshot.focusedIsTerminal && (kind == .undo || kind == .redo || kind == .tabKey || kind == .shiftTabKey) {
            return nil
        }
        if preSnapshot.isPermissionDialog {
            return nil
        }

        guard let ctx = makeSyntheticContext(for: displays[0].cgBounds.center, app: app, displays: displays) else {
            return nil
        }

        guard let currentApp = captureFrontmostApp(), currentApp.pid == app.pid else {
            return nil
        }

        let shortcutUncertain = AccessibleDesktopError.uncertainOutcome(
            "Sent \"\(description)\", but could not confirm the outcome."
        )
        let outcome: ActionOutcome
        do {
            outcome = try await input.execute(action: action, frame: ctx.frame, mapper: ctx.mapper)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw shortcutUncertain
        }
        try Task.checkCancellation()
        guard outcome.succeeded else {
            throw shortcutUncertain
        }

        let initialSettleMs: UInt64 = (kind == .nextTab || kind == .previousTab || kind == .find) ? 110 : 80
        for delayMs in [initialSettleMs, 140, 200] {
            try await Task.sleep(for: .milliseconds(delayMs))
            try Task.checkCancellation()

            let postPasteboardCount = NSPasteboard.general.changeCount
            let postSnapshot: AXShortcutSnapshot
            do {
                postSnapshot = try await runOffMain {
                    AXInspector.captureShortcutSnapshot(app: app)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw shortcutUncertain
            }
            try Task.checkCancellation()

            if let reply = verifyShortcutOutcome(
                kind: kind,
                prePasteboardCount: prePasteboardCount,
                postPasteboardCount: postPasteboardCount,
                preSnapshot: preSnapshot,
                postSnapshot: postSnapshot
            ) {
                return reply
            }
        }

        throw shortcutUncertain
    }

    private static func verifyShortcutOutcome(
        kind: DesktopRequest.ShortcutKind,
        prePasteboardCount: Int,
        postPasteboardCount: Int,
        preSnapshot: AXShortcutSnapshot,
        postSnapshot: AXShortcutSnapshot
    ) -> String? {
        switch kind {
        case .copy:
            guard postPasteboardCount != prePasteboardCount else { return nil }
            return "Copied to clipboard."

        case .selectAll:
            let selectionChanged = postSnapshot.selectionRangeLength > 0 &&
                (postSnapshot.selectionRangeLength != preSnapshot.selectionRangeLength ||
                 postSnapshot.selectionRangeLocation != preSnapshot.selectionRangeLocation ||
                 postSnapshot.selectedTextNonEmpty)
            let itemsChanged = postSnapshot.selectedChildCount > 0 && postSnapshot.selectedChildCount != preSnapshot.selectedChildCount
            guard selectionChanged || itemsChanged else { return nil }
            return "Selected all."

        case .nextTab:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.selectedTabSignature != preSnapshot.selectedTabSignature ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature else {
                return nil
            }
            return "Switched to next tab."

        case .previousTab:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.selectedTabSignature != preSnapshot.selectedTabSignature ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature else {
                return nil
            }
            return "Switched to previous tab."

        case .tabKey:
            guard postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.focusedFrame != preSnapshot.focusedFrame ||
                    postSnapshot.selectionRangeLocation != preSnapshot.selectionRangeLocation ||
                    postSnapshot.focusedValueLength != preSnapshot.focusedValueLength else {
                return nil
            }
            return "Pressed Tab."

        case .shiftTabKey:
            guard postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.focusedFrame != preSnapshot.focusedFrame ||
                    postSnapshot.selectionRangeLocation != preSnapshot.selectionRangeLocation else {
                return nil
            }
            return "Moved to previous field."

        case .escape:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.windowCount != preSnapshot.windowCount ||
                    postSnapshot.sheetCount != preSnapshot.sheetCount ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.frontmostPID != preSnapshot.frontmostPID else {
                return nil
            }
            return "Pressed Escape."

        case .find:
            guard postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.windowChildCount != preSnapshot.windowChildCount ||
                    postSnapshot.focusedRole == "AXSearchField" ||
                    postSnapshot.focusedRole == "AXTextField" else {
                return nil
            }
            return "Opened Find."

        case .newTab:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.selectedTabSignature != preSnapshot.selectedTabSignature ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.windowChildCount != preSnapshot.windowChildCount else {
                return nil
            }
            return "Opened new tab."

        case .closeTab:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.selectedTabSignature != preSnapshot.selectedTabSignature ||
                    postSnapshot.windowCount != preSnapshot.windowCount ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature else {
                return nil
            }
            return "Closed tab."

        case .reload:
            return "Reloaded."

        case .addressBar:
            guard postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.focusedRole == "AXTextField" ||
                    postSnapshot.focusedRole == "AXComboBox" ||
                    postSnapshot.focusedRole == "AXSearchField" else {
                return nil
            }
            return "Focused address bar."

        case .goBack:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.windowChildCount != preSnapshot.windowChildCount else {
                return nil
            }
            return "Went back."

        case .goForward:
            guard postSnapshot.windowTitle != preSnapshot.windowTitle ||
                    postSnapshot.focusedSignature != preSnapshot.focusedSignature ||
                    postSnapshot.windowChildCount != preSnapshot.windowChildCount else {
                return nil
            }
            return "Went forward."

        case .save:
            return "Saved."

        case .zoomIn:
            return "Zoomed in."

        case .zoomOut:
            return "Zoomed out."

        case .undo:
            guard postSnapshot.focusedValue != preSnapshot.focusedValue ||
                    postSnapshot.selectionRangeLocation != preSnapshot.selectionRangeLocation ||
                    postSnapshot.selectionRangeLength != preSnapshot.selectionRangeLength ||
                    postSnapshot.windowTitle != preSnapshot.windowTitle else {
                return nil
            }
            return "Undid last change."

        case .redo:
            guard postSnapshot.focusedValue != preSnapshot.focusedValue ||
                    postSnapshot.selectionRangeLocation != preSnapshot.selectionRangeLocation ||
                    postSnapshot.selectionRangeLength != preSnapshot.selectionRangeLength ||
                    postSnapshot.windowTitle != preSnapshot.windowTitle else {
                return nil
            }
            return "Redid change."
        }
    }

    // MARK: - Native Find in Page (Cmd+F + verbatim typeText + AX verification)

    @MainActor
    private static func performFindInPage(
        query: String,
        app: FocusedAppInfo,
        safety: SafetyPolicy,
        input: MacOSInputController
    ) async throws -> String? {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard !displays.isEmpty else { return nil }
        if DesktopRequest.isTerminalApp(appName: app.appName, bundleID: app.bundleID) {
            return nil
        }

        let findAction = DesktopAction(kind: .pressKey, key: "f", modifiers: ["cmd"], reason: "Find on page")
        let assessment = safety.assess(action: findAction, targetApp: app.appName, bundleID: app.bundleID)
        if assessment.tier == .forbidden || assessment.tier == .consequential {
            return nil
        }

        let preSnapshot = try await runOffMain {
            AXInspector.captureShortcutSnapshot(app: app)
        }
        try Task.checkCancellation()
        guard preSnapshot.hasSafetyContext else { return nil }
        if preSnapshot.isPermissionDialog || preSnapshot.focusedIsCredential || preSnapshot.focusedIsTerminal {
            return nil
        }

        guard let ctx = makeSyntheticContext(for: displays[0].cgBounds.center, app: app, displays: displays) else {
            return nil
        }
        guard let currentApp = captureFrontmostApp(), currentApp.pid == app.pid else {
            return nil
        }

        let findOutcome = try await input.execute(action: findAction, frame: ctx.frame, mapper: ctx.mapper)
        try Task.checkCancellation()
        guard findOutcome.succeeded else { return nil }

        // Brief settle so the native Find bar opens and takes focus cleanly.
        try await Task.sleep(for: .milliseconds(95))
        try Task.checkCancellation()

        guard let afterFindApp = captureFrontmostApp(), afterFindApp.pid == app.pid else {
            throw AccessibleDesktopError.uncertainOutcome("Opened Find, but the active window changed.")
        }

        let typeAction = DesktopAction(kind: .typeText, text: query, reason: "Find \"\(query)\"")
        let typeOutcome = try await input.execute(action: typeAction, frame: ctx.frame, mapper: ctx.mapper)
        try Task.checkCancellation()
        guard typeOutcome.succeeded else {
            throw AccessibleDesktopError.uncertainOutcome("Opened Find, but could not type \"\(query)\".")
        }

        for delayMs in [UInt64(85), UInt64(150)] {
            try await Task.sleep(for: .milliseconds(delayMs))
            try Task.checkCancellation()
            let postSnapshot = try await runOffMain {
                AXInspector.captureShortcutSnapshot(app: app)
            }
            let valueMatches = postSnapshot.focusedValue.localizedCaseInsensitiveContains(query)
                || DesktopRequest.fold(postSnapshot.focusedValue).contains(DesktopRequest.fold(query))
            let focusChanged = postSnapshot.focusedSignature != preSnapshot.focusedSignature
                || postSnapshot.windowChildCount != preSnapshot.windowChildCount
                || postSnapshot.focusedRole == "AXSearchField"
                || postSnapshot.focusedRole == "AXTextField"
            if valueMatches || focusChanged {
                return "Found \"\(query)\" on page."
            }
        }
        throw AccessibleDesktopError.uncertainOutcome("Searched for \"\(query)\", but could not verify the find bar.")
    }

    // MARK: - Helpers

    private enum PointerArrivalWaitMode: Sendable {
        case immediate
        case adaptive(
            start: Point2D,
            target: Point2D,
            initialWaitMs: UInt64,
            maxWaitMs: UInt64,
            pollIntervalMs: UInt64
        )
        case fallback(waitMs: UInt64)
    }

    private struct PointerArrivalPlan: Sendable {
        let mode: PointerArrivalWaitMode
        let displays: [DisplayDescriptor]
    }

    @MainActor
    private static func planPointerArrivalWait(
        target: Point2D,
        fallbackDisplays: [DisplayDescriptor]
    ) -> PointerArrivalPlan {
        let activeDisplays = ScreenCaptureService.enumerateDisplays()
        let effectiveDisplays = activeDisplays.isEmpty ? fallbackDisplays : activeDisplays

        guard target.x.isFinite, target.y.isFinite else {
            return PointerArrivalPlan(mode: .fallback(waitMs: fallbackDwellBeforeClickMs), displays: effectiveDisplays)
        }

        // Match OverlayWindows.guidePointer: active display geometry must contain target in half-open bounds.
        guard !activeDisplays.isEmpty,
              let targetDisplay = activeDisplays.first(where: {
                  target.x >= $0.cgBounds.minX && target.x < $0.cgBounds.maxX &&
                  target.y >= $0.cgBounds.minY && target.y < $0.cgBounds.maxY
              }) else {
            return PointerArrivalPlan(mode: .fallback(waitMs: fallbackDwellBeforeClickMs), displays: effectiveDisplays)
        }

        // Match OverlayWindows.guide: Reduce Motion disables pointer glide animation completely.
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            return PointerArrivalPlan(mode: .immediate, displays: activeDisplays)
        }

        // Match OverlayWindows.guide: read current cursor location before invoking onMove.
        guard let rawCursor = CGEvent(source: nil)?.location,
              rawCursor.x.isFinite, rawCursor.y.isFinite else {
            return PointerArrivalPlan(mode: .fallback(waitMs: fallbackDwellBeforeClickMs), displays: activeDisplays)
        }
        let start = Point2D(x: Double(rawCursor.x), y: Double(rawCursor.y))

        // Match OverlayWindows.guide: repeated same-point input (distance <= 2pt) skips trajectory animation.
        let distance = hypot(target.x - start.x, target.y - start.y)
        guard distance.isFinite else {
            return PointerArrivalPlan(mode: .fallback(waitMs: fallbackDwellBeforeClickMs), displays: activeDisplays)
        }
        if distance <= samePointDistanceThresholdPt {
            return PointerArrivalPlan(mode: .immediate, displays: activeDisplays)
        }

        // Use the exact same PointerTrajectory and active display rects as OverlayWindows.guide.
        let displayRects = activeDisplays.map(\.cgBounds)
        guard let trajectory = PointerTrajectory(start: start, target: target, displays: displayRects),
              trajectory.duration.isFinite,
              trajectory.duration >= 0.0 else {
            return PointerArrivalPlan(mode: .fallback(waitMs: fallbackDwellBeforeClickMs), displays: activeDisplays)
        }
        if trajectory.duration <= 0.0 {
            return PointerArrivalPlan(mode: .immediate, displays: activeDisplays)
        }

        var framePeriodMs = displayFramePeriodMs(for: targetDisplay.displayID)
        if let startDisplay = activeDisplays.first(where: {
            start.x >= $0.cgBounds.minX && start.x < $0.cgBounds.maxX &&
            start.y >= $0.cgBounds.minY && start.y < $0.cgBounds.maxY
        }), startDisplay.displayID != targetDisplay.displayID {
            framePeriodMs = max(framePeriodMs, displayFramePeriodMs(for: startDisplay.displayID))
        }

        let durationMs = UInt64(ceil(trajectory.duration * 1000.0))
        let initialSlackMs = max(minSchedulingSlackMs, UInt64(ceil(framePeriodMs)) + schedulingMarginMs)
        let initialWaitMs = min(fallbackDwellBeforeClickMs, durationMs + initialSlackMs)
        let maxSlackMs = max(initialSlackMs + arrivalSettlePollMaxMs, UInt64(ceil(framePeriodMs * 2.5)) + schedulingMarginMs)
        let maxWaitMs = min(fallbackDwellBeforeClickMs, durationMs + maxSlackMs)
        let pollIntervalMs = min(max(UInt64(ceil(framePeriodMs * 0.75)), arrivalSettlePollMinMs), arrivalSettlePollMaxMs)

        return PointerArrivalPlan(
            mode: .adaptive(
                start: start,
                target: target,
                initialWaitMs: initialWaitMs,
                maxWaitMs: maxWaitMs,
                pollIntervalMs: pollIntervalMs
            ),
            displays: activeDisplays
        )
    }

    @MainActor
    private static func displayFramePeriodMs(for displayID: CGDirectDisplayID) -> Double {
        var refreshHz = 0.0
        if let screen = NSScreen.screens.first(where: { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) {
            let maxFPS = screen.maximumFramesPerSecond
            if maxFPS > 0 {
                refreshHz = Double(maxFPS)
            }
        }
        if refreshHz <= 0.0, let mode = CGDisplayCopyDisplayMode(displayID), mode.refreshRate > 0.0 {
            refreshHz = mode.refreshRate
        }
        guard refreshHz.isFinite, refreshHz > 0.0 else {
            return 1000.0 / 60.0
        }
        let clampedHz = min(max(refreshHz, 24.0), 120.0)
        return 1000.0 / clampedHz
    }

    @MainActor
    private static func waitForPointerArrival(
        plan: PointerArrivalPlan,
        dispatchedAtMs: Double,
        expectedApp: FocusedAppInfo
    ) async throws -> Bool {
        try Task.checkCancellation()

        switch plan.mode {
        case .immediate:
            return captureFrontmostApp()?.pid == expectedApp.pid

        case .fallback(let waitMs):
            if waitMs > 0 {
                try await Task.sleep(for: .milliseconds(waitMs))
                try Task.checkCancellation()
            }
            return captureFrontmostApp()?.pid == expectedApp.pid

        case .adaptive(let start, let target, let initialWaitMs, let maxWaitMs, let pollIntervalMs):
            if initialWaitMs > 0 {
                try await Task.sleep(for: .milliseconds(initialWaitMs))
                try Task.checkCancellation()
            }
            guard captureFrontmostApp()?.pid == expectedApp.pid else {
                return false
            }

            // Confirm visible cursor arrival; if a display frame was delayed mid-flight,
            // wait in short cancellable slices up to the bounded conservative cap.
            while true {
                try Task.checkCancellation()
                guard captureFrontmostApp()?.pid == expectedApp.pid else {
                    return false
                }
                if NSEvent.pressedMouseButtons != 0 {
                    break
                }
                let elapsedMs = MonotonicClock.nowMs() - dispatchedAtMs
                if !elapsedMs.isFinite || elapsedMs >= Double(maxWaitMs) {
                    break
                }
                guard let rawCursor = CGEvent(source: nil)?.location,
                      rawCursor.x.isFinite, rawCursor.y.isFinite else {
                    break
                }
                let distToTarget = hypot(Double(rawCursor.x) - target.x, Double(rawCursor.y) - target.y)
                if !distToTarget.isFinite || distToTarget <= arrivalDistanceTolerancePt {
                    break
                }
                let distFromStart = hypot(Double(rawCursor.x) - start.x, Double(rawCursor.y) - start.y)
                if !distFromStart.isFinite || distFromStart <= samePointDistanceThresholdPt {
                    break
                }

                let remainingMs = UInt64(max(1.0, ceil(Double(maxWaitMs) - elapsedMs)))
                let sliceMs = min(pollIntervalMs, remainingMs)
                try await Task.sleep(for: .milliseconds(sliceMs))
            }

            try Task.checkCancellation()
            return captureFrontmostApp()?.pid == expectedApp.pid
        }
    }

    @MainActor
    private static func revalidateAndAssessTarget(
        match: AXCandidate,
        userText: String,
        app: FocusedAppInfo,
        safety: SafetyPolicy,
        displays: [DisplayDescriptor],
        forClick: Bool
    ) async throws -> AXTargetRevalidation? {
        try Task.checkCancellation()
        guard let currentFront = captureFrontmostApp(), currentFront.pid == app.pid else {
            return nil
        }

        let revalidation = try await runOffMain {
            try AXInspector.revalidateTarget(
                match,
                expectedApp: app,
                displays: displays,
                forClick: forClick
            )
        }
        try Task.checkCancellation()

        guard let fresh = revalidation, fresh.isValid else {
            return nil
        }

        if forClick {
            guard fresh.hitTestMatchesTarget else {
                return nil
            }
            if DesktopRequest.riskyClickReason(
                userText: userText,
                controlLabels: fresh.labels,
                windowTitle: fresh.windowTitle,
                dialogTexts: fresh.dialogTexts,
                windowRole: fresh.windowRole,
                windowSubrole: fresh.windowSubrole
            ) != nil {
                return nil
            }
            if DesktopRequest.isCredentialField(
                role: fresh.role,
                subrole: fresh.subrole,
                labels: fresh.labels,
                value: fresh.value
            ) {
                return nil
            }
            let freshAction = DesktopAction(
                kind: .click,
                x: fresh.point.x,
                y: fresh.point.y,
                reason: ([userText, fresh.windowTitle] + fresh.labels).joined(separator: " ")
            )
            let freshAssessment = safety.assess(action: freshAction, targetApp: app.appName, bundleID: app.bundleID)
            if freshAssessment.tier == .forbidden || freshAssessment.tier == .consequential {
                return nil
            }
        }

        return fresh
    }

    @MainActor
    private static func captureFrontmostApp() -> FocusedAppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        guard pid > 0 else { return nil }
        return FocusedAppInfo(
            pid: pid,
            appName: app.localizedName ?? "Desktop",
            bundleID: app.bundleIdentifier ?? ""
        )
    }

    private struct SyntheticInputContext: Sendable {
        let frame: ScreenFrame
        let mapper: CoordinateMapper
        let pixelPoint: Point2D
    }

    private static func makeSyntheticContext(
        for cgPoint: Point2D,
        app: FocusedAppInfo,
        displays: [DisplayDescriptor]
    ) -> SyntheticInputContext? {
        guard !displays.isEmpty else { return nil }
        let primaryHeight = displays.first(where: \.isPrimary)?.cgBounds.height ?? displays[0].cgBounds.height
        let display = displays.first(where: {
            cgPoint.x >= $0.cgBounds.minX && cgPoint.x < $0.cgBounds.maxX &&
            cgPoint.y >= $0.cgBounds.minY && cgPoint.y < $0.cgBounds.maxY
        }) ?? displays.first(where: {
            cgPoint.x >= $0.cgBounds.minX && cgPoint.x <= $0.cgBounds.maxX &&
            cgPoint.y >= $0.cgBounds.minY && cgPoint.y <= $0.cgBounds.maxY
        }) ?? displays.first(where: \.isPrimary) ?? displays[0]

        guard display.cgBounds.width > 0, display.cgBounds.height > 0 else { return nil }

        // 10x virtual pixel space preserves sub-point accuracy through CoordinateMapper without any capture.
        let imageWidth = max(1, Int((display.cgBounds.width * 10.0).rounded()))
        let imageHeight = max(1, Int((display.cgBounds.height * 10.0).rounded()))

        let mapper = CoordinateMapper(primaryDisplayHeight: primaryHeight)
        let pixelPoint = mapper.cgScreenPointToImagePixel(
            point: cgPoint,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            display: display
        )

        let frame = ScreenFrame(
            sequence: 0,
            monotonicMs: MonotonicClock.nowMs(),
            display: display,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            jpegData: Data(),
            perceptualHash: 0,
            frontmostApp: app.appName,
            frontmostBundleID: app.bundleID
        )
        return SyntheticInputContext(
            frame: frame,
            mapper: mapper,
            pixelPoint: pixelPoint
        )
    }

    /// Pure control candidate descriptor for deterministic targeting, visibility, and icon-button scoring tests.
    package struct ControlCandidateSpec: Sendable {
        package let role: String
        package let subrole: String
        package let isHidden: Bool
        package let isEnabled: Bool
        package let supportsPress: Bool
        package let title: String
        package let description: String
        package let help: String
        package let placeholder: String
        package let value: String
        package let extraTexts: [String]
        package let frame: Rect2D?

        package init(
            role: String = "AXButton",
            subrole: String = "",
            isHidden: Bool = false,
            isEnabled: Bool = true,
            supportsPress: Bool = true,
            title: String = "",
            description: String = "",
            help: String = "",
            placeholder: String = "",
            value: String = "",
            extraTexts: [String] = [],
            frame: Rect2D?
        ) {
            self.role = role
            self.subrole = subrole
            self.isHidden = isHidden
            self.isEnabled = isEnabled
            self.supportsPress = supportsPress
            self.title = title
            self.description = description
            self.help = help
            self.placeholder = placeholder
            self.value = value
            self.extraTexts = extraTexts
            self.frame = frame
        }
    }

    package struct ControlEvaluation: Sendable, Equatable {
        package let score: Int
        package let targetPoint: Point2D
        package let visibleRatio: Double
    }

    /// Evaluates a candidate control using the exact same matching, icon-button, role-hint, and
    /// on-screen visibility/bounds scoring used by live Accessibility targeting.
    package static func evaluateControlCandidate(
        _ spec: ControlCandidateSpec,
        query: String,
        hint: DesktopRequest.ControlHint = .any,
        windowFrame: Rect2D?,
        displays: [DisplayDescriptor]
    ) -> ControlEvaluation? {
        AXInspector.evaluateCandidate(
            spec,
            query: query,
            hint: hint,
            windowFrame: windowFrame,
            displays: displays
        )
    }

    /// Runs blocking AX IPC work on a detached worker task while forwarding cancellation.
    private static func runOffMain<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: .userInitiated) {
            try await work()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}

// MARK: - Internal Sendable Models

private struct FocusedAppInfo: Sendable, Equatable {
    let pid: pid_t
    let appName: String
    let bundleID: String
}

/// Thread-safe Sendable wrapper for immutable CFTypeRef AXUIElement handles.
private struct AXElementBox: @unchecked Sendable {
    let raw: AXUIElement
}

private struct AXCandidate: Sendable {
    let element: AXElementBox
    let displayName: String
    let role: String
    let subrole: String
    let value: String
    let allLabels: [String]
    let frame: Rect2D
    let targetPoint: Point2D
    let windowTitle: String
    let supportsAXPress: Bool
    let score: Int
}

private struct AXSearchResult: Sendable {
    let bestMatch: AXCandidate?
    let isAmbiguous: Bool
    let windowRole: String
    let windowSubrole: String
    let dialogTexts: [String]
}

private struct AXTargetRevalidation: Sendable {
    let isValid: Bool
    let role: String
    let subrole: String
    let value: String
    let point: Point2D
    let frame: Rect2D
    let labels: [String]
    let windowTitle: String
    let windowRole: String
    let windowSubrole: String
    let dialogTexts: [String]
    let hitTestMatchesTarget: Bool
    let hitTestSameApp: Bool
}

private struct AXPostClickSnapshot: Sendable, Equatable {
    let frontmostPID: pid_t
    let windowTitle: String
    let windowCount: Int
    let sheetCount: Int
    let windowChildCount: Int
    let focusedSignature: String
    let visibleTexts: [String]
    let targetMenuSignatures: [String]
    let visibleMenuSignatures: [String]
    let targetValid: Bool
    let targetTitle: String
    let targetDescription: String
    let targetValue: String
    let targetSelected: Bool?
    let targetExpanded: Bool?
    let targetFocused: Bool?
    let targetEnabled: Bool?
    let targetFrame: Rect2D?

    func differs(from other: AXPostClickSnapshot) -> Bool {
        self != other
    }
}

private struct AXFocusedEditableInfo: Sendable {
    let element: AXElementBox
    let isEditable: Bool
    let isCredential: Bool
    let isTerminalContext: Bool
    let preValue: String?
    let preCharCount: Int?
    let preSelectionLocation: Int?
    let preSelectionLength: Int?
    let centerPoint: Point2D?
}

private struct AXScrollTarget: Sendable {
    let point: Point2D
    let verticalBar: AXElementBox?
    let horizontalBar: AXElementBox?
    let preVerticalValue: Double?
    let preHorizontalValue: Double?
    let sampledChildren: [(AXElementBox, Point2D)]
}

private enum AXScrollVerification: Sendable {
    case moved
    case alreadyAtBoundary
    case unverified
}

private struct AXShortcutSnapshot: Sendable {
    let frontmostPID: pid_t
    let windowTitle: String
    let windowCount: Int
    let sheetCount: Int
    let windowChildCount: Int
    let focusedSignature: String
    let focusedRole: String
    let focusedFrame: Rect2D?
    let focusedValue: String
    let focusedValueLength: Int
    let selectionRangeLocation: Int
    let selectionRangeLength: Int
    let selectedTextNonEmpty: Bool
    let selectedChildCount: Int
    let selectedTabSignature: String
    let hasSafetyContext: Bool
    let focusedIsCredential: Bool
    let focusedIsTerminal: Bool
    let isPermissionDialog: Bool
}

// MARK: - Accessibility Tree Inspector (Off-Main)

private enum AXInspector {
    private static let maxTraversalNodes = 480
    private static let maxTraversalDepth = 12
    private static let maxChildrenPerNode = 72
    private static let maxTraversalDurationMs = 420.0
    private static let axMessagingTimeoutSeconds: Float = 0.18
    private static let sheetsAttribute = "AXSheets"
    private static let windowAttributes = [
        kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute,
        kAXPositionAttribute, kAXSizeAttribute, sheetsAttribute, kAXChildrenAttribute
    ]
    private static let sheetAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute
    ]
    private static let controlAttributes = [
        "AXHidden", kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute, "AXPlaceholderValue",
        kAXPositionAttribute, kAXSizeAttribute, kAXTitleUIElementAttribute
    ]
    private static let controlTreeAttributes = controlAttributes + [
        kAXVisibleChildrenAttribute, kAXChildrenAttribute
    ]
    private static let leafControlRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXScrollBar", "AXValueIndicator",
        "AXSplitter", "AXProgressIndicator", "AXIncrementor"
    ]
    private static let potentialCustomControlRoles: Set<String> = [
        "AXGroup", "AXGenericElement", "AXUnknown", "AXOutlineRow", "AXRow", "AXCell"
    ]
    // Keep the first eight fields in the order expected by collectContextLabels.
    private static let contextAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXHelpAttribute, "AXPlaceholderValue", "AXIdentifier",
        kAXTitleUIElementAttribute, "AXDOMClassList", kAXParentAttribute
    ]
    private static let focusedAttributes = contextAttributes + [
        kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute, kAXSelectedTextRangeAttribute
    ]

    private static let clickableRoles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXLink", "AXTab", "AXDisclosureTriangle", "AXComboBox",
        "AXTextField", "AXSearchField", "AXTextArea", "AXSegmentedControl", "AXCell", "AXRow"
    ]

    private static let buttonLikeRoles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXDisclosureTriangle"
    ]

    private static let textEntryRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]

    private static let digitWords: [String: String] = [
        "cero": "0", "uno": "1", "dos": "2", "tres": "3", "cuatro": "4",
        "cinco": "5", "seis": "6", "siete": "7", "ocho": "8", "nueve": "9",
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9"
    ]

    // MARK: - Search Controls in Focused Window

    static func findControl(
        in app: FocusedAppInfo,
        query: String,
        hint: DesktopRequest.ControlHint,
        requireActionable: Bool,
        displays: [DisplayDescriptor]
    ) async throws -> AXSearchResult {
        let axApp = createAppElement(pid: app.pid)
        guard let rootWindow = focusedOrMainWindow(of: axApp) else {
            return AXSearchResult(bestMatch: nil, isAmbiguous: false, windowRole: "", windowSubrole: "", dialogTexts: [])
        }

        let window = AXBatch(rootWindow, windowAttributes)
        let windowTitle = window.string(0) ?? ""

        // If an attached sheet is active, inspect it as the active surface (including dialog text).
        let activeSheetEl = window.elements(5).first ?? sheetChild(in: window.elements(6))
        let sheet = activeSheetEl.map { AXBatch($0, sheetAttributes) }
        let activeRoot = activeSheetEl ?? rootWindow
        let activeRole = sheet?.string(0) ?? window.string(1) ?? ""
        let activeSubrole = sheet?.string(1) ?? window.string(2) ?? ""
        let activeFrame = sheet?.frame(at: 2) ?? window.frame(at: 3)

        let queryFolded = DesktopRequest.fold(query)
        let queryTokens = DesktopRequest.tokens(query)
        guard !queryFolded.isEmpty, !queryTokens.isEmpty else {
            return AXSearchResult(bestMatch: nil, isAmbiguous: false, windowRole: activeRole, windowSubrole: activeSubrole, dialogTexts: [])
        }

        let deadlineMs = MonotonicClock.nowMs() + maxTraversalDurationMs
        var queue: [(element: AXUIElement, depth: Int)] = [(activeRoot, 0)]
        var head = 0
        var visited = 0
        var candidates: [AXCandidate] = []
        var dialogTexts: [String] = []

        while head < queue.count && visited < maxTraversalNodes {
            if visited % 8 == 0 {
                try Task.checkCancellation()
                if MonotonicClock.nowMs() >= deadlineMs { break }
            }
            if visited > 0 && visited % 40 == 0 {
                await Task.yield()
            }

            let current = queue[head]
            head += 1
            visited += 1

            let el = current.element
            let depth = current.depth

            let fetchChildren = depth < maxTraversalDepth
            let node = AXBatch(el, fetchChildren ? controlTreeAttributes : controlAttributes)
            if node.bool(0) == true { continue }

            let role = node.string(1) ?? ""
            let isLeaf = leafControlRoles.contains(role)
            let prefetchedChildren: [AXUIElement] = (fetchChildren && !isLeaf)
                ? node.preferredChildren(visibleIndex: 12, allIndex: 13, limit: maxChildrenPerNode)
                : []

            if depth > 0 {
                let title = node.string(4) ?? ""
                let shortVal = node.shortString(6)

                // Collect short static texts early so dialog/permission detection works for alerts and sheets.
                if role == "AXStaticText" && dialogTexts.count < 16 {
                    let text = !shortVal.isEmpty ? shortVal : title
                    if !text.isEmpty && text.count <= 240 {
                        dialogTexts.append(text)
                    }
                }

                let enabled = node.bool(3) ?? true
                if enabled {
                    let desc = node.string(5) ?? ""
                    let help = node.string(7) ?? ""
                    let placeholder = node.string(8) ?? ""
                    let roleClickable = clickableRoles.contains(role)
                    var cachedSupportsPress: Bool?
                    func resolveSupportsPress() -> Bool {
                        if let cached = cachedSupportsPress { return cached }
                        let actions = copyActions(el)
                        let supports = actions.contains(kAXPressAction) || actions.contains(kAXConfirmAction)
                        cachedSupportsPress = supports
                        return supports
                    }

                    // Gather child text / titleUIElement from the already-fetched batch without redundant IPC.
                    var extraTexts: [String] = []
                    if title.isEmpty && desc.isEmpty {
                        if let titleElText = titleText(of: node.element(11)), !titleElText.isEmpty {
                            extraTexts.append(titleElText)
                        }
                        if !prefetchedChildren.isEmpty,
                           (roleClickable || (potentialCustomControlRoles.contains(role) && prefetchedChildren.count <= 8 && resolveSupportsPress())) {
                            extraTexts.append(contentsOf: immediateStaticTexts(in: prefetchedChildren, limit: 4))
                        }
                    }

                    let baseScore = baseMatchScore(
                        queryFolded: queryFolded,
                        queryTokens: queryTokens,
                        title: title,
                        description: desc,
                        extraTexts: extraTexts,
                        placeholder: placeholder,
                        value: shortVal,
                        help: help
                    )

                    if baseScore > 0 {
                        let supportsPress = resolveSupportsPress()
                        let isDirectlyActionable = roleClickable || supportsPress
                        let subrole = node.string(2) ?? ""
                        let roleScore = applyRoleHint(
                            baseScore: baseScore,
                            hint: hint,
                            role: role,
                            subrole: subrole,
                            supportsPress: supportsPress
                        )

                        if roleScore >= 72 {
                            // If a static text matched during a click request, promote to its pressable parent if available.
                            let resolvedEl: AXUIElement?
                            let resolvedRole: String
                            let resolvedSubrole: String
                            let resolvedPress: Bool
                            let usedSelfElement: Bool

                            if requireActionable && !isDirectlyActionable {
                                if let parent = findActionableAncestor(of: el, maxHops: 3) {
                                    resolvedEl = parent.element
                                    resolvedRole = parent.role
                                    resolvedSubrole = parent.subrole
                                    resolvedPress = parent.supportsPress
                                    usedSelfElement = false
                                } else {
                                    resolvedEl = nil
                                    resolvedRole = role
                                    resolvedSubrole = subrole
                                    resolvedPress = false
                                    usedSelfElement = false
                                }
                            } else {
                                resolvedEl = el
                                resolvedRole = role
                                resolvedSubrole = subrole
                                resolvedPress = supportsPress
                                usedSelfElement = true
                            }

                            if let targetEl = resolvedEl,
                               let rawFrame = usedSelfElement ? node.frame(at: 9) : copyFrame(targetEl),
                               let placement = visiblePlacement(for: rawFrame, windowFrame: activeFrame, displays: displays) {
                                let finalScore = roleScore + visibilityScoreAdjustment(visibleRatio: placement.visibleRatio)
                                if finalScore >= 72 {
                                    let allLabels = ([title, desc, placeholder, shortVal, help] + extraTexts)
                                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        .filter { !$0.isEmpty }
                                    let displayName = [title, desc]
                                        .first(where: { !$0.isEmpty })
                                        ?? extraTexts.first
                                        ?? (!placeholder.isEmpty ? placeholder : nil)
                                        ?? (!help.isEmpty ? help : nil)
                                        ?? (!shortVal.isEmpty ? shortVal : nil)
                                        ?? query

                                    candidates.append(AXCandidate(
                                        element: AXElementBox(raw: targetEl),
                                        displayName: String(displayName.prefix(64)),
                                        role: resolvedRole,
                                        subrole: resolvedSubrole,
                                        value: shortVal,
                                        allLabels: allLabels,
                                        frame: rawFrame,
                                        targetPoint: placement.point,
                                        windowTitle: windowTitle,
                                        supportsAXPress: resolvedPress,
                                        score: finalScore
                                    ))
                                }
                            }
                        }
                    }
                }
            }

            guard fetchChildren, !isLeaf else { continue }
            for child in prefetchedChildren {
                if queue.count >= maxTraversalNodes * 2 { break }
                queue.append((child, depth + 1))
            }
        }

        let deduped = deduplicateCandidates(candidates)
        guard let best = deduped.first else {
            return AXSearchResult(bestMatch: nil, isAmbiguous: false, windowRole: activeRole, windowSubrole: activeSubrole, dialogTexts: dialogTexts)
        }

        var isAmbiguous = false
        if deduped.count >= 2 {
            let second = deduped[1]
            if best.score - second.score < 12 || (best.score >= 95 && second.score >= 95) {
                isAmbiguous = true
            }
        }

        return AXSearchResult(
            bestMatch: best,
            isAmbiguous: isAmbiguous,
            windowRole: activeRole,
            windowSubrole: activeSubrole,
            dialogTexts: dialogTexts
        )
    }

    // MARK: - Pre-Action Revalidation

    static func revalidateTarget(
        _ candidate: AXCandidate,
        expectedApp: FocusedAppInfo,
        displays: [DisplayDescriptor],
        forClick: Bool
    ) throws -> AXTargetRevalidation? {
        try Task.checkCancellation()
        let axApp = createAppElement(pid: expectedApp.pid)
        guard let rootWindow = focusedOrMainWindow(of: axApp) else { return nil }
        let window = AXBatch(rootWindow, windowAttributes)
        guard window.succeeded else { return nil }
        let activeSheetEl = window.elements(5).first ?? sheetChild(in: window.elements(6))
        let activeRoot = activeSheetEl ?? rootWindow
        let sheet = activeSheetEl.map { AXBatch($0, sheetAttributes) }
        guard sheet?.succeeded != false else { return nil }
        let windowTitle = window.string(0) ?? ""
        let windowRole = (sheet == nil ? window.string(1) : sheet?.string(0)) ?? ""
        let windowSubrole = (sheet == nil ? window.string(2) : sheet?.string(1)) ?? ""
        let windowFrame = sheet?.frame(at: 2) ?? window.frame(at: 3)

        // Verify target element still belongs to expected PID and is alive/enabled/visible.
        let el = candidate.element.raw
        var elPID: pid_t = 0
        guard AXUIElementGetPid(el, &elPID) == .success, elPID == expectedApp.pid else {
            return nil
        }
        let target = AXBatch(el, controlAttributes + [kAXChildrenAttribute])
        guard target.bool(0) != true else { return nil }
        guard target.bool(3) != false else { return nil }

        guard let freshRole = target.string(1), !freshRole.isEmpty else {
            return nil
        }
        if freshRole != candidate.role {
            return nil
        }

        // Verify geometry did not disappear or jump unexpectedly.
        guard let freshFrame = target.frame(at: 9),
              let freshPoint = visiblePointOnScreen(for: freshFrame, windowFrame: windowFrame, displays: displays) else {
            return nil
        }

        let drift = hypot(freshPoint.x - candidate.targetPoint.x, freshPoint.y - candidate.targetPoint.y)
        let allowedDrift = max(18.0, min(freshFrame.width, freshFrame.height) * 0.5)
        guard drift <= allowedDrift else { return nil }

        // Hit-test at real global coordinates via system-wide AX server.
        let systemWide = createSystemWideElement()
        var hitRef: AXUIElement?
        var hitMatchesTarget = false
        var hitSameApp = false

        if AXUIElementCopyElementAtPosition(systemWide, Float(freshPoint.x), Float(freshPoint.y), &hitRef) == .success,
           let hitEl = hitRef {
            var hitPID: pid_t = 0
            if AXUIElementGetPid(hitEl, &hitPID) == .success {
                hitSameApp = (hitPID == expectedApp.pid)
                if hitSameApp {
                    hitMatchesTarget = elementsRelated(hitEl, el) || framesCloselyMatch(copyFrame(hitEl), freshFrame)
                }
            }
        }

        // Never click if another application or an unrelated covering control occludes the target point.
        if forClick && (!hitSameApp || !hitMatchesTarget) {
            return nil
        }

        let freshSubrole = target.string(2) ?? candidate.subrole
        let freshTitle = target.string(4) ?? ""
        let freshDesc = target.string(5) ?? ""
        let freshHelp = target.string(7) ?? ""
        let freshPlaceholder = target.string(8) ?? ""
        let freshVal = target.shortString(6)
        var freshExtra: [String] = []
        if let titleElText = titleText(of: target.element(11)), !titleElText.isEmpty {
            freshExtra.append(titleElText)
        }
        freshExtra.append(contentsOf: immediateStaticTexts(in: target.elements(12, limit: 8), limit: 4))
        let freshLabels = ([freshTitle, freshDesc, freshPlaceholder, freshVal, freshHelp] + freshExtra)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // If the control's visible identity morphed into a completely unrelated label during dwell, abort.
        if !candidate.allLabels.isEmpty && !freshLabels.isEmpty {
            let oldFolded = Set(candidate.allLabels.map(DesktopRequest.fold).filter { !$0.isEmpty })
            let newFolded = Set(freshLabels.map(DesktopRequest.fold).filter { !$0.isEmpty })
            if !oldFolded.isEmpty && !newFolded.isEmpty && oldFolded.isDisjoint(with: newFolded) {
                return nil
            }
        }

        let dialogTexts = collectQuickStaticTexts(from: activeRoot, limit: 12)

        return AXTargetRevalidation(
            isValid: true,
            role: freshRole,
            subrole: freshSubrole,
            value: freshVal,
            point: freshPoint,
            frame: freshFrame,
            labels: freshLabels.isEmpty ? candidate.allLabels : freshLabels,
            windowTitle: windowTitle,
            windowRole: windowRole,
            windowSubrole: windowSubrole,
            dialogTexts: dialogTexts,
            hitTestMatchesTarget: hitMatchesTarget,
            hitTestSameApp: hitSameApp
        )
    }

    // MARK: - Post-Click Snapshot

    private struct SnapshotContext {
        let succeeded: Bool
        let rootWindow: AXUIElement?
        let activeRoot: AXUIElement?
        let focused: AXUIElement?
        let windowTitle: String
        let activeRole: String
        let activeSubrole: String
        let windowCount: Int
        let sheetCount: Int
        let windowChildCount: Int

        init(pid: pid_t) {
            let app = AXBatch(createAppElement(pid: pid), [
                kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute, kAXFocusedUIElementAttribute
            ])
            rootWindow = app.element(0) ?? app.element(1)
            windowCount = app.elements(2).count
            focused = app.element(3)
            let window = rootWindow.map {
                AXBatch($0, [kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute, sheetsAttribute, kAXChildrenAttribute])
            }
            let sheets = window?.elements(3) ?? []
            let children = window?.elements(4) ?? []
            let windowRead = app.succeeded && window?.succeeded != false
            windowTitle = window?.string(0) ?? ""
            sheetCount = sheets.count
            windowChildCount = children.count
            if let sheet = sheets.first ?? sheetChild(in: children) {
                activeRoot = sheet
                let attributes = AXBatch(sheet, [kAXRoleAttribute, kAXSubroleAttribute])
                succeeded = windowRead && attributes.succeeded
                activeRole = attributes.string(0) ?? ""
                activeSubrole = attributes.string(1) ?? ""
            } else {
                succeeded = windowRead
                activeRoot = rootWindow
                activeRole = window?.string(1) ?? ""
                activeSubrole = window?.string(2) ?? ""
            }
        }
    }

    static func capturePostClickSnapshot(target: AXElementBox, app: FocusedAppInfo) -> AXPostClickSnapshot {
        let currentPID = frontmostPIDViaSystemWide() ?? app.pid
        let context = SnapshotContext(pid: app.pid)
        let focusedSig = focusedElementSignature(context.focused)
        let visibleTexts = context.activeRoot.map { collectObservableTexts(from: $0, limit: 16) } ?? []

        let el = target.raw
        let attributes = AXBatch(el, [
            kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
            kAXSelectedAttribute, kAXExpandedAttribute, kAXFocusedAttribute, kAXEnabledAttribute,
            kAXPositionAttribute, kAXSizeAttribute, kAXSubroleAttribute
        ])
        let valid = attributes[0] != nil
        let menuVisibility = captureMenuVisibility(
            target: valid ? el : nil,
            activeRoot: context.activeRoot,
            rootWindow: context.rootWindow
        )

        return AXPostClickSnapshot(
            frontmostPID: currentPID,
            windowTitle: context.windowTitle,
            windowCount: context.windowCount,
            sheetCount: context.sheetCount,
            windowChildCount: context.windowChildCount,
            focusedSignature: focusedSig,
            visibleTexts: visibleTexts,
            targetMenuSignatures: menuVisibility.target,
            visibleMenuSignatures: menuVisibility.surface,
            targetValid: valid,
            targetTitle: valid ? (attributes.string(1) ?? "") : "",
            targetDescription: valid ? (attributes.string(2) ?? "") : "",
            targetValue: valid ? attributes.shortString(3) : "",
            targetSelected: valid ? attributes.bool(4) : nil,
            targetExpanded: valid ? attributes.bool(5) : nil,
            targetFocused: valid ? attributes.bool(6) : nil,
            targetEnabled: valid ? attributes.bool(7) : nil,
            targetFrame: valid ? attributes.frame(at: 8) : nil
        )
    }

    // MARK: - Focused Editable Field Inspection & Verification

    static func inspectFocusedEditableElement(app: FocusedAppInfo, displays: [DisplayDescriptor]) -> AXFocusedEditableInfo? {
        let axApp = createAppElement(pid: app.pid)
        guard let focused = copyElement(axApp, kAXFocusedUIElementAttribute) else { return nil }

        var elPID: pid_t = 0
        guard AXUIElementGetPid(focused, &elPID) == .success, elPID == app.pid else { return nil }
        let field = AXBatch(focused, focusedAttributes + [kAXEnabledAttribute, "AXEditable", kAXNumberOfCharactersAttribute])
        guard field.bool(15) != false else { return nil }

        let role = field.string(0) ?? ""
        let subrole = field.string(1) ?? ""
        let value = field.string(13)

        guard let labels = collectContextLabels(from: field, ancestorDepth: 5) else { return nil }
        let isCredential = DesktopRequest.isCredentialField(role: role, subrole: subrole, labels: labels, value: value ?? "")
        let isTerminal = DesktopRequest.isEmbeddedTerminalContext(labels: labels)

        var valueSettable: DarwinBoolean = false
        let canSetValue = AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &valueSettable) == .success && valueSettable.boolValue
        var rangeSettable: DarwinBoolean = false
        let canSetRange = AXUIElementIsAttributeSettable(focused, kAXSelectedTextRangeAttribute as CFString, &rangeSettable) == .success && rangeSettable.boolValue
        let explicitEditable = field.bool(16) == true

        let isEditable = !isCredential && (
            textEntryRoles.contains(role) ||
            explicitEditable ||
            (canSetValue && role != "AXWindow" && role != "AXApplication") ||
            (canSetRange && (role == "AXWebArea" || role == "AXGroup" || role == "AXStaticText"))
        )

        let charCount = (field[17] as? NSNumber)?.intValue
        let range = field.range(14)
        let center: Point2D? = field.frame(at: 11).flatMap { frame in
            visiblePointOnScreen(for: frame, windowFrame: nil, displays: displays)
        }

        return AXFocusedEditableInfo(
            element: AXElementBox(raw: focused),
            isEditable: isEditable,
            isCredential: isCredential,
            isTerminalContext: isTerminal,
            preValue: value,
            preCharCount: charCount,
            preSelectionLocation: range?.location,
            preSelectionLength: range?.length,
            centerPoint: center
        )
    }

    static func verifyTextTyped(expectedText: String, before: AXFocusedEditableInfo, app: FocusedAppInfo) -> Bool {
        let axApp = createAppElement(pid: app.pid)
        let target = copyElement(axApp, kAXFocusedUIElementAttribute) ?? before.element.raw
        let field = AXBatch(target, [
            kAXValueAttribute, kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute,
            kAXRoleAttribute, kAXSubroleAttribute
        ])

        if let postValue = field.string(0) {
            if postValue != before.preValue &&
                (postValue.contains(expectedText) || DesktopRequest.fold(postValue).contains(DesktopRequest.fold(expectedText))) {
                return true
            }
            if let preVal = before.preValue, postValue.count > preVal.count {
                return true
            }
        }
        if let postChars = (field[1] as? NSNumber)?.intValue,
           let preChars = before.preCharCount,
           postChars > preChars {
            return true
        }
        if let postRange = field.range(2),
           let preLoc = before.preSelectionLocation,
           postRange.location > preLoc {
            return true
        }
        return false
    }

    // MARK: - Scroll Context & Verification

    static func findScrollContext(app: FocusedAppInfo, displays: [DisplayDescriptor]) async throws -> AXScrollTarget? {
        let axApp = createAppElement(pid: app.pid)
        guard let rootWindow = focusedOrMainWindow(of: axApp) else { return nil }
        let rootBatch = AXBatch(rootWindow, [sheetsAttribute, kAXChildrenAttribute, kAXPositionAttribute, kAXSizeAttribute])
        let activeSheet = rootBatch.elements(0).first ?? sheetChild(in: rootBatch.elements(1))
        let activeRoot = activeSheet ?? rootWindow
        guard let winFrame = (activeSheet != nil ? copyFrame(activeRoot) : rootBatch.frame(at: 2)),
              let fallbackPoint = visiblePointOnScreen(for: winFrame, windowFrame: winFrame, displays: displays) else {
            return nil
        }

        // BFS for the largest visible AXScrollArea or AXWebArea inside the focused window.
        let deadlineMs = MonotonicClock.nowMs() + 260.0
        var queue: [(AXUIElement, Int)] = [(activeRoot, 0)]
        var head = 0
        var visited = 0
        var bestScrollEl: AXUIElement?
        var bestArea = 0.0
        var bestPoint = fallbackPoint

        while head < queue.count && visited < 220 {
            if visited % 8 == 0 {
                try Task.checkCancellation()
                if MonotonicClock.nowMs() >= deadlineMs { break }
            }
            if visited > 0 && visited % 40 == 0 {
                await Task.yield()
            }

            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let fetchChildren = depth < 8
            let scrollNode = AXBatch(
                el,
                fetchChildren
                    ? [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                    : [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute]
            )
            let role = scrollNode.string(0) ?? ""
            if role == "AXScrollArea" || role == "AXWebArea" {
                if let frame = scrollNode.frame(at: 1),
                   let pt = visiblePointOnScreen(for: frame, windowFrame: winFrame, displays: displays) {
                    let area = frame.width * frame.height
                    if area > bestArea {
                        bestArea = area
                        bestScrollEl = el
                        bestPoint = pt
                    }
                }
            }

            guard fetchChildren else { continue }
            for child in scrollNode.preferredChildren(visibleIndex: 3, allIndex: 4, limit: 40) {
                if queue.count >= 400 { break }
                queue.append((child, depth + 1))
            }
        }

        // Hit-test the scroll point to make sure we scroll the focused app and not an overlapping window.
        let systemWide = createSystemWideElement()
        var hitRef: AXUIElement?
        if AXUIElementCopyElementAtPosition(systemWide, Float(bestPoint.x), Float(bestPoint.y), &hitRef) == .success,
           let hitEl = hitRef {
            var hitPID: pid_t = 0
            if AXUIElementGetPid(hitEl, &hitPID) == .success, hitPID != app.pid {
                return nil
            }
        }

        let scrollContainer = bestScrollEl ?? activeRoot
        let bars = AXBatch(scrollContainer, [kAXVerticalScrollBarAttribute, kAXHorizontalScrollBarAttribute])
        let vBar = bars.element(0)
        let hBar = bars.element(1)
        let preV = vBar.flatMap { copyDouble($0, kAXValueAttribute) }
        let preH = hBar.flatMap { copyDouble($0, kAXValueAttribute) }
        let sampled = sampleVisibleChildPositions(in: scrollContainer, limit: 4)

        return AXScrollTarget(
            point: bestPoint,
            verticalBar: vBar.map { AXElementBox(raw: $0) },
            horizontalBar: hBar.map { AXElementBox(raw: $0) },
            preVerticalValue: preV,
            preHorizontalValue: preH,
            sampledChildren: sampled
        )
    }

    static func verifyScroll(
        before: AXScrollTarget,
        direction: DesktopRequest.ScrollDirection,
        app: FocusedAppInfo
    ) -> AXScrollVerification {
        let isVertical = (direction == .up || direction == .down)

        if isVertical, let bar = before.verticalBar, let pre = before.preVerticalValue,
           let post = copyDouble(bar.raw, kAXValueAttribute) {
            if abs(post - pre) >= 0.001 {
                return .moved
            }
            if direction == .up && pre <= 0.001 { return .alreadyAtBoundary }
            if direction == .down && pre >= 0.999 { return .alreadyAtBoundary }
        }

        if !isVertical, let bar = before.horizontalBar, let pre = before.preHorizontalValue,
           let post = copyDouble(bar.raw, kAXValueAttribute) {
            if abs(post - pre) >= 0.001 {
                return .moved
            }
            if direction == .left && pre <= 0.001 { return .alreadyAtBoundary }
            if direction == .right && pre >= 0.999 { return .alreadyAtBoundary }
        }

        for (childBox, prePos) in before.sampledChildren {
            if let postFrame = copyFrame(childBox.raw) {
                let delta = isVertical ? abs(postFrame.y - prePos.y) : abs(postFrame.x - prePos.x)
                if delta >= 2.0 {
                    return .moved
                }
            }
        }

        return .unverified
    }

    // MARK: - Shortcut Snapshot

    static func captureShortcutSnapshot(app: FocusedAppInfo) -> AXShortcutSnapshot {
        let currentPID = frontmostPIDViaSystemWide() ?? app.pid
        let context = SnapshotContext(pid: app.pid)
        let focused = context.focused.map {
            AXBatch($0, focusedAttributes + [kAXSelectedTextAttribute, kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute])
        }
        let focusedRole = focused?.string(0) ?? ""
        let focusedSubrole = focused?.string(1) ?? ""
        let focusedFrame = focused?.frame(at: 11)
        let focusedVal = focused?.string(13) ?? ""
        let focusedSig = focused.map {
            focusedElementSignature(role: focusedRole, title: $0.string(3) ?? $0.string(4) ?? "", frame: focusedFrame)
        } ?? "none"
        let range = focused?.range(14)
        let selectedText = focused?.string(15) ?? ""
        let selectedChildCount = focused.map { max($0.elements(16).count, $0.elements(17).count) } ?? 0

        let selectedTabSig = context.rootWindow.flatMap { findSelectedTabSignature(in: $0) } ?? ""
        let labels = collectContextLabels(from: focused, ancestorDepth: 5)
        let isCred = focused != nil && DesktopRequest.isCredentialField(
            role: focusedRole,
            subrole: focusedSubrole,
            labels: labels ?? [],
            value: focusedVal
        )
        let isTerm = DesktopRequest.isEmbeddedTerminalContext(labels: labels ?? [])
        let dialogTexts = context.activeRoot.map { collectQuickStaticTexts(from: $0, limit: 10) } ?? []
        let isPerm = DesktopRequest.isPermissionDialogContext(
            windowRole: context.activeRole,
            windowSubrole: context.activeSubrole,
            contextTexts: [context.windowTitle] + dialogTexts
        )

        return AXShortcutSnapshot(
            frontmostPID: currentPID,
            windowTitle: context.windowTitle,
            windowCount: context.windowCount,
            sheetCount: context.sheetCount,
            windowChildCount: context.windowChildCount,
            focusedSignature: focusedSig,
            focusedRole: focusedRole,
            focusedFrame: focusedFrame,
            focusedValue: String(focusedVal.prefix(512)),
            focusedValueLength: focusedVal.count,
            selectionRangeLocation: range?.location ?? -1,
            selectionRangeLength: range?.length ?? 0,
            selectedTextNonEmpty: !selectedText.isEmpty,
            selectedChildCount: selectedChildCount,
            selectedTabSignature: selectedTabSig,
            hasSafetyContext: context.succeeded && labels != nil,
            focusedIsCredential: isCred,
            focusedIsTerminal: isTerm,
            isPermissionDialog: isPerm
        )
    }

    // MARK: - Scoring & Deduplication

    static func evaluateCandidate(
        _ spec: AccessibleDesktop.ControlCandidateSpec,
        query: String,
        hint: DesktopRequest.ControlHint,
        windowFrame: Rect2D?,
        displays: [DisplayDescriptor]
    ) -> AccessibleDesktop.ControlEvaluation? {
        guard !spec.isHidden, spec.isEnabled else { return nil }
        let queryFolded = DesktopRequest.fold(query)
        let queryTokens = DesktopRequest.tokens(query)
        guard !queryFolded.isEmpty, !queryTokens.isEmpty else { return nil }
        guard let frame = spec.frame,
              let placement = visiblePlacement(for: frame, windowFrame: windowFrame, displays: displays) else {
            return nil
        }

        let baseScore = baseMatchScore(
            queryFolded: queryFolded,
            queryTokens: queryTokens,
            title: spec.title,
            description: spec.description,
            extraTexts: spec.extraTexts,
            placeholder: spec.placeholder,
            value: spec.value,
            help: spec.help
        )
        guard baseScore > 0 else { return nil }

        let roleScore = applyRoleHint(
            baseScore: baseScore,
            hint: hint,
            role: spec.role,
            subrole: spec.subrole,
            supportsPress: spec.supportsPress
        )
        let finalScore = roleScore + visibilityScoreAdjustment(visibleRatio: placement.visibleRatio)
        guard finalScore >= 72 else { return nil }
        return AccessibleDesktop.ControlEvaluation(
            score: finalScore,
            targetPoint: placement.point,
            visibleRatio: placement.visibleRatio
        )
    }

    private static let shortcutGlyphs = CharacterSet(charactersIn: "⌘⇧⌥⌃⌫⏎⎋⇥")

    private static func stripShortcutSuffix(_ label: String) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"),
              let openRange = trimmed.range(of: " (", options: .backwards) else {
            return nil
        }
        let inner = String(trimmed[openRange.upperBound..<trimmed.index(before: trimmed.endIndex)])
        guard !inner.isEmpty else { return nil }
        let hasShortcutGlyph = inner.unicodeScalars.contains { shortcutGlyphs.contains($0) }
        let lowerInner = inner.lowercased()
        let hasModifierWord = lowerInner.contains("cmd") || lowerInner.contains("ctrl")
            || lowerInner.contains("opt") || lowerInner.contains("shift") || lowerInner.contains("alt")
        guard hasShortcutGlyph || hasModifierWord else { return nil }
        let prefix = String(trimmed[..<openRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : prefix
    }

    private static func baseMatchScore(
        queryFolded: String,
        queryTokens: [String],
        title: String,
        description: String,
        extraTexts: [String],
        placeholder: String,
        value: String,
        help: String
    ) -> Int {
        let primarySources = [title, description] + extraTexts
        let secondarySources = [placeholder, value]

        var bestBase = 0
        for src in primarySources where !src.isEmpty {
            bestBase = max(bestBase, matchScore(label: src, queryFolded: queryFolded, queryTokens: queryTokens, exactScore: 100))
        }
        if !description.isEmpty, let stripped = stripShortcutSuffix(description) {
            bestBase = max(bestBase, matchScore(label: stripped, queryFolded: queryFolded, queryTokens: queryTokens, exactScore: 98))
        }
        for src in secondarySources where !src.isEmpty {
            bestBase = max(bestBase, matchScore(label: src, queryFolded: queryFolded, queryTokens: queryTokens, exactScore: 92))
        }
        if !help.isEmpty {
            // Icon-only controls commonly leave AXTitle empty and expose their human label via AXDescription or AXHelp.
            let helpExactScore: Int
            if title.isEmpty && description.isEmpty {
                helpExactScore = 94
            } else if title.isEmpty {
                helpExactScore = 88
            } else {
                helpExactScore = 78
            }
            bestBase = max(bestBase, matchScore(label: help, queryFolded: queryFolded, queryTokens: queryTokens, exactScore: helpExactScore))
            if let stripped = stripShortcutSuffix(help) {
                bestBase = max(bestBase, matchScore(label: stripped, queryFolded: queryFolded, queryTokens: queryTokens, exactScore: helpExactScore - 2))
            }
        }

        return bestBase
    }

    private static func visibilityScoreAdjustment(visibleRatio: Double) -> Int {
        if visibleRatio >= 0.85 { return 0 }
        if visibleRatio >= 0.50 { return -4 }
        if visibleRatio >= 0.25 { return -8 }
        return -14
    }

    private static func applyRoleHint(
        baseScore: Int,
        hint: DesktopRequest.ControlHint,
        role: String,
        subrole: String,
        supportsPress: Bool
    ) -> Int {
        var total = baseScore

        // Role hint preference.
        switch hint {
        case .any:
            if supportsPress || clickableRoles.contains(role) {
                total += 6
            } else if role == "AXStaticText" {
                total -= 6
            }
        case .button:
            if buttonLikeRoles.contains(role) {
                total += 10
            } else if supportsPress {
                total += 2
            } else {
                total -= 14
            }
        case .tab:
            if role == "AXTab" || subrole == "AXTabButton" || role == "AXRadioButton" {
                total += 12
            } else {
                total -= 12
            }
        case .link:
            if role == "AXLink" {
                total += 12
            } else if supportsPress {
                total -= 4
            } else {
                total -= 14
            }
        case .checkbox:
            if role == "AXCheckBox" {
                total += 12
            } else {
                total -= 14
            }
        case .textField:
            if textEntryRoles.contains(role) {
                total += 12
            } else {
                total -= 14
            }
        case .menuItem:
            if role == "AXMenuItem" || role == "AXMenuButton" || role == "AXPopUpButton" {
                total += 10
            } else if supportsPress {
                total += 2
            } else {
                total -= 10
            }
        }

        return total
    }

    private static func canonicalDigit(_ folded: String) -> String? {
        if folded.count == 1, let first = folded.first, first.isASCII, first.isNumber {
            return folded
        }
        return digitWords[folded]
    }

    private static func matchScore(label: String, queryFolded: String, queryTokens: [String], exactScore: Int) -> Int {
        let labelFolded = DesktopRequest.fold(label)
        guard !labelFolded.isEmpty else { return 0 }

        if labelFolded == queryFolded {
            return exactScore
        }

        if let qDigit = canonicalDigit(queryFolded),
           let lDigit = canonicalDigit(labelFolded),
           qDigit == lDigit {
            return exactScore
        }

        let labelTokens = DesktopRequest.tokens(label)
        guard !labelTokens.isEmpty else { return 0 }

        let labelSet = Set(labelTokens)
        if queryTokens.allSatisfy(labelSet.contains) {
            let coverage = Double(queryTokens.count) / Double(labelTokens.count)
            let bonus = Int((coverage * 12.0).rounded())
            return min(exactScore - 4, 76 + bonus)
        }

        if labelFolded.hasPrefix(queryFolded + " ") {
            return min(exactScore - 6, 82)
        }

        if queryFolded.count >= 4 && labelFolded.contains(queryFolded) {
            let ratio = Double(queryFolded.count) / Double(labelFolded.count)
            if ratio >= 0.45 {
                return min(exactScore - 10, 72 + Int((ratio * 8.0).rounded()))
            }
        }

        return 0
    }

    private static func deduplicateCandidates(_ candidates: [AXCandidate]) -> [AXCandidate] {
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.supportsAXPress != rhs.supportsAXPress { return lhs.supportsAXPress }
            return lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height
        }

        var unique: [AXCandidate] = []
        for candidate in sorted {
            let isDuplicate = unique.contains { existing in
                CFEqual(existing.element.raw, candidate.element.raw) ||
                elementsRelated(existing.element.raw, candidate.element.raw) ||
                framesStronglyOverlap(existing.frame, candidate.frame)
            }
            if !isDuplicate {
                unique.append(candidate)
            }
        }
        return unique
    }

    // MARK: - AX Primitive Helpers

    private static func createAppElement(pid: pid_t) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
        return el
    }

    private static func createSystemWideElement() -> AXUIElement {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
        return el
    }

    private static func focusedOrMainWindow(of axApp: AXUIElement) -> AXUIElement? {
        let windows = AXBatch(axApp, [kAXFocusedWindowAttribute, kAXMainWindowAttribute])
        return windows.element(0) ?? windows.element(1)
    }

    private static func sheetChild(in children: [AXUIElement]) -> AXUIElement? {
        children.prefix(12).first { copyString($0, kAXRoleAttribute) == "AXSheet" }
    }

    private static func findActionableAncestor(
        of element: AXUIElement,
        maxHops: Int
    ) -> (element: AXUIElement, role: String, subrole: String, supportsPress: Bool)? {
        var current = copyElement(element, kAXParentAttribute)
        for _ in 0..<maxHops {
            guard let parent = current else { break }
            let attributes = AXBatch(parent, [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute])
            let role = attributes.string(0) ?? ""
            if role == "AXWindow" || role == "AXApplication" || role == "AXScrollArea" {
                break
            }
            let subrole = attributes.string(1) ?? ""
            let actions = copyActions(parent)
            let supportsPress = actions.contains(kAXPressAction) || actions.contains(kAXConfirmAction)
            if clickableRoles.contains(role) || supportsPress {
                return (parent, role, subrole, supportsPress)
            }
            current = attributes.element(2)
        }
        return nil
    }

    private static func elementsRelated(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        if CFEqual(a, b) { return true }
        var cur: AXUIElement? = a
        for _ in 0..<6 {
            guard let parent = cur.flatMap({ copyElement($0, kAXParentAttribute) }) else { break }
            if CFEqual(parent, b) { return true }
            cur = parent
        }
        cur = b
        for _ in 0..<6 {
            guard let parent = cur.flatMap({ copyElement($0, kAXParentAttribute) }) else { break }
            if CFEqual(parent, a) { return true }
            cur = parent
        }
        return false
    }

    private static func framesCloselyMatch(_ a: Rect2D?, _ b: Rect2D?) -> Bool {
        guard let a, let b else { return false }
        let interMinX = max(a.minX, b.minX)
        let interMinY = max(a.minY, b.minY)
        let interMaxX = min(a.maxX, b.maxX)
        let interMaxY = min(a.maxY, b.maxY)
        let interW = max(0, interMaxX - interMinX)
        let interH = max(0, interMaxY - interMinY)
        let interArea = interW * interH
        let unionArea = (a.width * a.height) + (b.width * b.height) - interArea
        guard unionArea > 0 else { return false }
        return (interArea / unionArea) >= 0.65
    }

    private static func framesStronglyOverlap(_ a: Rect2D?, _ b: Rect2D?) -> Bool {
        guard let a, let b else { return false }
        let interMinX = max(a.minX, b.minX)
        let interMinY = max(a.minY, b.minY)
        let interMaxX = min(a.maxX, b.maxX)
        let interMaxY = min(a.maxY, b.maxY)
        let interW = max(0, interMaxX - interMinX)
        let interH = max(0, interMaxY - interMinY)
        let interArea = interW * interH
        let minArea = min(a.width * a.height, b.width * b.height)
        guard minArea > 0 else { return false }
        return (interArea / minArea) >= 0.65
    }

    private static func visiblePlacement(
        for rect: Rect2D,
        windowFrame: Rect2D?,
        displays: [DisplayDescriptor]
    ) -> (point: Point2D, visibleRatio: Double)? {
        guard rect.width >= 4, rect.height >= 4,
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return nil
        }

        let rawArea = rect.width * rect.height
        guard rawArea > 0, rawArea.isFinite else { return nil }

        var visible = rect
        if let win = windowFrame, win.width > 0, win.height > 0 {
            let minX = max(visible.minX, win.minX)
            let minY = max(visible.minY, win.minY)
            let maxX = min(visible.maxX, win.maxX)
            let maxY = min(visible.maxY, win.maxY)
            guard maxX - minX >= 4, maxY - minY >= 4 else { return nil }
            visible = Rect2D(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        var bestMatch: (point: Point2D, area: Double)?
        for display in displays {
            let b = display.cgBounds
            let minX = max(visible.minX, b.minX)
            let minY = max(visible.minY, b.minY)
            let maxX = min(visible.maxX, b.maxX)
            let maxY = min(visible.maxY, b.maxY)
            let w = maxX - minX
            let h = maxY - minY
            if w >= 4 && h >= 4 {
                let area = w * h
                if bestMatch == nil || area > bestMatch!.area {
                    bestMatch = (Point2D(x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5), area)
                }
            }
        }
        guard let best = bestMatch else { return nil }
        return (best.point, min(1.0, max(0.0, best.area / rawArea)))
    }

    private static func visiblePointOnScreen(
        for rect: Rect2D,
        windowFrame: Rect2D?,
        displays: [DisplayDescriptor]
    ) -> Point2D? {
        visiblePlacement(for: rect, windowFrame: windowFrame, displays: displays)?.point
    }

    // An absent focus is normal. A failed batch must not pass as an empty set of safety labels.
    private static func collectContextLabels(from focused: AXBatch?, ancestorDepth: Int) -> [String]? {
        guard var current = focused else { return [] }
        var labels: [String] = []
        for depth in 0...ancestorDepth {
            guard current.succeeded else { return nil }
            for index in 0..<8 {
                if let s = current.string(index), !s.isEmpty {
                    labels.append(s)
                }
            }
            if let titleElText = titleText(of: current.element(8)), !titleElText.isEmpty {
                labels.append(titleElText)
            }
            if let domClasses = current[9] as? [String], !domClasses.isEmpty {
                labels.append(domClasses.joined(separator: " "))
            }
            let role = current.string(0) ?? ""
            guard depth < ancestorDepth, role != "AXWindow", role != "AXApplication",
                  let parent = current.element(10) else { break }
            current = AXBatch(parent, contextAttributes)
        }
        return labels
    }

    private static func collectObservableTexts(from root: AXUIElement, limit: Int) -> [String] {
        let deadlineMs = MonotonicClock.nowMs() + 90.0
        var texts: [String] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 140 && texts.count < limit {
            if visited % 12 == 0 && MonotonicClock.nowMs() >= deadlineMs {
                break
            }
            let (el, depth) = queue[head]
            head += 1
            visited += 1
            let fetchChildren = depth < 9
            let attributes = AXBatch(
                el,
                fetchChildren
                    ? [kAXRoleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXSubroleAttribute, kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                    : [kAXRoleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXSubroleAttribute]
            )
            let role = attributes.string(0) ?? ""
            if role == "AXStaticText" || role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" {
                let val = attributes.shortString(1)
                let title = attributes.string(2) ?? ""
                let desc = attributes.string(3) ?? ""
                let text = !val.isEmpty ? val : (!title.isEmpty ? title : desc)
                if !text.isEmpty && text.count <= 120 {
                    texts.append(text)
                }
            }
            guard fetchChildren else { continue }
            for child in attributes.preferredChildren(visibleIndex: 5, allIndex: 6, limit: 24) {
                queue.append((child, depth + 1))
            }
        }
        return texts
    }

    private static func captureMenuVisibility(
        target: AXUIElement?,
        activeRoot: AXUIElement?,
        rootWindow: AXUIElement?
    ) -> (target: [String], surface: [String]) {
        let leafRoles: Set<String> = [
            "AXStaticText", "AXImage", "AXScrollBar", "AXValueIndicator",
            "AXSplitter", "AXSlider", "AXProgressIndicator", "AXIncrementor"
        ]

        func containsElement(_ list: [AXUIElement], _ candidate: AXUIElement) -> Bool {
            list.contains { CFEqual($0, candidate) }
        }

        func menuSignature(
            for element: AXUIElement,
            role: String,
            forceVisible: Bool
        ) -> (signature: String, isVisible: Bool) {
            let extras = role == "AXMenu" ? [kAXVisibleChildrenAttribute] : [kAXEnabledAttribute, "AXMenuItemMarkChar"]
            let attributes = AXBatch(element, [
                kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute, kAXDescriptionAttribute
            ] + extras)
            let hasFrame = attributes.frame(at: 0) != nil
            let title = attributes.string(2) ?? attributes.string(3) ?? ""
            if role == "AXMenu" {
                let visibleChildren = attributes.elements(4)
                let allChildren = visibleChildren.isEmpty
                    ? copyElementArray(element, kAXChildrenAttribute)
                    : visibleChildren
                let isVisible = forceVisible || hasFrame || !visibleChildren.isEmpty
                let sig = "M|\(isVisible ? 1 : 0)|\(visibleChildren.count)|\(allChildren.count)|\(title.prefix(48))"
                return (sig, isVisible)
            } else {
                let enabled = attributes.bool(4) ?? true
                let mark = attributes.string(5) ?? ""
                let isVisible = forceVisible || hasFrame
                let sig = "I|\(isVisible ? 1 : 0)|\(enabled ? 1 : 0)|\(mark.prefix(4))|\(title.prefix(48))"
                return (sig, isVisible)
            }
        }

        // 1. Cheap bounded check of the clicked element's child and visible menus.
        var targetVisible: [String] = []
        var targetFallback: [String] = []
        if let target {
            let targetDeadlineMs = MonotonicClock.nowMs() + 25.0
            var queue: [(element: AXUIElement, depth: Int, fromShownMenu: Bool)] = []
            var seeded: [AXUIElement] = []

            func seedTarget(_ candidate: AXUIElement, fromShownMenu: Bool) {
                guard !containsElement(seeded, candidate) else { return }
                seeded.append(candidate)
                queue.append((candidate, 0, fromShownMenu))
            }

            let seeds = AXBatch(target, ["AXShownMenuUIElement", kAXVisibleChildrenAttribute, kAXChildrenAttribute])
            if let shownMenu = seeds.element(0) {
                seedTarget(shownMenu, fromShownMenu: true)
            }
            for child in seeds.elements(1).prefix(24) {
                seedTarget(child, fromShownMenu: false)
            }
            for child in seeds.elements(2).prefix(24) {
                seedTarget(child, fromShownMenu: false)
            }

            var head = 0
            var visited = 0
            while head < queue.count && visited < 40 && targetVisible.count < 16 {
                if visited % 8 == 0 && MonotonicClock.nowMs() >= targetDeadlineMs {
                    break
                }
                let current = queue[head]
                head += 1
                visited += 1

                let fetchChildren = current.depth < 3
                let node = AXBatch(
                    current.element,
                    fetchChildren
                        ? ["AXHidden", kAXRoleAttribute, kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                        : ["AXHidden", kAXRoleAttribute]
                )
                if node.bool(0) == true { continue }
                let role = node.string(1) ?? ""

                if role == "AXMenu" || role == "AXMenuItem" {
                    let entry = menuSignature(
                        for: current.element,
                        role: role,
                        forceVisible: current.fromShownMenu
                    )
                    if entry.isVisible {
                        targetVisible.append(entry.signature)
                    } else if targetFallback.count < 8 {
                        targetFallback.append(entry.signature)
                    }
                }

                guard fetchChildren else { continue }
                if leafRoles.contains(role) { continue }
                let childLimit = (role == "AXMenu") ? 32 : 16
                for child in node.preferredChildren(visibleIndex: 2, allIndex: 3, limit: childLimit) {
                    if queue.count >= 80 { break }
                    queue.append((child, current.depth + 1, current.fromShownMenu && role == "AXMenu"))
                }
            }
        }

        // 2. Bounded BFS for visible AXMenu/AXMenuItem descendants under the active sheet or window.
        var surfaceVisible: [String] = []
        var surfaceFallback: [String] = []
        var surfaceQueue: [(element: AXUIElement, depth: Int, fromShownMenu: Bool)] = []
        if let activeRoot {
            surfaceQueue.append((activeRoot, 0, false))
        }
        if let rootWindow, activeRoot.map({ !CFEqual($0, rootWindow) }) ?? true {
            surfaceQueue.append((rootWindow, 0, false))
        }

        if !surfaceQueue.isEmpty {
            let surfaceDeadlineMs = MonotonicClock.nowMs() + 65.0
            var head = 0
            var visited = 0
            let maxDepth = 10

            while head < surfaceQueue.count && visited < 180 && surfaceVisible.count < 24 {
                if visited % 8 == 0 && MonotonicClock.nowMs() >= surfaceDeadlineMs {
                    break
                }
                let current = surfaceQueue[head]
                head += 1
                visited += 1

                let el = current.element
                let depth = current.depth

                if depth > 0, let activeRoot, CFEqual(el, activeRoot) { continue }
                let node = AXBatch(
                    el,
                    depth <= maxDepth
                        ? ["AXHidden", kAXRoleAttribute, "AXShownMenuUIElement", kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                        : ["AXHidden", kAXRoleAttribute, "AXShownMenuUIElement"]
                )
                if depth > 0 && node.bool(0) == true { continue }

                let role = node.string(1) ?? ""
                if depth > 0 && (role == "AXMenu" || role == "AXMenuItem") {
                    let entry = menuSignature(
                        for: el,
                        role: role,
                        forceVisible: current.fromShownMenu
                    )
                    if entry.isVisible {
                        surfaceVisible.append(entry.signature)
                    } else if surfaceFallback.count < 8 {
                        surfaceFallback.append(entry.signature)
                    }
                }

                var shownMenu: AXUIElement?
                if (role == "AXMenuButton" || role == "AXPopUpButton"),
                   let menu = node.element(2),
                   surfaceQueue.count < 360 {
                    shownMenu = menu
                    surfaceQueue.append((menu, depth + 1, true))
                }

                let allowExpand = depth < maxDepth || (role == "AXMenu" && depth == maxDepth)
                guard allowExpand else { continue }
                if depth > 0 && leafRoles.contains(role) { continue }

                let childLimit: Int
                if depth == 0 {
                    childLimit = 72
                } else if depth == 1 || role == "AXMenu" {
                    childLimit = 48
                } else {
                    childLimit = 24
                }

                let children: [AXUIElement]
                if depth == 0 {
                    let direct = node.elements(4, limit: childLimit)
                    children = direct.isEmpty ? node.elements(3, limit: childLimit) : direct
                } else {
                    children = node.preferredChildren(visibleIndex: 3, allIndex: 4, limit: childLimit)
                }

                for child in children {
                    if let shownMenu, CFEqual(shownMenu, child) { continue }
                    if surfaceQueue.count >= 360 { break }
                    surfaceQueue.append((child, depth + 1, current.fromShownMenu && role == "AXMenu"))
                }
            }
        }

        return (
            target: targetVisible + targetFallback,
            surface: surfaceVisible + surfaceFallback
        )
    }

    private static func collectQuickStaticTexts(from root: AXUIElement, limit: Int) -> [String] {
        var texts: [String] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 70 && texts.count < limit {
            let (el, depth) = queue[head]
            head += 1
            visited += 1
            let fetchChildren = depth < 5
            let attributes = AXBatch(
                el,
                fetchChildren
                    ? [kAXRoleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXSubroleAttribute, kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                    : [kAXRoleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXSubroleAttribute]
            )
            if attributes.string(0) == "AXStaticText" {
                let val = attributes.shortString(1)
                let title = attributes.string(2) ?? ""
                let text = !val.isEmpty ? val : title
                if !text.isEmpty && text.count <= 240 {
                    texts.append(text)
                }
            }
            guard fetchChildren else { continue }
            for child in attributes.preferredChildren(visibleIndex: 4, allIndex: 5, limit: 16) {
                queue.append((child, depth + 1))
            }
        }
        return texts
    }

    private static func immediateStaticTexts(in children: [AXUIElement], limit: Int) -> [String] {
        var out: [String] = []
        for child in children.prefix(8) {
            let attributes = AXBatch(child, [kAXRoleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXSubroleAttribute])
            if attributes.string(0) == "AXStaticText" {
                let text = attributes.shortString(1)
                if !text.isEmpty {
                    out.append(text)
                } else if let t = attributes.string(2), !t.isEmpty {
                    out.append(t)
                }
            }
            if out.count >= limit { break }
        }
        return out
    }

    private static func sampleVisibleChildPositions(in container: AXUIElement, limit: Int) -> [(AXElementBox, Point2D)] {
        var samples: [(AXElementBox, Point2D)] = []
        var queue: [(AXUIElement, Int)] = [(container, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 40 && samples.count < limit {
            let (el, depth) = queue[head]
            head += 1
            visited += 1
            let fetchChildren = depth < 3
            if depth > 0 {
                let attributes = AXBatch(
                    el,
                    fetchChildren
                        ? [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                        : [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute]
                )
                let role = attributes.string(0) ?? ""
                if role != "AXScrollBar" && role != "AXValueIndicator", let frame = attributes.frame(at: 1) {
                    samples.append((AXElementBox(raw: el), Point2D(x: frame.x, y: frame.y)))
                }
                guard fetchChildren else { continue }
                for child in attributes.preferredChildren(visibleIndex: 3, allIndex: 4, limit: 10) {
                    queue.append((child, depth + 1))
                }
            } else {
                let batch = AXBatch(el, [kAXVisibleChildrenAttribute, kAXChildrenAttribute])
                for child in batch.preferredChildren(visibleIndex: 0, allIndex: 1, limit: 10) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return samples
    }

    private static func findSelectedTabSignature(in window: AXUIElement) -> String? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 90 {
            let (el, depth) = queue[head]
            head += 1
            visited += 1
            let fetchChildren = depth < 5
            let group = AXBatch(
                el,
                fetchChildren
                    ? [kAXRoleAttribute, kAXTabsAttribute, kAXVisibleChildrenAttribute, kAXChildrenAttribute]
                    : [kAXRoleAttribute, kAXTabsAttribute]
            )
            if group.string(0) == "AXTabGroup" {
                for tab in group.elements(1).prefix(32) {
                    let attributes = AXBatch(tab, [
                        kAXSelectedAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                        kAXPositionAttribute, kAXSizeAttribute
                    ])
                    let selected = attributes.bool(0) == true || (attributes[1] as? NSNumber)?.intValue == 1
                    if selected {
                        let title = attributes.string(2) ?? attributes.string(3) ?? ""
                        let frame = attributes.frame(at: 4)
                        return "\(title)|\(Int(frame?.x ?? 0))|\(Int(frame?.y ?? 0))"
                    }
                }
            }
            guard fetchChildren else { continue }
            for child in group.preferredChildren(visibleIndex: 2, allIndex: 3, limit: 20) {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    private static func focusedElementSignature(_ focused: AXUIElement?) -> String {
        guard let focused else { return "none" }
        let attributes = AXBatch(focused, [
            kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute
        ])
        return focusedElementSignature(
            role: attributes.string(0) ?? "",
            title: attributes.string(1) ?? attributes.string(2) ?? "",
            frame: attributes.frame(at: 3)
        )
    }

    private static func focusedElementSignature(role: String, title: String, frame: Rect2D?) -> String {
        let fx = Int((frame?.x ?? -1).rounded())
        let fy = Int((frame?.y ?? -1).rounded())
        let fw = Int((frame?.width ?? -1).rounded())
        let fh = Int((frame?.height ?? -1).rounded())
        return "\(role)|\(title.prefix(40))|\(fx),\(fy),\(fw),\(fh)"
    }

    private static func frontmostPIDViaSystemWide() -> pid_t? {
        let system = createSystemWideElement()
        guard let appEl = copyElement(system, kAXFocusedApplicationAttribute) else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(appEl, &pid) == .success ? pid : nil
    }

    private static func copyElement(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func copyElementArray(_ element: AXUIElement, _ attr: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func copyString(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func titleText(of titleElement: AXUIElement?) -> String? {
        guard let titleElement else { return nil }
        let attributes = AXBatch(titleElement, [kAXValueAttribute, kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute])
        let value = attributes.shortString(0)
        return value.isEmpty ? attributes.string(1) : value
    }

    private static func copyDouble(_ element: AXUIElement, _ attr: String) -> Double? {
        var ref: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let num = ref as? NSNumber else {
            return nil
        }
        return num.doubleValue
    }

    private static func copyFrame(_ element: AXUIElement) -> Rect2D? {
        AXBatch(element, [kAXPositionAttribute, kAXSizeAttribute]).frame(at: 0)
    }

    private static func copyActions(_ element: AXUIElement) -> Set<String> {
        var namesRef: CFArray?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        guard AXUIElementCopyActionNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return []
        }
        return Set(names)
    }
}

private extension AXBatch {
    func shortString(_ index: Int) -> String {
        if let text = self[index] as? String {
            return String(text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        }
        return (self[index] as? NSNumber)?.stringValue ?? ""
    }

    func range(_ index: Int) -> CFRange? {
        guard let ref = self[index], CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let value = ref as! AXValue
        guard AXValueGetType(value) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value, .cfRange, &range) else { return nil }
        return range
    }

    /// Decode adjacent AXPosition and AXSize attributes.
    func frame(at index: Int) -> Rect2D? {
        guard let origin = point(index), let size = size(index + 1),
              size.width > 0, size.height > 0,
              Int(exactly: origin.x.rounded()) != nil, Int(exactly: origin.y.rounded()) != nil,
              Int(exactly: size.width.rounded()) != nil, Int(exactly: size.height.rounded()) != nil else { return nil }
        return Rect2D(x: Double(origin.x), y: Double(origin.y), width: Double(size.width), height: Double(size.height))
    }

    func preferredChildren(visibleIndex: Int, allIndex: Int, limit: Int) -> [AXUIElement] {
        let visible = elements(visibleIndex, limit: limit)
        if !visible.isEmpty { return visible }
        return elements(allIndex, limit: limit)
    }
}

private extension Rect2D {
    var center: Point2D {
        Point2D(x: x + width * 0.5, y: y + height * 0.5)
    }
}
