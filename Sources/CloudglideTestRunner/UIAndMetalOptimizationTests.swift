import Foundation
import Metal

/// Independent of the UI target. Build this file with -parse-as-library
/// -D UI_METAL_STANDALONE to run the checks outside cloudglide-tests.
enum UIAndMetalOptimizationTests {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func runAll() async throws -> [(name: String, passed: Bool, durationMs: Double, detail: String)] {
        let checks: [(String, () throws -> String)] = [
            ("Film shader source", testShaderSource),
            ("Metal pipeline and binary archive", testMetalArchive),
            ("Stroke layout and directions", testStrokeUniforms),
            ("Adaptive frame pacing", testFramePacing),
            ("Audio meter and observation", testAudioMeter),
            ("Voice modes and activity history", testVoiceModesAndActivity),
            ("Feedback WAV buffers", testSoundFeedback)
        ]
        return checks.map { name, check in
            let start = ProcessInfo.processInfo.systemUptime
            let outcome = Result { try check() }
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            switch outcome {
            case .success(let detail): return (name, true, ms, detail)
            case .failure(let error): return (name, false, ms, error.localizedDescription)
            }
        }
    }

    private static func source(_ name: String) throws -> String {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("CloudglideUI")
        return try String(contentsOf: directory.appendingPathComponent(name + ".swift"), encoding: .utf8)
    }

    private static func section(_ source: String, from start: String, until end: String) throws -> String {
        guard let first = source.range(of: start),
              let last = source.range(of: end, range: first.upperBound..<source.endIndex) else {
            throw Failure("Missing source section beginning with \(start)")
        }
        return String(source[first.lowerBound..<last.lowerBound])
    }

    private static func shader() throws -> String {
        let form = try source("ListeningForm")
        let marker = "private static let source = \"\"\"\n"
        let literal = try section(form, from: marker, until: "\n    \"\"\"")
        return literal.dropFirst(marker.count)
            .replacingOccurrences(of: #"\(MarkFrame.rearRadius)"#, with: "2.2")
            .replacingOccurrences(of: #"\(MarkFrame.radiusGain)"#, with: "1.0")
    }

    static func testShaderSource() throws -> String {
        let msl = try shader()
        let loop = try section(msl, from: "for (int i", until: "float aa")
        guard msl.contains("fragment half4 filmInk"), msl.contains("half2 uv"), msl.contains("half3 color"),
              msl.contains("float4 strokes[7]"), msl.contains("float2 directions[7]"), msl.contains("float2 _pad"),
              msl.contains("if (alpha <= 0.0h) return half4(0.0h)"),
              loop.contains("float2 axis = uniforms.directions[i]"), loop.contains("float sdf"),
              !loop.contains("sin("), !loop.contains("cos("), !msl.contains("angles[") else {
            throw Failure("Unexpected shading precision, uniform layout or stroke-loop trigonometry")
        }
        return "Float SDF, precomputed axes and half shading"
    }

    static func testMetalArchive() throws -> String {
        guard let device = MTLCreateSystemDefaultDevice() ?? MTLCopyAllDevices().first else {
            throw Failure("No Metal device available. Pipeline compilation and archive reload require a GPU.")
        }
        let options = MTLCompileOptions()
        options.fastMathEnabled = true
        let library = try device.makeLibrary(source: shader(), options: options)
        guard let vertex = library.makeFunction(name: "filmVertex"),
              let fragment = library.makeFunction(name: "filmInk") else {
            throw Failure("Missing Metal entry point")
        }
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = vertex
        pipeline.fragmentFunction = fragment
        pipeline.colorAttachments[0].pixelFormat = .bgra8Unorm
        _ = try device.makeRenderPipelineState(descriptor: pipeline)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).metallib.archive")
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
        try archive.addRenderPipelineFunctions(descriptor: pipeline)
        try archive.serialize(to: url)
        let reload = MTLBinaryArchiveDescriptor()
        reload.url = url
        let reloadedArchive = try device.makeBinaryArchive(descriptor: reload)
        pipeline.binaryArchives = [reloadedArchive]
        // A silent fallback to compilation must not count as a cache hit.
        _ = try device.makeRenderPipelineState(descriptor: pipeline, options: .failOnBinaryArchiveMiss, reflection: nil)
        return device.name
    }

    // Run the actual declarations in isolation so a regression in production
    // code cannot be hidden by a second implementation of the same algorithm.
    private static func exercise(_ body: String) throws -> String {
        let script = """
        import Foundation
        import Combine
        func check(_ condition: Bool, _ message: String) {
            if !condition { print(message); exit(1) }
        }
        \(body)
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", "-swift-version", "6", "-e", script]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else { throw Failure(detail) }
        return detail
    }

    static func testStrokeUniforms() throws -> String {
        let helpers = try source("LiquidGlassHelpers")
        let glide = try section(helpers, from: "struct GlideSignal", until: "@MainActor private final class MicEnvelope")
        let geometry = try section(source("ListeningForm"), from: "struct StrokeUniforms", until: "\n@MainActor\nstruct ListeningForm:")
        return try exercise(#"""
        import SwiftUI
        \#(glide)
        \#(geometry)
        typealias Layout = MemoryLayout<StrokeUniforms>
        check(Layout.offset(of: \.strokes) == 0, "Stroke offset")
        check(Layout.offset(of: \.directions) == 112, "Direction offset")
        check(Layout.offset(of: \.padding) == 168, "Padding offset")
        check(Layout.size == 176 && Layout.stride == 176 && Layout.alignment == 16, "Uniform layout")
        for step in -180...180 {
            let angle = Double(step) * .pi / 90
            let frame = MarkFrame(time: 0, unfolding: 1, signal: .zero, emphasis: 1,
                                  still: false, bloom: 1, rotation: angle)
            withUnsafeBytes(of: frame.strokeUniforms) { bytes in
                for index in 0..<7 {
                    let axis = bytes.load(fromByteOffset: 112 + index * 8, as: SIMD2<Float>.self)
                    let reference = angle + Double(index - 3) * 2 * .pi / 7
                    check(abs((axis * axis).sum() - 1) < 1e-6, "Non-unit direction")
                    check(abs(Double(axis.x) + sin(reference)) < 1e-6 &&
                          abs(Double(axis.y) - cos(reference)) < 1e-6, "Incorrect direction at \(step), \(index)")
                    check(bytes.load(fromByteOffset: index * 16, as: SIMD4<Float>.self) ==
                          frame.strokeUniforms.stroke(at: index), "Stroke index")
                }
            }
        }
        print("176 bytes, 16-byte alignment, 2,527 directions")
        """#)
    }

    static func testFramePacing() throws -> String {
        let rate = try section(source("ListeningForm"), from: "static func targetFrameRate(", until: "\n    }")
        return try exercise("""
        enum Pacing {
            \(rate)
            }
        }
        for fps in [30, 60, 120] {
            for idle in [true, false] {
                for low in [true, false] {
                    for reduced in [true, false] {
                        let actual = Pacing.targetFrameRate(idle: idle, reducedMotion: reduced, lowPowerMode: low, displayMaxFPS: fps)
                        let expected = reduced ? 0 : idle ? (low ? 0 : 8) : (fps == 120 ? 120 : 60)
                        check(actual == expected, "Incorrect refresh rate for \\(fps) Hz, idle=\\(idle), low=\\(low), reduced=\\(reduced)")
                    }
                }
            }
        }
        print("24 combinations covering pause, idle and native refresh")
        """)
    }

    static func testAudioMeter() throws -> String {
        let app = try source("AppViewModel")
        let island = try source("FloatingIslandView")
        guard !app.contains("@Published public var audioLevel"), app.contains("self.audioMeter.update(level)"),
              island.components(separatedBy: "audioMeter: vm.audioMeter").count == 3,
              !island.contains("vm.audioLevel"),
              try source("LiquidGlassHelpers").contains("@ObservedObject var audioMeter: AudioMeterModel") else {
            throw Failure("Audio levels must be observed only by the metered leaf")
        }
        let meter = try section(app, from: "@MainActor\npublic final class AudioMeterModel", until: "\n@MainActor\npublic final class CloudglideViewModel")
        return try exercise("""
        \(meter)
        let meter = AudioMeterModel()
        var changes = 0
        let subscription = meter.objectWillChange.sink { changes += 1 }
        meter.update(0.029)
        check(meter.level == 0 && changes == 0, "Noise floor")
        meter.update(0.030)
        meter.update(0.041)
        check(meter.level == 0.030 && changes == 1, "Deadband")
        meter.update(0.042)
        check(meter.level == 0.042 && changes == 2, "Threshold")
        meter.update(0.01)
        meter.reset()
        check(meter.level == 0 && changes == 3, "Zero crossing or duplicate reset")
        meter.level = 0.005
        meter.update(0)
        check(meter.level == 0 && changes == 5, "Sub-threshold return to silence")
        meter.update(0.5)
        meter.reset()
        check(meter.level == 0 && changes == 7, "Reset")
        print("Deadband, zero crossing and publication count")
        """)
    }

    static func testVoiceModesAndActivity() throws -> String {
        let app = try source("AppViewModel")
        let entry = try section(app, from: "public struct ActivityEntry", until: "\n@MainActor")
        let limit = try section(app, from: "public static let maxActivityEntries", until: "\n")
        let normalize = try section(app, from: "static func normalizedVoiceHotkeyMode(", until: "\n    }")
        let append = try section(app, from: "func appendActivity(", until: "\n    }")
        return try exercise("""
        \(entry)
        final class History {
            \(limit)
            var activity: [ActivityEntry] = []
            \(normalize)
            }
            \(append)
            }
        }
        for mode in ["hybrid", "pushToTalk", "toggle"] {
            check(History.normalizedVoiceHotkeyMode(mode) == mode, "Valid voice trigger rejected")
        }
        for mode in [nil, "", "unknown", "TOGGLE"] {
            check(History.normalizedVoiceHotkeyMode(mode) == "hybrid", "Invalid voice trigger fallback")
        }
        let history = History()
        for i in 0..<550 { history.appendActivity(role: "user", text: String(i)) }
        check(History.maxActivityEntries == 200 && history.activity.map(\\.text) == (350..<550).map(String.init),
              "History must contain the most recent 200 entries in order")
        print("Voice trigger defaults and 200-entry history")
        """)
    }

    static func testSoundFeedback() throws -> String {
        let cue = try section(source("SoundFeedback"), from: "enum Cue:", until: "\n    }")
        return try exercise(#"""
        \#(cue)
        }
        check(Cue.pttStart.recipe.length == 28 && Cue.pttEnd.recipe.length == 26, "PTT durations")
        for cue in Cue.allCases {
            let wav = cue.wave()
            let count = 48 * cue.recipe.length
            check(wav.count == 44 + count * 2, "Buffer size for \(cue)")
            func read(_ offset: Int) -> Int {
                Int(wav[offset]) | (Int(wav[offset + 1]) << 8)
            }
            func read32(_ offset: Int) -> Int { read(offset) | (read(offset + 2) << 16) }
            check(wav[0..<4].elementsEqual("RIFF".utf8) && read32(4) == wav.count - 8 &&
                  wav[8..<16].elementsEqual("WAVEfmt ".utf8) && read32(16) == 16, "RIFF header")
            check(read(20) == 1 && read(22) == 1 && read32(24) == 48000 && read32(28) == 96000 &&
                  read(32) == 2 && read(34) == 16, "PCM format")
            check(wav[36..<40].elementsEqual("data".utf8) && read32(40) == count * 2, "PCM chunk")
            check(read(44) == 0 && read(wav.count - 2) == 0, "Nonzero endpoint for \(cue)")
            var peak = 0
            for offset in stride(from: 44, to: wav.count, by: 2) {
                peak = max(peak, abs(Int(Int16(truncatingIfNeeded: read(offset)))))
            }
            check(peak > 0 && peak < Int(Int16.max), "Silent or clipped cue \(cue)")
        }
        print("\(Cue.allCases.count) mono 48 kHz 16-bit cues")
        """#)
    }
}

#if UI_METAL_STANDALONE
@main
private enum StandaloneUIRunner {
    static func main() async throws {
        let results = try await UIAndMetalOptimizationTests.runAll()
        for item in results {
            print(item.passed ? "PASS" : "FAIL", item.name, String(format: "%.1f ms", item.durationMs), item.detail)
        }
        if results.contains(where: { !$0.passed }) { exit(1) }
    }
}
#endif
