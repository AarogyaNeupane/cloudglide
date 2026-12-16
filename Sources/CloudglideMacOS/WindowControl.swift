import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import Carbon
import CloudglideCore

public enum WindowControlError: Error, LocalizedError, Sendable, Equatable {
    case accessibilityDenied
    case noFocusedWindow(WindowRequest)
    case blockedByPolicy(String)
    case blockedByPrivacy(String)
    case blockedBySheet(String)
    case controlOccluded(String)
    case targetChanged(String)
    case displayUnavailable
    case clickFailed(String)
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is required to control macOS windows. Enable Cloudglide in System Settings > Privacy & Security > Accessibility."
        case .noFocusedWindow(let request):
            switch request {
            case .close:
                return "There is no focused window to close."
            case .minimize:
                return "There is no focused window to minimize."
            case .tileLeft, .tileRight, .maximize, .center:
                return "There is no focused window to arrange."
            }
        case .blockedByPolicy(let reason):
            return reason
        case .blockedByPrivacy(let reason):
            return reason
        case .blockedBySheet(let reason):
            return reason
        case .controlOccluded(let reason):
            return reason
        case .targetChanged(let reason):
            return reason
        case .displayUnavailable:
            return "Could not resolve an active display for the frontmost window."
        case .clickFailed(let reason):
            return reason
        case .verificationFailed(let reason):
            return reason
        }
    }
}

public struct WindowControlAppInfo: Sendable, Equatable {
    public let pid: pid_t
    public let appName: String
    public let bundleID: String

    public init(pid: pid_t, appName: String, bundleID: String) {
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
    }
}

public struct WindowControlTarget: Sendable, Equatable {
    public let windowToken: String
    public let buttonToken: String
    public let windowTitle: String
    public let point: Point2D
    public let frame: Rect2D

    public init(
        windowToken: String,
        buttonToken: String,
        windowTitle: String,
        point: Point2D,
        frame: Rect2D
    ) {
        self.windowToken = windowToken
        self.buttonToken = buttonToken
        self.windowTitle = windowTitle
        self.point = point
        self.frame = frame
    }
}

public enum WindowControlInspectionResult: Sendable, Equatable {
    case ready(WindowControlTarget)
    case unsupportedControl
    case noFocusedWindow
    case blockedByPrivacy(String)
    case blockedBySheet(String)
    case occluded(String)
    case targetChanged(String)
}

public enum WindowControlPostClickState: Sendable, Equatable {
    case completed
    case saveDialog(String)
    case confirmationDialog(String)
    case unchanged
}

public enum WindowControlDialogKind: Sendable, Equatable {
    case saveDialog
    case confirmationDialog
}

public enum WindowLayoutResult: Sendable {
    case completed
    case unsupportedControl
}

public struct WindowLayoutTarget: Sendable {
    public let frame: Rect2D
    public let isFullScreen: Bool
    public let positionSettable: Bool
    public let sizeSettable: Bool

    public init(frame: Rect2D, isFullScreen: Bool, positionSettable: Bool, sizeSettable: Bool) {
        self.frame = frame
        self.isFullScreen = isFullScreen
        self.positionSettable = positionSettable
        self.sizeSettable = sizeSettable
    }
}

public protocol WindowControlEnvironment: Sendable {
    var selfPID: pid_t { get }
    var selfBundleID: String? { get }

    func isAccessibilityTrusted() -> Bool
    func isSecureEventInputEnabled() -> Bool
    @MainActor func frontmostApp() -> WindowControlAppInfo?
    func enumerateDisplays() -> [DisplayDescriptor]
    @MainActor func visibleFrames() -> [CGDirectDisplayID: Rect2D]

    /// Resolve the frame for the inspected window, then apply it only to that same window.
    func layoutFocusedWindow(
        for request: WindowRequest,
        app: WindowControlAppInfo,
        resolveFrame: @escaping @MainActor @Sendable (WindowLayoutTarget) throws -> Rect2D?
    ) async throws -> WindowLayoutResult

    func inspectInitialTarget(
        for request: WindowRequest,
        app: WindowControlAppInfo,
        displays: [DisplayDescriptor]
    ) async throws -> WindowControlInspectionResult

    func revalidateTarget(
        _ target: WindowControlTarget,
        for request: WindowRequest,
        app: WindowControlAppInfo,
        displays: [DisplayDescriptor]
    ) async throws -> WindowControlInspectionResult

    func checkPostClickState(
        for target: WindowControlTarget,
        request: WindowRequest,
        app: WindowControlAppInfo
    ) async throws -> WindowControlPostClickState
}

public extension WindowControlEnvironment {
    @MainActor func visibleFrames() -> [CGDirectDisplayID: Rect2D] { [:] }

    func layoutFocusedWindow(
        for request: WindowRequest,
        app: WindowControlAppInfo,
        resolveFrame: @escaping @MainActor @Sendable (WindowLayoutTarget) throws -> Rect2D?
    ) async throws -> WindowLayoutResult { .unsupportedControl }
}

/// Close and minimize use one verified click. Layout requests set AX size and position directly.
///
/// Guarantees:
/// - Returns `nil` for an unsupported control or a rejected frame change.
/// - Throws explicit errors for privacy, policy, sheet, focus, occlusion, or cancellation protections.
/// - Never returns `nil` after dispatching a click and never double-clicks or falls back to shortcuts.
/// - All Accessibility IPC runs off the main thread with bounded messaging timeouts.
public enum WindowControl {
    public static let defaultDwellBeforeClickMs: UInt64 = 215
    public static let defaultVerificationDelaysMs: [UInt64] = [140, 180, 240, 320]

    @MainActor
    public static func perform(
        _ request: WindowRequest,
        input: MacOSInputController,
        safety: SafetyPolicy = SafetyPolicy(),
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String? {
        try await perform(
            request,
            executor: input,
            environment: LiveWindowControlEnvironment(),
            safety: safety,
            dwellMs: defaultDwellBeforeClickMs,
            verificationDelaysMs: defaultVerificationDelaysMs,
            onMove: onMove,
            onClick: onClick
        )
    }

    @MainActor
    public static func perform(
        _ request: WindowRequest,
        executor: any DesktopToolExecutor,
        environment: any WindowControlEnvironment,
        safety: SafetyPolicy = SafetyPolicy(),
        dwellMs: UInt64 = defaultDwellBeforeClickMs,
        verificationDelaysMs: [UInt64] = defaultVerificationDelaysMs,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String? {
        try Task.checkCancellation()

        return try await withTaskCancellationHandler {
            do {
                return try await performInternal(
                    request,
                    executor: executor,
                    environment: environment,
                    safety: safety,
                    dwellMs: dwellMs,
                    verificationDelaysMs: verificationDelaysMs,
                    onMove: onMove,
                    onClick: onClick
                )
            } catch is CancellationError {
                await executor.releaseAllHeldInputs()
                throw CancellationError()
            } catch {
                await executor.releaseAllHeldInputs()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        } onCancel: {
            Task {
                await executor.releaseAllHeldInputs()
            }
        }
    }

    @MainActor
    private static func performInternal(
        _ request: WindowRequest,
        executor: any DesktopToolExecutor,
        environment: any WindowControlEnvironment,
        safety: SafetyPolicy,
        dwellMs: UInt64,
        verificationDelaysMs: [UInt64],
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String? {
        try Task.checkCancellation()

        guard environment.isAccessibilityTrusted() else {
            throw WindowControlError.accessibilityDenied
        }

        guard let app = environment.frontmostApp() else {
            throw WindowControlError.noFocusedWindow(request)
        }

        try validateAppPolicyAndPrivacy(
            app: app,
            request: request,
            environment: environment,
            safety: safety
        )

        let displays = environment.enumerateDisplays()
        guard !displays.isEmpty else {
            throw WindowControlError.displayUnavailable
        }

        switch request {
        case .tileLeft, .tileRight, .maximize, .center:
            let result = try await environment.layoutFocusedWindow(for: request, app: app) { target in
                try Task.checkCancellation()
                guard environment.isAccessibilityTrusted() else { throw WindowControlError.accessibilityDenied }
                guard let current = environment.frontmostApp(), current.pid == app.pid else {
                    throw WindowControlError.targetChanged("Frontmost application changed before arranging the window.")
                }
                try validateAppPolicyAndPrivacy(app: current, request: request, environment: environment, safety: safety)
                guard !target.isFullScreen, target.positionSettable, target.sizeSettable else { return nil }
                let display = layoutDisplay(for: target.frame, displays: displays)
                let bounds = display.cgBounds
                let visible = environment.visibleFrames()[display.displayID] ?? Rect2D(
                    x: bounds.x, y: bounds.y + 24, width: bounds.width, height: bounds.height - 24
                )
                return targetFrame(for: request, visibleFrame: visible)
            }
            try Task.checkCancellation()
            switch result {
            case .completed: return completionReply(for: request, appName: app.appName)
            case .unsupportedControl: return nil
            }
        case .close, .minimize:
            break
        }

        let initialInspection = try await environment.inspectInitialTarget(
            for: request,
            app: app,
            displays: displays
        )
        try Task.checkCancellation()

        let initialTarget: WindowControlTarget
        switch initialInspection {
        case .ready(let target):
            initialTarget = target
        case .unsupportedControl:
            // Only return nil before dispatch when the focused window does not expose
            // a supported generic close/minimize control.
            return nil
        case .noFocusedWindow:
            throw WindowControlError.noFocusedWindow(request)
        case .blockedByPrivacy(let reason):
            throw WindowControlError.blockedByPrivacy(reason)
        case .blockedBySheet(let reason):
            throw WindowControlError.blockedBySheet(reason)
        case .occluded(let reason):
            throw WindowControlError.controlOccluded(reason)
        case .targetChanged(let reason):
            throw WindowControlError.targetChanged(reason)
        }

        // Verify frontmost app did not change while inspecting AX off-main.
        guard let currentBeforeMove = environment.frontmostApp(), currentBeforeMove.pid == app.pid else {
            throw WindowControlError.targetChanged("Frontmost application changed before moving pointer.")
        }
        try validateAppPolicyAndPrivacy(
            app: currentBeforeMove,
            request: request,
            environment: environment,
            safety: safety
        )

        let moveLabel = request == .close ? "Closing window" : "Minimizing window"
        onMove(initialTarget.point, moveLabel)

        if dwellMs > 0 {
            try await Task.sleep(for: .milliseconds(dwellMs))
        }
        try Task.checkCancellation()

        // Revalidate frontmost app, policy, privacy, exact window/control identity, geometry, and hit-test.
        guard let frontAfterWait = environment.frontmostApp(), frontAfterWait.pid == app.pid else {
            throw WindowControlError.targetChanged("Frontmost application changed before clicking.")
        }
        try validateAppPolicyAndPrivacy(
            app: frontAfterWait,
            request: request,
            environment: environment,
            safety: safety
        )

        let freshDisplays = environment.enumerateDisplays()
        let activeDisplays = freshDisplays.isEmpty ? displays : freshDisplays

        let revalidation = try await environment.revalidateTarget(
            initialTarget,
            for: request,
            app: app,
            displays: activeDisplays
        )
        try Task.checkCancellation()

        let verifiedTarget: WindowControlTarget
        switch revalidation {
        case .ready(let target):
            verifiedTarget = target
        case .unsupportedControl:
            throw WindowControlError.targetChanged("Window control became unavailable before clicking.")
        case .noFocusedWindow:
            throw WindowControlError.noFocusedWindow(request)
        case .blockedByPrivacy(let reason):
            throw WindowControlError.blockedByPrivacy(reason)
        case .blockedBySheet(let reason):
            throw WindowControlError.blockedBySheet(reason)
        case .occluded(let reason):
            throw WindowControlError.controlOccluded(reason)
        case .targetChanged(let reason):
            throw WindowControlError.targetChanged(reason)
        }

        guard let frontBeforeClick = environment.frontmostApp(), frontBeforeClick.pid == app.pid else {
            throw WindowControlError.targetChanged("Frontmost application changed immediately before clicking.")
        }
        try validateAppPolicyAndPrivacy(
            app: frontBeforeClick,
            request: request,
            environment: environment,
            safety: safety
        )

        guard let clickContext = makeSyntheticClickContext(
            for: verifiedTarget.point,
            app: app,
            displays: activeDisplays
        ) else {
            throw WindowControlError.displayUnavailable
        }

        let clickReason = request == .close
            ? "Close frontmost window"
            : "Minimize frontmost window"
        let clickAction = DesktopAction(
            kind: .click,
            x: clickContext.pixelPoint.x,
            y: clickContext.pixelPoint.y,
            reason: clickReason
        )

        let finalAssessment = safety.assess(
            action: clickAction,
            targetApp: app.appName,
            bundleID: app.bundleID
        )
        if finalAssessment.tier == .forbidden || finalAssessment.tier == .consequential {
            throw WindowControlError.blockedByPolicy(finalAssessment.reason)
        }

        // Dispatch exactly one real CoreGraphics click via the input controller.
        // Never return nil after this point and never click a second time.
        let clickFailure = WindowControlError.clickFailed(
            request == .close
                ? "Could not complete the close window click."
                : "Could not complete the minimize window click."
        )
        let outcome: ActionOutcome
        do {
            outcome = try await executor.execute(
                action: clickAction,
                frame: clickContext.frame,
                mapper: clickContext.mapper
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw clickFailure
        }

        try Task.checkCancellation()
        guard outcome.succeeded else {
            throw clickFailure
        }
        onClick()

        // Bounded post-click effect verification. Never returns nil after dispatch.
        let verificationFailure = WindowControlError.verificationFailed(
            request == .close
                ? "Clicked the close button, but could not confirm the window closed."
                : "Clicked the minimize button, but could not confirm the window minimized."
        )
        let delays = verificationDelaysMs.isEmpty ? [UInt64(140)] : verificationDelaysMs

        for delayMs in delays {
            if delayMs > 0 {
                try await Task.sleep(for: .milliseconds(delayMs))
            }
            try Task.checkCancellation()

            let state: WindowControlPostClickState
            do {
                state = try await environment.checkPostClickState(
                    for: verifiedTarget,
                    request: request,
                    app: app
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw verificationFailure
            }
            try Task.checkCancellation()

            switch state {
            case .completed:
                return completionReply(for: request, appName: app.appName)
            case .saveDialog(let message):
                return message
            case .confirmationDialog(let message):
                return message
            case .unchanged:
                continue
            }
        }

        throw verificationFailure
    }

    private static func validateAppPolicyAndPrivacy(
        app: WindowControlAppInfo,
        request: WindowRequest,
        environment: any WindowControlEnvironment,
        safety: SafetyPolicy
    ) throws {
        if safety.mode == .observeOnly {
            throw WindowControlError.blockedByPolicy("Observe-only mode is active; window control is disabled.")
        }

        if app.pid == environment.selfPID {
            throw WindowControlError.blockedByPolicy("Cannot control Cloudglide's own window.")
        }
        if let ownBundle = environment.selfBundleID,
           !ownBundle.isEmpty,
           !app.bundleID.isEmpty,
           app.bundleID.caseInsensitiveCompare(ownBundle) == .orderedSame {
            throw WindowControlError.blockedByPolicy("Cannot control Cloudglide's own window.")
        }

        if environment.isSecureEventInputEnabled() {
            throw WindowControlError.blockedByPrivacy("Cannot control windows while macOS secure input is active.")
        }

        if DesktopRequest.isRestrictedSecurityApp(appName: app.appName, bundleID: app.bundleID) {
            throw WindowControlError.blockedByPolicy("Control of sensitive or security app (\(app.appName)) is blocked by safety policy.")
        }

        let probeReason = switch request {
        case .close: "Close frontmost window"
        case .minimize: "Minimize frontmost window"
        case .tileLeft, .tileRight, .maximize, .center: "Arrange frontmost window"
        }
        let probeAction = DesktopAction(kind: .click, x: 0, y: 0, reason: probeReason)
        let assessment = safety.assess(action: probeAction, targetApp: app.appName, bundleID: app.bundleID)
        if assessment.tier == .forbidden || assessment.tier == .consequential {
            throw WindowControlError.blockedByPolicy(assessment.reason)
        }
    }

    private static func completionReply(for request: WindowRequest, appName: String) -> String {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let window = trimmed.isEmpty ? "window" : "\(trimmed) window"
        switch request {
        case .close:
            return "Closed \(window)."
        case .minimize:
            return "Minimized \(window)."
        case .tileLeft: return "Tiled \(window) to the left."
        case .tileRight: return "Tiled \(window) to the right."
        case .maximize: return "Maximized \(window)."
        case .center: return "Centered \(window)."
        }
    }

    // MARK: - Pure Helpers (Shared with Tests)

    private static func layoutDisplay(for window: Rect2D, displays: [DisplayDescriptor]) -> DisplayDescriptor {
        var best = displays.first(where: \.isPrimary) ?? displays[0]
        var bestArea = 0.0
        for display in displays {
            let bounds = display.cgBounds
            let width = min(window.maxX, bounds.maxX) - max(window.minX, bounds.minX)
            let height = min(window.maxY, bounds.maxY) - max(window.minY, bounds.minY)
            guard width > 0, height > 0 else { continue }
            let area = width * height
            if area > bestArea || (area == bestArea && display.isPrimary) {
                best = display
                bestArea = area
            }
        }
        return best
    }

    /// All coordinates are in global CoreGraphics points, independent of backing scale.
    public static func targetFrame(for request: WindowRequest, visibleFrame: Rect2D) -> Rect2D? {
        let frame = visibleFrame
        guard frame.x.isFinite, frame.y.isFinite, frame.width.isFinite, frame.height.isFinite,
              frame.maxX.isFinite, frame.maxY.isFinite, frame.maxX > frame.x, frame.maxY > frame.y else {
            return nil
        }
        switch request {
        case .close, .minimize:
            return nil
        case .tileLeft, .tileRight:
            let leftWidth = (frame.width * 0.5).rounded()
            guard leftWidth > 0, leftWidth < frame.width else { return nil }
            if request == .tileLeft {
                return Rect2D(x: frame.x, y: frame.y, width: leftWidth, height: frame.height)
            }
            return Rect2D(x: frame.x + leftWidth, y: frame.y, width: frame.width - leftWidth, height: frame.height)
        case .maximize:
            return frame
        case .center:
            let width = min(frame.width, max(1, (frame.width * 0.72).rounded()))
            let height = min(frame.height, max(1, (frame.height * 0.78).rounded()))
            let dx = min(frame.width - width, ((frame.width - width) * 0.5).rounded())
            let dy = min(frame.height - height, ((frame.height - height) * 0.5).rounded())
            return Rect2D(x: frame.x + dx, y: frame.y + dy, width: width, height: height)
        }
    }

    public struct SyntheticClickContext: Sendable {
        public let frame: ScreenFrame
        public let mapper: CoordinateMapper
        public let pixelPoint: Point2D
    }

    public static func makeSyntheticClickContext(
        for cgPoint: Point2D,
        app: WindowControlAppInfo,
        displays: [DisplayDescriptor]
    ) -> SyntheticClickContext? {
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

        let imageWidth = max(1, Int((display.cgBounds.width * 10.0).rounded()))
        let imageHeight = max(1, Int((display.cgBounds.height * 10.0).rounded()))

        let normX = (cgPoint.x - display.cgBounds.minX) / display.cgBounds.width
        let normY = (cgPoint.y - display.cgBounds.minY) / display.cgBounds.height
        let px = min(max(normX * Double(imageWidth), 0.0), Double(imageWidth - 1))
        let py = min(max(normY * Double(imageHeight), 0.0), Double(imageHeight - 1))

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
        return SyntheticClickContext(
            frame: frame,
            mapper: CoordinateMapper(primaryDisplayHeight: primaryHeight),
            pixelPoint: Point2D(x: px, y: py)
        )
    }

    public static func visiblePointOnScreen(
        for rect: Rect2D,
        windowFrame: Rect2D?,
        displays: [DisplayDescriptor]
    ) -> Point2D? {
        guard rect.width >= 4, rect.height >= 4,
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return nil
        }

        var visible = rect
        if let win = windowFrame, win.width > 0, win.height > 0 {
            let minX = max(visible.minX, win.minX)
            let minY = max(visible.minY, win.minY)
            let maxX = min(visible.maxX, win.maxX)
            let maxY = min(visible.maxY, win.maxY)
            guard maxX - minX >= 4, maxY - minY >= 4 else { return nil }
            visible = Rect2D(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        for display in displays {
            let b = display.cgBounds
            let minX = max(visible.minX, b.minX)
            let minY = max(visible.minY, b.minY)
            let maxX = min(visible.maxX, b.maxX)
            let maxY = min(visible.maxY, b.maxY)
            if maxX - minX >= 4 && maxY - minY >= 4 {
                return Point2D(x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5)
            }
        }
        return nil
    }

    public static func isWithinDrift(original: Point2D, fresh: Point2D, frame: Rect2D) -> Bool {
        let drift = hypot(fresh.x - original.x, fresh.y - original.y)
        let allowed = max(10.0, min(frame.width, frame.height) * 0.5)
        return drift <= allowed
    }

    public static func isBlockingWindowKind(role: String, subrole: String, isModal: Bool) -> Bool {
        if isModal { return true }
        if role == "AXSheet" || role == "AXDialog" { return true }
        let blockingSubroles: Set<String> = [
            "AXSheet", "AXDialog", "AXSystemDialog", "AXStandardAlert", "AXAlert"
        ]
        return blockingSubroles.contains(subrole)
    }

    public static func classifyDialog(
        title: String,
        texts: [String],
        buttonLabels: [String]
    ) -> WindowControlDialogKind {
        let bodyFolded = DesktopRequest.fold(([title] + texts).joined(separator: " "))
        let buttonsFolded = buttonLabels.map(DesktopRequest.fold).filter { !$0.isEmpty }

        let savePhrases = [
            "do you want to save",
            "want to save",
            "save changes",
            "save the changes",
            "unsaved changes",
            "unsaved",
            "keep this new document",
            "keep changes",
            "revert changes",
            "deseas guardar",
            "desea guardar",
            "quiere guardar",
            "quieres guardar",
            "guardar los cambios",
            "guardar cambios",
            "cambios sin guardar",
            "sin guardar",
            "conservar los cambios",
            "mantener los cambios"
        ]
        if savePhrases.contains(where: { bodyFolded.contains($0) }) {
            return .saveDialog
        }

        let saveButtonLabels: Set<String> = [
            "save", "don t save", "dont save", "do not save",
            "discard", "discard changes", "revert changes",
            "guardar", "no guardar", "descartar", "descartar cambios"
        ]
        if buttonsFolded.contains(where: { saveButtonLabels.contains($0) }) {
            return .saveDialog
        }

        return .confirmationDialog
    }

    public static func surfaceMessage(for dialogKind: WindowControlDialogKind) -> String {
        switch dialogKind {
        case .saveDialog:
            return "A save dialog appeared for this window. Review it directly before closing."
        case .confirmationDialog:
            return "A confirmation dialog appeared before closing. Review it directly."
        }
    }
}

// MARK: - Live macOS Accessibility Environment (Off-Main)

private struct AXElementBox: @unchecked Sendable {
    let raw: AXUIElement
}

private struct LiveTargetRecord: @unchecked Sendable {
    let window: AXElementBox
    let button: AXElementBox
    let expectedSubrole: String
    var point: Point2D
    var frame: Rect2D
    var windowTitle: String
    var preWindowElements: [AXElementBox]
    var preWindowCount: Int
    var preMinimizedCount: Int
    var preSheetCount: Int
}

private final class LiveWindowControlEnvironment: WindowControlEnvironment, @unchecked Sendable {
    private static let axMessagingTimeoutSeconds: Float = 0.25
    private static let sheetsAttribute = "AXSheets"
    private static let modalAttribute = "AXModal"

    private let lock = NSLock()
    private var records: [String: LiveTargetRecord] = [:]

    var selfPID: pid_t {
        ProcessInfo.processInfo.processIdentifier
    }

    var selfBundleID: String? {
        Bundle.main.bundleIdentifier
    }

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func isSecureEventInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    @MainActor
    func frontmostApp() -> WindowControlAppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        guard pid > 0 else { return nil }
        return WindowControlAppInfo(
            pid: pid,
            appName: app.localizedName ?? "Desktop",
            bundleID: app.bundleIdentifier ?? ""
        )
    }

    func enumerateDisplays() -> [DisplayDescriptor] {
        ScreenCaptureService.enumerateDisplays()
    }

    @MainActor
    func visibleFrames() -> [CGDirectDisplayID: Rect2D] {
        let screens = NSScreen.screens
        guard let primaryHeight = (screens.first(where: { $0.frame.origin == .zero }) ?? screens.first)?.frame.height else {
            return [:]
        }
        var frames: [CGDirectDisplayID: Rect2D] = [:]
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in screens {
            guard let id = screen.deviceDescription[number] as? NSNumber else { continue }
            let visible = screen.visibleFrame
            frames[id.uint32Value] = Rect2D(
                x: visible.minX, y: primaryHeight - visible.maxY,
                width: visible.width, height: visible.height
            )
        }
        return frames
    }

    func layoutFocusedWindow(
        for request: WindowRequest,
        app: WindowControlAppInfo,
        resolveFrame: @escaping @MainActor @Sendable (WindowLayoutTarget) throws -> Rect2D?
    ) async throws -> WindowLayoutResult {
        try await runOffMain {
            try Task.checkCancellation()
            let axApp = AXUIElementCreateApplication(app.pid)
            let systemWide = AXUIElementCreateSystemWide()
            guard AXUIElementSetMessagingTimeout(axApp, Self.axMessagingTimeoutSeconds) == .success,
                  AXUIElementSetMessagingTimeout(systemWide, Self.axMessagingTimeoutSeconds) == .success else {
                return .unsupportedControl
            }
            if let reason = Self.checkPrivacyProtections(axApp: axApp, systemWide: systemWide, pid: app.pid) {
                throw WindowControlError.blockedByPrivacy(reason)
            }

            guard let window = Self.activeWindow(of: axApp, expectedPID: app.pid) else {
                throw WindowControlError.noFocusedWindow(request)
            }
            var pid: pid_t = 0
            guard AXUIElementSetMessagingTimeout(window, Self.axMessagingTimeoutSeconds) == .success,
                  AXUIElementGetPid(window, &pid) == .success, pid == app.pid else {
                return .unsupportedControl
            }
            if let block = Self.checkWindowProtections(window: window) {
                switch block {
                case .blockedByPrivacy(let reason): throw WindowControlError.blockedByPrivacy(reason)
                case .blockedBySheet(let reason): throw WindowControlError.blockedBySheet(reason)
                default: throw WindowControlError.targetChanged("Cannot verify the focused window.")
                }
            }
            guard Self.copyString(window, kAXRoleAttribute) == kAXWindowRole,
                  Self.copyBool(window, kAXMinimizedAttribute) != true,
                  Self.copyBool(window, "AXHidden") != true,
                  let original = Self.copyFrame(window) else {
                return .unsupportedControl
            }
            let target = WindowLayoutTarget(
                frame: original,
                isFullScreen: Self.copyBool(window, "AXFullScreen") == true,
                positionSettable: Self.isSettable(window, kAXPositionAttribute),
                sizeSettable: Self.isSettable(window, kAXSizeAttribute)
            )

            // Verify the exact AX window, then recheck the frontmost app on the MainActor.
            try Task.checkCancellation()
            guard let focusedBefore = Self.activeWindow(of: axApp, expectedPID: app.pid), CFEqual(window, focusedBefore) else {
                throw WindowControlError.targetChanged("Focused window changed before arranging it.")
            }
            guard let frame = try await resolveFrame(target) else { return .unsupportedControl }
            guard !IsSecureEventInputEnabled() else {
                throw WindowControlError.blockedByPrivacy("Cannot control windows while macOS secure input is active.")
            }
            try Task.checkCancellation()
            guard let focusedAfter = Self.activeWindow(of: axApp, expectedPID: app.pid), CFEqual(window, focusedAfter) else {
                throw WindowControlError.targetChanged("Focused window changed before arranging it.")
            }
            return try Self.applyFrame(frame, to: window, original: original)
        }
    }

    private static func isSettable(_ window: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(window, attribute as CFString, &settable) == .success && settable.boolValue
    }

    private static func setPosition(_ point: CGPoint, on window: AXUIElement) -> Bool {
        var mutablePoint = point
        guard let value = AXValueCreate(.cgPoint, &mutablePoint) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    private static func setSize(_ size: CGSize, on window: AXUIElement) -> Bool {
        var mutableSize = size
        guard let value = AXValueCreate(.cgSize, &mutableSize) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }

    private static func framesWithinTolerance(_ a: Rect2D, _ b: Rect2D, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance &&
        abs(a.y - b.y) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
    }

    private static func applyFrame(_ frame: Rect2D, to window: AXUIElement, original: Rect2D) throws -> WindowLayoutResult {
        let targetPoint = CGPoint(x: frame.x, y: frame.y)
        let targetSize = CGSize(width: frame.width, height: frame.height)
        let originalPoint = CGPoint(x: original.x, y: original.y)

        // Pass 1: move then resize so enlarging from near an edge isn't clamped by the old origin.
        guard setPosition(targetPoint, on: window) else {
            return .unsupportedControl
        }
        guard !Task.isCancelled, setSize(targetSize, on: window) else {
            // AX has no atomic frame setter. Attempt to restore the original position if resize failed.
            _ = setPosition(originalPoint, on: window)
            try Task.checkCancellation()
            return .unsupportedControl
        }

        if let actual = copyFrame(window), framesWithinTolerance(actual, frame, tolerance: 2.0) {
            return .completed
        }

        // Pass 2: if the window's old size clamped its origin on pass 1 (e.g. maximized -> tileRight),
        // re-apply position and size now that the window has been resized.
        try Task.checkCancellation()
        guard setPosition(targetPoint, on: window), setSize(targetSize, on: window) else {
            return .unsupportedControl
        }

        guard let actual = copyFrame(window) else {
            return .unsupportedControl
        }
        if framesWithinTolerance(actual, frame, tolerance: 24.0) {
            return .completed
        }
        // If the app silently ignored AX writes and stayed at its original frame, hand off gracefully.
        if framesWithinTolerance(actual, original, tolerance: 2.0) &&
            !framesWithinTolerance(original, frame, tolerance: 24.0) {
            return .unsupportedControl
        }
        return .completed
    }

    func inspectInitialTarget(
        for request: WindowRequest,
        app: WindowControlAppInfo,
        displays: [DisplayDescriptor]
    ) async throws -> WindowControlInspectionResult {
        try await runOffMain { [self] in
            try Task.checkCancellation()

            let axApp = Self.createAppElement(pid: app.pid)
            let systemWide = Self.createSystemWideElement()

            if let privacyBlock = Self.checkPrivacyProtections(axApp: axApp, systemWide: systemWide, pid: app.pid) {
                return .blockedByPrivacy(privacyBlock)
            }

            guard let window = Self.activeWindow(of: axApp, expectedPID: app.pid) else {
                return .noFocusedWindow
            }

            if let windowBlock = Self.checkWindowProtections(window: window) {
                return windowBlock
            }

            guard let (buttonAttr, expectedSubrole) = Self.buttonAttributes(for: request),
                  let button = Self.copyElement(window, buttonAttr) else {
                return .unsupportedControl
            }
            guard let (buttonFrame, point) = Self.validateControlButton(
                button,
                window: window,
                expectedPID: app.pid,
                expectedSubrole: expectedSubrole,
                displays: displays
            ) else {
                return .unsupportedControl
            }

            if let occlusionReason = Self.verifyHitTest(
                at: point,
                expectedButton: button,
                expectedWindow: window,
                expectedPID: app.pid,
                expectedSubrole: expectedSubrole,
                expectedFrame: buttonFrame,
                systemWide: systemWide
            ) {
                return .occluded(occlusionReason)
            }

            let allWindows = Self.copyElementArray(axApp, kAXWindowsAttribute)
            let minimizedCount = allWindows.filter { Self.copyBool($0, kAXMinimizedAttribute) == true }.count
            let sheetCount = Self.copyElementArray(window, Self.sheetsAttribute).count
            let windowTitle = Self.copyString(window, kAXTitleAttribute) ?? ""

            let windowToken = UUID().uuidString
            let buttonToken = UUID().uuidString
            let record = LiveTargetRecord(
                window: AXElementBox(raw: window),
                button: AXElementBox(raw: button),
                expectedSubrole: expectedSubrole,
                point: point,
                frame: buttonFrame,
                windowTitle: windowTitle,
                preWindowElements: allWindows.map { AXElementBox(raw: $0) },
                preWindowCount: allWindows.count,
                preMinimizedCount: minimizedCount,
                preSheetCount: sheetCount
            )
            self.storeRecord(record, for: windowToken)

            return .ready(WindowControlTarget(
                windowToken: windowToken,
                buttonToken: buttonToken,
                windowTitle: windowTitle,
                point: point,
                frame: buttonFrame
            ))
        }
    }

    func revalidateTarget(
        _ target: WindowControlTarget,
        for request: WindowRequest,
        app: WindowControlAppInfo,
        displays: [DisplayDescriptor]
    ) async throws -> WindowControlInspectionResult {
        try await runOffMain { [self] in
            try Task.checkCancellation()

            guard var record = self.loadRecord(for: target.windowToken) else {
                return .targetChanged("Window control state expired before clicking.")
            }

            let axApp = Self.createAppElement(pid: app.pid)
            let systemWide = Self.createSystemWideElement()

            if let privacyBlock = Self.checkPrivacyProtections(axApp: axApp, systemWide: systemWide, pid: app.pid) {
                return .blockedByPrivacy(privacyBlock)
            }

            guard let currentWindow = Self.activeWindow(of: axApp, expectedPID: app.pid) else {
                return .targetChanged("Focused window is no longer active.")
            }
            guard CFEqual(currentWindow, record.window.raw) else {
                return .targetChanged("Active window changed before clicking.")
            }

            if let windowBlock = Self.checkWindowProtections(window: currentWindow) {
                return windowBlock
            }

            guard let (buttonAttr, _) = Self.buttonAttributes(for: request),
                  let freshButton = Self.copyElement(currentWindow, buttonAttr) else {
                return .targetChanged("Window control disappeared before clicking.")
            }
            guard CFEqual(freshButton, record.button.raw) else {
                return .targetChanged("Window control element changed before clicking.")
            }

            guard let (freshFrame, freshPoint) = Self.validateControlButton(
                freshButton,
                window: currentWindow,
                expectedPID: app.pid,
                expectedSubrole: record.expectedSubrole,
                displays: displays
            ) else {
                return .targetChanged("Window control became unavailable before clicking.")
            }

            guard WindowControl.isWithinDrift(original: record.point, fresh: freshPoint, frame: freshFrame) else {
                return .targetChanged("Window moved before clicking.")
            }

            if let occlusionReason = Self.verifyHitTest(
                at: freshPoint,
                expectedButton: freshButton,
                expectedWindow: currentWindow,
                expectedPID: app.pid,
                expectedSubrole: record.expectedSubrole,
                expectedFrame: freshFrame,
                systemWide: systemWide
            ) {
                return .occluded(occlusionReason)
            }

            // Refresh exact pre-click snapshot immediately prior to click dispatch.
            let allWindows = Self.copyElementArray(axApp, kAXWindowsAttribute)
            record.point = freshPoint
            record.frame = freshFrame
            record.windowTitle = Self.copyString(currentWindow, kAXTitleAttribute) ?? record.windowTitle
            record.preWindowElements = allWindows.map { AXElementBox(raw: $0) }
            record.preWindowCount = allWindows.count
            record.preMinimizedCount = allWindows.filter { Self.copyBool($0, kAXMinimizedAttribute) == true }.count
            record.preSheetCount = Self.copyElementArray(currentWindow, Self.sheetsAttribute).count
            self.storeRecord(record, for: target.windowToken)

            return .ready(WindowControlTarget(
                windowToken: target.windowToken,
                buttonToken: target.buttonToken,
                windowTitle: record.windowTitle,
                point: freshPoint,
                frame: freshFrame
            ))
        }
    }

    func checkPostClickState(
        for target: WindowControlTarget,
        request: WindowRequest,
        app: WindowControlAppInfo
    ) async throws -> WindowControlPostClickState {
        try await runOffMain { [self] in
            try Task.checkCancellation()

            guard let record = self.loadRecord(for: target.windowToken) else {
                return .unchanged
            }

            let axApp = Self.createAppElement(pid: app.pid)
            let originalWindow = record.window.raw
            let currentWindows = Self.copyElementArray(axApp, kAXWindowsAttribute)
            let currentFocused = Self.copyElement(axApp, kAXFocusedWindowAttribute)

            switch request {
            case .close:
                // 1. Always inspect for save or confirmation dialogs first without taking any action.
                if let dialogState = Self.detectPostCloseDialog(
                    originalWindow: originalWindow,
                    record: record,
                    currentWindows: currentWindows,
                    currentFocused: currentFocused
                ) {
                    return dialogState
                }

                // 2. If the app exited cleanly upon closing its last window, the window closed.
                if kill(app.pid, 0) != 0 && errno == ESRCH {
                    return .completed
                }

                // 3. Verify the exact window is gone.
                var roleRef: CFTypeRef?
                let handleAlive = AXUIElementCopyAttributeValue(
                    originalWindow,
                    kAXRoleAttribute as CFString,
                    &roleRef
                ) == .success
                if !handleAlive {
                    return .completed
                }

                let stillInWindows = currentWindows.contains { CFEqual($0, originalWindow) }
                let stillFocused = currentFocused.map { CFEqual($0, originalWindow) } ?? false
                let isMinimized = Self.copyBool(originalWindow, kAXMinimizedAttribute) == true
                if !stillInWindows && !stillFocused && !isMinimized {
                    return .completed
                }

                return .unchanged

            case .minimize:
                if let sheet = Self.activeSheet(of: originalWindow) {
                    let info = Self.extractDialogInfo(from: sheet)
                    let kind = WindowControl.classifyDialog(
                        title: info.title,
                        texts: info.texts,
                        buttonLabels: info.buttonLabels
                    )
                    return .confirmationDialog(WindowControl.surfaceMessage(for: kind))
                }

                if Self.copyBool(originalWindow, kAXMinimizedAttribute) == true {
                    return .completed
                }

                if let matched = currentWindows.first(where: { CFEqual($0, originalWindow) }),
                   Self.copyBool(matched, kAXMinimizedAttribute) == true {
                    return .completed
                }

                let minimizedCount = currentWindows.filter { Self.copyBool($0, kAXMinimizedAttribute) == true }.count
                let stillFocused = currentFocused.map { CFEqual($0, originalWindow) } ?? false
                if minimizedCount > record.preMinimizedCount && !stillFocused {
                    return .completed
                }

                return .unchanged
            case .tileLeft, .tileRight, .maximize, .center:
                return .unchanged
            }
        }
    }

    // MARK: - Record Storage

    private func storeRecord(_ record: LiveTargetRecord, for token: String) {
        lock.lock()
        defer { lock.unlock() }
        records[token] = record
    }

    private func loadRecord(for token: String) -> LiveTargetRecord? {
        lock.lock()
        defer { lock.unlock() }
        return records[token]
    }

    // MARK: - Off-Main Runner

    private func runOffMain<T: Sendable>(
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

    // MARK: - AX Inspection Helpers (Off-Main Only)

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

    private static func buttonAttributes(for request: WindowRequest) -> (String, String)? {
        switch request {
        case .close: return (kAXCloseButtonAttribute, kAXCloseButtonSubrole)
        case .minimize: return (kAXMinimizeButtonAttribute, kAXMinimizeButtonSubrole)
        case .tileLeft, .tileRight, .maximize, .center: return nil
        }
    }

    private static func activeWindow(of axApp: AXUIElement, expectedPID: pid_t) -> AXUIElement? {
        if let focused = copyElement(axApp, kAXFocusedWindowAttribute) {
            var winPID: pid_t = 0
            guard AXUIElementGetPid(focused, &winPID) == .success, winPID == expectedPID else {
                return nil
            }
            if copyBool(focused, kAXMinimizedAttribute) == true || copyBool(focused, "AXHidden") == true {
                return nil
            }
            return focused
        }

        if let main = copyElement(axApp, kAXMainWindowAttribute) {
            var winPID: pid_t = 0
            guard AXUIElementGetPid(main, &winPID) == .success, winPID == expectedPID else {
                return nil
            }
            if copyBool(main, kAXMinimizedAttribute) == true || copyBool(main, "AXHidden") == true {
                return nil
            }
            return main
        }

        return nil
    }

    private static func checkPrivacyProtections(
        axApp: AXUIElement,
        systemWide: AXUIElement,
        pid: pid_t
    ) -> String? {
        if IsSecureEventInputEnabled() {
            return "Cannot control windows while macOS secure input is active."
        }

        if let sysFocused = copyElement(systemWide, kAXFocusedUIElementAttribute) {
            if isSecureOrCredentialElement(sysFocused) {
                return "Cannot control windows while a password or credential field is focused."
            }
        }

        if let appFocused = copyElement(axApp, kAXFocusedUIElementAttribute) {
            var focusedPID: pid_t = 0
            if AXUIElementGetPid(appFocused, &focusedPID) == .success,
               focusedPID == pid,
               isSecureOrCredentialElement(appFocused) {
                return "Cannot control windows while a password or credential field is focused."
            }
        }

        return nil
    }

    private static func isSecureOrCredentialElement(_ element: AXUIElement) -> Bool {
        let role = copyString(element, kAXRoleAttribute) ?? ""
        let subrole = copyString(element, kAXSubroleAttribute) ?? ""
        if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole {
            return true
        }
        let value = copyShortStringValue(element)
        var labels: [String] = []
        for attr in [
            kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
            "AXPlaceholderValue", "AXIdentifier"
        ] {
            if let s = copyString(element, attr), !s.isEmpty {
                labels.append(s)
            }
        }
        return DesktopRequest.isCredentialField(
            role: role,
            subrole: subrole,
            labels: labels,
            value: value
        )
    }

    private static func checkWindowProtections(window: AXUIElement) -> WindowControlInspectionResult? {
        let role = copyString(window, kAXRoleAttribute) ?? ""
        let subrole = copyString(window, kAXSubroleAttribute) ?? ""
        let title = copyString(window, kAXTitleAttribute) ?? ""
        let isModal = copyBool(window, modalAttribute) == true
        let attachedSheet = activeSheet(of: window)

        let surfaceToInspect = attachedSheet ?? window
        let surfaceRole = copyString(surfaceToInspect, kAXRoleAttribute) ?? role
        let surfaceSubrole = copyString(surfaceToInspect, kAXSubroleAttribute) ?? subrole

        let isBlockingSurface = attachedSheet != nil ||
            WindowControl.isBlockingWindowKind(role: role, subrole: subrole, isModal: isModal)

        if isBlockingSurface || subrole != kAXStandardWindowSubrole {
            let quickTexts = collectQuickStaticTexts(from: surfaceToInspect, limit: 12, maxNodes: 48, budgetMs: 50.0)
            if DesktopRequest.isPermissionDialogContext(
                windowRole: surfaceRole,
                windowSubrole: surfaceSubrole,
                contextTexts: [title] + quickTexts
            ) {
                return .blockedByPrivacy("Cannot control a system permission or authorization dialog.")
            }
        }

        if isBlockingSurface {
            return .blockedBySheet("Cannot control this window while a sheet or dialog is open.")
        }

        return nil
    }

    private static func validateControlButton(
        _ button: AXUIElement,
        window: AXUIElement,
        expectedPID: pid_t,
        expectedSubrole: String,
        displays: [DisplayDescriptor]
    ) -> (Rect2D, Point2D)? {
        var btnPID: pid_t = 0
        guard AXUIElementGetPid(button, &btnPID) == .success, btnPID == expectedPID else {
            return nil
        }

        let role = copyString(button, kAXRoleAttribute) ?? ""
        guard role == kAXButtonRole else { return nil }

        let subrole = copyString(button, kAXSubroleAttribute) ?? ""
        guard subrole.isEmpty || subrole == expectedSubrole else { return nil }

        guard copyBool(button, "AXHidden") != true else { return nil }
        guard copyBool(button, kAXEnabledAttribute) != false else { return nil }

        guard let buttonFrame = copyFrame(button) else { return nil }
        let windowFrame = copyFrame(window)
        guard let visiblePoint = WindowControl.visiblePointOnScreen(
            for: buttonFrame,
            windowFrame: windowFrame,
            displays: displays
        ) else {
            return nil
        }

        return (buttonFrame, visiblePoint)
    }

    private static func verifyHitTest(
        at point: Point2D,
        expectedButton: AXUIElement,
        expectedWindow: AXUIElement,
        expectedPID: pid_t,
        expectedSubrole: String,
        expectedFrame: Rect2D,
        systemWide: AXUIElement
    ) -> String? {
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hitEl = hitRef else {
            return "Could not verify the window control at its screen position."
        }

        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hitEl, &hitPID) == .success, hitPID == expectedPID else {
            return "Another application's window is covering the window control."
        }

        if let hitWindow = owningWindow(of: hitEl), !CFEqual(hitWindow, expectedWindow) {
            return "Another window is covering the window control."
        }

        if CFEqual(hitEl, expectedButton) || elementsRelated(hitEl, expectedButton) {
            return nil
        }

        let hitRole = copyString(hitEl, kAXRoleAttribute) ?? ""
        let hitSubrole = copyString(hitEl, kAXSubroleAttribute) ?? ""
        if hitRole == kAXButtonRole &&
            (hitSubrole.isEmpty || hitSubrole == expectedSubrole) &&
            framesCloselyMatch(copyFrame(hitEl), expectedFrame) {
            return nil
        }

        return "The window control is occluded by another element."
    }

    private static func detectPostCloseDialog(
        originalWindow: AXUIElement,
        record: LiveTargetRecord,
        currentWindows: [AXUIElement],
        currentFocused: AXUIElement?
    ) -> WindowControlPostClickState? {
        // 1. Attached sheet appeared on the original window.
        if let sheet = activeSheet(of: originalWindow) {
            let info = extractDialogInfo(from: sheet)
            let kind = WindowControl.classifyDialog(
                title: info.title,
                texts: info.texts,
                buttonLabels: info.buttonLabels
            )
            let message = WindowControl.surfaceMessage(for: kind)
            return kind == .saveDialog ? .saveDialog(message) : .confirmationDialog(message)
        }

        let originalStillOpen = currentWindows.contains { CFEqual($0, originalWindow) }

        // 2. A newly opened modal/dialog/alert window became focused while the original window stayed open.
        if let focused = currentFocused, !CFEqual(focused, originalWindow) {
            let role = copyString(focused, kAXRoleAttribute) ?? ""
            let subrole = copyString(focused, kAXSubroleAttribute) ?? ""
            let isModal = copyBool(focused, modalAttribute) == true
            let wasPreexisting = record.preWindowElements.contains { CFEqual($0.raw, focused) }

            if WindowControl.isBlockingWindowKind(role: role, subrole: subrole, isModal: isModal) ||
                (!wasPreexisting && originalStillOpen) {
                let info = extractDialogInfo(from: focused)
                let kind = WindowControl.classifyDialog(
                    title: info.title,
                    texts: info.texts,
                    buttonLabels: info.buttonLabels
                )
                let message = WindowControl.surfaceMessage(for: kind)
                return kind == .saveDialog ? .saveDialog(message) : .confirmationDialog(message)
            }
        }

        // 3. Any newly opened blocking dialog window while the original window is still open.
        if originalStillOpen {
            for win in currentWindows where !CFEqual(win, originalWindow) {
                let wasPreexisting = record.preWindowElements.contains { CFEqual($0.raw, win) }
                if wasPreexisting { continue }
                let role = copyString(win, kAXRoleAttribute) ?? ""
                let subrole = copyString(win, kAXSubroleAttribute) ?? ""
                let isModal = copyBool(win, modalAttribute) == true
                if WindowControl.isBlockingWindowKind(role: role, subrole: subrole, isModal: isModal) {
                    let info = extractDialogInfo(from: win)
                    let kind = WindowControl.classifyDialog(
                        title: info.title,
                        texts: info.texts,
                        buttonLabels: info.buttonLabels
                    )
                    let message = WindowControl.surfaceMessage(for: kind)
                    return kind == .saveDialog ? .saveDialog(message) : .confirmationDialog(message)
                }
            }
        }

        return nil
    }

    private struct DialogTextInfo {
        let title: String
        let texts: [String]
        let buttonLabels: [String]
    }

    private static func extractDialogInfo(from root: AXUIElement) -> DialogTextInfo {
        let title = copyString(root, kAXTitleAttribute) ?? ""
        var texts: [String] = []
        var buttonLabels: [String] = []
        let deadlineMs = MonotonicClock.nowMs() + 60.0
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < 56 {
            if visited % 8 == 0 && MonotonicClock.nowMs() >= deadlineMs {
                break
            }
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyString(el, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" && texts.count < 12 {
                let val = copyShortStringValue(el)
                let t = copyString(el, kAXTitleAttribute) ?? ""
                let text = !val.isEmpty ? val : t
                if !text.isEmpty && text.count <= 240 {
                    texts.append(text)
                }
            } else if role == kAXButtonRole && buttonLabels.count < 12 {
                let label = copyString(el, kAXTitleAttribute)
                    ?? copyString(el, kAXDescriptionAttribute)
                    ?? ""
                if !label.isEmpty && label.count <= 80 {
                    buttonLabels.append(label)
                }
            }

            guard depth < 5 else { continue }
            for child in copyElementArray(el, kAXChildrenAttribute).prefix(20) {
                if queue.count >= 96 { break }
                queue.append((child, depth + 1))
            }
        }

        return DialogTextInfo(title: title, texts: texts, buttonLabels: buttonLabels)
    }

    private static func activeSheet(of window: AXUIElement) -> AXUIElement? {
        if let sheet = copyElementArray(window, sheetsAttribute).first {
            return sheet
        }
        for child in copyElementArray(window, kAXChildrenAttribute).prefix(16) {
            let role = copyString(child, kAXRoleAttribute) ?? ""
            let subrole = copyString(child, kAXSubroleAttribute) ?? ""
            if role == "AXSheet" || subrole == "AXSheet" {
                return child
            }
        }
        return nil
    }

    private static func owningWindow(of element: AXUIElement) -> AXUIElement? {
        if let direct = copyElement(element, kAXWindowAttribute) {
            return direct
        }
        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let el = current else { break }
            if copyString(el, kAXRoleAttribute) == kAXWindowRole {
                return el
            }
            current = copyElement(el, kAXParentAttribute)
        }
        return nil
    }

    private static func elementsRelated(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        if CFEqual(a, b) { return true }
        var cur: AXUIElement? = a
        for _ in 0..<4 {
            guard let parent = cur.flatMap({ copyElement($0, kAXParentAttribute) }) else { break }
            if CFEqual(parent, b) { return true }
            cur = parent
        }
        cur = b
        for _ in 0..<4 {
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

    private static func collectQuickStaticTexts(
        from root: AXUIElement,
        limit: Int,
        maxNodes: Int,
        budgetMs: Double
    ) -> [String] {
        let deadlineMs = MonotonicClock.nowMs() + budgetMs
        var texts: [String] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < maxNodes && texts.count < limit {
            if visited % 8 == 0 && MonotonicClock.nowMs() >= deadlineMs {
                break
            }
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyString(el, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" {
                let val = copyShortStringValue(el)
                let title = copyString(el, kAXTitleAttribute) ?? ""
                let text = !val.isEmpty ? val : title
                if !text.isEmpty && text.count <= 240 {
                    texts.append(text)
                }
            }

            guard depth < 4 else { continue }
            for child in copyElementArray(el, kAXChildrenAttribute).prefix(16) {
                if queue.count >= maxNodes * 2 { break }
                queue.append((child, depth + 1))
            }
        }
        return texts
    }

    // MARK: - Low-Level AX Attribute Readers

    private static func copyElement(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func copyElementArray(_ element: AXUIElement, _ attr: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func copyString(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func copyShortStringValue(_ element: AXUIElement) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
              let ref else {
            return ""
        }
        if let str = ref as? String {
            return String(
                str.replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(120)
            )
        }
        if let num = ref as? NSNumber {
            return num.stringValue
        }
        return ""
    }

    private static func copyBool(_ element: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let num = ref as? NSNumber else {
            return nil
        }
        return num.boolValue
    }

    private static func copyFrame(_ element: AXUIElement) -> Rect2D? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0,
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite else {
            return nil
        }
        return Rect2D(x: Double(point.x), y: Double(point.y), width: Double(size.width), height: Double(size.height))
    }
}
