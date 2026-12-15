import SwiftUI
import AppKit

/// Seven microphone samples travel as one animation vector. The final lane is padding.
package struct GlideSignal: VectorArithmetic {
    package var samples = SIMD8<Double>.zero
    package static let zero = GlideSignal()
    package init(samples: SIMD8<Double> = .zero) { self.samples = samples }
    package static func + (a: Self, b: Self) -> Self { Self(samples: a.samples + b.samples) }
    package static func - (a: Self, b: Self) -> Self { Self(samples: a.samples - b.samples) }
    package mutating func scale(by rhs: Double) { samples *= rhs }
    package var magnitudeSquared: Double { (samples * samples).sum() }
}

struct GlideMark: Shape {
    static let tilt = 22.0
    static let strokes: [(Double, Double, Double)] = [
        (5, 29, 42), (24, 11, 78), (43, 3, 94), (62, 9, 30),
        (62, 61, 30), (81, 23, 16), (81, 61, 16)
    ]
    func path(in rect: CGRect) -> Path {
        let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: rect.width / 100, y: rect.height / 100)
            .rotated(by: Self.tilt * .pi / 180)
            .translatedBy(x: -50, y: -50)
        var path = Path()
        for (x, y, height) in Self.strokes {
            path.addRoundedRect(in: CGRect(x: x, y: y, width: 15, height: height),
                                cornerSize: CGSize(width: 7.5, height: 7.5))
        }
        return path.applying(transform)
    }

    @MainActor static var menuIcon: NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(GlideMark().path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }
}

@MainActor private final class MicEnvelope: ObservableObject {
    @Published var signal = GlideSignal.zero
}

public struct IslandMark: View {
    let active: Bool
    let listening: Bool
    let level: Float
    let floating: Bool
    let working: Bool
    private let audioMeter: AudioMeterModel?

    public init(active: Bool, listening: Bool = false, level: Float = 0, floating: Bool = false, working: Bool = false) {
        self.active = active
        self.listening = listening
        self.level = level
        self.audioMeter = nil
        self.floating = floating
        self.working = working
    }

    public init(active: Bool, listening: Bool = false, audioMeter: AudioMeterModel, floating: Bool = false, working: Bool = false) {
        self.active = active
        self.listening = listening
        self.level = 0
        self.audioMeter = audioMeter
        self.floating = floating
        self.working = working
    }

    @MainActor public static var menuIcon: NSImage { GlideMark.menuIcon }

    public var body: some View {
        if let audioMeter {
            MeteredIslandMark(audioMeter: audioMeter, mark: self)
        } else {
            IslandMarkContent(mark: self, level: level)
        }
    }
}

private struct MeteredIslandMark: View {
    @ObservedObject var audioMeter: AudioMeterModel
    let mark: IslandMark

    var body: some View {
        IslandMarkContent(mark: mark, level: audioMeter.level)
    }
}

@MainActor
private struct IslandMarkContent: View {
    let mark: IslandMark
    let level: Float
    @StateObject private var envelope = MicEnvelope()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let (active, listening, working, floating) = (mark.active, mark.listening, mark.working, mark.floating)
        let meter = listening && !reduceMotion
        ListeningForm(unfolding: listening || working ? 1 : 0, signal: envelope.signal, emphasis: active ? 1 : 0, bloom: working ? 1 : 0)
            .animation(reduceMotion ? nil : .smooth(duration: 0.48), value: working)
            .scaleEffect(floating ? 1.0 : 0.64)
            .frame(width: floating ? 64 : 41, height: floating ? 64 : 26)
            .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: listening)
            .animation(reduceMotion ? nil : .smooth(duration: 0.23), value: active)
            .onChange(of: meter, initial: true) { _, enabled in
                if !enabled {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                        envelope.signal = .zero
                    }
                }
            }
            .onChange(of: level) { _, next in
                guard meter else { return }
                // A short, asymmetric history propagates out from the centre.
                // Lower levels decay gently while consonants attack quickly.
                let old = envelope.signal.samples
                let energy = sqrt(max(0, min(1, (Double(next) - 0.045) * 1.45)))
                let peak = max(energy, old[3] * 0.75)
                var values = old
                values[0] = old[1]
                values[1] = old[2]
                values[2] = old[3]
                values[3] = peak
                values[4] = (peak + old[3]) / 2
                values[5] = old[4]
                values[6] = old[5]
                withAnimation(.smooth(duration: peak > old[3] ? 0.065 : 0.105)) {
                    envelope.signal.samples = values
                }
            }
            .accessibilityHidden(true)
    }
}

struct IslandSurface: View {
    let radius: CGFloat
    let awake: Bool
    @Environment(\.accessibilityReduceTransparency) var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let highContrast = contrast == .increased
        ZStack {
            #if compiler(>=6.2)
            if #available(macOS 26, *), !opaque {
                Color.clear.glassEffect(.regular, in: shape)
            } else if !opaque {
                shape.fill(.ultraThinMaterial)
            }
            #else
            if !opaque {
                shape.fill(.ultraThinMaterial)
            }
            #endif
            shape.fill(Color(white: 0.068).opacity(opaque ? 1 : 0.79))
                .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
            if highContrast {
                shape.strokeBorder(.white.opacity(0.72), lineWidth: 1)
            } else {
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.36), .white.opacity(0.12), .white.opacity(0.21)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.75
                )
                .opacity(awake ? 1 : 0.68)
            }
        }
        .allowsHitTesting(false)
    }
}
