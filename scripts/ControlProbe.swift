import Foundation
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import CloudglideCore
import CloudglideProviders
import CloudglideMacOS

// QA-only reproducible macOS generalization benchmark CLI.
//
// Guest mode (disposable Revyl guest, no credentials):
//   probe guest DIR INSTRUCTION
//
// Host mode (signed-in host with Codex subscription):
//   probe host REQUEST_PATH RESPONSE_PATH --share-test-screen
//
// Compiles against existing release CloudglideCore, CloudglideProviders, and CloudglideMacOS.

private enum ProbeConstants {
    static let schemaVersion = 1
    static let calculatorBundleID = "com.apple.calculator"
    static let maxRelayWaitSeconds: Double = 22.0
    static let relayPollIntervalMs: UInt64 = 40
    static let defaultMaxSteps = 10
    static let maxAllowedSteps = 16
    static let maxInstructionLength = 500
    static let maxWindowTitleLength = 80
    static let maxAXSummaryLength = 2000
    static let maxRecentHistoryCount = 6
    static let maxHistoryEntryLength = 300
    static let maxPreviousOutcomesCount = 8
    static let maxOutcomeDetailLength = 200
    static let maxImageDimension = 4096
}

// MARK: - Errors

private enum ProbeError: Error, LocalizedError, Sendable {
    case invalidArguments(String)
    case permissionDenied(String)
    case calculatorNotForeground(String)
    case relayError(String)
    case responseTimeout(sequence: Int, timeoutSeconds: Double, lastDecodeError: String?)
    case responseMismatch(String)
    case hostProviderError(String)
    case disallowedAction(String)
    case invalidRequest(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg):
            return "Invalid arguments: \(msg)"
        case .permissionDenied(let msg):
            return "Permission check failed: \(msg)"
        case .calculatorNotForeground(let msg):
            return "Calculator foreground requirement failed: \(msg)"
        case .relayError(let msg):
            return "File relay error: \(msg)"
        case .responseTimeout(let seq, let timeout, let lastErr):
            if let lastErr, !lastErr.isEmpty {
                return "Timed out waiting \(Int(timeout))s for response-\(seq).json (last decode error: \(lastErr))"
            }
            return "Timed out waiting \(Int(timeout))s for response-\(seq).json"
        case .responseMismatch(let msg):
            return "Relay response mismatch: \(msg)"
        case .hostProviderError(let msg):
            return "Host provider error: \(msg)"
        case .disallowedAction(let msg):
            return "Disallowed action blocked: \(msg)"
        case .invalidRequest(let msg):
            return "Invalid relay request: \(msg)"
        }
    }
}

// MARK: - Wire Format (Request / Response)

private struct SerializedScreenFrame: Codable, Sendable {
    let sequence: UInt64
    let capturedAt: Date
    let monotonicMs: Double
    let display: DisplayDescriptor
    let imageWidth: Int
    let imageHeight: Int
    let imageJPEGBase64: Data
    let perceptualHash: UInt64
    let frontmostApp: String
    let frontmostBundleID: String
    let windowTitle: String
    let axSummary: String

    init(frame: ScreenFrame) {
        self.sequence = frame.sequence
        self.capturedAt = frame.capturedAt
        self.monotonicMs = frame.monotonicMs
        self.display = frame.display
        self.imageWidth = frame.imageWidth
        self.imageHeight = frame.imageHeight
        self.imageJPEGBase64 = frame.jpegData
        self.perceptualHash = frame.perceptualHash
        self.frontmostApp = frame.frontmostApp
        self.frontmostBundleID = frame.frontmostBundleID
        self.windowTitle = frame.windowTitle
        self.axSummary = frame.axSummary
    }
}

private struct SerializedTurnContext: Codable, Sendable {
    let turnID: String
    let taskID: Int64
    let taskTitle: String
    let userInstruction: String
    let frame: SerializedScreenFrame
    let recentHistory: [ConversationMessage]
    let memoryContext: String
    let previousOutcomes: [ActionOutcome]
    let stepIndex: Int
    let maxSteps: Int
    let displayChangedSinceLastStep: Bool

    init(context: TurnContext) {
        self.turnID = context.turnID
        self.taskID = context.taskID
        self.taskTitle = context.taskTitle
        self.userInstruction = context.userInstruction
        self.frame = SerializedScreenFrame(frame: context.frame)
        self.recentHistory = context.recentHistory
        self.memoryContext = ""
        self.previousOutcomes = context.previousOutcomes
        self.stepIndex = context.stepIndex
        self.maxSteps = context.maxSteps
        self.displayChangedSinceLastStep = context.displayChangedSinceLastStep
    }
}

private struct GuestRequestMetadata: Codable, Sendable {
    let mode: String
    let calculatorAppName: String
    let calculatorBundleID: String
    let calculatorPID: Int32
    let windowTitle: String
    let displayID: UInt32
    let imageWidth: Int
    let imageHeight: Int
    let jpegByteCount: Int
    let frameSequence: UInt64
    let frameMonotonicMs: Double
    let frameCapturedAt: Date
    let perceptualHash: UInt64
}

private struct RelayRequest: Codable, Sendable {
    let schemaVersion: Int
    let requestID: String
    let sequenceNumber: Int
    let createdAt: Date
    let guestMetadata: GuestRequestMetadata
    let context: SerializedTurnContext
}

private struct RelayResponse: Codable, Sendable {
    let schemaVersion: Int
    let requestID: String
    let sequenceNumber: Int
    let createdAt: Date
    let providerID: String
    let model: String
    let latencyMs: Double
    let decision: ModelDecision?
    let error: String?
}

// MARK: - Machine-Readable Reports

private struct ValidatedClickRecord: Codable, Sendable {
    let actionID: String
    let pixelX: Double
    let pixelY: Double
    let screenX: Double
    let screenY: Double
    let buttonLabel: String
    let buttonFrame: Rect2D
    let succeeded: Bool
    let durationMs: Double
}

private struct BlockedActionRecord: Codable, Sendable {
    let actionID: String
    let kind: String
    let category: String
    let reason: String
}

private struct GuestCounters: Codable, Sendable {
    var framesCaptured: Int = 0
    var requestsWritten: Int = 0
    var responsesReceived: Int = 0
    var responseTimeouts: Int = 0
    var mismatchedResponses: Int = 0
    var modelDecisions: Int = 0
    var dispatchedClicks: Int = 0
    var dispatchedWaits: Int = 0
    var blockedActions: Int = 0
    var blockedDisallowedKind: Int = 0
    var blockedModifierClick: Int = 0
    var blockedInvalidCoordinates: Int = 0
    var blockedForegroundMismatch: Int = 0
    var blockedAXHitTest: Int = 0
    var confirmationsDenied: Int = 0
    var staleFrameRejections: Int = 0
    var strippedAnnotations: Int = 0
    var strippedMemoryUpdates: Int = 0
    var totalInputTokens: Int = 0
    var totalCachedInputTokens: Int = 0
    var totalOutputTokens: Int = 0
}

private struct GuestTimingReport: Codable, Sendable {
    let totalDurationMs: Double
    let relayWaitMs: LatencySummary
    let hostProviderMs: LatencySummary
}

private struct GuestFinalReport: Codable, Sendable {
    let mode: String
    let succeeded: Bool
    let cancelled: Bool
    let preflightPassed: Bool
    let error: String?
    let instruction: String
    let relayDirectory: String
    let memoryPersistenceDisabled: Bool
    let permissions: PermissionStatus
    let turnID: String?
    let stepsExecuted: Int
    let finalReply: String
    let outcomes: [ActionOutcome]
    let validatedClicks: [ValidatedClickRecord]
    let blockedEvents: [BlockedActionRecord]
    let counters: GuestCounters
    let metrics: SessionMetricsSnapshot?
    let timing: GuestTimingReport
    let finalCalculatorDisplayTexts: [String]
}

private struct HostFinalReport: Codable, Sendable {
    let mode: String
    let succeeded: Bool
    let requestID: String?
    let sequenceNumber: Int?
    let providerID: String
    let model: String
    let latencyMs: Double
    let usage: TokenUsage?
    let actionCount: Int
    let done: Bool?
    let needsVerification: Bool?
    let requestPath: String
    let responsePath: String
    let error: String?
}

// MARK: - JSON & Atomic File Utilities

private enum ProbeIO {
    static func makeEncoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if pretty {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func writeAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parentURL = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)

        let tempName = ".\(destinationURL.lastPathComponent).tmp.\(UUID().uuidString)"
        let tempURL = parentURL.appendingPathComponent(tempName)

        do {
            try data.write(to: tempURL, options: .withoutOverwriting)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: tempURL.path)
            if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
                let code = errno
                try? fm.removeItem(at: tempURL)
                throw ProbeError.relayError("Atomic rename failed (\(code)): \(String(cString: strerror(code)))")
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    static func printJSON<T: Encodable>(_ value: T) {
        do {
            let data = try makeEncoder(pretty: true).encode(value)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            let fallback = "{\"succeeded\":false,\"error\":\"Failed to encode JSON report\"}\n"
            FileHandle.standardOutput.write(Data(fallback.utf8))
        }
    }

    static func sanitizeSingleLine(_ text: String, maxLength: Int) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Foreground Calculator & AX Hit-Test Validation

private struct ForegroundCalculatorInfo: Sendable {
    let pid: pid_t
    let appName: String
    let bundleID: String
    let windowTitle: String
}

private struct ValidatedAXButton: Sendable {
    let label: String
    let frame: Rect2D
    let role: String
    let allLabels: [String]
}

private enum AXClickValidationResult: Sendable {
    case allowed(ValidatedAXButton)
    case blocked(String)
}

private enum CalculatorAXValidator {
    private static let blockedSubroles: Set<String> = [
        "axclosebutton",
        "axminimizebutton",
        "axzoombutton",
        "axfullscreenbutton",
        "axmenubutton",
        "axpopupbutton",
        "axsortbutton",
        "axincrementarrow",
        "axdecrementarrow"
    ]

    private static let blockedLabelKeywords: [String] = [
        "close",
        "minimize",
        "zoom",
        "full screen",
        "fullscreen",
        "history",
        "sidebar",
        "mode",
        "basic",
        "scientific",
        "programmer",
        "convert",
        "menu",
        "settings",
        "preferences",
        "quit",
        "hide",
        "window",
        "paper tape",
        "math notes",
        "rpn"
    ]

    // Strict allowlist for Calculator digit and arithmetic keypad buttons.
    private static let allowedButtonLabels: Set<String> = [
        // Digits
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        // Decimal separator
        ".", ",", "decimal", "decimal point", "decimal separator", "point", "comma",
        // Arithmetic operators
        "+", "add", "addition", "plus",
        "-", "\u{2212}", "\u{2013}", "subtract", "subtraction", "minus",
        "\u{00D7}", "*", "x", "multiply", "multiplication", "times",
        "\u{00F7}", "/", "divide", "division", "divided by",
        "=", "equals", "equal", "equal to", "equals sign",
        "%", "percent", "percentage",
        "\u{00B1}", "+/-", "\u{207A}\u{2215}\u{208B}", "negate", "plus minus", "plus/minus",
        "change sign", "invert sign", "sign",
        // Keypad clear / delete
        "ac", "c", "ce", "clear", "all clear", "clear all", "clear entry", "delete", "backspace", "\u{232B}",
        // Grouping parentheses (pure arithmetic)
        "(", ")", "open parenthesis", "close parenthesis", "left parenthesis", "right parenthesis"
    ]

    static func requireForegroundCalculator() -> Result<ForegroundCalculatorInfo, ProbeError> {
        guard !IsSecureEventInputEnabled() else {
            return .failure(.calculatorNotForeground("macOS secure event input is active"))
        }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return .failure(.calculatorNotForeground("No frontmost application detected"))
        }
        let bundleID = (app.bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let appName = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = app.processIdentifier
        guard pid > 0, bundleID.lowercased() == ProbeConstants.calculatorBundleID else {
            return .failure(.calculatorNotForeground(
                "Frontmost app is '\(appName)' (\(bundleID.isEmpty ? "unknown" : bundleID)), expected \(ProbeConstants.calculatorBundleID)"
            ))
        }
        if AXIsProcessTrusted(), let axFocusedPID = focusedApplicationPID(), axFocusedPID != pid {
            let axBundle = NSRunningApplication(processIdentifier: axFocusedPID)?.bundleIdentifier ?? "unknown"
            return .failure(.calculatorNotForeground(
                "AX focused application PID \(axFocusedPID) (\(axBundle)) does not match Calculator PID \(pid)"
            ))
        }

        let windowTitle = readCalculatorFocusedWindowTitle(pid: pid) ?? "Calculator"
        return .success(ForegroundCalculatorInfo(
            pid: pid,
            appName: appName.isEmpty ? "Calculator" : appName,
            bundleID: ProbeConstants.calculatorBundleID,
            windowTitle: windowTitle
        ))
    }

    static func verifyCalculatorFocusedWindowReadable(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted(), pid > 0 else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        var focusedWindowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
        guard status == .success,
              let windowObj = focusedWindowRef,
              CFGetTypeID(windowObj) == AXUIElementGetTypeID() else {
            return false
        }
        return true
    }

    static func readCalculatorDisplayTexts(pid: pid_t) -> [String] {
        guard AXIsProcessTrusted(), pid > 0 else { return [] }
        let axApp = AXUIElementCreateApplication(pid)
        var focusedWindowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
              let windowObj = focusedWindowRef,
              CFGetTypeID(windowObj) == AXUIElementGetTypeID() else {
            return []
        }
        let windowEl = windowObj as! AXUIElement
        var texts: [String] = []
        var visited = 0

        func walk(_ element: AXUIElement, depth: Int) {
            guard visited < 120, depth <= 8 else { return }
            visited += 1
            let role = copyStringAttr(element, kAXRoleAttribute as CFString) ?? ""
            if role == "AXStaticText" {
                if let value = copyStringValue(element), !value.isEmpty {
                    texts.append(value)
                } else if let title = copyStringAttr(element, kAXTitleAttribute as CFString), !title.isEmpty {
                    texts.append(title)
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children.prefix(40) {
                    walk(child, depth: depth + 1)
                }
            }
        }

        walk(windowEl, depth: 0)
        return Array(texts.prefix(12))
    }

    static func validateClickTarget(
        cgPoint: CGPoint,
        expectedPID: pid_t
    ) -> AXClickValidationResult {
        guard AXIsProcessTrusted() else {
            return .blocked("Accessibility permission is not trusted")
        }
        guard !IsSecureEventInputEnabled() else {
            return .blocked("Secure event input is active")
        }
        switch requireForegroundCalculator() {
        case .failure(let err):
            return .blocked(err.localizedDescription)
        case .success(let info):
            guard info.pid == expectedPID else {
                return .blocked("Calculator PID changed from \(expectedPID) to \(info.pid)")
            }
        }

        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        let hitStatus = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(cgPoint.x),
            Float(cgPoint.y),
            &hitRef
        )
        guard hitStatus == .success, let hitEl = hitRef else {
            return .blocked("AX hit test at (\(Int(cgPoint.x)), \(Int(cgPoint.y))) returned no element (status=\(hitStatus.rawValue))")
        }

        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hitEl, &hitPID) == .success, hitPID == expectedPID else {
            let hitBundle = NSRunningApplication(processIdentifier: hitPID)?.bundleIdentifier ?? "unknown"
            return .blocked("AX hit test resolved to non-Calculator process pid=\(hitPID) (\(hitBundle))")
        }
        guard let running = NSRunningApplication(processIdentifier: hitPID),
              running.bundleIdentifier?.lowercased() == ProbeConstants.calculatorBundleID else {
            return .blocked("AX hit test process bundle ID is not \(ProbeConstants.calculatorBundleID)")
        }

        guard let buttonEl = resolveEnclosingButton(from: hitEl, expectedPID: expectedPID) else {
            let hitRole = copyStringAttr(hitEl, kAXRoleAttribute as CFString) ?? "unknown"
            return .blocked("AX hit test element (role=\(hitRole)) is not an AXButton")
        }

        let role = copyStringAttr(buttonEl, kAXRoleAttribute as CFString) ?? ""
        guard role == "AXButton" else {
            return .blocked("Resolved control role '\(role)' is not AXButton")
        }

        if let subrole = copyStringAttr(buttonEl, kAXSubroleAttribute as CFString),
           !subrole.isEmpty,
           blockedSubroles.contains(subrole.lowercased()) {
            return .blocked("Blocked window or menu button subrole '\(subrole)'")
        }

        if copyBoolAttr(buttonEl, "AXHidden" as CFString) == true {
            return .blocked("Target AXButton is hidden")
        }
        if copyBoolAttr(buttonEl, kAXEnabledAttribute as CFString) == false {
            return .blocked("Target AXButton is disabled")
        }

        let actions = copyActionNames(buttonEl)
        guard actions.contains(kAXPressAction) else {
            return .blocked("Target AXButton does not support AXPress")
        }

        guard let buttonFrame = copyFrame(buttonEl) else {
            return .blocked("Target AXButton frame could not be read")
        }
        let epsilon = 1.5
        guard cgPoint.x >= buttonFrame.minX - epsilon,
              cgPoint.x <= buttonFrame.maxX + epsilon,
              cgPoint.y >= buttonFrame.minY - epsilon,
              cgPoint.y <= buttonFrame.maxY + epsilon else {
            return .blocked("Mapped CG point (\(Int(cgPoint.x)), \(Int(cgPoint.y))) is outside button frame (\(Int(buttonFrame.x)), \(Int(buttonFrame.y)) \(Int(buttonFrame.width))x\(Int(buttonFrame.height)))")
        }

        let primaryLabels = collectPrimaryButtonLabels(buttonEl)
        let candidateLabels: [String]
        if !primaryLabels.isEmpty {
            candidateLabels = primaryLabels
        } else {
            candidateLabels = collectChildStaticTexts(buttonEl, limit: 4)
        }

        guard !candidateLabels.isEmpty else {
            return .blocked("Target AXButton has no readable label")
        }

        let normalizedLabels = candidateLabels.map(normalizeButtonLabel).filter { !$0.isEmpty }
        guard !normalizedLabels.isEmpty else {
            return .blocked("Target AXButton label normalized to empty")
        }

        for label in normalizedLabels {
            if blockedLabelKeywords.contains(where: { label.contains($0) }) {
                return .blocked("Blocked Calculator non-keypad button '\(label)'")
            }
            guard allowedButtonLabels.contains(label) else {
                return .blocked("Button label '\(label)' is not an allowed digit or arithmetic button")
            }
        }

        let displayLabel = candidateLabels.first ?? normalizedLabels[0]
        return .allowed(ValidatedAXButton(
            label: displayLabel,
            frame: buttonFrame,
            role: role,
            allLabels: candidateLabels
        ))
    }

    private static func resolveEnclosingButton(from element: AXUIElement, expectedPID: pid_t) -> AXUIElement? {
        var current = element
        for _ in 0...3 {
            var pid: pid_t = 0
            guard AXUIElementGetPid(current, &pid) == .success, pid == expectedPID else {
                return nil
            }
            let role = copyStringAttr(current, kAXRoleAttribute as CFString) ?? ""
            if role == "AXButton" {
                return current
            }
            // Only walk upward from benign inner label/image containers inside a button.
            guard role == "AXStaticText" || role == "AXImage" || role == "AXGroup" || role == "AXUnknown" else {
                return nil
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentObj = parentRef,
                  CFGetTypeID(parentObj) == AXUIElementGetTypeID() else {
                return nil
            }
            current = parentObj as! AXUIElement
        }
        return nil
    }

    private static func focusedApplicationPID() -> pid_t? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let appObj = appRef,
              CFGetTypeID(appObj) == AXUIElementGetTypeID() else {
            return nil
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(appObj as! AXUIElement, &pid) == .success, pid > 0 else {
            return nil
        }
        return pid
    }

    private static func readCalculatorFocusedWindowTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted(), pid > 0 else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winObj = winRef,
              CFGetTypeID(winObj) == AXUIElementGetTypeID() else {
            return nil
        }
        return copyStringAttr(winObj as! AXUIElement, kAXTitleAttribute as CFString)
    }

    private static func collectPrimaryButtonLabels(_ element: AXUIElement) -> [String] {
        let attrs: [CFString] = [
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            "AXLabel" as CFString
        ]
        var labels: [String] = []
        for attr in attrs {
            if let value = copyStringAttr(element, attr), !value.isEmpty {
                labels.append(value)
            }
        }
        return labels
    }

    private static func collectChildStaticTexts(_ element: AXUIElement, limit: Int) -> [String] {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return []
        }
        var out: [String] = []
        for child in children.prefix(limit) {
            let role = copyStringAttr(child, kAXRoleAttribute as CFString) ?? ""
            if role == "AXStaticText" {
                if let v = copyStringValue(child), !v.isEmpty {
                    out.append(v)
                } else if let t = copyStringAttr(child, kAXTitleAttribute as CFString), !t.isEmpty {
                    out.append(t)
                }
            }
        }
        return out
    }

    private static func normalizeButtonLabel(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF:
                return false
            default:
                return true
            }
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
        return cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    private static func copyStringAttr(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func copyStringValue(_ element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
              let ref else {
            return nil
        }
        if let str = ref as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let num = ref as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    private static func copyBoolAttr(_ element: AXUIElement, _ attr: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else {
            return nil
        }
        if let boolVal = ref as? Bool {
            return boolVal
        }
        if let num = ref as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private static func copyActionNames(_ element: AXUIElement) -> [String] {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return []
        }
        return names
    }

    private static func copyFrame(_ element: AXUIElement) -> Rect2D? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz),
              sz.width > 0, sz.height > 0 else {
            return nil
        }
        return Rect2D(x: Double(pt.x), y: Double(pt.y), width: Double(sz.width), height: Double(sz.height))
    }
}

// MARK: - Telemetry & Counters

private actor ProbeTelemetry {
    private var counters = GuestCounters()
    private var validatedClicks: [ValidatedClickRecord] = []
    private var blockedEvents: [BlockedActionRecord] = []
    private var relayWaitSamplesMs: [Double] = []
    private var hostLatencySamplesMs: [Double] = []

    func recordFrameCaptured() {
        counters.framesCaptured += 1
    }

    func recordRequestWritten() {
        counters.requestsWritten += 1
    }

    func recordResponseReceived(waitMs: Double, hostLatencyMs: Double, usage: TokenUsage?) {
        counters.responsesReceived += 1
        relayWaitSamplesMs.append(waitMs)
        hostLatencySamplesMs.append(hostLatencyMs)
        if let usage {
            counters.totalInputTokens += usage.inputTokens
            counters.totalCachedInputTokens += usage.cachedInputTokens
            counters.totalOutputTokens += usage.outputTokens
        }
    }

    func recordResponseTimeout() {
        counters.responseTimeouts += 1
    }

    func recordMismatchedResponse() {
        counters.mismatchedResponses += 1
    }

    func recordModelDecision() {
        counters.modelDecisions += 1
    }

    func recordStrippedFields(annotations: Int, memoryUpdates: Int) {
        counters.strippedAnnotations += annotations
        counters.strippedMemoryUpdates += memoryUpdates
    }

    func recordDispatchedClick(_ record: ValidatedClickRecord) {
        counters.dispatchedClicks += 1
        validatedClicks.append(record)
    }

    func recordDispatchedWait() {
        counters.dispatchedWaits += 1
    }

    func recordConfirmationDenied() {
        counters.confirmationsDenied += 1
    }

    func recordStaleFrameRejection() {
        counters.staleFrameRejections += 1
    }

    func recordBlockedAction(actionID: String, kind: String, category: String, reason: String) {
        counters.blockedActions += 1
        switch category {
        case "disallowed_kind": counters.blockedDisallowedKind += 1
        case "modifier_click": counters.blockedModifierClick += 1
        case "invalid_coordinates": counters.blockedInvalidCoordinates += 1
        case "foreground_mismatch": counters.blockedForegroundMismatch += 1
        case "ax_hit_test": counters.blockedAXHitTest += 1
        default: break
        }
        blockedEvents.append(BlockedActionRecord(
            actionID: actionID,
            kind: kind,
            category: category,
            reason: reason
        ))
    }

    func snapshot(totalDurationMs: Double) -> (
        counters: GuestCounters,
        clicks: [ValidatedClickRecord],
        blocked: [BlockedActionRecord],
        timing: GuestTimingReport
    ) {
        (
            counters: counters,
            clicks: validatedClicks,
            blocked: blockedEvents,
            timing: GuestTimingReport(
                totalDurationMs: totalDurationMs,
                relayWaitMs: LatencySummary.compute(from: relayWaitSamplesMs),
                hostProviderMs: LatencySummary.compute(from: hostLatencySamplesMs)
            )
        )
    }
}

// MARK: - Guarded Production ScreenCaptureService

private actor CalculatorGuardedScreenCapture: ScreenCaptureProvider {
    private let underlying: ScreenCaptureService
    private let telemetry: ProbeTelemetry

    init(underlying: ScreenCaptureService, telemetry: ProbeTelemetry) {
        self.underlying = underlying
        self.telemetry = telemetry
    }

    func latestFrame() async throws -> ScreenFrame {
        try ensureCalculatorForeground()
        let frame = try await underlying.latestFrame()
        try verifyCalculatorFrame(frame)
        await telemetry.recordFrameCaptured()
        return frame
    }

    func captureFreshFrame() async throws -> ScreenFrame {
        try ensureCalculatorForeground()
        let frame = try await underlying.captureFreshFrame()
        try verifyCalculatorFrame(frame)
        await telemetry.recordFrameCaptured()
        return frame
    }

    func currentDisplayTopology() async -> [DisplayDescriptor] {
        await underlying.currentDisplayTopology()
    }

    private func ensureCalculatorForeground() throws {
        switch CalculatorAXValidator.requireForegroundCalculator() {
        case .success:
            return
        case .failure(let error):
            throw error
        }
    }

    private func verifyCalculatorFrame(_ frame: ScreenFrame) throws {
        guard frame.frontmostBundleID.lowercased() == ProbeConstants.calculatorBundleID else {
            throw ProbeError.calculatorNotForeground(
                "Captured frame frontmost app was '\(frame.frontmostApp)' (\(frame.frontmostBundleID)), expected \(ProbeConstants.calculatorBundleID)"
            )
        }
    }
}

// MARK: - Guarded Production MacOSInputController

private actor CalculatorGuardedExecutor: DesktopToolExecutor {
    private let underlying: MacOSInputController
    private let telemetry: ProbeTelemetry

    init(underlying: MacOSInputController, telemetry: ProbeTelemetry) {
        self.underlying = underlying
        self.telemetry = telemetry
    }

    func releaseAllHeldInputs() async {
        await underlying.releaseAllHeldInputs()
    }

    func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
        let t0 = MonotonicClock.nowMs()

        // Always require Calculator to be foreground both in the decision frame and right now.
        guard frame.frontmostBundleID.lowercased() == ProbeConstants.calculatorBundleID else {
            return await block(
                action: action,
                category: "foreground_mismatch",
                reason: "Decision frame bundle ID '\(frame.frontmostBundleID)' is not \(ProbeConstants.calculatorBundleID)",
                startedAtMs: t0
            )
        }

        let calcInfo: ForegroundCalculatorInfo
        switch CalculatorAXValidator.requireForegroundCalculator() {
        case .success(let info):
            calcInfo = info
        case .failure(let err):
            return await block(
                action: action,
                category: "foreground_mismatch",
                reason: err.localizedDescription,
                startedAtMs: t0
            )
        }

        switch action.kind {
        case .finish:
            return ActionOutcome(
                actionID: action.id,
                kind: .finish,
                succeeded: true,
                detail: "Finish requested",
                durationMs: MonotonicClock.nowMs() - t0
            )

        case .wait:
            let outcome = try await underlying.execute(action: action, frame: frame, mapper: mapper)
            await telemetry.recordDispatchedWait()
            return outcome

        case .click:
            let nonEmptyModifiers = (action.modifiers ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !nonEmptyModifiers.isEmpty {
                return await block(
                    action: action,
                    category: "modifier_click",
                    reason: "Click included disallowed modifiers: \(nonEmptyModifiers.joined(separator: ","))",
                    startedAtMs: t0
                )
            }

            guard let x = action.x, let y = action.y,
                  x.isFinite, y.isFinite,
                  frame.imageWidth > 0, frame.imageHeight > 0,
                  x >= 0, x < Double(frame.imageWidth),
                  y >= 0, y < Double(frame.imageHeight) else {
                return await block(
                    action: action,
                    category: "invalid_coordinates",
                    reason: "Click coordinates out of bounds or missing for \(frame.imageWidth)x\(frame.imageHeight) frame",
                    startedAtMs: t0
                )
            }

            let screenPoint = mapper.imagePixelToCGScreenPoint(
                pixel: Point2D(x: x, y: y),
                imageWidth: frame.imageWidth,
                imageHeight: frame.imageHeight,
                display: frame.display
            )
            let cgPoint = CGPoint(x: screenPoint.x, y: screenPoint.y)

            let validatedButton: ValidatedAXButton
            switch CalculatorAXValidator.validateClickTarget(cgPoint: cgPoint, expectedPID: calcInfo.pid) {
            case .allowed(let button):
                validatedButton = button
            case .blocked(let reason):
                return await block(
                    action: action,
                    category: "ax_hit_test",
                    reason: reason,
                    startedAtMs: t0
                )
            }

            // Re-verify foreground PID immediately before dispatching synthetic CGEvent input.
            switch CalculatorAXValidator.requireForegroundCalculator() {
            case .success(let freshInfo) where freshInfo.pid == calcInfo.pid:
                break
            case .success(let freshInfo):
                return await block(
                    action: action,
                    category: "foreground_mismatch",
                    reason: "Calculator PID changed from \(calcInfo.pid) to \(freshInfo.pid) right before dispatch",
                    startedAtMs: t0
                )
            case .failure(let err):
                return await block(
                    action: action,
                    category: "foreground_mismatch",
                    reason: err.localizedDescription,
                    startedAtMs: t0
                )
            }

            let outcome = try await underlying.execute(action: action, frame: frame, mapper: mapper)
            await telemetry.recordDispatchedClick(ValidatedClickRecord(
                actionID: action.id,
                pixelX: x,
                pixelY: y,
                screenX: screenPoint.x,
                screenY: screenPoint.y,
                buttonLabel: validatedButton.label,
                buttonFrame: validatedButton.frame,
                succeeded: outcome.succeeded,
                durationMs: outcome.durationMs
            ))
            return outcome

        case .doubleClick, .rightClick, .move, .drag, .scroll,
             .typeText, .pressKey, .openApp, .focusApp,
             .annotate, .clearAnnotations, .systemNotify:
            return await block(
                action: action,
                category: "disallowed_kind",
                reason: "Action kind '\(action.kind.rawValue)' is disallowed; only unmodified click on Calculator button, wait, or finish is permitted",
                startedAtMs: t0
            )
        }
    }

    private func block(
        action: DesktopAction,
        category: String,
        reason: String,
        startedAtMs: Double
    ) async -> ActionOutcome {
        await telemetry.recordBlockedAction(
            actionID: action.id,
            kind: action.kind.rawValue,
            category: category,
            reason: reason
        )
        return ActionOutcome(
            actionID: action.id,
            kind: action.kind,
            succeeded: false,
            detail: "Blocked before dispatch: \(reason)",
            durationMs: MonotonicClock.nowMs() - startedAtMs
        )
    }
}

// MARK: - File-Based Test ModelProvider (Guest Side)

private actor RelayModelProvider: ModelProvider {
    private let relayDirURL: URL
    private let telemetry: ProbeTelemetry
    private let maxWaitSeconds: Double
    private var nextSequenceNumber: Int = 1

    nonisolated let capabilities = ProviderCapabilities(
        providerID: "control-probe-file-relay",
        displayName: "Control Probe QA File Relay",
        authMode: .testDouble,
        streamingAudioInput: false,
        streamingAudioOutput: false,
        streamingVideoInput: false,
        supportsImages: true,
        supportsTools: true,
        supportsStructuredOutput: true,
        supportsCancellation: true,
        recommendedPipeline: .cascadedBatch,
        defaultModel: "qa-file-relay",
        availableModels: ["qa-file-relay"],
        notes: "QA-only file relay; no credentials in guest."
    )

    init(
        relayDirURL: URL,
        telemetry: ProbeTelemetry,
        maxWaitSeconds: Double = ProbeConstants.maxRelayWaitSeconds
    ) {
        self.relayDirURL = relayDirURL
        self.telemetry = telemetry
        self.maxWaitSeconds = min(ProbeConstants.maxRelayWaitSeconds, max(1.0, maxWaitSeconds))
    }

    func healthCheck() async -> ProviderHealth {
        let isWritable = FileManager.default.isWritableFile(atPath: relayDirURL.path)
        return ProviderHealth(
            providerID: capabilities.providerID,
            available: isWritable,
            reason: isWritable ? "Relay directory is writable" : "Relay directory is not writable",
            capabilities: capabilities
        )
    }

    func decide(context: TurnContext) async throws -> ModelDecision {
        try Task.checkCancellation()

        // Ensure Calculator is foreground before exporting a frame over the file relay.
        let calcInfo: ForegroundCalculatorInfo
        switch CalculatorAXValidator.requireForegroundCalculator() {
        case .success(let info):
            calcInfo = info
        case .failure(let err):
            throw err
        }
        guard context.frame.frontmostBundleID.lowercased() == ProbeConstants.calculatorBundleID else {
            throw ProbeError.calculatorNotForeground(
                "Context frame bundle ID '\(context.frame.frontmostBundleID)' is not \(ProbeConstants.calculatorBundleID)"
            )
        }

        let seq = nextSequenceNumber
        nextSequenceNumber += 1

        let requestID = UUID().uuidString
        let request = RelayRequest(
            schemaVersion: ProbeConstants.schemaVersion,
            requestID: requestID,
            sequenceNumber: seq,
            createdAt: Date(),
            guestMetadata: GuestRequestMetadata(
                mode: "guest",
                calculatorAppName: calcInfo.appName,
                calculatorBundleID: calcInfo.bundleID,
                calculatorPID: calcInfo.pid,
                windowTitle: calcInfo.windowTitle,
                displayID: context.frame.display.displayID,
                imageWidth: context.frame.imageWidth,
                imageHeight: context.frame.imageHeight,
                jpegByteCount: context.frame.jpegData.count,
                frameSequence: context.frame.sequence,
                frameMonotonicMs: context.frame.monotonicMs,
                frameCapturedAt: context.frame.capturedAt,
                perceptualHash: context.frame.perceptualHash
            ),
            context: SerializedTurnContext(context: context)
        )

        let requestURL = relayDirURL.appendingPathComponent("request-\(seq).json")
        let responseURL = relayDirURL.appendingPathComponent("response-\(seq).json")

        let encodedRequest = try ProbeIO.makeEncoder().encode(request)
        try ProbeIO.writeAtomically(encodedRequest, to: requestURL)
        await telemetry.recordRequestWritten()

        let waitStartMs = MonotonicClock.nowMs()
        let deadlineMs = waitStartMs + (maxWaitSeconds * 1_000.0)
        var lastDecodeError: String?

        while true {
            try Task.checkCancellation()

            if FileManager.default.fileExists(atPath: responseURL.path) {
                do {
                    let data = try Data(contentsOf: responseURL)
                    let response = try ProbeIO.makeDecoder().decode(RelayResponse.self, from: data)

                    guard response.schemaVersion == ProbeConstants.schemaVersion else {
                        await telemetry.recordMismatchedResponse()
                        throw ProbeError.responseMismatch(
                            "Expected schemaVersion \(ProbeConstants.schemaVersion), got \(response.schemaVersion)"
                        )
                    }
                    guard response.requestID == requestID else {
                        await telemetry.recordMismatchedResponse()
                        throw ProbeError.responseMismatch(
                            "Expected requestID \(requestID), got \(response.requestID)"
                        )
                    }
                    guard response.sequenceNumber == seq else {
                        await telemetry.recordMismatchedResponse()
                        throw ProbeError.responseMismatch(
                            "Expected sequenceNumber \(seq), got \(response.sequenceNumber)"
                        )
                    }

                    if let hostErr = response.error, !hostErr.isEmpty {
                        throw ProbeError.hostProviderError(hostErr)
                    }
                    guard let proposed = response.decision else {
                        throw ProbeError.hostProviderError("Response contained neither decision nor error")
                    }

                    let waitMs = MonotonicClock.nowMs() - waitStartMs
                    await telemetry.recordResponseReceived(
                        waitMs: waitMs,
                        hostLatencyMs: response.latencyMs,
                        usage: proposed.usage
                    )

                    // TurnEngine executes annotate/clearAnnotations directly without calling DesktopToolExecutor,
                    // so fail closed here if the model proposed those disallowed action kinds.
                    for action in proposed.actions where action.kind == .annotate || action.kind == .clearAnnotations {
                        let reason = "Action kind '\(action.kind.rawValue)' bypasses desktop executor and is disallowed"
                        await telemetry.recordBlockedAction(
                            actionID: action.id,
                            kind: action.kind.rawValue,
                            category: "disallowed_kind",
                            reason: reason
                        )
                        throw ProbeError.disallowedAction(reason)
                    }

                    if !proposed.annotations.isEmpty || !proposed.memoryUpdates.isEmpty {
                        await telemetry.recordStrippedFields(
                            annotations: proposed.annotations.count,
                            memoryUpdates: proposed.memoryUpdates.count
                        )
                    }

                    // Disable all memory persistence and GUI overlay annotations while feeding proposed actions to real TurnEngine.
                    return ModelDecision(
                        taskTitle: proposed.taskTitle,
                        spokenReply: proposed.spokenReply,
                        statusLabel: proposed.statusLabel,
                        actions: proposed.actions,
                        annotations: [],
                        memoryUpdates: [],
                        needsVerification: proposed.needsVerification,
                        done: proposed.done,
                        usage: proposed.usage
                    )
                } catch let err as ProbeError {
                    throw err
                } catch {
                    // Tolerate brief transient read/decode races if an external relay writes non-atomically.
                    lastDecodeError = error.localizedDescription
                }
            }

            if MonotonicClock.nowMs() >= deadlineMs {
                await telemetry.recordResponseTimeout()
                throw ProbeError.responseTimeout(
                    sequence: seq,
                    timeoutSeconds: maxWaitSeconds,
                    lastDecodeError: lastDecodeError
                )
            }

            try await Task.sleep(nanoseconds: ProbeConstants.relayPollIntervalMs * 1_000_000)
        }
    }
}

// MARK: - Turn Event Listener (Fail-Closed Confirmation + Telemetry)

private actor ProbeEventListener: TurnEventListener {
    private let telemetry: ProbeTelemetry
    private weak var engine: TurnEngine?

    init(telemetry: ProbeTelemetry, engine: TurnEngine) {
        self.telemetry = telemetry
        self.engine = engine
    }

    func onEvent(_ event: TurnEvent) async {
        switch event {
        case .modelDecision:
            await telemetry.recordModelDecision()
        case .staleFrameDetected:
            await telemetry.recordStaleFrameRejection()
        case .confirmationRequired(let pending):
            await telemetry.recordConfirmationDenied()
            if let engine {
                // Fail closed immediately so headless TurnEngine never hangs on a confirmation prompt.
                Task {
                    await engine.respondToConfirmation(approved: false, id: pending.id)
                }
            }
        default:
            break
        }
    }
}

// MARK: - Host Mode Bounded Context Construction

private enum HostContextBuilder {
    static func buildBoundedCalculatorContext(from request: RelayRequest) throws -> TurnContext {
        guard request.schemaVersion == ProbeConstants.schemaVersion else {
            throw ProbeError.invalidRequest("Unsupported schemaVersion \(request.schemaVersion)")
        }
        guard !request.requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProbeError.invalidRequest("requestID is empty")
        }
        guard request.sequenceNumber >= 1 else {
            throw ProbeError.invalidRequest("sequenceNumber must be >= 1")
        }

        let src = request.context
        let srcFrame = src.frame

        guard srcFrame.frontmostBundleID.lowercased() == ProbeConstants.calculatorBundleID else {
            throw ProbeError.invalidRequest(
                "Host mode only accepts Calculator requests (\(ProbeConstants.calculatorBundleID)), got '\(srcFrame.frontmostBundleID)'"
            )
        }
        guard request.guestMetadata.calculatorBundleID.lowercased() == ProbeConstants.calculatorBundleID else {
            throw ProbeError.invalidRequest(
                "Guest metadata bundle ID must be \(ProbeConstants.calculatorBundleID)"
            )
        }

        let jpegData = srcFrame.imageJPEGBase64
        guard jpegData.count >= 4, jpegData[0] == 0xFF, jpegData[1] == 0xD8 else {
            throw ProbeError.invalidRequest("Guest frame image is missing or not a valid JPEG")
        }
        guard srcFrame.imageWidth > 0, srcFrame.imageHeight > 0,
              srcFrame.imageWidth <= ProbeConstants.maxImageDimension,
              srcFrame.imageHeight <= ProbeConstants.maxImageDimension else {
            throw ProbeError.invalidRequest("Invalid guest image dimensions \(srcFrame.imageWidth)x\(srcFrame.imageHeight)")
        }
        guard srcFrame.display.cgBounds.x.isFinite,
              srcFrame.display.cgBounds.y.isFinite,
              srcFrame.display.cgBounds.width.isFinite,
              srcFrame.display.cgBounds.height.isFinite,
              srcFrame.display.cgBounds.width > 0,
              srcFrame.display.cgBounds.height > 0,
              srcFrame.display.scaleFactor.isFinite,
              srcFrame.display.scaleFactor > 0 else {
            throw ProbeError.invalidRequest("Invalid guest display geometry")
        }

        let instruction = ProbeIO.sanitizeSingleLine(src.userInstruction, maxLength: ProbeConstants.maxInstructionLength)
        guard !instruction.isEmpty else {
            throw ProbeError.invalidRequest("userInstruction is empty")
        }

        let boundedWindowTitle = ProbeIO.sanitizeSingleLine(
            srcFrame.windowTitle.isEmpty ? "Calculator" : srcFrame.windowTitle,
            maxLength: ProbeConstants.maxWindowTitleLength
        )
        let boundedAXSummary = String(srcFrame.axSummary.prefix(ProbeConstants.maxAXSummaryLength))

        let boundedFrame = ScreenFrame(
            sequence: srcFrame.sequence,
            capturedAt: srcFrame.capturedAt,
            monotonicMs: srcFrame.monotonicMs,
            display: srcFrame.display,
            imageWidth: srcFrame.imageWidth,
            imageHeight: srcFrame.imageHeight,
            jpegData: jpegData,
            perceptualHash: srcFrame.perceptualHash,
            frontmostApp: "Calculator",
            frontmostBundleID: ProbeConstants.calculatorBundleID,
            windowTitle: boundedWindowTitle,
            axSummary: boundedAXSummary
        )

        let boundedHistory: [ConversationMessage] = src.recentHistory
            .suffix(ProbeConstants.maxRecentHistoryCount)
            .compactMap { msg in
                let role = msg.role.lowercased()
                guard role == "user" || role == "assistant" || role == "system" else { return nil }
                let text = ProbeIO.sanitizeSingleLine(msg.text, maxLength: ProbeConstants.maxHistoryEntryLength)
                guard !text.isEmpty else { return nil }
                return ConversationMessage(role: role, text: text, timestamp: msg.timestamp)
            }

        let boundedOutcomes: [ActionOutcome] = src.previousOutcomes
            .suffix(ProbeConstants.maxPreviousOutcomesCount)
            .map { outcome in
                ActionOutcome(
                    actionID: ProbeIO.sanitizeSingleLine(outcome.actionID, maxLength: 64),
                    kind: outcome.kind,
                    succeeded: outcome.succeeded,
                    detail: ProbeIO.sanitizeSingleLine(outcome.detail, maxLength: ProbeConstants.maxOutcomeDetailLength),
                    durationMs: outcome.durationMs,
                    skippedDueToStaleFrame: outcome.skippedDueToStaleFrame,
                    cancelled: outcome.cancelled
                )
            }

        let boundedMaxSteps = max(1, min(src.maxSteps, ProbeConstants.maxAllowedSteps))
        let boundedStepIndex = max(0, min(src.stepIndex, boundedMaxSteps - 1))

        return TurnContext(
            turnID: ProbeIO.sanitizeSingleLine(src.turnID, maxLength: 64),
            taskID: 0,
            taskTitle: "Calculator",
            userInstruction: instruction,
            frame: boundedFrame,
            recentHistory: boundedHistory,
            memoryContext: "",
            previousOutcomes: boundedOutcomes,
            stepIndex: boundedStepIndex,
            maxSteps: boundedMaxSteps,
            displayChangedSinceLastStep: src.displayChangedSinceLastStep
        )
    }
}

// MARK: - CLI Entrypoint

@main
struct ControlProbeCLI {
    @MainActor
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        Task {
            let code = await run(args: args)
            exit(code)
        }
        RunLoop.main.run()
    }

    private static func printUsage() {
        let text = """
        ControlProbe - QA-only macOS Calculator generalization benchmark tool

        Usage:
          probe guest DIR INSTRUCTION [--max-steps N]
          probe host REQUEST_PATH RESPONSE_PATH --share-test-screen [--model SLUG] [--timeout SEC]
        """
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    private static func run(args: [String]) async -> Int32 {
        guard let subcommand = args.first else {
            printUsage()
            return 2
        }
        let rest = Array(args.dropFirst())
        switch subcommand {
        case "guest":
            return await runGuest(args: rest)
        case "host":
            return await runHost(args: rest)
        case "-h", "--help", "help":
            printUsage()
            return 0
        default:
            FileHandle.standardError.write(Data("Unknown subcommand: \(subcommand)\n".utf8))
            printUsage()
            return 2
        }
    }

    // MARK: - Guest Mode

    private static func runGuest(args: [String]) async -> Int32 {
        let startMs = MonotonicClock.nowMs()

        var positionals: [String] = []
        var maxSteps = ProbeConstants.defaultMaxSteps
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "--max-steps" {
                guard idx + 1 < args.count, let parsed = Int(args[idx + 1]), parsed >= 1 else {
                    FileHandle.standardError.write(Data("Error: --max-steps requires a positive integer.\n".utf8))
                    return 2
                }
                maxSteps = min(parsed, ProbeConstants.maxAllowedSteps)
                idx += 2
                continue
            }
            positionals.append(arg)
            idx += 1
        }

        guard positionals.count == 2 else {
            printUsage()
            return 2
        }

        let relayDirPath = positionals[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = positionals[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relayDirPath.isEmpty, !instruction.isEmpty else {
            FileHandle.standardError.write(Data("Error: DIR and INSTRUCTION must be non-empty.\n".utf8))
            return 2
        }

        let relayDirURL = URL(fileURLWithPath: relayDirPath, isDirectory: true)
        let permissions = PermissionsManager.currentStatus()
        let telemetry = ProbeTelemetry()

        func emitPreflightFailure(_ message: String) async -> Int32 {
            let snap = await telemetry.snapshot(totalDurationMs: MonotonicClock.nowMs() - startMs)
            ProbeIO.printJSON(GuestFinalReport(
                mode: "guest",
                succeeded: false,
                cancelled: false,
                preflightPassed: false,
                error: message,
                instruction: instruction,
                relayDirectory: relayDirURL.path,
                memoryPersistenceDisabled: true,
                permissions: permissions,
                turnID: nil,
                stepsExecuted: 0,
                finalReply: "",
                outcomes: [],
                validatedClicks: snap.clicks,
                blockedEvents: snap.blocked,
                counters: snap.counters,
                metrics: nil,
                timing: snap.timing,
                finalCalculatorDisplayTexts: []
            ))
            return 1
        }

        // Preflight 1: Accessibility and Screen Recording permissions (no GUI prompts).
        guard permissions.accessibility && permissions.screenRecording else {
            return await emitPreflightFailure(
                "Missing required macOS permissions (accessibility=\(permissions.accessibility), screenRecording=\(permissions.screenRecording))"
            )
        }

        // Preflight 2: Active display exists.
        guard !ScreenCaptureService.enumerateDisplays().isEmpty else {
            return await emitPreflightFailure("No active macOS display available for ScreenCaptureService")
        }

        // Preflight 3: Calculator must be the foreground application with a readable AX window.
        let calcInfo: ForegroundCalculatorInfo
        switch CalculatorAXValidator.requireForegroundCalculator() {
        case .success(let info):
            calcInfo = info
        case .failure(let err):
            return await emitPreflightFailure(err.localizedDescription)
        }
        guard CalculatorAXValidator.verifyCalculatorFocusedWindowReadable(pid: calcInfo.pid) else {
            return await emitPreflightFailure("Calculator focused window is not readable through Accessibility")
        }

        // Preflight 4: Ensure relay directory exists and is writable.
        do {
            try FileManager.default.createDirectory(at: relayDirURL, withIntermediateDirectories: true)
            guard FileManager.default.isWritableFile(atPath: relayDirURL.path) else {
                return await emitPreflightFailure("Relay directory is not writable: \(relayDirURL.path)")
            }
        } catch {
            return await emitPreflightFailure("Could not prepare relay directory: \(error.localizedDescription)")
        }

        // Disable all memory persistence using an ephemeral in-memory SQLite database.
        let memory: MemoryStore
        do {
            memory = try MemoryStore(databasePath: ":memory:")
        } catch {
            return await emitPreflightFailure("Failed to initialize in-memory store: \(error.localizedDescription)")
        }

        let realScreen = ScreenCaptureService()
        let realInput = MacOSInputController()
        let guardedScreen = CalculatorGuardedScreenCapture(underlying: realScreen, telemetry: telemetry)
        let guardedDesktop = CalculatorGuardedExecutor(underlying: realInput, telemetry: telemetry)
        let relayProvider = RelayModelProvider(
            relayDirURL: relayDirURL,
            telemetry: telemetry,
            maxWaitSeconds: ProbeConstants.maxRelayWaitSeconds
        )

        // Preserve production FrameFence and settle timing; bound step count for multi-button arithmetic.
        let engineConfig = TurnEngineConfig(maxStepsPerTurn: maxSteps)
        let engine = TurnEngine(
            provider: relayProvider,
            screen: guardedScreen,
            desktop: guardedDesktop,
            memory: memory,
            safety: SafetyPolicy(),
            speech: NoopSpeechOutput(),
            config: engineConfig
        )
        let listener = ProbeEventListener(telemetry: telemetry, engine: engine)
        let listenerID = await engine.addListener(listener)

        let turnResult = await engine.submitInstruction(instruction)
        await engine.removeListener(listenerID)
        await realInput.releaseAllHeldInputs()

        let metrics = await engine.metricsSnapshot()
        let snap = await telemetry.snapshot(totalDurationMs: MonotonicClock.nowMs() - startMs)

        let finalDisplayTexts: [String]
        if case .success(let freshCalc) = CalculatorAXValidator.requireForegroundCalculator() {
            finalDisplayTexts = CalculatorAXValidator.readCalculatorDisplayTexts(pid: freshCalc.pid)
        } else {
            finalDisplayTexts = []
        }

        let overallSuccess = turnResult.succeeded
            && !turnResult.cancelled
            && snap.counters.blockedActions == 0
            && snap.counters.responseTimeouts == 0
            && snap.counters.mismatchedResponses == 0

        let reportError: String?
        if overallSuccess {
            reportError = nil
        } else if let firstBlocked = snap.blocked.first {
            reportError = firstBlocked.reason
        } else if !turnResult.finalReply.isEmpty {
            reportError = turnResult.finalReply
        } else {
            reportError = "Turn did not complete successfully"
        }

        ProbeIO.printJSON(GuestFinalReport(
            mode: "guest",
            succeeded: overallSuccess,
            cancelled: turnResult.cancelled,
            preflightPassed: true,
            error: reportError,
            instruction: instruction,
            relayDirectory: relayDirURL.path,
            memoryPersistenceDisabled: true,
            permissions: permissions,
            turnID: turnResult.turnID,
            stepsExecuted: turnResult.stepsExecuted,
            finalReply: turnResult.finalReply,
            outcomes: turnResult.outcomes,
            validatedClicks: snap.clicks,
            blockedEvents: snap.blocked,
            counters: snap.counters,
            metrics: metrics,
            timing: snap.timing,
            finalCalculatorDisplayTexts: finalDisplayTexts
        ))

        return overallSuccess ? 0 : 1
    }

    // MARK: - Host Mode

    private static func runHost(args: [String]) async -> Int32 {
        var positionals: [String] = []
        var shareTestScreen = false
        var modelOverride: String?
        var timeoutOverride: Double?

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "--share-test-screen" {
                shareTestScreen = true
                idx += 1
                continue
            }
            if arg == "--model" {
                guard idx + 1 < args.count, !args[idx + 1].isEmpty else {
                    FileHandle.standardError.write(Data("Error: --model requires a value.\n".utf8))
                    return 2
                }
                modelOverride = args[idx + 1]
                idx += 2
                continue
            }
            if arg == "--timeout" {
                guard idx + 1 < args.count, let secs = Double(args[idx + 1]), secs >= 5.0 else {
                    FileHandle.standardError.write(Data("Error: --timeout requires a number >= 5.\n".utf8))
                    return 2
                }
                timeoutOverride = secs
                idx += 2
                continue
            }
            positionals.append(arg)
            idx += 1
        }

        guard shareTestScreen else {
            FileHandle.standardError.write(
                Data("Error: --share-test-screen is required to authorize sending the guest Calculator frame through the host Codex subscription.\n".utf8)
            )
            return 2
        }

        guard positionals.count == 2 else {
            printUsage()
            return 2
        }

        let requestURL = URL(fileURLWithPath: positionals[0])
        let responseURL = URL(fileURLWithPath: positionals[1])

        let provider: CodexSubscriptionProvider
        if let modelOverride, let timeoutOverride {
            provider = CodexSubscriptionProvider(model: modelOverride, timeoutSeconds: timeoutOverride)
        } else if let modelOverride {
            provider = CodexSubscriptionProvider(model: modelOverride)
        } else if let timeoutOverride {
            provider = CodexSubscriptionProvider(timeoutSeconds: timeoutOverride)
        } else {
            provider = CodexSubscriptionProvider()
        }

        let providerID = provider.capabilities.providerID
        let providerModel = provider.model

        let request: RelayRequest
        do {
            let rawData = try Data(contentsOf: requestURL)
            request = try ProbeIO.makeDecoder().decode(RelayRequest.self, from: rawData)
        } catch {
            ProbeIO.printJSON(HostFinalReport(
                mode: "host",
                succeeded: false,
                requestID: nil,
                sequenceNumber: nil,
                providerID: providerID,
                model: providerModel,
                latencyMs: 0,
                usage: nil,
                actionCount: 0,
                done: nil,
                needsVerification: nil,
                requestPath: requestURL.path,
                responsePath: responseURL.path,
                error: "Failed to read or decode request: \(error.localizedDescription)"
            ))
            return 1
        }

        let boundedContext: TurnContext
        do {
            boundedContext = try HostContextBuilder.buildBoundedCalculatorContext(from: request)
        } catch {
            let errResponse = RelayResponse(
                schemaVersion: ProbeConstants.schemaVersion,
                requestID: request.requestID,
                sequenceNumber: request.sequenceNumber,
                createdAt: Date(),
                providerID: providerID,
                model: providerModel,
                latencyMs: 0,
                decision: nil,
                error: error.localizedDescription
            )
            if let encoded = try? ProbeIO.makeEncoder().encode(errResponse) {
                try? ProbeIO.writeAtomically(encoded, to: responseURL)
            }
            ProbeIO.printJSON(HostFinalReport(
                mode: "host",
                succeeded: false,
                requestID: request.requestID,
                sequenceNumber: request.sequenceNumber,
                providerID: providerID,
                model: providerModel,
                latencyMs: 0,
                usage: nil,
                actionCount: 0,
                done: nil,
                needsVerification: nil,
                requestPath: requestURL.path,
                responsePath: responseURL.path,
                error: error.localizedDescription
            ))
            return 1
        }

        let startMs = MonotonicClock.nowMs()
        do {
            let decision = try await provider.decide(context: boundedContext)
            let latencyMs = MonotonicClock.nowMs() - startMs

            let response = RelayResponse(
                schemaVersion: ProbeConstants.schemaVersion,
                requestID: request.requestID,
                sequenceNumber: request.sequenceNumber,
                createdAt: Date(),
                providerID: providerID,
                model: providerModel,
                latencyMs: latencyMs,
                decision: decision,
                error: nil
            )
            let encoded = try ProbeIO.makeEncoder().encode(response)
            try ProbeIO.writeAtomically(encoded, to: responseURL)

            ProbeIO.printJSON(HostFinalReport(
                mode: "host",
                succeeded: true,
                requestID: request.requestID,
                sequenceNumber: request.sequenceNumber,
                providerID: providerID,
                model: providerModel,
                latencyMs: latencyMs,
                usage: decision.usage,
                actionCount: decision.actions.count,
                done: decision.done,
                needsVerification: decision.needsVerification,
                requestPath: requestURL.path,
                responsePath: responseURL.path,
                error: nil
            ))
            return 0
        } catch {
            let latencyMs = MonotonicClock.nowMs() - startMs
            let errResponse = RelayResponse(
                schemaVersion: ProbeConstants.schemaVersion,
                requestID: request.requestID,
                sequenceNumber: request.sequenceNumber,
                createdAt: Date(),
                providerID: providerID,
                model: providerModel,
                latencyMs: latencyMs,
                decision: nil,
                error: error.localizedDescription
            )
            if let encoded = try? ProbeIO.makeEncoder().encode(errResponse) {
                try? ProbeIO.writeAtomically(encoded, to: responseURL)
            }
            ProbeIO.printJSON(HostFinalReport(
                mode: "host",
                succeeded: false,
                requestID: request.requestID,
                sequenceNumber: request.sequenceNumber,
                providerID: providerID,
                model: providerModel,
                latencyMs: latencyMs,
                usage: nil,
                actionCount: 0,
                done: nil,
                needsVerification: nil,
                requestPath: requestURL.path,
                responsePath: responseURL.path,
                error: error.localizedDescription
            ))
            return 1
        }
    }
}
