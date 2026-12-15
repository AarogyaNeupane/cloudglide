import Foundation

/// The pointer phases of a press-drag-release gesture.
public enum DragGesturePhase: String, Sendable, Equatable {
    /// Move the idle pointer onto the drag source and let hover state settle.
    case approach
    /// Press the button and hold it long enough that the source treats it as a press, not a click.
    case press
    /// Small moves that cross the source's drag threshold and start a drag session.
    case lift
    /// Eased travel from the source to the drop target.
    case travel
    /// Small moves over the target so HTML5 `dragenter`/`dragover` handlers run and the page can
    /// render and arm its drop zone before the drop.
    case hover
    /// Release on the target.
    case release
}

public enum DragGestureEvent: String, Sendable, Equatable {
    case move
    case down
    case drag
    case up
}

public struct DragGestureStep: Sendable, Equatable {
    public let event: DragGestureEvent
    /// CoreGraphics global screen point.
    public let point: Point2D
    public let phase: DragGesturePhase
    /// Time to wait after posting this event, in milliseconds.
    public let pauseAfterMs: Double

    public init(event: DragGestureEvent, point: Point2D, phase: DragGesturePhase, pauseAfterMs: Double) {
        self.event = event
        self.point = point
        self.phase = phase
        self.pauseAfterMs = pauseAfterMs
    }
}

/// Timing for synthetic drags.
///
/// macOS drag-and-drop is asynchronous on both ends. The source (Finder, or Cloudglide's own drag
/// source) only starts a drag session after it has handled the press and a drag past its threshold,
/// and the window server then needs a moment to hand the session to destinations. A browser
/// destination forwards every `draggingUpdated:` to its web content process and only learns
/// whether the page accepts the drop when the page's `dragover` handler replies. A release before
/// that reply, or with a single update over the drop zone, is treated as a rejected drop, so the
/// files snap back or the browser opens the file instead of uploading it. These values give each
/// stage time to complete while keeping a full gesture under about two seconds.
public struct DragGestureTiming: Sendable, Equatable {
    public var approachSettleMs: Double = 60
    public var pressHoldMs: Double = 110
    /// Distances from the press point, along the drag direction, for the lift moves.
    public var liftOffsets: [Double] = [2, 4, 7, 11]
    public var liftIntervalMs: Double = 16
    /// Pause after the last lift move so the drag session can start before travel.
    public var pickupPauseMs: Double = 140
    /// Maximum distance between consecutive travel samples, in points.
    public var travelSpacing: Double = 18
    public var travelMinSteps: Int = 12
    public var travelMaxSteps: Int = 80
    public var travelIntervalMs: Double = 9
    /// Offsets around the target for hover moves. The gesture always ends exactly on the target.
    public var hoverOffsets: [Point2D] = [
        Point2D(x: 3, y: 0), Point2D(x: 0, y: 3), Point2D(x: -3, y: 0), Point2D(x: 0, y: -3),
        Point2D(x: 2, y: 2), Point2D(x: -2, y: -2), Point2D(x: 1, y: 0)
    ]
    public var hoverIntervalMs: Double = 45
    /// Time spent motionless on the target before the release.
    public var dropDwellMs: Double = 240
    public var releaseSettleMs: Double = 60

    public init() {}

    public static let standard = DragGestureTiming()
}

public enum DragGesturePlanner {
    /// Plans a straight press-drag-release gesture from `start` to `target`.
    ///
    /// `start` and `target` are used exactly. Intermediate lift and hover points are clamped to
    /// `bounds` (the display the gesture runs on) so they never leave the screen.
    public static func plan(
        from start: Point2D,
        to target: Point2D,
        bounds: Rect2D?,
        timing: DragGestureTiming = .standard
    ) -> [DragGestureStep] {
        var steps: [DragGestureStep] = []

        steps.append(DragGestureStep(event: .move, point: start, phase: .approach, pauseAfterMs: timing.approachSettleMs))
        steps.append(DragGestureStep(event: .down, point: start, phase: .press, pauseAfterMs: timing.pressHoldMs))

        let dx = target.x - start.x
        let dy = target.y - start.y
        let distance = hypot(dx, dy)
        let direction = distance >= 1 ? Point2D(x: dx / distance, y: dy / distance) : Point2D(x: 1, y: 0)
        // On short drags (sliders, small nudges) keep the lift well inside the path so it never overshoots.
        let liftLimit = distance >= 1 ? distance * 0.4 : (timing.liftOffsets.last ?? 0)

        var liftEnd = start
        let offsets = timing.liftOffsets.map { min($0, liftLimit) }
        for (index, offset) in offsets.enumerated() {
            let point = clamp(Point2D(x: start.x + direction.x * offset, y: start.y + direction.y * offset), to: bounds)
            let isLast = index == offsets.count - 1
            steps.append(DragGestureStep(
                event: .drag,
                point: point,
                phase: .lift,
                pauseAfterMs: isLast ? timing.pickupPauseMs : timing.liftIntervalMs
            ))
            liftEnd = point
        }

        let remaining = hypot(target.x - liftEnd.x, target.y - liftEnd.y)
        let spacing = max(1, timing.travelSpacing)
        let stepCount = min(max(Int((remaining / spacing).rounded(.up)), timing.travelMinSteps), max(timing.travelMinSteps, timing.travelMaxSteps))
        for index in 1...max(1, stepCount) {
            let t = Double(index) / Double(max(1, stepCount))
            let eased = smootherStep(t)
            let point = index == stepCount
                ? target
                : Point2D(x: liftEnd.x + (target.x - liftEnd.x) * eased, y: liftEnd.y + (target.y - liftEnd.y) * eased)
            steps.append(DragGestureStep(event: .drag, point: point, phase: .travel, pauseAfterMs: timing.travelIntervalMs))
        }

        for offset in timing.hoverOffsets {
            let point = clamp(Point2D(x: target.x + offset.x, y: target.y + offset.y), to: bounds)
            steps.append(DragGestureStep(event: .drag, point: point, phase: .hover, pauseAfterMs: timing.hoverIntervalMs))
        }
        steps.append(DragGestureStep(event: .drag, point: target, phase: .hover, pauseAfterMs: timing.dropDwellMs))

        steps.append(DragGestureStep(event: .up, point: target, phase: .release, pauseAfterMs: timing.releaseSettleMs))
        return steps
    }

    /// Total planned duration in milliseconds.
    public static func duration(of steps: [DragGestureStep]) -> Double {
        steps.reduce(0) { $0 + $1.pauseAfterMs }
    }

    /// Quintic ease-in-out: zero velocity and acceleration at both ends.
    private static func smootherStep(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        return x * x * x * (x * (x * 6 - 15) + 10)
    }

    private static func clamp(_ point: Point2D, to bounds: Rect2D?) -> Point2D {
        guard let bounds else { return point }
        let maxX = max(bounds.minX, bounds.maxX - 1)
        let maxY = max(bounds.minY, bounds.maxY - 1)
        return Point2D(x: min(maxX, max(bounds.minX, point.x)), y: min(maxY, max(bounds.minY, point.y)))
    }
}
