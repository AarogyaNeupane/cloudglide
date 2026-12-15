import AppKit
import QuartzCore
import SwiftUI
import CloudglideCore

/// A stroke lives on the display it describes. Core Animation reveals the ink
/// and carries the pencil along the same path, without redrawing the desktop.
@MainActor
final class SpatialInk {
    private unowned let host: NSView
    private var drawings: [CALayer] = []
    private var labels: [(text: String, target: CGRect, color: NSColor, callout: Bool, delay: Double)] = []
    private var renderedLabelCount: Int = 0
    private var epoch: CFTimeInterval = 0
    private(set) var drawingDuration: Double = 0
    var remainingDrawingDuration: Double { max(0, (epoch + drawingDuration) - CACurrentMediaTime()) }
    private var captions: [AnswerCard] = []
    private var answer: AnswerCard?
    private var dismissingAnswers: [AnswerCard] = []
    private var answerTimeout: Task<Void, Never>?
    private var targets: [CGRect] = []
    private(set) var activity: NSView?
    var onBecameIdle: (() -> Void)?
    var hasDrawing: Bool { !targets.isEmpty }
    var hasActiveVisuals: Bool {
        hasDrawing || answer != nil || !captions.isEmpty || activity != nil || !dismissingAnswers.isEmpty
    }
    private var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var safe: CGRect { host.bounds.insetBy(dx: 3, dy: 3) }
    private var cardArea: CGRect {
        guard let window = host.window, let screen = window.screen else { return safe }
        let visible = window.convertFromScreen(screen.visibleFrame)
        return host.bounds.intersection(visible).insetBy(dx: 12, dy: 12)
    }

    init(host: NSView) { self.host = host }

    func clearDrawing() {
        for drawing in drawings {
            drawing.removeAllAnimations()
            drawing.removeFromSuperlayer()
        }
        drawings.removeAll()
        clearCaptions()
        targets.removeAll()
        labels.removeAll()
        renderedLabelCount = 0
        drawingDuration = 0
        epoch = CACurrentMediaTime()
    }

    private func clearCaptions() {
        captions.forEach { $0.removeImmediately() }
        captions.removeAll()
    }

    func clearAnswers() {
        answerTimeout?.cancel()
        answerTimeout = nil
        answer?.removeImmediately()
        answer = nil
        // Forget outgoing cards first so cancelled fades can't notify during a display change.
        let outgoing = dismissingAnswers
        dismissingAnswers.removeAll()
        outgoing.forEach { $0.removeImmediately() }
    }

    private func dismissAnswer(_ card: AnswerCard) {
        dismissingAnswers.append(card)
        card.dismiss { [weak self, weak card] in
            guard let self, let index = dismissingAnswers.firstIndex(where: { $0 === card }) else { return }
            dismissingAnswers.remove(at: index)
            if !hasActiveVisuals { onBecameIdle?() }
        }
    }

    @discardableResult
    func write(_ text: String, fallback point: CGPoint) -> Double {
        answerTimeout?.cancel()
        let previous = answer
        answer = nil
        clearCaptions()
        showActivity(nil, at: .zero)
        let card = AnswerCard(text: text, width: min(354, cardArea.width), height: cardArea.height)
        let target = targets.last ?? CGRect(origin: point, size: .zero)
        card.setFrameOrigin(position(card.frame.size, outside: target, gap: hasDrawing ? 17 : 30))
        host.addSubview(card)
        answer = card
        // With Reduce Motion, dismiss completes synchronously. Register the new answer first.
        if let previous { dismissAnswer(previous) }
        card.present(reduced: reduced)
        let seconds = Self.readingDuration(for: text)
        answerTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(35)) } catch { return }
            guard let self, !Task.isCancelled, let answer = self.answer else { return }
            answerTimeout = nil
            self.answer = nil
            dismissAnswer(answer)
        }
        return seconds
    }

    /// Balanced reading-speed lifetime for speech/answer cards:
    /// snappy for short confirmations (~3.8s), comfortable for explanations (~6-14s), capped at 18s.
    static func readingDuration(for text: String) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = trimmed.count
        let words = trimmed.split(whereSeparator: \.isWhitespace).count
        if chars <= 28 && words <= 4 {
            return 3.8
        }
        // ~14 chars/sec + 2.4s visual orienting time, smoothly bounded to 5.0...18.0s
        let estimated = 2.4 + Double(chars) / 14.0
        return min(18.0, max(5.0, estimated))
    }

    func showActivity(_ label: String?, at target: CGPoint) {
        activity?.layer?.removeAllAnimations()
        activity?.removeFromSuperview()
        activity = nil
        guard answer == nil, let text = label?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        let card = AnswerCard(text: text, width: min(248, cardArea.width), height: min(76, cardArea.height), compact: true)
        card.setFrameOrigin(position(card.frame.size, outside: CGRect(origin: target, size: .zero), gap: 28))
        host.addSubview(card)
        activity = card
        card.present(reduced: reduced)
    }

    // Resolve the placement once at the destination. Include the island's
    // actual frame, which changes with the Dock, display and composer state.
    private func position(_ size: CGSize, outside target: CGRect, gap: CGFloat) -> CGPoint {
        let area = cardArea
        let island = NSApp.windows.compactMap { $0 as? FloatingIslandPanel }
            .first(where: { $0.isVisible }).flatMap { host.window?.convertFromScreen($0.frame) }
        let cards = captions.map(\.frame) + [activity?.frame, answer?.frame].compactMap { $0 }
        // Bound exclusion geometry when many freehand strokes are active so placement stays <0.1 ms on MainActor.
        let targetBoxes: [CGRect]
        if targets.count > 16 {
            let union = targets.reduce(CGRect.null) { $0.union($1) }
            targetBoxes = union.isNull ? [] : [union]
        } else {
            targetBoxes = targets
        }
        let exclusions = (cards + targetBoxes).map { $0.insetBy(dx: -9, dy: -9) }
            + [target.insetBy(dx: -gap + 1, dy: -gap + 1)]
        func around(_ box: CGRect, margin: CGFloat) -> [CGPoint] {
            [
                CGPoint(x: box.maxX + margin, y: target.midY - size.height / 2),
                CGPoint(x: box.minX - size.width - margin, y: target.midY - size.height / 2),
                CGPoint(x: target.midX - size.width / 2, y: box.maxY + margin),
                CGPoint(x: target.midX - size.width / 2, y: box.minY - size.height - margin)
            ]
        }
        var best = area.origin
        var minimum = CGFloat.infinity
        func evaluate(_ origin: CGPoint) -> CGPoint? {
            let candidate = CGRect(x: max(area.minX, min(origin.x, area.maxX - size.width)),
                                   y: max(area.minY, min(origin.y, area.maxY - size.height)),
                                   width: size.width, height: size.height)
            var penalty: CGFloat = 0
            if let island, candidate.intersects(island.insetBy(dx: -8, dy: -8)) { penalty += 1e9 }
            for box in exclusions where candidate.intersects(box) {
                let overlap = candidate.intersection(box)
                penalty += 1000 + overlap.width * overlap.height
            }
            if penalty == 0 { return candidate.origin }
            if penalty < minimum { best = candidate.origin; minimum = penalty }
            return nil
        }

        // Fast path: evaluate direct cardinal candidates around target, island, and nearby boxes first.
        var direct = around(target, margin: gap)
        if let island { direct += around(island, margin: 12) }
        for box in cards + targetBoxes { direct += around(box, margin: 12) }
        for origin in direct {
            if let perfect = evaluate(origin) { return perfect }
        }

        // Fallback corner grid (bounded to <= 12 x 12 axes so MainActor never stutters).
        let xs = Array(Set(direct.map(\.x) + [area.minX, area.maxX - size.width])).sorted().prefix(12)
        let ys = Array(Set(direct.map(\.y) + [area.minY, area.maxY - size.height])).sorted().prefix(12)
        for x in xs {
            for y in ys {
                if let perfect = evaluate(CGPoint(x: x, y: y)) { return perfect }
            }
        }
        return best
    }

    private static func color(_ hex: String) -> NSColor {
        let hex = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = hex.dropFirst()
        guard hex.first == "#",
              digits.count == 6 || digits.count == 8, digits.allSatisfy(\.isHexDigit),
              let value = UInt32(digits, radix: 16) else {
            return NSColor(srgbRed: 247/255, green: 217/255, blue: 110/255, alpha: 1)
        }
        let rgba = digits.count == 6 ? (value << 8) | 0xff : value
        func channel(_ shift: Int) -> CGFloat { CGFloat((rgba >> shift) & 255) / 255 }
        return NSColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(safe.maxX, max(safe.minX, point.x)), y: min(safe.maxY, max(safe.minY, point.y)))
    }

    private func fit(_ rect: CGRect) -> CGRect {
        let width = min(safe.width, max(16, rect.width))
        let height = min(safe.height, max(16, rect.height))
        return CGRect(x: min(safe.maxX - width, max(safe.minX, rect.midX - width / 2)),
                      y: min(safe.maxY - height, max(safe.minY, rect.midY - height / 2)),
                      width: width, height: height)
    }

    func draw(_ item: ScreenAnnotation, rect: CGRect?, point: CGPoint?, end: CGPoint?, points: [CGPoint], strokes: [[CGPoint]] = []) {
        guard safe.width > 0, safe.height > 0 else { return }
        let ink = Self.color(item.colorHex)
        let point = point.map { clamp($0) }
        let rect = rect.flatMap { $0.midX.isFinite && $0.midY.isFinite ? $0.standardized : nil }
        let box = rect ?? point.map { CGRect(x: $0.x - 29, y: $0.y - 22, width: 58, height: 44) }
        let target: CGRect
        switch item.kind {
        case .highlightBox, .targetRing:
            guard let box else { return }
            let ring = item.kind == .targetRing
            target = fit(box.insetBy(dx: ring ? -7 : -5, dy: -6))
            let path = ring ? Self.loop(target) : Self.frame(target)
            trace(path, ink: ink, duration: min(0.78, 0.34 + (target.width + target.height) / 950))
        case .underline:
            let start: CGPoint
            let finish: CGPoint
            if let rect {
                start = clamp(CGPoint(x: rect.minX - 2, y: rect.minY - 3))
                finish = clamp(CGPoint(x: rect.maxX + 2, y: rect.minY - 3))
            } else if let point, let end {
                start = point
                finish = clamp(end)
            } else { return }
            let dx = finish.x - start.x, dy = finish.y - start.y
            let length = hypot(dx, dy)
            guard length > 0 else { return }
            let bend = min(3, length * 0.035) / length
            let path = CGMutablePath()
            path.move(to: start)
            path.addQuadCurve(to: finish, control: clamp(CGPoint(x: start.x + dx * 0.48 - dy * bend,
                                                                 y: start.y + dy * 0.48 + dx * bend)))
            target = path.boundingBoxOfPath.union(rect ?? .null)
            trace(path, ink: ink, duration: min(0.55, 0.18 + length / 1050))
        case .freehand:
            let rawStrokes: [[CGPoint]] = !strokes.isEmpty ? strokes : (points.isEmpty ? [] : [points])
            var unionBox: CGRect = .null
            for raw in rawStrokes {
                let vertices = raw.filter { $0.x.isFinite && $0.y.isFinite }.map { clamp($0) }
                guard vertices.count > 1 else { continue }
                let path = CGMutablePath()
                path.move(to: vertices[0])
                var length: CGFloat = 0
                for i in 1..<vertices.count {
                    let a = vertices[max(0, i - 2)], b = vertices[i - 1]
                    let c = vertices[i], d = vertices[min(vertices.count - 1, i + 1)]
                    length += hypot(c.x - b.x, c.y - b.y)
                    let first = clamp(CGPoint(x: b.x + (c.x - a.x) / 6, y: b.y + (c.y - a.y) / 6))
                    let last = clamp(CGPoint(x: c.x - (d.x - b.x) / 6, y: c.y - (d.y - b.y) / 6))
                    path.addCurve(to: c, control1: first, control2: last)
                }
                guard length > 0 else { continue }
                unionBox = unionBox.isNull ? path.boundingBoxOfPath : unionBox.union(path.boundingBoxOfPath)
                trace(path, ink: ink, duration: min(0.95, 0.14 + length / 950))
            }
            guard !unionBox.isNull else { return }
            target = unionBox
        case .arrow:
            guard var start = point, let end = end.map({ clamp($0) }) else { return }
            // Very short or fully clipped arrows still need a legible head.
            if hypot(end.x - start.x, end.y - start.y) < 18 {
                start = clamp(CGPoint(x: end.x + (end.x > safe.midX ? -48 : 48),
                                      y: end.y + (end.y > safe.midY ? -28 : 28)))
            }
            let dx = end.x - start.x, dy = end.y - start.y
            let length = max(hypot(dx, dy), 1)
            let bend = min(30, length * 0.14)
            let control = clamp(CGPoint(x: start.x + dx * 0.48 - dy / length * bend,
                                        y: start.y + dy * 0.48 + dx / length * bend))
            let shaft = CGMutablePath()
            shaft.move(to: start)
            shaft.addQuadCurve(to: end, control: control)
            let angle = atan2(end.y - control.y, end.x - control.x)
            let wing = min(18, max(8, length * 0.27))
            let head = CGMutablePath()
            func feather(_ side: CGFloat, _ distance: CGFloat) -> CGPoint {
                clamp(CGPoint(x: end.x - distance * cos(angle + side),
                              y: end.y - distance * sin(angle + side)))
            }
            head.move(to: feather(-0.5, wing))
            head.addQuadCurve(to: end, control: feather(-0.4, wing * 0.5))
            head.addQuadCurve(to: feather(0.46, wing * 0.94), control: feather(0.38, wing * 0.49))
            target = shaft.boundingBoxOfPath.union(head.boundingBoxOfPath)
            trace(shaft, ink: ink, duration: min(0.6, 0.2 + length / 1100))
            trace(head, ink: ink, duration: 0.15)
        case .callout:
            guard let at = point ?? rect.map({ clamp(CGPoint(x: $0.midX, y: $0.midY)) }),
                  item.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return }
            target = rect ?? CGRect(origin: at, size: .zero)
        }
        targets.append(target)
        if let text = item.label?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            labels.append((text, target, ink, item.kind == .callout, drawingDuration))
        }
    }

    func finishDrawing() {
        guard let target = targets.last else { return }
        showActivity(nil, at: .zero)
        if let answer {
            self.answer = nil
            answer.setFrameOrigin(position(answer.frame.size, outside: target, gap: 17))
            self.answer = answer
            return
        }
        var seen = Set<String>(captions.compactMap { _ in nil })
        if renderedLabelCount < labels.count {
            let pending = labels[renderedLabelCount...]
            renderedLabelCount = labels.count
            for label in pending where label.callout || targets.count > 1 {
                guard seen.insert(label.text).inserted else { continue }
                let card = AnswerCard(text: label.text, width: min(242, cardArea.width),
                                      height: min(140, cardArea.height), compact: true, accent: label.color)
                card.setFrameOrigin(position(card.frame.size, outside: label.target, gap: 14))
                host.addSubview(card)
                captions.append(card)
                card.present(reduced: reduced, delay: label.delay)
            }
        }
    }

    // A loose contour with independent corner radii and a short closing overlap.
    private static func frame(_ box: CGRect) -> CGMutablePath {
        let path = CGMutablePath()
        let w = box.width, h = box.height
        let r = min(21, w * 0.24, h * 0.38)
        let drift = min(2.5, r * 0.16)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: box.minX + x, y: box.minY + y) }
        path.move(to: p(w * 0.37, h - drift))
        path.addQuadCurve(to: p(r, h - drift), control: p(w * 0.22, h))
        path.addCurve(to: p(drift, h - r), control1: p(r * 0.28, h - drift), control2: p(drift, h - r * 0.32))
        path.addQuadCurve(to: p(drift, r), control: p(drift * 0.48, h * 0.42))
        path.addQuadCurve(to: p(r, drift), control: p(drift, 0))
        path.addCurve(to: p(w - r, drift), control1: p(w * 0.42, 0), control2: p(w * 0.64, drift * 2))
        path.addQuadCurve(to: p(w - drift, r), control: p(w - drift, drift))
        path.addQuadCurve(to: p(w - drift, h - r), control: p(w - drift * 0.35, h * 0.57))
        path.addQuadCurve(to: p(w - r, h - drift), control: p(w - drift, h - drift))
        path.addCurve(to: p(w * 0.29, h - drift * 1.6), control1: p(w * 0.62, h),
                      control2: p(w * 0.48, h - drift * 0.5))
        return path
    }

    /// Unequal quadrants, a shallow tilt and a short overrun give the closing
    /// line the same direction as the writer's hand. No frame-to-frame noise.
    private static func loop(_ box: CGRect) -> CGMutablePath {
        let path = CGMutablePath()
        let rx = box.width * 0.53, ry = box.height * 0.56
        let tilt = min(5, ry * 0.13)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: box.midX + x * rx, y: box.midY + y * ry + x * tilt)
        }
        path.move(to: p(0.53, 0.88))
        path.addCurve(to: p(-1, -0.02), control1: p(-0.05, 1.16), control2: p(-1.03, 0.78))
        path.addCurve(to: p(0.11, -0.98), control1: p(-0.98, -0.75), control2: p(-0.59, -1.06))
        path.addCurve(to: p(1, 0.08), control1: p(0.66, -0.94), control2: p(1.05, -0.54))
        path.addCurve(to: p(-0.12, 0.89), control1: p(0.95, 0.92), control2: p(0.32, 1.02))
        let extent = path.boundingBoxOfPath
        var transform = CGAffineTransform(translationX: box.minX, y: box.minY)
            .scaledBy(x: box.width / extent.width, y: box.height / extent.height)
            .translatedBy(x: -extent.minX, y: -extent.minY)
        return path.mutableCopy(using: &transform) ?? path
    }

    private static let pencilBodyPath: CGPath = {
        let body = CGMutablePath()
        body.move(to: .zero)
        body.addLine(to: CGPoint(x: -3.35, y: 7))
        body.addLine(to: CGPoint(x: -3.35, y: 25))
        body.addQuadCurve(to: CGPoint(x: 3.35, y: 25), control: CGPoint(x: 0, y: 28))
        body.addLine(to: CGPoint(x: 3.35, y: 7))
        body.closeSubpath()
        return body
    }()

    private static let pencilTipPath: CGPath = {
        let tip = CGMutablePath()
        tip.move(to: .zero)
        tip.addLine(to: CGPoint(x: -2.7, y: 6.6))
        tip.addLine(to: CGPoint(x: 2.7, y: 6.6))
        tip.closeSubpath()
        return tip
    }()

    private func trace(_ path: CGPath, ink: NSColor, duration: Double) {
        guard let layer = host.layer else { return }
        let line = CAShapeLayer()
        line.bounds = path.boundingBoxOfPath.insetBy(dx: -6, dy: -6)
        line.position = CGPoint(x: line.bounds.midX, y: line.bounds.midY)
        line.path = path
        line.contentsScale = host.window?.backingScaleFactor ?? 2
        line.fillColor = nil
        line.shadowColor = NSColor.black.cgColor
        line.shadowOffset = CGSize(width: 0, height: -0.6)
        line.shadowOpacity = 0.53
        line.shadowRadius = 1.1
        line.lineWidth = 2.15
        line.strokeColor = ink.cgColor
        line.lineCap = .round
        line.lineJoin = .round
        layer.addSublayer(line)
        drawings.append(line)
        guard !reduced else { return }

        // Both animations advance by distance on the same uninterrupted path.
        // Anchor to max(now, epoch + drawingDuration) so streamed strokes appended asynchronously
        // chain smoothly onto the active pencil tip without ever scheduling in the past.
        let now = CACurrentMediaTime()
        if drawings.count == 1 {
            epoch = now
            drawingDuration = 0
        }
        let start = max(now, epoch + drawingDuration)
        drawingDuration = (start - epoch) + duration + 0.08
        let timing = CAMediaTimingFunction(name: .linear)
        let stroke = CABasicAnimation(keyPath: "strokeEnd")
        stroke.fromValue = 0
        stroke.toValue = 1
        stroke.duration = duration
        stroke.fillMode = .backwards
        stroke.beginTime = start
        stroke.timingFunction = timing
        line.add(stroke, forKey: "stroke")

        let pencil = CAShapeLayer()
        pencil.contentsScale = line.contentsScale
        pencil.shadowColor = NSColor.black.cgColor
        pencil.shadowOpacity = 0.48
        pencil.shadowRadius = 1.8
        pencil.shadowOffset = CGSize(width: 0, height: -1)
        pencil.path = Self.pencilBodyPath
        pencil.shadowPath = Self.pencilBodyPath
        pencil.fillColor = NSColor(white: 0.1, alpha: 1).cgColor
        pencil.strokeColor = NSColor.white.cgColor
        pencil.lineWidth = 1.15
        pencil.lineJoin = .round
        pencil.setAffineTransform(CGAffineTransform(rotationAngle: -0.68))
        let nib = CAShapeLayer()
        nib.contentsScale = line.contentsScale
        nib.path = Self.pencilTipPath
        nib.fillColor = ink.cgColor
        pencil.addSublayer(nib)
        pencil.position = path.currentPoint
        pencil.opacity = 0
        layer.addSublayer(pencil)
        drawings.append(pencil)
        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.calculationMode = .paced
        move.duration = duration
        move.beginTime = start
        move.timingFunction = timing
        pencil.add(move, forKey: "write")
        let lift = CABasicAnimation(keyPath: "position.y")
        lift.fromValue = path.currentPoint.y
        lift.toValue = path.currentPoint.y + 5
        lift.beginTime = start + duration
        lift.duration = 0.1
        pencil.add(lift, forKey: "lift")
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.045, NSNumber(value: duration / (duration + 0.1)), 1]
        fade.beginTime = start
        fade.duration = duration + 0.1
        pencil.add(fade, forKey: "fade")
    }
}

/// Keep the text and mark above the native backdrop, with identical optical
/// padding on systems using the visual-effect fallback.
@MainActor
private final class AnswerCard: NSView {
    init(text: String, width: CGFloat, height: CGFloat, compact: Bool = false, accent: NSColor? = nil) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = compact ? 1 : 2
        style.lineBreakMode = .byWordWrapping
        let string = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: compact ? 12 : 13, weight: .medium),
            .paragraphStyle: style, .foregroundColor: NSColor(white: 0.97, alpha: 1)
        ])
        let leading: CGFloat = accent == nil ? 33 : 21
        let trailing: CGFloat = compact ? 11 : 13
        let padding: CGFloat = compact ? 6 : 8
        let limit = CGSize(width: max(1, width - leading - trailing - 2), height: max(1, min(520, height - 2 * padding)))
        let size = content.boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading]).integral.size
        let textRect = CGRect(x: leading, y: padding, width: min(size.width, limit.width) + 2,
                              height: min(size.height, limit.height))
        super.init(frame: CGRect(x: 0, y: 0, width: textRect.maxX + trailing, height: textRect.maxY + padding))
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let radius = min(bounds.height / 2, compact ? 12 : 15)
        if !solid {
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView(frame: bounds)
                glass.style = .regular
                glass.cornerRadius = radius
                addSubview(glass)
            } else {
                let frost = NSVisualEffectView(frame: bounds)
                frost.blendingMode = .behindWindow
                frost.state = .active
                frost.material = .hudWindow
                frost.wantsLayer = true
                frost.layer?.cornerRadius = radius
                frost.layer?.cornerCurve = .continuous
                frost.layer?.masksToBounds = true
                addSubview(frost)
            }
            #else
            let frost = NSVisualEffectView(frame: bounds)
            frost.blendingMode = .behindWindow
            frost.state = .active
            frost.material = .hudWindow
            frost.wantsLayer = true
            frost.layer?.cornerRadius = radius
            frost.layer?.cornerCurve = .continuous
            frost.layer?.masksToBounds = true
            addSubview(frost)
            #endif
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOffset = CGSize(width: 0, height: -3)
            layer?.shadowOpacity = 0.24
            layer?.shadowRadius = 8
            layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let surface = NSView(frame: bounds)
        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor(white: 0.068, alpha: solid ? 1 : 0.79).cgColor
        surface.layer?.cornerRadius = radius
        surface.layer?.cornerCurve = .continuous
        surface.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        surface.layer?.borderWidth = 0.65
        addSubview(surface)
        let edge = CAGradientLayer()
        edge.frame = CGRect(x: radius, y: bounds.height - 0.65, width: bounds.width - 2 * radius, height: 0.65)
        edge.startPoint = CGPoint(x: 0, y: 0.5)
        edge.endPoint = CGPoint(x: 1, y: 0.5)
        edge.colors = [NSColor.clear.cgColor, NSColor(white: 1, alpha: 0.16).cgColor, NSColor.clear.cgColor]
        surface.layer?.addSublayer(edge)
        let mark = CAShapeLayer()
        mark.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        let center = bounds.height - padding - (compact ? 7.5 : 8)
        if let accent {
            mark.path = CGPath(roundedRect: CGRect(x: 11, y: center - 4, width: 2.5, height: 8),
                               cornerWidth: 1.25, cornerHeight: 1.25, transform: nil)
            mark.fillColor = accent.cgColor
        } else {
            mark.frame = CGRect(x: 11, y: center - 7, width: 14, height: 14)
            mark.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
            mark.path = GlideMark().path(in: mark.bounds).cgPath
            mark.fillColor = NSColor(white: 1, alpha: 0.8).cgColor
        }
        surface.layer?.addSublayer(mark)
        let label = NSTextField(wrappingLabelWithString: string)
        label.isSelectable = false
        label.attributedStringValue = content
        label.frame = textRect.insetBy(dx: -2, dy: 0)
        surface.addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    func present(reduced: Bool, delay: TimeInterval = 0) {
        guard !reduced else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.beginTime = CACurrentMediaTime() + delay
        fade.fillMode = .backwards
        fade.duration = 0.15
        layer?.add(fade, forKey: "appear")
    }

    func removeImmediately() {
        layer?.removeAllAnimations()
        removeFromSuperview()
    }

    func dismiss(completion: @escaping @MainActor @Sendable () -> Void) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            removeImmediately()
            completion()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.removeFromSuperview()
                completion()
            }
        }
    }
}
