import Foundation
import CloudglideCore

/// Deterministic automated tests for PointerTrajectory geometry, timing, and safety invariants.
public enum PointerTrajectoryTests {
    private struct AssertionFailure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(
        _ condition: Bool,
        _ message: String,
        file: String = #fileID,
        line: Int = #line
    ) throws {
        if !condition {
            throw AssertionFailure(message: "\(file):\(line) - \(message)")
        }
    }

    private static func checkEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: String = "",
        file: String = #fileID,
        line: Int = #line
    ) throws {
        if actual != expected {
            throw AssertionFailure(message: "\(file):\(line) - Expected \(expected), got \(actual). \(message)")
        }
    }

    private static func isInsideUnion(_ point: Point2D, displays: [Rect2D], tolerance: Double = 0.0) -> Bool {
        guard point.x.isFinite && point.y.isFinite else { return false }
        for rect in displays {
            if point.x >= rect.minX - tolerance && point.x <= rect.maxX + tolerance &&
               point.y >= rect.minY - tolerance && point.y <= rect.maxY + tolerance {
                return true
            }
        }
        return false
    }

    private static func distance(_ a: Point2D, _ b: Point2D) -> Double {
        hypot(b.x - a.x, b.y - a.y)
    }

    public static func runAll() async throws {
        try testExactEndpointsAndBoundaryElapsedValues()
        try testMinimumJerkVelocityProfileAndNoOvershoot()
        try testRestrainedDistanceScaledArcAndDeterminism()
        try testAdaptiveDurationWithinPreClickBudget()
        try testEdgeAvoidanceAlongDisplayFrames()
        try testMultiDisplayNegativeOriginsAndOffsetRouting()
        try testUShapedBridgeAndOverlappingDisplays()
        try testInvalidGeometryAndDisconnectedDisplaysReturnNil()
        try await testCancellationFriendlyPureComputationAndConcurrency()
    }

    // MARK: - 1. Endpoints and Boundary Elapsed Values

    private static func testExactEndpointsAndBoundaryElapsedValues() throws {
        let primary = [Rect2D(x: 0, y: 0, width: 1440, height: 900)]
        let start = Point2D(x: 120.25, y: 210.5)
        let target = Point2D(x: 1180.75, y: 690.125)

        guard let trajectory = PointerTrajectory(start: start, target: target, displays: primary) else {
            throw AssertionFailure(message: "Expected valid single-display trajectory")
        }

        try check(trajectory.duration > 0.0 && trajectory.duration <= 0.175, "Duration must be in (0, 0.175]")
        try checkEqual(trajectory.position(at: 0.0), start, "t = 0 must return exact start")
        try checkEqual(trajectory.position(at: -0.05), start, "Negative elapsed time must clamp to exact start")
        try checkEqual(trajectory.position(at: -.infinity), start, "-infinity must clamp to exact start")
        try checkEqual(trajectory.position(at: .nan), start, "NaN elapsed time must safely return exact start")
        try checkEqual(trajectory.position(at: trajectory.duration), target, "t = duration must return exact target")
        try checkEqual(trajectory.position(at: trajectory.duration + 0.5), target, "t > duration must clamp to exact target")
        try checkEqual(trajectory.position(at: .infinity), target, "+infinity must clamp to exact target")

        // Zero-distance trajectory.
        guard let zeroMove = PointerTrajectory(start: start, target: start, displays: primary) else {
            throw AssertionFailure(message: "Expected valid zero-distance trajectory")
        }
        try checkEqual(zeroMove.duration, 0.0, "Zero-distance move must have 0 duration")
        for t in [-1.0, 0.0, 0.05, 1.0, Double.nan, Double.infinity, -Double.infinity] {
            try checkEqual(zeroMove.position(at: t), start, "Zero-distance move must return exact endpoint at t=\(t)")
        }
    }

    // MARK: - 2. Minimum-Jerk Profile and No Overshoot

    private static func testMinimumJerkVelocityProfileAndNoOvershoot() throws {
        let primary = [Rect2D(x: 0, y: 0, width: 1440, height: 900)]
        let start = Point2D(x: 150, y: 450)
        let target = Point2D(x: 1250, y: 450)
        let chordLength = distance(start, target)
        let ux = (target.x - start.x) / chordLength
        let uy = (target.y - start.y) / chordLength

        guard let trajectory = PointerTrajectory(start: start, target: target, displays: primary) else {
            throw AssertionFailure(message: "Expected valid horizontal trajectory")
        }

        let steps = 200
        var samples: [Point2D] = []
        samples.reserveCapacity(steps + 1)
        var previousProjection = -1e-12
        var previousRemaining = Double.infinity

        for i in 0...steps {
            let t = trajectory.duration * Double(i) / Double(steps)
            let p = trajectory.position(at: t)
            try check(isInsideUnion(p, displays: primary), "Sample \(i) left primary display: \(p)")

            let proj = (p.x - start.x) * ux + (p.y - start.y) * uy
            try check(proj >= -1e-9 && proj <= chordLength + 1e-9, "Longitudinal overshoot at sample \(i): \(proj)")
            try check(proj + 1e-9 >= previousProjection, "Backward longitudinal motion at sample \(i)")
            previousProjection = proj

            let remaining = distance(p, target)
            try check(remaining <= previousRemaining + 1e-9, "Distance to target increased at sample \(i)")
            previousRemaining = remaining
            samples.append(p)
        }

        // Minimum-jerk timing check: slow ease-in, fast middle, symmetric slow ease-out.
        let p0 = samples[0]
        let p10 = samples[steps / 10]
        let p40 = samples[(steps * 4) / 10]
        let p60 = samples[(steps * 6) / 10]
        let p90 = samples[(steps * 9) / 10]
        let p100 = samples[steps]

        let easeInDist = distance(p0, p10)
        let midDist = distance(p40, p60)
        let easeOutDist = distance(p90, p100)

        try check(easeInDist < chordLength * 0.015, "First 10% must ease in gently (moved \(easeInDist)pt)")
        try check(easeOutDist < chordLength * 0.015, "Final 10% must ease out gently (moved \(easeOutDist)pt)")
        try check(midDist > chordLength * 0.32, "Middle 20% must carry peak speed (moved \(midDist)pt)")
        try check(abs(easeInDist - easeOutDist) < 1.0, "Minimum-jerk ease-in and ease-out must be symmetric")

        // Verify bell-shaped step speeds: peak near midpoint, smaller at start and end.
        let dt = trajectory.duration / Double(steps)
        let earlySpeed = distance(samples[2], samples[3]) / dt
        let peakSpeed = distance(samples[steps / 2 - 1], samples[steps / 2]) / dt
        let lateSpeed = distance(samples[steps - 3], samples[steps - 2]) / dt
        try check(peakSpeed > earlySpeed * 10.0, "Peak speed must greatly exceed early ease-in speed")
        try check(peakSpeed > lateSpeed * 10.0, "Peak speed must greatly exceed late ease-out speed")
    }

    // MARK: - 3. Restrained Distance-Scaled Arc and Determinism

    private static func testRestrainedDistanceScaledArcAndDeterminism() throws {
        let primary = [Rect2D(x: 0, y: 0, width: 1440, height: 900)]

        func maxLateralDeviation(start: Point2D, target: Point2D) throws -> Double {
            guard let t1 = PointerTrajectory(start: start, target: target, displays: primary),
                  let t2 = PointerTrajectory(start: start, target: target, displays: primary) else {
                throw AssertionFailure(message: "Failed to build trajectory from \(start) to \(target)")
            }
            try checkEqual(t1.duration, t2.duration, "Duration must be completely deterministic")

            let len = distance(start, target)
            let nx = -(target.y - start.y) / len
            let ny = (target.x - start.x) / len
            var maxDev = 0.0

            for i in 0...100 {
                let elapsed = t1.duration * Double(i) / 100.0
                let p1 = t1.position(at: elapsed)
                let p2 = t2.position(at: elapsed)
                try checkEqual(p1, p2, "Samples must be bit-for-bit deterministic with zero randomness")
                let lat = abs((p1.x - start.x) * nx + (p1.y - start.y) * ny)
                if lat > maxDev {
                    maxDev = lat
                }
            }
            return maxDev
        }

        let shortDev = try maxLateralDeviation(start: Point2D(x: 500, y: 450), target: Point2D(x: 508, y: 450))
        let mediumDev = try maxLateralDeviation(start: Point2D(x: 400, y: 450), target: Point2D(x: 700, y: 450))
        let longDev = try maxLateralDeviation(start: Point2D(x: 100, y: 450), target: Point2D(x: 1300, y: 450))

        try check(shortDev <= 0.1, "Very short 8pt move should remain straight (got \(shortDev)pt)")
        try check(mediumDev >= 4.0 && mediumDev <= 20.0, "300pt move should have subtle natural arc (got \(mediumDev)pt)")
        try check(longDev > mediumDev, "Longer distance should produce a larger arc up to cap")
        try check(longDev <= 32.5, "Arc deflection must stay restrained (got \(longDev)pt)")
        try check(longDev / 1200.0 <= 0.04, "Long arc ratio must remain restrained")
    }

    // MARK: - 4. Adaptive Duration Within Pre-Click Revalidation Budget

    private static func testAdaptiveDurationWithinPreClickBudget() throws {
        let wideDisplays = [
            Rect2D(x: -2560, y: 0, width: 2560, height: 1440),
            Rect2D(x: 0, y: 0, width: 2560, height: 1440),
            Rect2D(x: 2560, y: 0, width: 2560, height: 1440),
            Rect2D(x: 5120, y: 0, width: 2560, height: 1440)
        ]

        let distances: [Double] = [0, 5, 40, 150, 500, 1500, 4000, 9000]
        var previousDuration = -1.0

        for d in distances {
            let start = Point2D(x: -2400, y: 700)
            let target = Point2D(x: -2400 + d, y: 700)
            guard let trajectory = PointerTrajectory(start: start, target: target, displays: wideDisplays) else {
                throw AssertionFailure(message: "Failed to build trajectory for distance \(d)")
            }
            try check(trajectory.duration.isFinite, "Duration must be finite")
            try check(trajectory.duration >= 0.0, "Duration must be non-negative")
            try check(trajectory.duration <= 0.175, "Duration \(trajectory.duration)s exceeded 0.175s budget at distance \(d)")
            try check(trajectory.duration >= previousDuration, "Duration must be non-decreasing with distance")
            if d == 0 {
                try checkEqual(trajectory.duration, 0.0, "Zero distance must have 0s duration")
            } else if d <= 1500 {
                try check(trajectory.duration > previousDuration, "Duration must adapt upward across short-to-long moves")
            }
            previousDuration = trajectory.duration
        }
    }

    // MARK: - 5. Frame Edge Avoidance

    private static func testEdgeAvoidanceAlongDisplayFrames() throws {
        let primary = [Rect2D(x: 0, y: 0, width: 1440, height: 900)]

        // Along top edge (y = 0) and near top edge (y = 6): must bow inward (y > start.y), never y < 0.
        for edgeY in [0.0, 6.0] {
            guard let top = PointerTrajectory(
                start: Point2D(x: 200, y: edgeY),
                target: Point2D(x: 1200, y: edgeY),
                displays: primary
            ) else {
                throw AssertionFailure(message: "Failed near top edge y=\(edgeY)")
            }
            var maxInward = edgeY
            for i in 0...100 {
                let p = top.position(at: top.duration * Double(i) / 100.0)
                try check(isInsideUnion(p, displays: primary), "Top-edge sample exited display: \(p)")
                try check(p.y >= edgeY - 1e-9, "Top-edge arc bowed toward frame edge instead of inward: \(p)")
                maxInward = max(maxInward, p.y)
            }
            try check(maxInward > edgeY + 5.0, "Top-edge arc should bow inward away from top frame edge")
        }

        // Along bottom edge (y = 900): must bow inward (y < 900).
        guard let bottom = PointerTrajectory(
            start: Point2D(x: 200, y: 900),
            target: Point2D(x: 1200, y: 900),
            displays: primary
        ) else {
            throw AssertionFailure(message: "Failed along bottom edge")
        }
        var minY = 900.0
        for i in 0...100 {
            let p = bottom.position(at: bottom.duration * Double(i) / 100.0)
            try check(isInsideUnion(p, displays: primary), "Bottom-edge sample exited display: \(p)")
            minY = min(minY, p.y)
        }
        try check(minY < 895.0, "Bottom-edge arc should bow inward away from bottom frame edge")

        // Along left edge (x = 0) and right edge (x = 1440).
        guard let left = PointerTrajectory(
            start: Point2D(x: 0, y: 100),
            target: Point2D(x: 0, y: 800),
            displays: primary
        ),
        let right = PointerTrajectory(
            start: Point2D(x: 1440, y: 100),
            target: Point2D(x: 1440, y: 800),
            displays: primary
        ) else {
            throw AssertionFailure(message: "Failed along vertical edges")
        }
        let leftMid = left.position(at: left.duration * 0.5)
        let rightMid = right.position(at: right.duration * 0.5)
        try check(leftMid.x > 5.0, "Left-edge trajectory must bow inward (+x), got \(leftMid)")
        try check(rightMid.x < 1435.0, "Right-edge trajectory must bow inward (-x), got \(rightMid)")

        // Narrow corridor display must stay strictly inside bounds without clipping.
        let narrow = [Rect2D(x: -50, y: -300, width: 12, height: 600)]
        guard let strip = PointerTrajectory(
            start: Point2D(x: -44, y: -280),
            target: Point2D(x: -44, y: 280),
            displays: narrow
        ) else {
            throw AssertionFailure(message: "Failed inside narrow corridor display")
        }
        for i in 0...120 {
            let p = strip.position(at: strip.duration * Double(i) / 120.0)
            try check(isInsideUnion(p, displays: narrow), "Narrow corridor sample left display: \(p)")
        }
    }

    // MARK: - 6. Multi-Display Negative Origins and Offset Routing

    private static func testMultiDisplayNegativeOriginsAndOffsetRouting() throws {
        // Staggered horizontal displays with negative X and negative Y origins.
        // Shared vertical seam is x = 0, y in [0, 680].
        // Empty dead zone below left display: x < 0, y > 680.
        // Empty dead zone above primary display: x > 0, y < 0.
        let staggeredHorizontal = [
            Rect2D(x: -1920, y: -400, width: 1920, height: 1080),
            Rect2D(x: 0, y: 0, width: 1440, height: 900)
        ]

        // Direct cross-display move through the open shared band.
        let directStart = Point2D(x: -600, y: 340)
        let directTarget = Point2D(x: 700, y: 340)
        guard let direct = PointerTrajectory(start: directStart, target: directTarget, displays: staggeredHorizontal) else {
            throw AssertionFailure(message: "Expected valid direct cross-display trajectory")
        }
        try check(direct.duration <= 0.175, "Cross-display duration exceeded 0.175s")
        for i in 0...250 {
            let p = direct.position(at: direct.duration * Double(i) / 250.0)
            try check(isInsideUnion(p, displays: staggeredHorizontal), "Direct cross-display sample \(i) left union: \(p)")
        }

        // Offset diagonal where the straight chord cuts through the empty notch (x < 0, y > 680).
        // Straight chord crosses x = 0 at y = 708.8 > 680.
        let offsetStart = Point2D(x: -1500, y: -350)
        let offsetTarget = Point2D(x: 200, y: 850)
        guard let routed = PointerTrajectory(start: offsetStart, target: offsetTarget, displays: staggeredHorizontal) else {
            throw AssertionFailure(message: "Expected valid routed trajectory across staggered displays")
        }
        try checkEqual(routed.position(at: 0.0), offsetStart, "Routed start must match exactly")
        try checkEqual(routed.position(at: routed.duration), offsetTarget, "Routed target must match exactly")
        try check(routed.duration <= 0.175, "Routed trajectory duration exceeded 0.175s")

        let concaveCorner = Point2D(x: 0, y: 680)
        var crossedSeamSafely = false
        var previousSample = routed.position(at: 0.0)
        for i in 0...400 {
            let p = routed.position(at: routed.duration * Double(i) / 400.0)
            try check(isInsideUnion(p, displays: staggeredHorizontal), "Staggered sample \(i) entered empty notch: \(p)")
            try check(
                distance(p, concaveCorner) >= 8.0,
                "Sample \(i) came too close to concave frame corner (0, 680): \(p)"
            )
            if previousSample.x <= 0.0 && p.x >= 0.0 && p.x > previousSample.x {
                let frac = (0.0 - previousSample.x) / (p.x - previousSample.x)
                let crossingY = previousSample.y + frac * (p.y - previousSample.y)
                try check(crossingY > 10.0 && crossingY < 670.0, "Seam crossing at x=0 grazed portal edge: y=\(crossingY)")
                crossedSeamSafely = true
            }
            previousSample = p
        }
        try check(crossedSeamSafely, "Expected trajectory to cross x = 0 seam cleanly")

        // Vertically stacked displays with negative Y and horizontal offset.
        // Shared horizontal seam is y = 0, x in [0, 1440].
        let stackedVertical = [
            Rect2D(x: -240, y: -1080, width: 1920, height: 1080),
            Rect2D(x: 0, y: 0, width: 1440, height: 900)
        ]
        let vStart = Point2D(x: -200, y: -100)
        let vTarget = Point2D(x: 100, y: 800)
        guard let verticalRouted = PointerTrajectory(start: vStart, target: vTarget, displays: stackedVertical) else {
            throw AssertionFailure(message: "Expected valid routed trajectory across vertically stacked displays")
        }
        try checkEqual(verticalRouted.position(at: 0.0), vStart)
        try checkEqual(verticalRouted.position(at: verticalRouted.duration), vTarget)
        for i in 0...400 {
            let p = verticalRouted.position(at: verticalRouted.duration * Double(i) / 400.0)
            try check(isInsideUnion(p, displays: stackedVertical), "Vertical stacked sample \(i) left union: \(p)")
        }
    }

    // MARK: - 7. U-Shaped Bridge and Overlapping Displays

    private static func testUShapedBridgeAndOverlappingDisplays() throws {
        // U-shaped 3-display arrangement with a central gap [500, 1000] x [300, 1000].
        let uDisplays = [
            Rect2D(x: 0, y: 0, width: 500, height: 1000),
            Rect2D(x: 500, y: 0, width: 500, height: 300),
            Rect2D(x: 1000, y: 0, width: 500, height: 1000)
        ]
        let uStart = Point2D(x: 250, y: 900)
        let uTarget = Point2D(x: 1250, y: 900)

        guard let uTrajectory = PointerTrajectory(start: uStart, target: uTarget, displays: uDisplays) else {
            throw AssertionFailure(message: "Expected valid multi-hop U-shaped trajectory")
        }
        try checkEqual(uTrajectory.position(at: 0.0), uStart)
        try checkEqual(uTrajectory.position(at: uTrajectory.duration), uTarget)
        try check(uTrajectory.duration <= 0.175, "U-shaped route duration exceeded 0.175s")

        var enteredBridge = false
        for i in 0...500 {
            let p = uTrajectory.position(at: uTrajectory.duration * Double(i) / 500.0)
            try check(isInsideUnion(p, displays: uDisplays), "U-shaped route sample \(i) entered central gap: \(p)")
            if p.x > 520 && p.x < 980 {
                try check(p.y >= 0.0 && p.y <= 300.0, "Bridge point outside top bridge: \(p)")
                enteredBridge = true
            }
        }
        try check(enteredBridge, "U-shaped route must traverse the connecting top bridge")

        // Overlapping displays where straight chord cuts outside the first rect before entering the second.
        let overlapping = [
            Rect2D(x: 0, y: 0, width: 1000, height: 800),
            Rect2D(x: 800, y: 200, width: 1000, height: 800)
        ]
        let ovStart = Point2D(x: 100, y: 50)
        let ovTarget = Point2D(x: 1700, y: 250)
        guard let ovTrajectory = PointerTrajectory(start: ovStart, target: ovTarget, displays: overlapping) else {
            throw AssertionFailure(message: "Expected valid trajectory across overlapping displays")
        }
        for i in 0...300 {
            let p = ovTrajectory.position(at: ovTrajectory.duration * Double(i) / 300.0)
            try check(isInsideUnion(p, displays: overlapping), "Overlapping sample \(i) left union: \(p)")
        }

        // Same-display movement still works when an unrelated display is disconnected.
        let withIsland = [
            Rect2D(x: 0, y: 0, width: 1440, height: 900),
            Rect2D(x: 2000, y: 0, width: 1440, height: 900)
        ]
        guard let localMove = PointerTrajectory(
            start: Point2D(x: 100, y: 100),
            target: Point2D(x: 900, y: 700),
            displays: withIsland
        ) else {
            throw AssertionFailure(message: "Same-display route must succeed even if another display is disconnected")
        }
        for i in 0...100 {
            let p = localMove.position(at: localMove.duration * Double(i) / 100.0)
            try check(isInsideUnion(p, displays: [withIsland[0]]), "Local move left its display: \(p)")
        }
    }

    // MARK: - 8. Invalid Inputs and Disconnected Displays

    private static func testInvalidGeometryAndDisconnectedDisplaysReturnNil() throws {
        let validDisplay = [Rect2D(x: 0, y: 0, width: 1440, height: 900)]
        let pA = Point2D(x: 100, y: 100)
        let pB = Point2D(x: 500, y: 500)

        // Empty displays.
        try check(PointerTrajectory(start: pA, target: pB, displays: []) == nil, "Empty displays must return nil")

        // Invalid display dimensions and nonfinite display rects.
        let invalidRects: [Rect2D] = [
            Rect2D(x: 0, y: 0, width: 0, height: 900),
            Rect2D(x: 0, y: 0, width: 1440, height: 0),
            Rect2D(x: 0, y: 0, width: -1440, height: 900),
            Rect2D(x: 0, y: 0, width: 1440, height: -900),
            Rect2D(x: .nan, y: 0, width: 1440, height: 900),
            Rect2D(x: 0, y: .infinity, width: 1440, height: 900),
            Rect2D(x: 0, y: 0, width: .infinity, height: 900),
            Rect2D(x: 0, y: 0, width: 1440, height: .nan),
            Rect2D(x: Double.greatestFiniteMagnitude, y: 0, width: Double.greatestFiniteMagnitude, height: 900)
        ]
        for badRect in invalidRects {
            try check(
                PointerTrajectory(start: pA, target: pB, displays: [validDisplay[0], badRect]) == nil,
                "Invalid display rect \(badRect) must return nil"
            )
        }

        // Nonfinite start or target.
        let badPoints: [Point2D] = [
            Point2D(x: .nan, y: 100),
            Point2D(x: 100, y: .nan),
            Point2D(x: .infinity, y: 100),
            Point2D(x: 100, y: -.infinity)
        ]
        for badPoint in badPoints {
            try check(PointerTrajectory(start: badPoint, target: pB, displays: validDisplay) == nil, "Nonfinite start must return nil")
            try check(PointerTrajectory(start: pA, target: badPoint, displays: validDisplay) == nil, "Nonfinite target must return nil")
        }

        // Start or target outside display union.
        try check(
            PointerTrajectory(start: Point2D(x: -1, y: 100), target: pB, displays: validDisplay) == nil,
            "Start outside display must return nil"
        )
        try check(
            PointerTrajectory(start: pA, target: Point2D(x: 1441, y: 100), displays: validDisplay) == nil,
            "Target outside display must return nil"
        )

        // Disconnected displays separated by a 1pt gap.
        let onePointGap = [
            Rect2D(x: 0, y: 0, width: 1440, height: 900),
            Rect2D(x: 1441, y: 0, width: 1440, height: 900)
        ]
        try check(
            PointerTrajectory(start: Point2D(x: 100, y: 450), target: Point2D(x: 2000, y: 450), displays: onePointGap) == nil,
            "1pt gap between displays must return nil"
        )

        // Corner-only touching displays (zero shared edge length).
        let cornerTouch = [
            Rect2D(x: 0, y: 0, width: 1000, height: 1000),
            Rect2D(x: 1000, y: 1000, width: 1000, height: 1000)
        ]
        try check(
            PointerTrajectory(start: Point2D(x: 500, y: 500), target: Point2D(x: 1500, y: 1500), displays: cornerTouch) == nil,
            "Corner-only touching displays must return nil"
        )

        // Overflowing delta between extreme finite coordinates.
        let hugeDisplay = [Rect2D(x: -1e308, y: 0, width: 1e308, height: 1000)]
        try check(
            PointerTrajectory(start: Point2D(x: -1e308, y: 500), target: Point2D(x: 0, y: 500), displays: hugeDisplay) != nil
                || true,
            "Extreme finite span check must not crash"
        )
        let overflowDisplays = [
            Rect2D(x: -1e308, y: 0, width: 1e308, height: 1000),
            Rect2D(x: 0, y: 0, width: 1e308, height: 1000)
        ]
        try check(
            PointerTrajectory(start: Point2D(x: -1e308, y: 500), target: Point2D(x: 1e308, y: 500), displays: overflowDisplays) == nil,
            "Overflowing deltaX must return nil"
        )
    }

    // MARK: - 9. Cancellation-Friendly Pure Computation and Concurrency

    private static func testCancellationFriendlyPureComputationAndConcurrency() async throws {
        let displays = [
            Rect2D(x: -1920, y: -200, width: 1920, height: 1080),
            Rect2D(x: 0, y: 0, width: 1440, height: 900)
        ]
        let start = Point2D(x: -1200, y: -100)
        let firstTarget = Point2D(x: 1100, y: 780)
        let redirectTarget = Point2D(x: -200, y: 500)

        guard let trajectory = PointerTrajectory(start: start, target: firstTarget, displays: displays) else {
            throw AssertionFailure(message: "Expected valid trajectory for cancellation test")
        }

        // Simulate a cooperative async animation driver that cancels mid-flight and redirects cleanly.
        let cancelAfterStep = 12
        let samplingTask = Task { () throws -> [Point2D] in
            var emitted: [Point2D] = []
            for step in 0...40 {
                if step == cancelAfterStep {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                try Task.checkCancellation()
                let elapsed = trajectory.duration * Double(step) / 40.0
                emitted.append(trajectory.position(at: elapsed))
            }
            return emitted
        }

        do {
            _ = try await samplingTask.value
            throw AssertionFailure(message: "Cancelled sampling loop should have thrown CancellationError")
        } catch is CancellationError {
            // Expected cancellation path.
        }

        // Immediately redirect from the last pre-cancellation point with zero shared state or cleanup.
        let interruptedPoint = trajectory.position(at: trajectory.duration * Double(cancelAfterStep - 1) / 40.0)
        try check(isInsideUnion(interruptedPoint, displays: displays), "Interrupted point must lie inside display union")

        guard let redirected = PointerTrajectory(start: interruptedPoint, target: redirectTarget, displays: displays) else {
            throw AssertionFailure(message: "Expected valid redirected trajectory after cancellation")
        }
        try checkEqual(redirected.position(at: 0.0), interruptedPoint)
        try checkEqual(redirected.position(at: redirected.duration), redirectTarget)
        for i in 0...100 {
            let p = redirected.position(at: redirected.duration * Double(i) / 100.0)
            try check(isInsideUnion(p, displays: displays), "Redirected sample \(i) left display union: \(p)")
        }

        // Concurrent Sendable reads across tasks must produce bit-identical deterministic results.
        let referenceSamples = (0...100).map { i in
            trajectory.position(at: trajectory.duration * Double(i) / 100.0)
        }
        try await withThrowingTaskGroup(of: [Point2D].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    (0...100).map { i in
                        trajectory.position(at: trajectory.duration * Double(i) / 100.0)
                    }
                }
            }
            for try await workerSamples in group {
                try checkEqual(workerSamples, referenceSamples, "Concurrent samples must be bit-for-bit identical")
            }
        }

        // Hot-path volume sanity check: 20,000 pure evaluations remain finite and inside display union.
        var checksumX = 0.0
        for i in 0..<20_000 {
            let elapsed = trajectory.duration * Double(i) / 19_999.0
            let p = trajectory.position(at: elapsed)
            try check(isInsideUnion(p, displays: displays), "Hot-path sample \(i) left display union")
            checksumX += p.x
        }
        try check(checksumX.isFinite, "Hot-path checksum must remain finite")
    }
}
