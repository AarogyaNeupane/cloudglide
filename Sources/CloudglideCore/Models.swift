import Foundation

public struct Point2D: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct Rect2D: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
}

public struct DisplayDescriptor: Codable, Sendable, Equatable {
    public let displayID: UInt32
    /// Display bounds in CoreGraphics global screen coordinates (top-left origin of primary display).
    public let cgBounds: Rect2D
    /// Backing scale factor (e.g., 2.0 on Retina displays, 1.0 on standard displays).
    public let scaleFactor: Double
    public let isPrimary: Bool

    public init(displayID: UInt32, cgBounds: Rect2D, scaleFactor: Double, isPrimary: Bool) {
        self.displayID = displayID
        self.cgBounds = cgBounds
        self.scaleFactor = scaleFactor
        self.isPrimary = isPrimary
    }

    public var pixelWidth: Int { Int((cgBounds.width * scaleFactor).rounded()) }
    public var pixelHeight: Int { Int((cgBounds.height * scaleFactor).rounded()) }
}

public struct ScreenFrame: Sendable, Equatable {
    public let sequence: UInt64
    public let capturedAt: Date
    public let monotonicMs: Double
    public let display: DisplayDescriptor
    public let imageWidth: Int
    public let imageHeight: Int
    public let jpegData: Data
    public let perceptualHash: UInt64
    public let frontmostApp: String
    public let frontmostBundleID: String
    public let windowTitle: String
    public let axSummary: String

    public init(
        sequence: UInt64,
        capturedAt: Date = Date(),
        monotonicMs: Double,
        display: DisplayDescriptor,
        imageWidth: Int,
        imageHeight: Int,
        jpegData: Data,
        perceptualHash: UInt64,
        frontmostApp: String,
        frontmostBundleID: String = "",
        windowTitle: String = "",
        axSummary: String = ""
    ) {
        self.sequence = sequence
        self.capturedAt = capturedAt
        self.monotonicMs = monotonicMs
        self.display = display
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.jpegData = jpegData
        self.perceptualHash = perceptualHash
        self.frontmostApp = frontmostApp
        self.frontmostBundleID = frontmostBundleID
        self.windowTitle = windowTitle
        self.axSummary = axSummary
    }
}

public enum AnnotationKind: String, Codable, Sendable {
    case highlightBox
    case targetRing
    case arrow
    case callout
    case underline
    case freehand
}

public struct ScreenAnnotation: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: AnnotationKind
    /// Coordinates in the captured frame image pixel space.
    public let rect: Rect2D?
    public let point: Point2D?
    public let toPoint: Point2D?
    /// Ordered polyline vertices in image pixel space for freehand hand-drawn sketches/strokes.
    public let points: [Point2D]?
    /// Optional multiple freehand strokes carried in a single freehand annotation.
    public let strokes: [[Point2D]]?
    public let label: String?
    public let colorHex: String
    public let ttlSeconds: Double

    public init(
        id: String = UUID().uuidString,
        kind: AnnotationKind,
        rect: Rect2D? = nil,
        point: Point2D? = nil,
        toPoint: Point2D? = nil,
        points: [Point2D]? = nil,
        strokes: [[Point2D]]? = nil,
        label: String? = nil,
        colorHex: String = "#F7D96E",
        ttlSeconds: Double = 6.0
    ) {
        self.id = id
        self.kind = kind
        self.rect = rect
        self.point = point
        self.toPoint = toPoint
        self.points = points
        self.strokes = strokes
        self.label = label
        self.colorHex = colorHex
        self.ttlSeconds = ttlSeconds
    }
}

public enum DesktopActionKind: String, Codable, Sendable {
    case click
    case doubleClick
    case rightClick
    case move
    case drag
    case drawPath
    case scroll
    case typeText
    case pressKey
    case openApp
    case focusApp
    case wait
    case annotate
    case clearAnnotations
    case systemNotify
    case finish
}

public struct DesktopAction: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: DesktopActionKind
    /// Coordinates in the current frame's image pixel space (0..imageWidth, 0..imageHeight).
    public let x: Double?
    public let y: Double?
    public let toX: Double?
    public let toY: Double?
    /// Ordered waypoints in image pixel space for smooth freehand drawing (`drawPath` or curved `drag`).
    public let points: [Point2D]?
    /// Multiple ordered freehand strokes executed sequentially in a single `drawPath` action.
    public let strokes: [[Point2D]]?
    public let deltaX: Double?
    public let deltaY: Double?
    public let text: String?
    public let key: String?
    public let modifiers: [String]?
    public let appName: String?
    public let durationMs: Int?
    public let annotation: ScreenAnnotation?
    /// Absolute or `~/` paths of files to drag onto `toX`/`toY`. When set, a `drag` uses Cloudglide
    /// itself as the drag source instead of pressing on an on-screen icon.
    public let filePaths: [String]?
    public let reason: String

    public init(
        id: String = UUID().uuidString,
        kind: DesktopActionKind,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        points: [Point2D]? = nil,
        strokes: [[Point2D]]? = nil,
        deltaX: Double? = nil,
        deltaY: Double? = nil,
        text: String? = nil,
        key: String? = nil,
        modifiers: [String]? = nil,
        appName: String? = nil,
        durationMs: Int? = nil,
        annotation: ScreenAnnotation? = nil,
        filePaths: [String]? = nil,
        reason: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.points = points
        self.strokes = strokes
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.text = text
        self.key = key
        self.modifiers = modifiers
        self.appName = appName
        self.durationMs = durationMs
        self.annotation = annotation
        self.filePaths = filePaths
        self.reason = reason
    }

    /// True for a `drag` that carries files from known paths.
    public var isFileDrop: Bool {
        kind == .drag && !(filePaths ?? []).isEmpty
    }

    /// Resolves all ordered freehand strokes in image pixel space (supporting `strokes`, `points`, or `x/y -> toX/toY`).
    public var resolvedStrokes: [[Point2D]] {
        if let strokes, !strokes.isEmpty {
            let nonEmpty = strokes.filter { !$0.isEmpty }
            if !nonEmpty.isEmpty { return nonEmpty }
        }
        if let points, !points.isEmpty {
            return [points]
        }
        if let x, let y, let toX, let toY {
            return [[Point2D(x: x, y: y), Point2D(x: toX, y: toY)]]
        }
        return []
    }

    /// Primary coordinate anchor in image pixel space (either explicit `x/y`, `toX/toY`, or the first stroke vertex).
    public var primaryPoint: Point2D? {
        if let x, let y {
            return Point2D(x: x, y: y)
        }
        if let first = resolvedStrokes.first?.first {
            return first
        }
        if let toX, let toY {
            return Point2D(x: toX, y: toY)
        }
        return nil
    }
}

public struct MemoryUpdate: Codable, Sendable, Equatable {
    public let scope: String // "preference", "global", or "task"
    public let key: String
    public let value: String

    public init(scope: String, key: String, value: String) {
        self.scope = scope
        self.key = key
        self.value = value
    }
}

public struct TokenUsage: Codable, Sendable, Equatable {
    public let inputTokens: Int
    public let cachedInputTokens: Int
    public let outputTokens: Int
    public let estimatedCostUSD: Double?

    public init(inputTokens: Int = 0, cachedInputTokens: Int = 0, outputTokens: Int = 0, estimatedCostUSD: Double? = nil) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.estimatedCostUSD = estimatedCostUSD
    }
}

public struct ModelDecision: Codable, Sendable, Equatable {
    public let taskTitle: String?
    public let spokenReply: String
    public let statusLabel: String
    public let actions: [DesktopAction]
    public let annotations: [ScreenAnnotation]
    public let memoryUpdates: [MemoryUpdate]
    public let needsVerification: Bool
    public let done: Bool
    public let usage: TokenUsage?

    public init(
        taskTitle: String? = nil,
        spokenReply: String,
        statusLabel: String = "Working",
        actions: [DesktopAction] = [],
        annotations: [ScreenAnnotation] = [],
        memoryUpdates: [MemoryUpdate] = [],
        needsVerification: Bool = false,
        done: Bool = false,
        usage: TokenUsage? = nil
    ) {
        self.taskTitle = taskTitle
        self.spokenReply = spokenReply
        self.statusLabel = statusLabel
        self.actions = actions
        self.annotations = annotations
        self.memoryUpdates = memoryUpdates
        self.needsVerification = needsVerification
        self.done = done
        self.usage = usage
    }
}

public struct ActionOutcome: Codable, Sendable, Equatable {
    public let actionID: String
    public let kind: DesktopActionKind
    public let succeeded: Bool
    public let detail: String
    public let durationMs: Double
    public let skippedDueToStaleFrame: Bool
    public let cancelled: Bool
    /// Set on a failure the executor knows left the desktop unchanged, so the model may observe and
    /// replan instead of the turn stopping.
    public let safeToReplan: Bool

    public init(
        actionID: String,
        kind: DesktopActionKind,
        succeeded: Bool,
        detail: String,
        durationMs: Double,
        skippedDueToStaleFrame: Bool = false,
        cancelled: Bool = false,
        safeToReplan: Bool = false
    ) {
        self.actionID = actionID
        self.kind = kind
        self.succeeded = succeeded
        self.detail = detail
        self.durationMs = durationMs
        self.skippedDueToStaleFrame = skippedDueToStaleFrame
        self.cancelled = cancelled
        self.safeToReplan = safeToReplan
    }

    private enum CodingKeys: String, CodingKey {
        case actionID, kind, succeeded, detail, durationMs, skippedDueToStaleFrame, cancelled, safeToReplan
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        actionID = try container.decode(String.self, forKey: .actionID)
        kind = try container.decode(DesktopActionKind.self, forKey: .kind)
        succeeded = try container.decode(Bool.self, forKey: .succeeded)
        detail = try container.decode(String.self, forKey: .detail)
        durationMs = try container.decode(Double.self, forKey: .durationMs)
        skippedDueToStaleFrame = try container.decode(Bool.self, forKey: .skippedDueToStaleFrame)
        cancelled = try container.decode(Bool.self, forKey: .cancelled)
        safeToReplan = try container.decodeIfPresent(Bool.self, forKey: .safeToReplan) ?? false
    }
}

public struct PendingConfirmation: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let action: DesktopAction
    public let riskReason: String
    public let targetApp: String

    public init(id: String = UUID().uuidString, action: DesktopAction, riskReason: String, targetApp: String) {
        self.id = id
        self.action = action
        self.riskReason = riskReason
        self.targetApp = targetApp
    }
}

public enum AssistantState: Sendable, Equatable {
    case idle
    case listening(partialTranscript: String)
    case thinking(label: String)
    case acting(label: String)
    case verifying
    case awaitingConfirmation(PendingConfirmation)
    case paused
    case error(String)

    public var label: String {
        switch self {
        case .idle: return "Cloudglide"
        case .listening(let partial): return partial.isEmpty ? "Listening..." : partial
        case .thinking(let label): return label.isEmpty ? "Thinking..." : label
        case .acting(let label): return label.isEmpty ? "Acting..." : label
        case .verifying: return "Verifying..."
        case .awaitingConfirmation(let c): return "Confirm: \(c.action.kind.rawValue)"
        case .paused: return "Paused"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

public struct ConversationMessage: Codable, Sendable, Equatable {
    public let role: String // "user", "assistant", "system"
    public let text: String
    public let timestamp: Date

    public init(role: String, text: String, timestamp: Date = Date()) {
        self.role = role
        self.text = text
        self.timestamp = timestamp
    }
}

public struct TurnContext: Sendable {
    public let turnID: String
    public let taskID: Int64
    public let taskTitle: String
    public let userInstruction: String
    public let frame: ScreenFrame
    public let recentHistory: [ConversationMessage]
    public let memoryContext: String
    public let previousOutcomes: [ActionOutcome]
    public let stepIndex: Int
    public let maxSteps: Int
    public let displayChangedSinceLastStep: Bool

    public init(
        turnID: String,
        taskID: Int64,
        taskTitle: String,
        userInstruction: String,
        frame: ScreenFrame,
        recentHistory: [ConversationMessage],
        memoryContext: String,
        previousOutcomes: [ActionOutcome],
        stepIndex: Int,
        maxSteps: Int,
        displayChangedSinceLastStep: Bool
    ) {
        self.turnID = turnID
        self.taskID = taskID
        self.taskTitle = taskTitle
        self.userInstruction = userInstruction
        self.frame = frame
        self.recentHistory = recentHistory
        self.memoryContext = memoryContext
        self.previousOutcomes = previousOutcomes
        self.stepIndex = stepIndex
        self.maxSteps = maxSteps
        self.displayChangedSinceLastStep = displayChangedSinceLastStep
    }
}

public enum TurnEvent: Sendable {
    case stateChanged(AssistantState)
    case partialTranscript(String)
    case finalTranscript(String, voiceToIntentMs: Double)
    case modelDecision(ModelDecision, latencyMs: Double)
    case actionStarted(DesktopAction, screenPoint: Point2D?)
    case actionCompleted(ActionOutcome)
    case annotationsUpdated([ScreenAnnotation], display: DisplayDescriptor, imageSize: (Int, Int))
    case staleFrameDetected(expectedSeq: UInt64, actualSeq: UInt64, reason: String)
    case spokenOutput(String)
    case interrupted(reason: String, cancelLatencyMs: Double)
    case confirmationRequired(PendingConfirmation)
    case log(String)
}

public struct LatencySummary: Codable, Sendable, Equatable {
    public let count: Int
    public let minMs: Double
    public let p50Ms: Double
    public let p95Ms: Double
    public let maxMs: Double
    public let meanMs: Double

    public static func compute(from samples: [Double]) -> LatencySummary {
        guard !samples.isEmpty else {
            return LatencySummary(count: 0, minMs: 0, p50Ms: 0, p95Ms: 0, maxMs: 0, meanMs: 0)
        }
        let sorted = samples.sorted()
        let count = sorted.count
        let sum = sorted.reduce(0, +)
        func percentile(_ p: Double) -> Double {
            let idx = min(count - 1, max(0, Int(ceil(p * Double(count))) - 1))
            return sorted[idx]
        }
        return LatencySummary(
            count: count,
            minMs: sorted[0],
            p50Ms: percentile(0.50),
            p95Ms: percentile(0.95),
            maxMs: sorted[count - 1],
            meanMs: sum / Double(count)
        )
    }
}

public struct SessionMetricsSnapshot: Codable, Sendable, Equatable {
    public let voiceToIntent: LatencySummary
    public let intentToFirstAction: LatencySummary
    public let actionToVerification: LatencySummary
    public let cancellation: LatencySummary
    public let totalTurns: Int
    public let succeededTurns: Int
    public let cancelledTurns: Int
    public let staleFrameRejections: Int
    public let totalInputTokens: Int
    public let totalOutputTokens: Int

    public init(
        voiceToIntent: LatencySummary,
        intentToFirstAction: LatencySummary,
        actionToVerification: LatencySummary,
        cancellation: LatencySummary,
        totalTurns: Int,
        succeededTurns: Int,
        cancelledTurns: Int,
        staleFrameRejections: Int,
        totalInputTokens: Int,
        totalOutputTokens: Int
    ) {
        self.voiceToIntent = voiceToIntent
        self.intentToFirstAction = intentToFirstAction
        self.actionToVerification = actionToVerification
        self.cancellation = cancellation
        self.totalTurns = totalTurns
        self.succeededTurns = succeededTurns
        self.cancelledTurns = cancelledTurns
        self.staleFrameRejections = staleFrameRejections
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
    }
}

public enum MonotonicClock {
    public static func nowMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
    }
}
