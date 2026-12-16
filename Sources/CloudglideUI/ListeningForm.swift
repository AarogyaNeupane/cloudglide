import Combine
import CryptoKit
import Darwin
import MetalKit
import os
import SwiftUI

/// Mirrors the Metal constant buffer. The two arrays begin at bytes 0 and 112
/// and the final eight bytes round the stride up to 176 (16-byte alignment).
package struct StrokeUniforms {
    package private(set) var strokes: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                                       SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) =
        (.zero, .zero, .zero, .zero, .zero, .zero, .zero)
    package private(set) var directions: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>,
                                          SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) =
        (.zero, .zero, .zero, .zero, .zero, .zero, .zero)
    package let padding: SIMD2<Float> = .zero

    mutating func setStroke(_ stroke: SIMD4<Float>, direction: SIMD2<Float>, at index: Int) {
        switch index {
        case 0: (strokes.0, directions.0) = (stroke, direction)
        case 1: (strokes.1, directions.1) = (stroke, direction)
        case 2: (strokes.2, directions.2) = (stroke, direction)
        case 3: (strokes.3, directions.3) = (stroke, direction)
        case 4: (strokes.4, directions.4) = (stroke, direction)
        case 5: (strokes.5, directions.5) = (stroke, direction)
        case 6: (strokes.6, directions.6) = (stroke, direction)
        default: preconditionFailure("Invalid stroke index")
        }
    }

    package func stroke(at index: Int) -> SIMD4<Float> {
        switch index {
        case 0: strokes.0
        case 1: strokes.1
        case 2: strokes.2
        case 3: strokes.3
        case 4: strokes.4
        case 5: strokes.5
        case 6: strokes.6
        default: preconditionFailure("Invalid stroke index")
        }
    }
}

/// Local points in a fixed viewport. A split pair needs horizontal clearance
/// before it can close its vertical gap. The same path runs backwards on stop.
package struct MarkFrame {
    package static let size = CGSize(width: 64, height: 64)
    package private(set) var strokeUniforms = StrokeUniforms()
    package private(set) var axes = SIMD8<Float>.zero
    package let material: SIMD4<Float>

    static let spacing = 2 * Double.pi / 7
    private static let quietLengths = [5.0, 7.5, 11, 14, 11, 7.5, 5.0]
    private static let turns = GlideMark.strokes.indices.map { index in
        let angle = Double(index - 3) * spacing
        return (angle: angle, sine: sin(angle), cosine: cos(angle))
    }
    fileprivate static let rearRadius = 2.2
    fileprivate static let radiusGain = 1.0

    package init(time: Double, unfolding: Double, signal: GlideSignal, emphasis: Double, still: Bool, bloom: Double = 0, rotation: Double = 0) {
        let open = min(1, max(0, unfolding))
        let phase = still ? 0 : time
        let fold = max(0, min(1, bloom))
        let lift = still ? 0 : sin(1.4 * phase)
        let energy = min(1, max(0, signal.samples[3]))
        let scale = 0.29 + 0.005 * lift + 0.012 * emphasis
        let angle = GlideMark.tilt * (1 - open) * .pi / 180
        let c = cos(angle), s = sin(angle)
        let spread = open * (2 - open)
        let close = max(0, (open - 0.32) / 0.68)
        let align = close * close * (3 - 2 * close)
        let radius = (15 * scale * (1 - open) + 5 * open) / 2
        let orbit = 20 + 1.1 * sin(1.7 * phase)
        let spin = rotation * fold
        let cosSpin = cos(spin), sinSpin = sin(spin)
        let sway = 0.14 * sin(0.7 * phase)
        func mix(_ from: Double, _ to: Double) -> Double { from + (to - from) * fold }
        material = SIMD4(Float(phase), Float(fold), Float(energy), Float(emphasis))
        for (index, piece) in GlideMark.strokes.enumerated() {
            let (x, y, height) = piece
            let column = Double(index - 3)
            let distance = abs(column)
            let voice = min(1, max(0, signal.samples[index]))
            let dx = (x + 7.5 - 50) * scale
            let dy = (y + height / 2 - 50) * scale
            let offset = dx + (column * 7.5 - dx) * spread
            // Keep the baseline level even as the envelope changes.
            let center = dy * (1 - align)
            let quiet = Self.quietLengths[index]
            let length = quiet + (28 - distance * 5.5 - quiet) * voice
            let extent = max(0, (height * scale * (1 - align) + length * align) / 2 - radius)
            // Bend the row into an arc before closing the two outside lanes.
            // Rotate the whole arc so opposite strokes never trade places.
            let turn = Self.turns[index]
            let azimuth = turn.angle + spin - .pi / 2
            let sinAzimuth = turn.sine * sinSpin - turn.cosine * cosSpin
            let cosAzimuth = turn.sine * cosSpin + turn.cosine * sinSpin
            let depth = (1 + sinAzimuth) / 2
            let startX = offset * c - center * s
            let startY = offset * s + center * c
            let arcX = mix(startX, orbit * turn.sine)
            let arcY = mix(startY, -orbit * turn.cosine)
            let projectedY = 16.8 * sinAzimuth + 1.5 * sin(2 * azimuth + 0.9 * phase) + 2 * cosAzimuth
            let px = arcX * cosSpin - arcY * sinSpin
            let py = arcX * sinSpin + arcY * cosSpin + fold * (projectedY - orbit * sinAzimuth)
            let halfLength = 2.7 + 2.6 * depth + 1.1 * sin(2 * azimuth - 1.5 * phase)
            let petalRadius = Self.rearRadius + Self.radiusGain * depth
            let axis = Float(mix(angle, turn.angle + sway) + spin)
            axes[index] = axis
            let stroke = SIMD4(Float(px), Float(py), Float(mix(extent, halfLength)), Float(mix(radius, petalRadius)))
            strokeUniforms.setStroke(stroke, direction: SIMD2(-sin(axis), cos(axis)), at: index)
        }
    }

    func path() -> Path {
        var path = Path()
        for index in GlideMark.strokes.indices {
            let stroke = strokeUniforms.stroke(at: index)
            let radius = CGFloat(stroke.w), length = CGFloat(stroke.z)
            let rect = CGRect(x: -radius, y: -length - radius, width: 2 * radius, height: 2 * (length + radius))
            let transform = CGAffineTransform(translationX: 32 + CGFloat(stroke.x), y: 32 + CGFloat(stroke.y))
                .rotated(by: CGFloat(axes[index]))
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius), transform: transform)
        }
        return path
    }
}

@MainActor
package struct ListeningForm: View, Animatable {
    nonisolated var unfolding: Double
    nonisolated var signal: GlideSignal
    nonisolated var emphasis: Double
    nonisolated var bloom: Double
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var film = FilmState()

    package nonisolated static func targetFrameRate(idle: Bool, reducedMotion: Bool, lowPowerMode: Bool, displayMaxFPS: Int) -> Int {
        if reducedMotion || (idle && lowPowerMode) { return 0 }
        return idle ? 8 : max(60, displayMaxFPS)
    }

    package nonisolated static var metalShaderSource: String { FilmRenderer.source }

    package nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, GlideSignal>> {
        get { .init(.init(unfolding, emphasis), .init(bloom, signal)) }
        set { unfolding = newValue.first.first; emphasis = newValue.first.second; bloom = newValue.second.first; signal = newValue.second.second }
    }

    package var body: some View {
        let solid = opaque || contrast == .increased
        let inputs = FilmInputs(unfolding: unfolding, signal: signal, emphasis: emphasis, bloom: bloom, reduced: reduced)
        Group {
            if let renderer = film.renderer, !solid {
                FilmView(renderer: renderer, inputs: inputs, film: film)
            } else {
                TimelineView(.animation(minimumInterval: inputs.idle ? 1.0 / 8.0 : nil,
                                        paused: reduced || (inputs.idle && film.lowPowerMode))) { tick in
                    let (frame, origin) = inputs.frame(at: tick.date, laneOrigin: film.laneOrigin)
                    let path = frame.path()
                    path.fill(.white)
                        .overlay(path.stroke(Color(red: 0.19, green: 0.30, blue: 0.48),
                                             lineWidth: bloom * (solid ? 1 : 0.65)))
                        .onChange(of: origin, initial: true) { _, origin in
                            if let origin { film.laneOrigin = origin }
                        }
                }
                .onAppear { film.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled }
                .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
                    .receive(on: DispatchQueue.main)) { _ in
                    film.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                }
            }
        }
        .frame(width: MarkFrame.size.width, height: MarkFrame.size.height)
        .task {
            if film.renderer == nil {
                film.renderer = await FilmRenderer.shared.value
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor private final class FilmState: ObservableObject {
    @Published var renderer: FilmRenderer? = FilmRenderer.cached
    @Published var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    var laneOrigin: Double?
}

private struct FilmInputs: Equatable {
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
    private static let cachedLock = OSAllocatedUnfairLock<FilmRenderer?>(initialState: nil)
    static var cached: FilmRenderer? { cachedLock.withLock { $0 } }
    static let shared = Task.detached(priority: .userInitiated) {
        let renderer = try? FilmRenderer()
        if let renderer { cachedLock.withLock { $0 = renderer } }
        return renderer
    }
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let pipeline: any MTLRenderPipelineState

    private init?() throws {
        guard let device = MTLCreateSystemDefaultDevice() ?? MTLCopyAllDevices().first,
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        let options = MTLCompileOptions()
        options.fastMathEnabled = true
        let library = try device.makeLibrary(source: Self.source, options: options)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "filmVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "filmInk")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let cache = try? PipelineCache(device: device)
        if let archive = cache?.load(device: device) {
            descriptor.binaryArchives = [archive]
            if let cached = try? device.makeRenderPipelineState(
                descriptor: descriptor, options: .failOnBinaryArchiveMiss, reflection: nil
            ) {
                pipeline = cached
                return
            }
            // A readable archive may still be incompatible with the current driver.
            descriptor.binaryArchives = nil
        }
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        try? cache?.store(descriptor, device: device)
    }

    private struct PipelineCache {
        let archiveURL: URL
        let keyURL: URL
        let key: String

        init(device: any MTLDevice) throws {
            let files = FileManager.default
            let caches = try files.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let directory = caches.appendingPathComponent("dev.cloudglide.desktop/metal", isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            archiveURL = directory.appendingPathComponent("listening-form.metallib.archive")
            keyURL = archiveURL.appendingPathExtension("key")
            let identity = FilmRenderer.source + device.name + ProcessInfo.processInfo.operatingSystemVersionString
            key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        func load(device: any MTLDevice) -> (any MTLBinaryArchive)? {
            guard FileManager.default.fileExists(atPath: archiveURL.path),
                  (try? String(contentsOf: keyURL, encoding: .utf8)) == key else { return nil }
            let descriptor = MTLBinaryArchiveDescriptor()
            descriptor.url = archiveURL
            return try? device.makeBinaryArchive(descriptor: descriptor)
        }

        func store(_ descriptor: MTLRenderPipelineDescriptor, device: any MTLDevice) throws {
            let archive = try device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
            try archive.addRenderPipelineFunctions(descriptor: descriptor)
            let temporary = archiveURL.appendingPathExtension(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try archive.serialize(to: temporary)
            // Same-directory rename atomically installs both new and replacement archives.
            guard Darwin.rename(temporary.path, archiveURL.path) == 0 else { return }
            try key.write(to: keyURL, atomically: true, encoding: .utf8)
        }
    }

    @MainActor func draw(_ frame: MarkFrame, in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = queue.makeCommandBuffer() else { return }
        // The full-screen triangle writes every pixel in filmInk (blending disabled), so TBDR needs no tile clear.
        pass.colorAttachments[0].loadAction = .dontCare
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        var material = frame.material
        encoder.setFragmentBytes(&material, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        var strokeUniforms = frame.strokeUniforms
        encoder.setFragmentBytes(&strokeUniforms, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    fileprivate static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 point; };
    struct StrokeUniforms {
        float4 strokes[7];
        float2 directions[7];
        float2 _pad;
    };

    vertex Vertex filmVertex(uint id [[vertex_id]]) {
        float2 p = float2(id == 1 ? 3 : -1, id == 2 ? 3 : -1);
        return {float4(p, 0, 1), p * float2(32, -32)};
    }

    // Keep each time offset in [-pi, pi] before the half conversion so that
    // even the fastest oscillation keeps moving smoothly late in the cycle.
    inline half wrappedPhase(float radians) {
        constexpr float tau = 6.28318530718f;
        return half(radians - tau * round(radians / tau));
    }

    fragment half4 filmInk(Vertex v [[stage_in]], constant float4 &material [[buffer(0)]],
                           constant StrokeUniforms &uniforms [[buffer(1)]]) {
        float d = 50;
        float2 local = 0;
        float radius = 1;
        float2 center = 0;
        for (int i = 0; i < 7; ++i) {
            float4 stroke = uniforms.strokes[i];
            float2 q = v.point - stroke.xy;
            float2 axis = uniforms.directions[i];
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
        half alpha = half(1.0f - smoothstep(-aa, aa, d));
        if (alpha <= 0.0h) return half4(0.0h);
        // A low-frequency warped field shared across all seven pieces.
        float t = material.x;
        half fold = half(material.y), voice = half(material.z), activity = half(material.w);
        half drift = wrappedPhase(t * .5f);
        half2 uv = half2(v.point) * .078h;
        uv.y += .42h * sin(uv.x * 2.4h + wrappedPhase(t * .7f)) + voice * .17h;
        uv.x += .34h * cos(uv.y * 2.7h - drift);
        half band = uv.x * 1.6h + uv.y * 2.2h + .8h * cos(uv.x * 2.1h + wrappedPhase(t * .6f)) - wrappedPhase(t * .8f);
        half3 tint = .5h + .5h * cos(band + half3(0.0h, 2.0h, 4.0h));
        half3 porcelain = half3(1.0h, .977h, .945h);
        half3 film = half3(.70h, .67h, .71h) + tint * half3(.35h, .31h, .26h);
        half wash = smoothstep(-1.0h, .86h, sin(uv.y * 2.3h + uv.x - drift));
        half3 color = mix(porcelain, film, .12h + .38h * wash + .12h * activity + .25h * voice);
        if (fold > 0.0h) {
            half depth = saturate((half(radius) - \(MarkFrame.rearRadius)h) / \(MarkFrame.radiusGain)h);
            half azimuth = atan2(half(center.y), half(center.x));
            half wave = .5h + .5h * cos(azimuth - wrappedPhase(2.3f * t));
            half2 coords = half2(local);
            half travel = coords.x + .25h * coords.y + .36h * sin(azimuth - wrappedPhase(1.6f * t));
            half glint = exp(-12.0h * travel * travel);
            half3 ice = mix(half3(.50h, .68h, .93h), half3(.81h, .91h, 1.0h), depth);
            half3 pearl = mix(ice, half3(1.0h, .965h, .99h), .22h + .22h * wave - .21h * coords.y);
            pearl = mix(pearl, half3(1.0h), .83h * glint);
            // A cool, narrow rim stays inside the capsule on bright wallpaper.
            half rim = smoothstep(-1.05h, -.05h, half(d));
            pearl = mix(pearl, half3(.19h, .31h, .52h), .79h * rim);
            color = mix(color, pearl, smoothstep(.1h, .94h, fold));
            alpha *= 1.0h - fold * (.29h * (1.0h - depth) + .09h * (1.0h - wave));
        }
        return half4(saturate(color) * alpha, alpha);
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
        private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        var configuration: FilmView? {
            didSet {
                guard let next = configuration?.inputs, oldValue?.inputs != next else { return }
                if let previous = oldValue?.inputs,
                   previous.idle == next.idle,
                   previous.reduced == next.reduced {
                    // During active animations the display link already draws the updated inputs on the next tick.
                    if enableSetNeedsDisplay { needsDisplay = true }
                    return
                }
                updatePlayback()
            }
        }

        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window {
                isPaused = true
                for name in Self.windowEvents {
                    NotificationCenter.default.removeObserver(self, name: name, object: window)
                }
                NotificationCenter.default.removeObserver(self, name: .NSProcessInfoPowerStateDidChange, object: nil)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        private static let windowEvents = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification
        ]

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                for name in Self.windowEvents {
                    NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
                }
                NotificationCenter.default.addObserver(self, selector: #selector(powerStateChanged(_:)),
                                                       name: .NSProcessInfoPowerStateDidChange, object: nil)
            }
            updatePlayback()
        }

        @objc private func windowChanged(_ notification: Notification) { updatePlayback() }

        @objc nonisolated private func powerStateChanged(_ notification: Notification) {
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lowPowerMode = lowPower
                self.updatePlayback()
            }
        }

        override func viewDidHide() {
            super.viewDidHide()
            isPaused = true
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            updatePlayback()
        }

        private func updatePlayback() {
            guard let inputs = configuration?.inputs, let window, window.isVisible, !window.isMiniaturized,
                  window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor else {
                isPaused = true
                return
            }
            let rate = ListeningForm.targetFrameRate(
                idle: inputs.idle, reducedMotion: inputs.reduced,
                lowPowerMode: lowPowerMode,
                displayMaxFPS: window.screen?.maximumFramesPerSecond ?? 60
            )
            if rate == 0 {
                if !isPaused { isPaused = true }
                if !enableSetNeedsDisplay { enableSetNeedsDisplay = true }
                needsDisplay = true
                return
            }
            if enableSetNeedsDisplay { enableSetNeedsDisplay = false }
            if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }
            if isPaused {
                isPaused = false
                needsDisplay = true
            }
        }

        nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        // The macOS 14 SDK omits MainActor on MTKViewDelegate. This view is its
        // own delegate and draws synchronously on AppKit's main run loop.
        nonisolated func draw(in view: MTKView) {
            MainActor.assumeIsolated {
                guard let configuration else { return }
                let film = configuration.film
                let (frame, origin) = configuration.inputs.frame(at: Date(), laneOrigin: film.laneOrigin)
                if let origin { film.laneOrigin = origin }
                configuration.renderer.draw(frame, in: view)
            }
        }
    }
}
