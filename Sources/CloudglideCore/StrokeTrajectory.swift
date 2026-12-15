import Foundation

/// Smooths coarse model-planned canvas waypoints into natural, C1-continuous hand-drawn
/// pointer trajectories using a centripetal Catmull-Rom spline (alpha = 0.5, guaranteed
/// free of cusps and self-intersections).
public enum StrokeTrajectory {
    /// Resamples raw waypoints in display point space into evenly spaced pointer samples
    /// suitable for 120-180 Hz CoreGraphics `.leftMouseDragged` canvas input.
    public static func resample(
        points rawPoints: [Point2D],
        spacing: Double = 5.5,
        maxSamples: Int = 240,
        bounds: Rect2D? = nil
    ) -> [Point2D] {
        guard !rawPoints.isEmpty else { return [] }

        let safeSpacing = max(1.5, spacing)
        let safeMax = max(2, maxSamples)

        // Single-point or micro-stroke: emit a tiny 2 pt micro-drag so canvases like tldraw
        // and Excalidraw register a crisp visible dot instead of dropping a zero-length stroke.
        if rawPoints.count == 1 {
            let p = clamp(rawPoints[0], to: bounds)
            let p2 = clamp(Point2D(x: p.x + 1.8, y: p.y + 0.8), to: bounds)
            return [p, p2]
        }

        // Deduplicate near-identical consecutive points while keeping the final endpoint intact.
        var cleaned: [Point2D] = [rawPoints[0]]
        for i in 1..<rawPoints.count {
            let prev = cleaned[cleaned.count - 1]
            let cur = rawPoints[i]
            let isLast = (i == rawPoints.count - 1)
            let dist = hypot(cur.x - prev.x, cur.y - prev.y)
            if dist >= 1.2 || (isLast && dist >= 0.25) {
                cleaned.append(cur)
            }
        }

        if cleaned.count == 1 {
            let p = clamp(cleaned[0], to: bounds)
            let p2 = clamp(Point2D(x: p.x + 1.8, y: p.y + 0.8), to: bounds)
            return [p, p2]
        }

        if cleaned.count == 2 {
            return subdivideLine(from: cleaned[0], to: cleaned[1], spacing: safeSpacing, maxSamples: safeMax, bounds: bounds)
        }

        // Detect closed loops (circles, ovals, hearts, boxes) so closure is C1-smooth without a kink.
        let closingDist = hypot(cleaned.last!.x - cleaned.first!.x, cleaned.last!.y - cleaned.first!.y)
        let isClosed = cleaned.count >= 4 && closingDist <= 10.0

        var work = cleaned
        if isClosed && closingDist > 0.1 {
            // Snap closure cleanly to the exact starting point.
            work[work.count - 1] = work[0]
        }

        // Estimate total chord length so we never exceed `safeMax` samples on long drawings.
        var totalLength = 0.0
        for i in 0..<(work.count - 1) {
            totalLength += hypot(work[i + 1].x - work[i].x, work[i + 1].y - work[i].y)
        }
        let effectiveSpacing = max(safeSpacing, totalLength / Double(max(1, safeMax - 1)))

        var output: [Point2D] = []
        output.reserveCapacity(min(safeMax, Int(totalLength / effectiveSpacing) + work.count))
        output.append(clamp(work[0], to: bounds))

        let segmentCount = work.count - 1
        for i in 0..<segmentCount {
            let p1 = work[i]
            let p2 = work[i + 1]
            let p0: Point2D
            let p3: Point2D

            if isClosed {
                // Periodic neighbors around the ring (work[0] == work[segmentCount]).
                p0 = (i == 0) ? work[segmentCount - 1] : work[i - 1]
                p3 = (i + 1 == segmentCount) ? work[1] : work[i + 2]
            } else {
                p0 = (i == 0)
                    ? Point2D(x: 2 * p1.x - p2.x, y: 2 * p1.y - p2.y)
                    : work[i - 1]
                p3 = (i + 1 == segmentCount)
                    ? Point2D(x: 2 * p2.x - p1.x, y: 2 * p2.y - p1.y)
                    : work[i + 2]
            }

            let segLen = hypot(p2.x - p1.x, p2.y - p1.y)
            let steps = max(1, Int(ceil(segLen / effectiveSpacing)))
            for s in 1...steps {
                let u = Double(s) / Double(steps)
                let pt = centripetalCatmullRom(p0: p0, p1: p1, p2: p2, p3: p3, u: u)
                let clamped = clamp(pt, to: bounds)
                if let last = output.last, hypot(clamped.x - last.x, clamped.y - last.y) < 0.35, !(i == segmentCount - 1 && s == steps) {
                    continue
                }
                output.append(clamped)
            }
        }

        // Guarantee exact final vertex (closed or open).
        let finalClamped = clamp(work[work.count - 1], to: bounds)
        if let last = output.last, hypot(finalClamped.x - last.x, finalClamped.y - last.y) > 0.25 {
            output.append(finalClamped)
        }
        return output
    }

    private static func subdivideLine(
        from start: Point2D,
        to end: Point2D,
        spacing: Double,
        maxSamples: Int,
        bounds: Rect2D?
    ) -> [Point2D] {
        let len = hypot(end.x - start.x, end.y - start.y)
        if len < 1.5 {
            let p = clamp(start, to: bounds)
            let p2 = clamp(Point2D(x: p.x + 1.8, y: p.y + 0.8), to: bounds)
            return [p, p2]
        }
        let steps = min(maxSamples - 1, max(2, Int(ceil(len / spacing))))
        var out: [Point2D] = []
        out.reserveCapacity(steps + 1)
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            out.append(clamp(Point2D(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), to: bounds))
        }
        return out
    }

    /// Evaluates a centripetal Catmull-Rom spline (alpha = 0.5) on segment [p1, p2] for u in [0, 1].
    private static func centripetalCatmullRom(
        p0: Point2D,
        p1: Point2D,
        p2: Point2D,
        p3: Point2D,
        u: Double
    ) -> Point2D {
        func knot(_ ti: Double, _ a: Point2D, _ b: Point2D) -> Double {
            let d = hypot(b.x - a.x, b.y - a.y)
            return ti + max(1e-4, sqrt(d))
        }
        let t0 = 0.0
        let t1 = knot(t0, p0, p1)
        let t2 = knot(t1, p1, p2)
        let t3 = knot(t2, p2, p3)
        let t = t1 + (t2 - t1) * u

        func lerp(_ a: Point2D, _ b: Point2D, _ ta: Double, _ tb: Double) -> Point2D {
            let denom = tb - ta
            guard abs(denom) > 1e-6 else { return a }
            let w1 = (tb - t) / denom
            let w2 = (t - ta) / denom
            return Point2D(x: a.x * w1 + b.x * w2, y: a.y * w1 + b.y * w2)
        }

        let a1 = lerp(p0, p1, t0, t1)
        let a2 = lerp(p1, p2, t1, t2)
        let a3 = lerp(p2, p3, t2, t3)
        let b1 = lerp(a1, a2, t0, t2)
        let b2 = lerp(a2, a3, t1, t3)
        return lerp(b1, b2, t1, t2)
    }

    private static func clamp(_ pt: Point2D, to bounds: Rect2D?) -> Point2D {
        guard let b = bounds else { return pt }
        let minX = b.x + 1
        let maxX = max(minX, b.x + b.width - 1)
        let minY = b.y + 1
        let maxY = max(minY, b.y + b.height - 1)
        return Point2D(
            x: min(maxX, max(minX, pt.x)),
            y: min(maxY, max(minY, pt.y))
        )
    }
}
