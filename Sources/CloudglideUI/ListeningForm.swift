import SwiftUI
import MetalKit

/// Local points in a fixed viewport. A split pair needs horizontal clearance
/// before it can close its vertical gap. The same path runs backwards on stop.
struct MarkFrame {
    static let size = CGSize(width: 64, height: 64)
    private(set) var strokes: [SIMD4<Float>] = []
    private(set) var axes = SIMD8<Float>.zero
    let material: SIMD4<Float>

    static let spacing = 2 * Double.pi / 7
    fileprivate static let rearRadius = 2.2
    fileprivate static let radiusGain = 1.0

    init(time: Double, unfolding: Double, signal: GlideSignal, emphasis: Double, still: Bool, bloom: Double = 0, rotation: Double = 0) {
        let open = min(1, max(0, unfolding))
        let phase = still ? 0 : time
        let fold = max(0, min(1, bloom))
        let lift = still ? 0 : sin(1.4 * phase)
        let energy = min(1, max(0, signal.samples[3]))
        let scale = 0.29 + 0.005 * lift + 0.012 * emphasis
        let angle = GlideMark.tilt * (1 - open) * .pi / 180
        let c = cos(angle), s = sin(angle)
        material = SIMD4(Float(phase), Float(fold), Float(energy), Float(emphasis))
        strokes.reserveCapacity(7)
        for (index, piece) in GlideMark.strokes.enumerated() {
            let (x, y, height) = piece
            let column = Double(index - 3)
            let distance = abs(column)
            let voice = min(1, max(0, signal.samples[index]))
            let spread = open * (2 - open)
            let close = max(0, (open - 0.32) / 0.68)
            let align = close * close * (3 - 2 * close)
            let dx = (x + 7.5 - 50) * scale
            let dy = (y + height / 2 - 50) * scale
            let offset = dx + (column * 7.5 - dx) * spread
            // Keep the baseline level even as the envelope changes.
            let center = dy * (1 - align)
            let radius = (15 * scale * (1 - open) + 5 * open) / 2
            let quiet = [5.0, 7.5, 11, 14, 11, 7.5, 5.0][index]
            let length = quiet + (28 - distance * 5.5 - quiet) * voice
            let extent = max(0, (height * scale * (1 - align) + length * align) / 2 - radius)
            // Bend the row into an arc before closing the two outside lanes.
            // Rotate the whole arc so opposite strokes never trade places.
            let turn = column * Self.spacing
            let spin = rotation * fold
            let azimuth = turn + spin - .pi / 2
            let depth = (1 + sin(azimuth)) / 2
            let orbit = 20 + 1.1 * sin(1.7 * phase)
            let startX = offset * c - center * s
            let startY = offset * s + center * c
            func mix(_ from: Double, _ to: Double) -> Double { from + (to - from) * fold }
            let arcX = mix(startX, orbit * sin(turn))
            let arcY = mix(startY, -orbit * cos(turn))
            let projectedY = 16.8 * sin(azimuth) + 1.5 * sin(2 * azimuth + 0.9 * phase) + 2 * cos(azimuth)
            let px = arcX * cos(spin) - arcY * sin(spin)
            let py = arcX * sin(spin) + arcY * cos(spin) + fold * (projectedY - orbit * sin(azimuth))
            let halfLength = 2.7 + 2.6 * depth + 1.1 * sin(2 * azimuth - 1.5 * phase)
            let petalRadius = Self.rearRadius + Self.radiusGain * depth
            axes[index] = Float(mix(angle, turn + 0.14 * sin(0.7 * phase)) + spin)
            strokes.append(SIMD4(Float(px), Float(py), Float(mix(extent, halfLength)),
                                 Float(mix(radius, petalRadius))))
        }
    }

    func path() -> Path {
        var path = Path()
        for (index, stroke) in strokes.enumerated() {
            let radius = CGFloat(stroke.w), length = CGFloat(stroke.z)
            let rect = CGRect(x: -radius, y: -length - radius, width: 2 * radius, height: 2 * (length + radius))
            let transform = CGAffineTransform(translationX: 32 + CGFloat(stroke.x), y: 32 + CGFloat(stroke.y))
                .rotated(by: CGFloat(axes[index]))
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius), transform: transform)
        }
        return path
    }
}

struct ListeningForm: View, Animatable {
    nonisolated var unfolding: Double
    nonisolated var signal: GlideSignal
    nonisolated var emphasis: Double
    nonisolated var bloom: Double
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var film = FilmState()

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, GlideSignal>> {
        get { .init(.init(unfolding, emphasis), .init(bloom, signal)) }
        set { unfolding = newValue.first.first; emphasis = newValue.first.second; bloom = newValue.second.first; signal = newValue.second.second }
    }

    var body: some View {
        let solid = opaque || contrast == .increased
        let inputs = FilmInputs(unfolding: unfolding, signal: signal, emphasis: emphasis, bloom: bloom, reduced: reduced)
        Group {
            if let renderer = film.renderer, !solid {
                FilmView(renderer: renderer, inputs: inputs, film: film)
            } else {
                TimelineView(.animation(minimumInterval: inputs.idle ? 1/20 : nil, paused: reduced)) { tick in
                    let (frame, origin) = inputs.frame(at: tick.date, laneOrigin: film.laneOrigin)
                    frame.path().fill(.white)
                        .overlay(frame.path().stroke(Color(red: 0.19, green: 0.30, blue: 0.48),
                                                     lineWidth: bloom * (solid ? 1 : 0.65)))
                        .onChange(of: origin, initial: true) { _, origin in
                            if let origin { film.laneOrigin = origin }
                        }
                }
            }
        }
        .frame(width: MarkFrame.size.width, height: MarkFrame.size.height)
        .task { film.renderer = await FilmRenderer.shared.value }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor private final class FilmState: ObservableObject {
    @Published var renderer: FilmRenderer?
    var laneOrigin: Double?
}

private struct FilmInputs {
    let unfolding: Double
    let signal: GlideSignal
    let emphasis: Double
    let bloom: Double
    let reduced: Bool

    var idle: Bool { unfolding == 0 && emphasis == 0 && bloom == 0 }

    func frame(at date: Date, laneOrigin: Double?) -> (MarkFrame, Double?) {
        let time = reduced ? 0 : date.timeIntervalSinceReferenceDate
        let phase = time.truncatingRemainder(dividingBy: 20 * .pi)
        let orbit = 0.7 * time - 0.2 * cos(1.2 * phase)
        // A complete constellation repeats every seventh of a revolution.
        // Lock the nearest lane during a morph, including interrupted returns.
        let nearest = (orbit / MarkFrame.spacing).rounded() * MarkFrame.spacing
        let closed = bloom >= 1 || bloom <= 0
        let rotation = reduced ? 0 : orbit - (closed ? nearest : laneOrigin ?? nearest)
        let frame = MarkFrame(time: phase, unfolding: unfolding, signal: signal, emphasis: emphasis,
                              still: reduced, bloom: bloom, rotation: rotation)
        return (frame, closed ? nearest : nil)
    }
}

/// Only the ink is shaded. Devices without Metal keep the same animated silhouette.
private final class FilmRenderer: @unchecked Sendable {
    static let shared = Task.detached(priority: .userInitiated) { try? FilmRenderer() }
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let pipeline: any MTLRenderPipelineState

    private init?() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: Self.source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "filmVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "filmInk")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    @MainActor func draw(_ frame: MarkFrame, in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        var material = frame.material
        encoder.setFragmentBytes(&material, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        frame.strokes.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress { encoder.setFragmentBytes(address, length: bytes.count, index: 1) }
        }
        var axes = frame.axes
        encoder.setFragmentBytes(&axes, length: MemoryLayout<SIMD8<Float>>.stride, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 point; };

    vertex Vertex filmVertex(uint id [[vertex_id]]) {
        float2 p = float2(id == 1 ? 3 : -1, id == 2 ? 3 : -1);
        return {float4(p, 0, 1), p * float2(32, -32)};
    }

    fragment float4 filmInk(Vertex v [[stage_in]], constant float4 &material [[buffer(0)]],
                            constant float4 *strokes [[buffer(1)]], constant float *angles [[buffer(2)]]) {
        float fold = material.y;
        float t = material.x, voice = material.z, activity = material.w;
        float d = 50;
        float2 local = 0;
        float radius = 1;
        float2 center = 0;
        for (int i = 0; i < 7; ++i) {
            float4 stroke = strokes[i];
            float2 q = v.point - stroke.xy;
            float2 axis = float2(-sin(angles[i]), cos(angles[i]));
            float along = dot(q, axis);
            float sdf = length(q - axis * clamp(along, -stroke.z, stroke.z)) - stroke.w;
            if (sdf < d) {
                d = sdf;
                local = float2(dot(q, float2(axis.y, -axis.x)) / stroke.w, along / (stroke.z + stroke.w));
                radius = stroke.w;
                center = stroke.xy;
            }
        }
        float aa = max(0.001f, 0.82f * length(float2(dfdx(d), dfdy(d))));
        float alpha = 1.0 - smoothstep(-aa, aa, d);
        if (alpha == 0) return 0;
        // A low-frequency warped field shared across all seven pieces.
        float2 uv = v.point * .078;
        uv.y += .42 * sin(uv.x * 2.4 + t * .7) + voice * .17;
        uv.x += .34 * cos(uv.y * 2.7 - t * .5);
        float band = uv.x * 1.6 + uv.y * 2.2 + .8 * cos(uv.x * 2.1 + t * .6) - t * .8;
        float3 tint = .5 + .5 * cos(band + float3(0, 2.0, 4.0));
        float3 porcelain = float3(1, .977, .945);
        float3 film = float3(.70, .67, .71) + tint * float3(.35, .31, .26);
        float wash = smoothstep(-1.0, .86, sin(uv.y * 2.3 + uv.x - t * .5));
        float3 color = mix(porcelain, film, .12 + .38 * wash + .12 * activity + .25 * voice);
        if (fold > 0) {
            float depth = saturate((radius - \(MarkFrame.rearRadius)) / \(MarkFrame.radiusGain));
            float azimuth = atan2(center.y, center.x);
            float wave = .5 + .5 * cos(azimuth - 2.3 * t);
            float travel = local.x + .25 * local.y + .36 * sin(azimuth - 1.6 * t);
            float glint = exp(-12 * travel * travel);
            float3 ice = mix(float3(.50,.68,.93), float3(.81,.91,1), depth);
            float3 pearl = mix(ice, float3(1,.965,.99), .22 + .22 * wave - .21 * local.y);
            pearl = mix(pearl, float3(1), .83 * glint);
            // A cool, narrow rim stays inside the capsule on bright wallpaper.
            float rim = smoothstep(-1.05, -.05, d);
            pearl = mix(pearl, float3(.19,.31,.52), .79 * rim);
            color = mix(color, pearl, smoothstep(.1,.94,fold));
            alpha *= 1 - fold * (.29 * (1 - depth) + .09 * (1 - wave));
        }
        return float4(saturate(color) * alpha, alpha);
    }
    """
}

private struct FilmView: NSViewRepresentable {
    let renderer: FilmRenderer
    let inputs: FilmInputs
    let film: FilmState

    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: CGRect(origin: .zero, size: MarkFrame.size), device: renderer.device)
        view.isPaused = true
        view.framebufferOnly = true
        view.colorPixelFormat = .bgra8Unorm
        view.autoResizeDrawable = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.layer?.isOpaque = false
        view.delegate = view
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.configuration = self
    }

    final class Surface: MTKView, MTKViewDelegate {
        var configuration: FilmView? {
            didSet { updatePlayback() }
        }

        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window {
                for name in Self.windowEvents {
                    NotificationCenter.default.removeObserver(self, name: name, object: window)
                }
            }
            super.viewWillMove(toWindow: newWindow)
        }

        private static let windowEvents = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification]

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                for name in Self.windowEvents {
                    NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
                }
            }
            updatePlayback()
        }

        @objc private func windowChanged(_ notification: Notification) { updatePlayback() }

        override func viewDidHide() {
            super.viewDidHide()
            isPaused = true
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            updatePlayback()
        }

        private func updatePlayback() {
            guard let inputs = configuration?.inputs, let window, window.isVisible,
                  window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor else {
                isPaused = true
                return
            }
            let rate = inputs.idle ? 20 : (window.screen?.maximumFramesPerSecond ?? 60)
            if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }
            if enableSetNeedsDisplay != inputs.reduced { enableSetNeedsDisplay = inputs.reduced }
            if isPaused != inputs.reduced { isPaused = inputs.reduced }
            if inputs.reduced { needsDisplay = true }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let configuration else { return }
            let film = configuration.film
            let (frame, origin) = configuration.inputs.frame(at: Date(), laneOrigin: film.laneOrigin)
            if let origin { film.laneOrigin = origin }
            configuration.renderer.draw(frame, in: view)
        }
    }
}
