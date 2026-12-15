import Combine
import Foundation
import Metal
import CloudglideCore
import CloudglideProviders
import CloudglideUI

/// Directly exercises compiled CloudglideUI types and live Metal pipeline/archive creation in-process.
enum UIAndMetalOptimizationTests {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func runAll() async throws -> [(name: String, passed: Bool, durationMs: Double, detail: String)] {
        let checks: [(String, () async throws -> String)] = [
            ("Film shader source", testShaderSource),
            ("Metal pipeline and binary archive", testMetalArchive),
            ("Stroke layout and directions", testStrokeUniforms),
            ("Adaptive frame pacing", testFramePacing),
            ("Audio meter and observation", testAudioMeter),
            ("Voice modes, Escape hook, and activity cap", testVoiceModesAndActivity),
            ("Feedback WAV buffers", testSoundFeedback)
        ]
        var results: [(name: String, passed: Bool, durationMs: Double, detail: String)] = []
        for (name, check) in checks {
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let detail = try await check()
                let ms = (ProcessInfo.processInfo.systemUptime - start) * 1_000
                results.append((name, true, ms, detail))
            } catch {
                let ms = (ProcessInfo.processInfo.systemUptime - start) * 1_000
                results.append((name, false, ms, error.localizedDescription))
            }
        }
        return results
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    static func testShaderSource() throws -> String {
        let msl = ListeningForm.metalShaderSource
        guard let loopStart = msl.range(of: "for (int i"),
              let loopEnd = msl.range(of: "float aa", range: loopStart.upperBound..<msl.endIndex) else {
            throw Failure("Missing stroke SDF loop in Metal shader")
        }
        let loop = String(msl[loopStart.lowerBound..<loopEnd.lowerBound])
        try check(
            msl.contains("fragment half4 filmInk")
                && msl.contains("half2 uv")
                && msl.contains("half3 color")
                && msl.contains("float4 strokes[7]")
                && msl.contains("float2 directions[7]")
                && msl.contains("float2 _pad")
                && msl.contains("if (alpha <= 0.0h) return half4(0.0h)")
                && loop.contains("float2 axis = uniforms.directions[i]")
                && loop.contains("float sdf")
                && !loop.contains("sin(")
                && !loop.contains("cos(")
                && !msl.contains("angles["),
            "Unexpected shading precision, uniform layout or stroke-loop trigonometry"
        )
        return "Float SDF, precomputed axes and half shading"
    }

    static func testMetalArchive() throws -> String {
        guard let device = MTLCreateSystemDefaultDevice() ?? MTLCopyAllDevices().first else {
            throw Failure("No Metal device available. Pipeline compilation and archive reload require a GPU.")
        }
        let options = MTLCompileOptions()
        options.fastMathEnabled = true
        let library = try device.makeLibrary(source: ListeningForm.metalShaderSource, options: options)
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
        _ = try device.makeRenderPipelineState(descriptor: pipeline, options: .failOnBinaryArchiveMiss, reflection: nil)
        return device.name
    }

    static func testStrokeUniforms() throws -> String {
        typealias Layout = MemoryLayout<StrokeUniforms>
        try check(Layout.offset(of: \.strokes) == 0, "Stroke offset")
        try check(Layout.offset(of: \.directions) == 112, "Direction offset")
        try check(Layout.offset(of: \.padding) == 168, "Padding offset")
        try check(Layout.size == 176 && Layout.stride == 176 && Layout.alignment == 16, "Uniform layout")
        for step in -180...180 {
            let angle = Double(step) * .pi / 90
            let frame = MarkFrame(time: 0, unfolding: 1, signal: .zero, emphasis: 1,
                                  still: false, bloom: 1, rotation: angle)
            try withUnsafeBytes(of: frame.strokeUniforms) { bytes in
                for index in 0..<7 {
                    let axis = bytes.load(fromByteOffset: 112 + index * 8, as: SIMD2<Float>.self)
                    let reference = angle + Double(index - 3) * 2 * .pi / 7
                    try check(abs((axis * axis).sum() - 1) < 1e-6, "Non-unit direction")
                    try check(
                        abs(Double(axis.x) + sin(reference)) < 1e-6 &&
                        abs(Double(axis.y) - cos(reference)) < 1e-6,
                        "Incorrect direction at \(step), \(index)"
                    )
                    try check(
                        bytes.load(fromByteOffset: index * 16, as: SIMD4<Float>.self) ==
                        frame.strokeUniforms.stroke(at: index),
                        "Stroke index"
                    )
                }
            }
        }
        return "176 bytes, 16-byte alignment, 2,527 directions"
    }

    static func testFramePacing() throws -> String {
        for fps in [30, 60, 120] {
            for idle in [true, false] {
                for low in [true, false] {
                    for reduced in [true, false] {
                        let actual = ListeningForm.targetFrameRate(
                            idle: idle, reducedMotion: reduced, lowPowerMode: low, displayMaxFPS: fps
                        )
                        let expected = reduced ? 0 : idle ? (low ? 0 : 8) : (fps == 120 ? 120 : 60)
                        try check(
                            actual == expected,
                            "Incorrect refresh rate for \(fps) Hz, idle=\(idle), low=\(low), reduced=\(reduced)"
                        )
                    }
                }
            }
        }
        return "24 combinations covering pause, idle and native refresh"
    }

    @MainActor
    static func testAudioMeter() async throws -> String {
        let meter = AudioMeterModel()
        var changes = 0
        let subscription = meter.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        meter.update(0.029)
        try check(meter.level == 0 && changes == 0, "Noise floor")
        meter.update(0.030)
        meter.update(0.041)
        try check(meter.level == 0.030 && changes == 1, "Deadband")
        meter.update(0.042)
        try check(meter.level == 0.042 && changes == 2, "Threshold")
        meter.update(0.01)
        meter.reset()
        try check(meter.level == 0 && changes == 3, "Zero crossing or duplicate reset")
        meter.level = 0.005
        meter.update(0)
        try check(meter.level == 0 && changes == 5, "Sub-threshold return to silence")
        meter.update(0.5)
        meter.reset()
        try check(meter.level == 0 && changes == 7, "Reset")

        // Verify audioMeter updates do not invalidate CloudglideViewModel.
        let store = try MemoryStore(databasePath: ":memory:")
        let vm = CloudglideViewModel(memoryStore: store, initialProvider: StubUIModelProvider(), startBackgroundServices: false)
        var vmChanges = 0
        let vmSub = vm.objectWillChange.sink { vmChanges += 1 }
        defer { vmSub.cancel() }
        vm.audioMeter.update(0.6)
        vm.audioMeter.update(0.2)
        vm.audioMeter.reset()
        try check(vmChanges == 0, "AudioMeter updates must not trigger CloudglideViewModel.objectWillChange")
        await vm.shutdown()
        return "Deadband, zero crossing and zero VM invalidations"
    }

    @MainActor
    static func testVoiceModesAndActivity() async throws -> String {
        for mode in ["hybrid", "pushToTalk", "toggle"] {
            try check(CloudglideViewModel.normalizedVoiceHotkeyMode(mode) == mode, "Valid voice trigger rejected")
        }
        for mode in [nil, "", "unknown", "TOGGLE"] {
            try check(CloudglideViewModel.normalizedVoiceHotkeyMode(mode) == "hybrid", "Invalid voice trigger fallback")
        }
        let store = try MemoryStore(databasePath: ":memory:")
        let vm = CloudglideViewModel(memoryStore: store, initialProvider: StubUIModelProvider(), startBackgroundServices: false)
        var stopHookCalled = 0
        vm.onStopOrPause = { stopHookCalled += 1 }
        for i in 0..<550 { vm.appendActivity(role: "user", text: String(i)) }
        try check(
            CloudglideViewModel.maxActivityEntries == 200
                && vm.activity.map(\.text) == (350..<550).map(String.init),
            "History must contain the most recent 200 entries in order"
        )
        vm.stopOrPause()
        try check(stopHookCalled == 1, "stopOrPause must invoke onStopOrPause hook to cancel active hotkey hold")
        await vm.shutdown()
        return "Voice trigger defaults, Escape hold hook, and 200-entry history"
    }

    static func testSoundFeedback() throws -> String {
        try check(SoundFeedback.Cue.pttStart.recipe.length == 28 && SoundFeedback.Cue.pttEnd.recipe.length == 26, "PTT durations")
        for cue in SoundFeedback.Cue.allCases {
            let wav = cue.wave()
            let count = 48 * cue.recipe.length
            try check(wav.count == 44 + count * 2, "Buffer size for \(cue)")
            func read(_ offset: Int) -> Int {
                Int(wav[offset]) | (Int(wav[offset + 1]) << 8)
            }
            func read32(_ offset: Int) -> Int { read(offset) | (read(offset + 2) << 16) }
            try check(
                wav[0..<4].elementsEqual("RIFF".utf8) && read32(4) == wav.count - 8
                    && wav[8..<16].elementsEqual("WAVEfmt ".utf8) && read32(16) == 16,
                "RIFF header"
            )
            try check(
                read(20) == 1 && read(22) == 1 && read32(24) == 48000 && read32(28) == 96000
                    && read(32) == 2 && read(34) == 16,
                "PCM format"
            )
            try check(wav[36..<40].elementsEqual("data".utf8) && read32(40) == count * 2, "PCM chunk")
            try check(read(44) == 0 && read(wav.count - 2) == 0, "Nonzero endpoint for \(cue)")
            var peak = 0
            for offset in stride(from: 44, to: wav.count, by: 2) {
                peak = max(peak, abs(Int(Int16(truncatingIfNeeded: read(offset)))))
            }
            try check(peak > 0 && peak < Int(Int16.max), "Silent or clipped cue \(cue)")
        }
        return "\(SoundFeedback.Cue.allCases.count) mono 48 kHz 16-bit cues"
    }
}

private struct StubUIModelProvider: ModelProvider {
    var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "stub-ui-test",
            displayName: "Stub",
            authMode: .subscriptionCLI,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: "stub",
            availableModels: ["stub"],
            notes: "Test stub"
        )
    }

    func healthCheck() async -> ProviderHealth {
        ProviderHealth(providerID: "stub-ui-test", available: true, reason: "OK", capabilities: capabilities)
    }

    func decide(context: TurnContext) async throws -> ModelDecision {
        ModelDecision(spokenReply: "Done", statusLabel: "Done", done: true)
    }
}
