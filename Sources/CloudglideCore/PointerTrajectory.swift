import Foundation

/// Pure geometric pointer trajectory in CoreGraphics global screen point space.
///
/// Generates a deterministic, human-like minimum-jerk motion profile along a
/// restrained natural arc or smooth multi-display route that stays within the
/// active display union, avoids gaps and outer frame edges, never overshoots,
/// and finishes within the pre-click revalidation timing budget.
public struct PointerTrajectory: Sendable {
    /// Total motion duration in seconds. Always finite, non-negative, and at most 0.175s.
    public let duration: Double

    private let start: Point2D
    private let target: Point2D
    private let storage: RouteStorage

    private static let maxDurationSeconds: Double = 0.175
    private static let minMovingDurationBase: Double = 0.040
    private static let durationLogScale: Double = 0.024
    private static let durationDistanceReference: Double = 18.0

    private static let arcMinDistance: Double = 12.0
    private static let arcMaxDeflection: Double = 32.0
    private static let arcSlope: Double = 0.045
    private static let arcDistanceSoftener: Double = 60.0

    private static let preferredEdgeMargin: Double = 12.0
    private static let crossDisplayClearanceTarget: Double = 8.0
    private static let portalInsetCap: Double = 16.0
    private static let portalInsetFraction: Double = 0.25
    private static let maxFilletRadius: Double = 72.0

    private static let seamTolerance: Double = 1e-6
    private static let minPortalSpan: Double = 1e-3
    private static let containmentEpsilon: Double = 1e-9

    /// Builds a deterministic trajectory from `start` to `target` within `displays`.
    ///
    /// Returns `nil` if any coordinate or display rectangle is nonfinite or degenerate,
    /// if `start` or `target` lies outside the display union, or if no safe connected
    /// route exists across the displays.
    public init?(start: Point2D, target: Point2D, displays: [Rect2D]) {
        guard Self.isFinitePoint(start), Self.isFinitePoint(target), !displays.isEmpty else {
            return nil
        }

        let deltaX = target.x - start.x
        let deltaY = target.y - start.y
        guard deltaX.isFinite, deltaY.isFinite else {
            return nil
        }
        let straightDistance = hypot(deltaX, deltaY)
        guard straightDistance.isFinite else {
            return nil
        }

        for rect in displays {
            guard Self.isValidDisplayRect(rect) else {
                return nil
            }
        }

        let startDisplays = Self.containingDisplayIndices(for: start, in: displays)
        let targetDisplays = Self.containingDisplayIndices(for: target, in: displays)
        guard !startDisplays.isEmpty, !targetDisplays.isEmpty else {
            return nil
        }

        if start == target {
            self.start = start
            self.target = target
            self.duration = 0.0
            self.storage = .single(p0: start, p1: start, p2: target)
            return
        }

        let shareDisplay = Self.shareAnyIndex(startDisplays, targetDisplays)
        let portals = Self.buildPortals(displays: displays)

        if !shareDisplay {
            guard Self.areDisplaysConnected(
                from: startDisplays,
                to: targetDisplays,
                displayCount: displays.count,
                portals: portals
            ) else {
                return nil
            }
        }

        if let singleArc = Self.buildSingleArc(
            start: start,
            target: target,
            straightDistance: straightDistance,
            shareDisplay: shareDisplay,
            displays: displays
        ) {
            let pathLength = Self.quadraticBezierLength(singleArc.p0, singleArc.p1, singleArc.p2)
            guard pathLength.isFinite else {
                return nil
            }
            self.start = start
            self.target = target
            self.duration = Self.adaptiveDuration(forDistance: pathLength)
            self.storage = .single(p0: singleArc.p0, p1: singleArc.p1, p2: singleArc.p2)
            return
        }

        guard let piecewise = Self.buildMultiDisplayRoute(
            start: start,
            target: target,
            startDisplays: startDisplays,
            targetDisplays: targetDisplays,
            displays: displays,
            portals: portals
        ) else {
            return nil
        }

        guard piecewise.totalLength.isFinite else {
            return nil
        }

        self.start = start
        self.target = target
        self.duration = Self.adaptiveDuration(forDistance: piecewise.totalLength)
        self.storage = .piecewise(segments: piecewise.segments, totalLength: piecewise.totalLength)
    }

    /// Evaluates the pointer position at `elapsedSeconds` using minimum-jerk easing.
    ///
    /// Returns exact `start` for non-positive or nonfinite inputs, and exact `target`
    /// at or beyond `duration`. Pure and allocation-free on the hot path.
    public func position(at elapsedSeconds: Double) -> Point2D {
        if duration <= 0.0 {
            return target
        }
        if elapsedSeconds.isNaN || elapsedSeconds <= 0.0 {
            return start
        }
        if elapsedSeconds >= duration {
            return target
        }

        let tau = elapsedSeconds / duration
        let tau2 = tau * tau
        let tau3 = tau2 * tau
        // Flash-Hogan minimum-jerk polynomial: s(t) = 10t^3 - 15t^4 + 6t^5.
        let s = tau3 * (10.0 + tau * (-15.0 + 6.0 * tau))

        switch storage {
        case .single(let p0, let p1, let p2):
            return Self.evaluateQuadratic(p0, p1, p2, s: s)

        case .piecewise(let segments, let totalLength):
            guard totalLength > 0.0, !segments.isEmpty else {
                return target
            }
            let targetDistance = s * totalLength
            for index in segments.indices {
                let seg = segments[index]
                let endDistance = seg.startDistance + seg.length
                if targetDistance <= endDistance || index == segments.count - 1 {
                    let localS: Double
                    if seg.length > 0.0 {
                        localS = min(max((targetDistance - seg.startDistance) / seg.length, 0.0), 1.0)
                    } else {
                        localS = 1.0
                    }
                    return Self.evaluateQuadratic(seg.p0, seg.p1, seg.p2, s: localS)
                }
            }
            return target
        }
    }

    // MARK: - Internal Representation

    private struct CurveSegment: Sendable {
        let p0: Point2D
        let p1: Point2D
        let p2: Point2D
        let startDistance: Double
        let length: Double
    }

    private enum RouteStorage: Sendable {
        case single(p0: Point2D, p1: Point2D, p2: Point2D)
        case piecewise(segments: [CurveSegment], totalLength: Double)
    }

    private enum PortalGeometry {
        case verticalEdge(x: Double, minY: Double, maxY: Double, safeMinY: Double, safeMaxY: Double)
        case horizontalEdge(y: Double, minX: Double, maxX: Double, safeMinX: Double, safeMaxX: Double)
        case overlapBox(full: Rect2D, safe: Rect2D)

        func candidateAnchors() -> [Point2D] {
            switch self {
            case .verticalEdge(let x, _, _, let safeMinY, let safeMaxY):
                let midY = 0.5 * (safeMinY + safeMaxY)
                if abs(safeMaxY - safeMinY) <= 1e-6 {
                    return [Point2D(x: x, y: midY)]
                }
                return [
                    Point2D(x: x, y: safeMinY),
                    Point2D(x: x, y: midY),
                    Point2D(x: x, y: safeMaxY)
                ]
            case .horizontalEdge(let y, _, _, let safeMinX, let safeMaxX):
                let midX = 0.5 * (safeMinX + safeMaxX)
                if abs(safeMaxX - safeMinX) <= 1e-6 {
                    return [Point2D(x: midX, y: y)]
                }
                return [
                    Point2D(x: safeMinX, y: y),
                    Point2D(x: midX, y: y),
                    Point2D(x: safeMaxX, y: y)
                ]
            case .overlapBox(_, let safe):
                let mid = Point2D(x: 0.5 * (safe.minX + safe.maxX), y: 0.5 * (safe.minY + safe.maxY))
                if safe.width <= 1e-6 && safe.height <= 1e-6 {
                    return [mid]
                }
                return [
                    mid,
                    Point2D(x: safe.minX, y: safe.minY),
                    Point2D(x: safe.maxX, y: safe.minY),
                    Point2D(x: safe.minX, y: safe.maxY),
                    Point2D(x: safe.maxX, y: safe.maxY)
                ]
            }
        }

        func optimalPoint(between a: Point2D, and b: Point2D) -> Point2D {
            switch self {
            case .verticalEdge(let x, _, _, let safeMinY, let safeMaxY):
                let dx1 = abs(a.x - x)
                let dx2 = abs(b.x - x)
                let rawY: Double
                if dx1 + dx2 > 1e-12 {
                    rawY = (dx2 * a.y + dx1 * b.y) / (dx1 + dx2)
                } else {
                    rawY = 0.5 * (a.y + b.y)
                }
                let clampedY = min(max(rawY, safeMinY), safeMaxY)
                return Point2D(x: x, y: clampedY)

            case .horizontalEdge(let y, _, _, let safeMinX, let safeMaxX):
                let dy1 = abs(a.y - y)
                let dy2 = abs(b.y - y)
                let rawX: Double
                if dy1 + dy2 > 1e-12 {
                    rawX = (dy2 * a.x + dy1 * b.x) / (dy1 + dy2)
                } else {
                    rawX = 0.5 * (a.x + b.x)
                }
                let clampedX = min(max(rawX, safeMinX), safeMaxX)
                return Point2D(x: clampedX, y: y)

            case .overlapBox(_, let safe):
                if let clipped = PointerTrajectory.clipSegment(a, b, to: safe) {
                    let midT = 0.5 * (clipped.0 + clipped.1)
                    return Point2D(
                        x: min(max(a.x + (b.x - a.x) * midT, safe.minX), safe.maxX),
                        y: min(max(a.y + (b.y - a.y) * midT, safe.minY), safe.maxY)
                    )
                }
                // Segment misses the safe overlap box; check optimal point on each of its 4 edges.
                let candidates: [Point2D] = [
                    PortalGeometry.verticalEdge(
                        x: safe.minX, minY: safe.minY, maxY: safe.maxY,
                        safeMinY: safe.minY, safeMaxY: safe.maxY
                    ).optimalPoint(between: a, and: b),
                    PortalGeometry.verticalEdge(
                        x: safe.maxX, minY: safe.minY, maxY: safe.maxY,
                        safeMinY: safe.minY, safeMaxY: safe.maxY
                    ).optimalPoint(between: a, and: b),
                    PortalGeometry.horizontalEdge(
                        y: safe.minY, minX: safe.minX, maxX: safe.maxX,
                        safeMinX: safe.minX, safeMaxX: safe.maxX
                    ).optimalPoint(between: a, and: b),
                    PortalGeometry.horizontalEdge(
                        y: safe.maxY, minX: safe.minX, maxX: safe.maxX,
                        safeMinX: safe.minX, safeMaxX: safe.maxX
                    ).optimalPoint(between: a, and: b)
                ]
                var best = candidates[0]
                var bestCost = hypot(best.x - a.x, best.y - a.y) + hypot(b.x - best.x, b.y - best.y)
                for candidate in candidates.dropFirst() {
                    let cost = hypot(candidate.x - a.x, candidate.y - a.y)
                        + hypot(b.x - candidate.x, b.y - candidate.y)
                    if cost < bestCost {
                        bestCost = cost
                        best = candidate
                    }
                }
                return best
            }
        }
    }

    private struct Portal {
        let displayA: Int
        let displayB: Int
        let geometry: PortalGeometry
    }

    // MARK: - Timing

    private static func adaptiveDuration(forDistance distance: Double) -> Double {
        guard distance > 0.0, distance.isFinite else {
            return 0.0
        }
        let fitts = minMovingDurationBase + durationLogScale * log(1.0 + distance / durationDistanceReference)
        return min(maxDurationSeconds, max(0.0, fitts))
    }

    private static func desiredArcDeflection(forDistance distance: Double) -> Double {
        guard distance > arcMinDistance else {
            return 0.0
        }
        let raw = arcSlope * (distance - arcMinDistance) * (distance / (distance + arcDistanceSoftener))
        return min(arcMaxDeflection, max(0.0, raw))
    }

    // MARK: - Validation and Basic Containment

    private static func isFinitePoint(_ point: Point2D) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    private static func isValidDisplayRect(_ rect: Rect2D) -> Bool {
        guard rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return false
        }
        guard rect.width > 0.0, rect.height > 0.0 else {
            return false
        }
        let maxX = rect.maxX
        let maxY = rect.maxY
        return maxX.isFinite && maxY.isFinite && maxX > rect.minX && maxY > rect.minY
    }

    private static func pointInRect(_ point: Point2D, _ rect: Rect2D) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX &&
        point.y >= rect.minY && point.y <= rect.maxY
    }

    private static func pointContainedInUnion(_ point: Point2D, displays: [Rect2D]) -> Bool {
        for rect in displays where pointInRect(point, rect) {
            return true
        }
        return false
    }

    private static func containingDisplayIndices(for point: Point2D, in displays: [Rect2D]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(displays.count)
        for index in displays.indices where pointInRect(point, displays[index]) {
            result.append(index)
        }
        return result
    }

    private static func shareAnyIndex(_ lhs: [Int], _ rhs: [Int]) -> Bool {
        for a in lhs {
            for b in rhs where a == b {
                return true
            }
        }
        return false
    }

    // MARK: - Single-Arc Construction

    private static func buildSingleArc(
        start: Point2D,
        target: Point2D,
        straightDistance: Double,
        shareDisplay: Bool,
        displays: [Rect2D]
    ) -> (p0: Point2D, p1: Point2D, p2: Point2D)? {
        let ux = (target.x - start.x) / straightDistance
        let uy = (target.y - start.y) / straightDistance
        let mid = Point2D(x: 0.5 * (start.x + target.x), y: 0.5 * (start.y + target.y))

        let desired = desiredArcDeflection(forDistance: straightDistance)

        // Two unit normals perpendicular to the chord.
        let nA = Point2D(x: -uy, y: ux)
        let nB = Point2D(x: uy, y: -ux)

        // Deterministic preferred side: bias gently upward (-y in CG space), or +x on vertical moves.
        let primaryNormal: Point2D
        let secondaryNormal: Point2D
        if abs(nA.y - nB.y) > 1e-9 {
            if nA.y < nB.y {
                primaryNormal = nA
                secondaryNormal = nB
            } else {
                primaryNormal = nB
                secondaryNormal = nA
            }
        } else if nA.x >= nB.x {
            primaryNormal = nA
            secondaryNormal = nB
        } else {
            primaryNormal = nB
            secondaryNormal = nA
        }

        let startClearance = clearanceToOutside(of: start, displays: displays, maxProbe: preferredEdgeMargin)
        let targetClearance = clearanceToOutside(of: target, displays: displays, maxProbe: preferredEdgeMargin)
        let endpointMinClearance = min(startClearance, targetClearance)

        let straightValid = quadraticBezierContainedInUnion(start, mid, target, displays: displays)
        let chordInteriorClearance: Double
        if straightValid {
            chordInteriorClearance = minimumInteriorClearance(
                p0: start, p1: mid, p2: target, displays: displays, maxProbe: preferredEdgeMargin
            )
        } else {
            chordInteriorClearance = -1.0
        }

        // Minimum interior clearance required for an arc to be considered edge-safe.
        let requiredInteriorClearance: Double
        if shareDisplay {
            requiredInteriorClearance = min(preferredEdgeMargin, max(0.0, chordInteriorClearance))
        } else {
            requiredInteriorClearance = min(crossDisplayClearanceTarget, max(0.0, endpointMinClearance))
        }

        struct ArcCandidate {
            let control: Point2D
            let deflection: Double
            let interiorClearance: Double
            let isPrimary: Bool
        }

        func evaluateSide(_ normal: Point2D, isPrimary: Bool) -> ArcCandidate? {
            guard desired > 0.0 else {
                return nil
            }

            func isSafe(deflection: Double) -> (ok: Bool, control: Point2D, clearance: Double) {
                let control = Point2D(
                    x: mid.x + 2.0 * deflection * normal.x,
                    y: mid.y + 2.0 * deflection * normal.y
                )
                guard isFinitePoint(control) else {
                    return (false, mid, -1.0)
                }
                guard quadraticBezierContainedInUnion(start, control, target, displays: displays) else {
                    return (false, control, -1.0)
                }
                let clearance = minimumInteriorClearance(
                    p0: start, p1: control, p2: target, displays: displays, maxProbe: preferredEdgeMargin
                )
                let ok = clearance + 1e-6 >= requiredInteriorClearance
                return (ok, control, clearance)
            }

            let fullCheck = isSafe(deflection: desired)
            if fullCheck.ok {
                return ArcCandidate(
                    control: fullCheck.control,
                    deflection: desired,
                    interiorClearance: fullCheck.clearance,
                    isPrimary: isPrimary
                )
            }

            // If straight line is outside (for example, grazing an L-corner), test if a partial arc clears it.
            if !straightValid {
                var best: ArcCandidate?
                let steps = 8
                for step in stride(from: steps, through: 1, by: -1) {
                    let frac = Double(step) / Double(steps)
                    let trial = isSafe(deflection: desired * frac)
                    if trial.ok {
                        best = ArcCandidate(
                            control: trial.control,
                            deflection: desired * frac,
                            interiorClearance: trial.clearance,
                            isPrimary: isPrimary
                        )
                        break
                    }
                }
                return best
            }

            // Straight line is valid; binary search for the largest safe deflection on this side.
            var low = 0.0
            var high = desired
            var bestControl = mid
            var bestClearance = chordInteriorClearance
            var bestDeflection = 0.0
            for _ in 0..<10 {
                let testDeflection = 0.5 * (low + high)
                let trial = isSafe(deflection: testDeflection)
                if trial.ok {
                    low = testDeflection
                    bestDeflection = testDeflection
                    bestControl = trial.control
                    bestClearance = trial.clearance
                } else {
                    high = testDeflection
                }
            }
            if bestDeflection > 1e-3 {
                return ArcCandidate(
                    control: bestControl,
                    deflection: bestDeflection,
                    interiorClearance: bestClearance,
                    isPrimary: isPrimary
                )
            }
            return nil
        }

        let primaryCandidate = evaluateSide(primaryNormal, isPrimary: true)
        let secondaryCandidate = evaluateSide(secondaryNormal, isPrimary: false)

        if let p = primaryCandidate, let s = secondaryCandidate {
            // Prefer full desired deflection; if primary hits an edge and shrinks while secondary stays full, choose secondary.
            if p.deflection + 0.5 < s.deflection {
                return (start, s.control, target)
            }
            if s.deflection + 0.5 < p.deflection {
                return (start, p.control, target)
            }
            // Both achieve full deflection: if primary hugs an edge while secondary moves clearly inward, pick secondary.
            if p.interiorClearance + 2.0 < s.interiorClearance && p.interiorClearance < preferredEdgeMargin - 0.5 {
                return (start, s.control, target)
            }
            return (start, p.control, target)
        }
        if let p = primaryCandidate {
            return (start, p.control, target)
        }
        if let s = secondaryCandidate {
            return (start, s.control, target)
        }

        // Fall back to straight segment if it is strictly valid and clears any cross-display corner safely.
        if straightValid && (shareDisplay || chordInteriorClearance + 1e-6 >= requiredInteriorClearance) {
            return (start, mid, target)
        }

        return nil
    }

    // MARK: - Multi-Display Graph and Smooth Routing

    private static func buildPortals(displays: [Rect2D]) -> [Portal] {
        var portals: [Portal] = []
        guard displays.count >= 2 else { return portals }

        for i in 0..<(displays.count - 1) {
            let a = displays[i]
            for j in (i + 1)..<displays.count {
                let b = displays[j]
                let ix0 = max(a.minX, b.minX)
                let ix1 = min(a.maxX, b.maxX)
                let iy0 = max(a.minY, b.minY)
                let iy1 = min(a.maxY, b.maxY)
                let dx = ix1 - ix0
                let dy = iy1 - iy0

                if dx >= minPortalSpan && dy >= minPortalSpan {
                    let full = Rect2D(x: ix0, y: iy0, width: dx, height: dy)
                    let insetX = min(portalInsetCap, dx * portalInsetFraction)
                    let insetY = min(portalInsetCap, dy * portalInsetFraction)
                    let safe = Rect2D(
                        x: ix0 + insetX,
                        y: iy0 + insetY,
                        width: max(0.0, dx - 2.0 * insetX),
                        height: max(0.0, dy - 2.0 * insetY)
                    )
                    portals.append(Portal(displayA: i, displayB: j, geometry: .overlapBox(full: full, safe: safe)))
                } else if abs(dx) <= seamTolerance && dy >= minPortalSpan {
                    let seamX = 0.5 * (ix0 + ix1)
                    let inset = min(portalInsetCap, dy * portalInsetFraction)
                    portals.append(
                        Portal(
                            displayA: i,
                            displayB: j,
                            geometry: .verticalEdge(
                                x: seamX,
                                minY: iy0,
                                maxY: iy1,
                                safeMinY: iy0 + inset,
                                safeMaxY: iy1 - inset
                            )
                        )
                    )
                } else if abs(dy) <= seamTolerance && dx >= minPortalSpan {
                    let seamY = 0.5 * (iy0 + iy1)
                    let inset = min(portalInsetCap, dx * portalInsetFraction)
                    portals.append(
                        Portal(
                            displayA: i,
                            displayB: j,
                            geometry: .horizontalEdge(
                                y: seamY,
                                minX: ix0,
                                maxX: ix1,
                                safeMinX: ix0 + inset,
                                safeMaxX: ix1 - inset
                            )
                        )
                    )
                }
            }
        }
        return portals
    }

    private static func areDisplaysConnected(
        from startDisplays: [Int],
        to targetDisplays: [Int],
        displayCount: Int,
        portals: [Portal]
    ) -> Bool {
        var adjacency = Array(repeating: [Int](), count: displayCount)
        for portal in portals {
            adjacency[portal.displayA].append(portal.displayB)
            adjacency[portal.displayB].append(portal.displayA)
        }
        var visited = Array(repeating: false, count: displayCount)
        var targetMask = Array(repeating: false, count: displayCount)
        for idx in targetDisplays {
            targetMask[idx] = true
        }
        var queue: [Int] = []
        queue.reserveCapacity(displayCount)
        for idx in startDisplays {
            if targetMask[idx] { return true }
            if !visited[idx] {
                visited[idx] = true
                queue.append(idx)
            }
        }
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            for next in adjacency[current] where !visited[next] {
                if targetMask[next] { return true }
                visited[next] = true
                queue.append(next)
            }
        }
        return false
    }

    private static func buildMultiDisplayRoute(
        start: Point2D,
        target: Point2D,
        startDisplays: [Int],
        targetDisplays: [Int],
        displays: [Rect2D],
        portals: [Portal]
    ) -> (segments: [CurveSegment], totalLength: Double)? {
        struct GraphNode {
            let point: Point2D
            let displayIndices: [Int]
            let portalIndex: Int?
        }

        var nodes: [GraphNode] = []
        nodes.reserveCapacity(2 + portals.count * 3)
        nodes.append(GraphNode(point: start, displayIndices: startDisplays, portalIndex: nil))
        nodes.append(GraphNode(point: target, displayIndices: targetDisplays, portalIndex: nil))

        for (portalIndex, portal) in portals.enumerated() {
            let pair = [portal.displayA, portal.displayB]
            for anchor in portal.geometry.candidateAnchors() {
                nodes.append(GraphNode(point: anchor, displayIndices: pair, portalIndex: portalIndex))
            }
        }

        let nodeCount = nodes.count
        var distances = Array(repeating: Double.infinity, count: nodeCount)
        var previous = Array(repeating: -1, count: nodeCount)
        var settled = Array(repeating: false, count: nodeCount)
        distances[0] = 0.0

        for _ in 0..<nodeCount {
            var current = -1
            var bestDist = Double.infinity
            for i in 0..<nodeCount where !settled[i] && distances[i] < bestDist {
                bestDist = distances[i]
                current = i
            }
            if current == -1 || current == 1 {
                break
            }
            settled[current] = true
            let currentNode = nodes[current]

            for next in 0..<nodeCount where !settled[next] {
                let nextNode = nodes[next]
                if currentNode.portalIndex != nil && currentNode.portalIndex == nextNode.portalIndex {
                    continue
                }
                guard shareAnyIndex(currentNode.displayIndices, nextNode.displayIndices) else {
                    continue
                }
                let step = hypot(nextNode.point.x - currentNode.point.x, nextNode.point.y - currentNode.point.y)
                let candidate = bestDist + step
                if candidate < distances[next] {
                    distances[next] = candidate
                    previous[next] = current
                }
            }
        }

        guard distances[1].isFinite, previous[1] != -1 else {
            return nil
        }

        // Reconstruct node sequence from start (0) to target (1).
        var pathNodeIndices: [Int] = []
        var cursor = 1
        while cursor != -1 {
            pathNodeIndices.append(cursor)
            cursor = previous[cursor]
        }
        pathNodeIndices.reverse()

        // Extract waypoints and corresponding portal constraints for string-pulling relaxation.
        var waypoints: [Point2D] = pathNodeIndices.map { nodes[$0].point }
        let portalIndices: [Int?] = pathNodeIndices.map { nodes[$0].portalIndex }

        if waypoints.count >= 3 {
            for _ in 0..<8 {
                for i in 1..<(waypoints.count - 1) {
                    if let pIdx = portalIndices[i] {
                        waypoints[i] = portals[pIdx].geometry.optimalPoint(
                            between: waypoints[i - 1],
                            and: waypoints[i + 1]
                        )
                    }
                }
            }
        }

        // Deduplicate coincident consecutive waypoints while preserving exact endpoints.
        var cleaned: [Point2D] = [start]
        for i in 1..<(waypoints.count - 1) {
            let candidate = waypoints[i]
            let prev = cleaned[cleaned.count - 1]
            if hypot(candidate.x - prev.x, candidate.y - prev.y) > 1e-9 &&
               hypot(target.x - candidate.x, target.y - candidate.y) > 1e-9 {
                cleaned.append(candidate)
            }
        }
        cleaned.append(target)

        // Build C1-smooth corner-filleted piecewise quadratic Bezier segments.
        let segmentTriples = buildFilletedSegments(waypoints: cleaned, displays: displays)
        guard !segmentTriples.isEmpty else {
            return nil
        }

        var segments: [CurveSegment] = []
        segments.reserveCapacity(segmentTriples.count)
        var cumulativeDistance = 0.0

        for triple in segmentTriples {
            guard isFinitePoint(triple.p0), isFinitePoint(triple.p1), isFinitePoint(triple.p2) else {
                return nil
            }
            guard quadraticBezierContainedInUnion(triple.p0, triple.p1, triple.p2, displays: displays) else {
                return nil
            }
            let length = quadraticBezierLength(triple.p0, triple.p1, triple.p2)
            guard length.isFinite else {
                return nil
            }
            if length > 1e-9 {
                segments.append(
                    CurveSegment(
                        p0: triple.p0,
                        p1: triple.p1,
                        p2: triple.p2,
                        startDistance: cumulativeDistance,
                        length: length
                    )
                )
                cumulativeDistance += length
            }
        }

        guard !segments.isEmpty, cumulativeDistance > 0.0 else {
            return nil
        }

        return (segments, cumulativeDistance)
    }

    private static func buildFilletedSegments(
        waypoints: [Point2D],
        displays: [Rect2D]
    ) -> [(p0: Point2D, p1: Point2D, p2: Point2D)] {
        guard waypoints.count >= 2 else { return [] }
        if waypoints.count == 2 {
            let a = waypoints[0]
            let b = waypoints[1]
            let mid = Point2D(x: 0.5 * (a.x + b.x), y: 0.5 * (a.y + b.y))
            return [(a, mid, b)]
        }

        let legCount = waypoints.count - 1
        var legLengths = Array(repeating: 0.0, count: legCount)
        for i in 0..<legCount {
            legLengths[i] = hypot(waypoints[i + 1].x - waypoints[i].x, waypoints[i + 1].y - waypoints[i].y)
        }

        // Compute safe fillet radius at each interior corner.
        var filletRadii = Array(repeating: 0.0, count: waypoints.count)
        for k in 1..<(waypoints.count - 1) {
            let inLen = legLengths[k - 1]
            let outLen = legLengths[k]
            let maxR = min(maxFilletRadius, 0.45 * min(inLen, outLen))
            guard maxR > 1e-3 else { continue }

            let inDirX = (waypoints[k].x - waypoints[k - 1].x) / inLen
            let inDirY = (waypoints[k].y - waypoints[k - 1].y) / inLen
            let outDirX = (waypoints[k + 1].x - waypoints[k].x) / outLen
            let outDirY = (waypoints[k + 1].y - waypoints[k].y) / outLen
            let dot = inDirX * outDirX + inDirY * outDirY
            if dot > 0.9999 {
                continue
            }

            let corner = waypoints[k]
            let cornerClearance = clearanceToOutside(of: corner, displays: displays, maxProbe: preferredEdgeMargin)
            let requiredClearance = min(crossDisplayClearanceTarget, max(0.0, cornerClearance * 0.5))

            func fits(radius: Double) -> Bool {
                let entry = Point2D(x: corner.x - inDirX * radius, y: corner.y - inDirY * radius)
                let exit = Point2D(x: corner.x + outDirX * radius, y: corner.y + outDirY * radius)
                guard quadraticBezierContainedInUnion(entry, corner, exit, displays: displays) else {
                    return false
                }
                let midClearance = clearanceToOutside(
                    of: evaluateQuadratic(entry, corner, exit, s: 0.5),
                    displays: displays,
                    maxProbe: preferredEdgeMargin
                )
                return midClearance + 1e-6 >= requiredClearance
            }

            if fits(radius: maxR) {
                filletRadii[k] = maxR
            } else {
                var low = 0.0
                var high = maxR
                var best = 0.0
                for _ in 0..<10 {
                    let midR = 0.5 * (low + high)
                    if fits(radius: midR) {
                        low = midR
                        best = midR
                    } else {
                        high = midR
                    }
                }
                filletRadii[k] = best
            }
        }

        var result: [(p0: Point2D, p1: Point2D, p2: Point2D)] = []
        result.reserveCapacity(waypoints.count * 2)
        var currentPoint = waypoints[0]

        for k in 1..<(waypoints.count - 1) {
            let corner = waypoints[k]
            let radius = filletRadii[k]
            if radius > 1e-4 {
                let inLen = legLengths[k - 1]
                let outLen = legLengths[k]
                let inDirX = (corner.x - waypoints[k - 1].x) / inLen
                let inDirY = (corner.y - waypoints[k - 1].y) / inLen
                let outDirX = (waypoints[k + 1].x - corner.x) / outLen
                let outDirY = (waypoints[k + 1].y - corner.y) / outLen

                let entry = Point2D(x: corner.x - inDirX * radius, y: corner.y - inDirY * radius)
                let exit = Point2D(x: corner.x + outDirX * radius, y: corner.y + outDirY * radius)

                if hypot(entry.x - currentPoint.x, entry.y - currentPoint.y) > 1e-7 {
                    let legMid = Point2D(x: 0.5 * (currentPoint.x + entry.x), y: 0.5 * (currentPoint.y + entry.y))
                    result.append((currentPoint, legMid, entry))
                }
                result.append((entry, corner, exit))
                currentPoint = exit
            } else {
                if hypot(corner.x - currentPoint.x, corner.y - currentPoint.y) > 1e-7 {
                    let legMid = Point2D(x: 0.5 * (currentPoint.x + corner.x), y: 0.5 * (currentPoint.y + corner.y))
                    result.append((currentPoint, legMid, corner))
                }
                currentPoint = corner
            }
        }

        let end = waypoints[waypoints.count - 1]
        if hypot(end.x - currentPoint.x, end.y - currentPoint.y) > 1e-7 {
            let legMid = Point2D(x: 0.5 * (currentPoint.x + end.x), y: 0.5 * (currentPoint.y + end.y))
            result.append((currentPoint, legMid, end))
        }

        return result
    }

    // MARK: - Exact Geometry Primitives

    @inline(__always)
    private static func safeLerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        let value = a + (b - a) * t
        if a <= b {
            return min(max(value, a), b)
        } else {
            return min(max(value, b), a)
        }
    }

    @inline(__always)
    private static func evaluateQuadratic(
        _ p0: Point2D,
        _ p1: Point2D,
        _ p2: Point2D,
        s: Double
    ) -> Point2D {
        let q0x = safeLerp(p0.x, p1.x, s)
        let q1x = safeLerp(p1.x, p2.x, s)
        let x = safeLerp(q0x, q1x, s)

        let q0y = safeLerp(p0.y, p1.y, s)
        let q1y = safeLerp(p1.y, p2.y, s)
        let y = safeLerp(q0y, q1y, s)
        return Point2D(x: x, y: y)
    }

    /// 8-point Gauss-Legendre quadrature for quadratic Bezier arc length on [0, 1].
    private static func quadraticBezierLength(_ p0: Point2D, _ p1: Point2D, _ p2: Point2D) -> Double {
        // Nodes and weights mapped from [-1, 1] to [0, 1].
        let nodes: (Double, Double, Double, Double, Double, Double, Double, Double) = (
            0.019855071751231884, 0.10166676129318663,
            0.2372337950418355,   0.4082826787521751,
            0.5917173212478249,   0.7627662049581645,
            0.8983332387068134,   0.9801449282487681
        )
        let weights: (Double, Double, Double, Double, Double, Double, Double, Double) = (
            0.05061426814518813, 0.11119051722668723,
            0.15685332293894364, 0.181341891689181,
            0.181341891689181,   0.15685332293894364,
            0.11119051722668723, 0.05061426814518813
        )

        let ax = 2.0 * (p1.x - p0.x)
        let ay = 2.0 * (p1.y - p0.y)
        let bx = 2.0 * (p2.x - 2.0 * p1.x + p0.x)
        let by = 2.0 * (p2.y - 2.0 * p1.y + p0.y)

        @inline(__always)
        func speed(at s: Double) -> Double {
            hypot(ax + bx * s, ay + by * s)
        }

        return weights.0 * speed(at: nodes.0)
            + weights.1 * speed(at: nodes.1)
            + weights.2 * speed(at: nodes.2)
            + weights.3 * speed(at: nodes.3)
            + weights.4 * speed(at: nodes.4)
            + weights.5 * speed(at: nodes.5)
            + weights.6 * speed(at: nodes.6)
            + weights.7 * speed(at: nodes.7)
    }

    private static func quadraticBezierExactBounds(
        _ p0: Point2D,
        _ p1: Point2D,
        _ p2: Point2D
    ) -> Rect2D {
        var minX = min(p0.x, p2.x)
        var maxX = max(p0.x, p2.x)
        let denomX = p0.x - 2.0 * p1.x + p2.x
        if abs(denomX) > 1e-12 {
            let tx = (p0.x - p1.x) / denomX
            if tx > 0.0 && tx < 1.0 {
                let x = evaluateQuadratic(p0, p1, p2, s: tx).x
                minX = min(minX, x)
                maxX = max(maxX, x)
            }
        }

        var minY = min(p0.y, p2.y)
        var maxY = max(p0.y, p2.y)
        let denomY = p0.y - 2.0 * p1.y + p2.y
        if abs(denomY) > 1e-12 {
            let ty = (p0.y - p1.y) / denomY
            if ty > 0.0 && ty < 1.0 {
                let y = evaluateQuadratic(p0, p1, p2, s: ty).y
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }

        return Rect2D(x: minX, y: minY, width: max(0.0, maxX - minX), height: max(0.0, maxY - minY))
    }

    private static func quadraticBezierContainedInUnion(
        _ p0: Point2D,
        _ p1: Point2D,
        _ p2: Point2D,
        displays: [Rect2D],
        depth: Int = 0
    ) -> Bool {
        let bounds = quadraticBezierExactBounds(p0, p1, p2)
        if rectContainedInUnion(bounds, displays: displays) {
            return true
        }

        let mid = evaluateQuadratic(p0, p1, p2, s: 0.5)
        if !pointContainedInUnion(mid, displays: displays) {
            return false
        }

        if depth >= 10 {
            return false
        }

        let m01 = Point2D(x: 0.5 * (p0.x + p1.x), y: 0.5 * (p0.y + p1.y))
        let m12 = Point2D(x: 0.5 * (p1.x + p2.x), y: 0.5 * (p1.y + p2.y))
        let m012 = Point2D(x: 0.5 * (m01.x + m12.x), y: 0.5 * (m01.y + m12.y))

        return quadraticBezierContainedInUnion(p0, m01, m012, displays: displays, depth: depth + 1)
            && quadraticBezierContainedInUnion(m012, m12, p2, displays: displays, depth: depth + 1)
    }

    /// Exact test whether axis-aligned rectangle `query` is completely covered by the union of `displays`.
    private static func rectContainedInUnion(_ query: Rect2D, displays: [Rect2D]) -> Bool {
        let eps = containmentEpsilon
        for rect in displays {
            if query.minX >= rect.minX - eps && query.maxX <= rect.maxX + eps &&
               query.minY >= rect.minY - eps && query.maxY <= rect.maxY + eps {
                return true
            }
        }

        if query.width <= eps && query.height <= eps {
            return false
        }

        if query.width <= eps {
            return verticalSpanCovered(
                x: query.minX,
                minY: query.minY,
                maxY: query.maxY,
                displays: displays,
                eps: eps
            )
        }

        var xs: [Double] = [query.minX, query.maxX]
        xs.reserveCapacity(displays.count * 2 + 2)
        for rect in displays {
            if rect.maxX <= query.minX - eps || rect.minX >= query.maxX + eps ||
               rect.maxY <= query.minY - eps || rect.minY >= query.maxY + eps {
                continue
            }
            if rect.minX > query.minX + eps && rect.minX < query.maxX - eps {
                xs.append(rect.minX)
            }
            if rect.maxX > query.minX + eps && rect.maxX < query.maxX - eps {
                xs.append(rect.maxX)
            }
        }
        xs.sort()

        var yIntervals: [(Double, Double)] = []
        yIntervals.reserveCapacity(displays.count)

        for i in 0..<(xs.count - 1) {
            let x0 = xs[i]
            let x1 = xs[i + 1]
            if x1 - x0 <= eps { continue }
            let midX = 0.5 * (x0 + x1)
            yIntervals.removeAll(keepingCapacity: true)
            for rect in displays {
                if midX >= rect.minX - eps && midX <= rect.maxX + eps &&
                   rect.maxY >= query.minY - eps && rect.minY <= query.maxY + eps {
                    let lo = max(query.minY, rect.minY)
                    let hi = min(query.maxY, rect.maxY)
                    if hi >= lo - eps {
                        yIntervals.append((lo, hi))
                    }
                }
            }
            if !intervalsCover(yIntervals, minVal: query.minY, maxVal: query.maxY, eps: eps) {
                return false
            }
        }
        return true
    }

    private static func verticalSpanCovered(
        x: Double,
        minY: Double,
        maxY: Double,
        displays: [Rect2D],
        eps: Double
    ) -> Bool {
        var intervals: [(Double, Double)] = []
        intervals.reserveCapacity(displays.count)
        for rect in displays {
            if x >= rect.minX - eps && x <= rect.maxX + eps &&
               rect.maxY >= minY - eps && rect.minY <= maxY + eps {
                let lo = max(minY, rect.minY)
                let hi = min(maxY, rect.maxY)
                if hi >= lo - eps {
                    intervals.append((lo, hi))
                }
            }
        }
        return intervalsCover(intervals, minVal: minY, maxVal: maxY, eps: eps)
    }

    private static func intervalsCover(
        _ rawIntervals: [(Double, Double)],
        minVal: Double,
        maxVal: Double,
        eps: Double
    ) -> Bool {
        guard !rawIntervals.isEmpty else { return false }
        let sorted = rawIntervals.sorted { $0.0 < $1.0 }
        if sorted[0].0 > minVal + eps {
            return false
        }
        var covered = minVal
        for (lo, hi) in sorted {
            if lo > covered + eps {
                return false
            }
            if hi > covered {
                covered = hi
            }
        }
        return covered >= maxVal - eps
    }

    private static func clearanceToOutside(
        of point: Point2D,
        displays: [Rect2D],
        maxProbe: Double
    ) -> Double {
        guard pointContainedInUnion(point, displays: displays) else {
            return -1.0
        }
        let maxBox = Rect2D(
            x: point.x - maxProbe,
            y: point.y - maxProbe,
            width: 2.0 * maxProbe,
            height: 2.0 * maxProbe
        )
        if rectContainedInUnion(maxBox, displays: displays) {
            return maxProbe
        }
        var low = 0.0
        var high = maxProbe
        for _ in 0..<10 {
            let mid = 0.5 * (low + high)
            let box = Rect2D(
                x: point.x - mid,
                y: point.y - mid,
                width: 2.0 * mid,
                height: 2.0 * mid
            )
            if rectContainedInUnion(box, displays: displays) {
                low = mid
            } else {
                high = mid
            }
        }
        return low
    }

    private static func minimumInteriorClearance(
        p0: Point2D,
        p1: Point2D,
        p2: Point2D,
        displays: [Rect2D],
        maxProbe: Double
    ) -> Double {
        var minClearance = maxProbe
        for step in 1...9 {
            let s = Double(step) * 0.1
            let pt = evaluateQuadratic(p0, p1, p2, s: s)
            let c = clearanceToOutside(of: pt, displays: displays, maxProbe: minClearance)
            if c < minClearance {
                minClearance = c
                if minClearance <= 0.0 {
                    return minClearance
                }
            }
        }
        return minClearance
    }

    /// Liang-Barsky segment clipping against an axis-aligned rectangle.
    private static func clipSegment(_ a: Point2D, _ b: Point2D, to rect: Rect2D) -> (Double, Double)? {
        let dx = b.x - a.x
        let dy = b.y - a.y
        var t0 = 0.0
        var t1 = 1.0

        func clip(p: Double, q: Double) -> Bool {
            if abs(p) <= 1e-12 {
                return q >= -1e-12
            }
            let r = q / p
            if p < 0.0 {
                if r > t1 { return false }
                if r > t0 { t0 = r }
            } else {
                if r < t0 { return false }
                if r < t1 { t1 = r }
            }
            return true
        }

        guard clip(p: -dx, q: a.x - rect.minX),
              clip(p: dx, q: rect.maxX - a.x),
              clip(p: -dy, q: a.y - rect.minY),
              clip(p: dy, q: rect.maxY - a.y) else {
            return nil
        }
        return (t0, t1)
    }
}
