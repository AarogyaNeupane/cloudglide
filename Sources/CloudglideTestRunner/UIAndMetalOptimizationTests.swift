import Combine
import Foundation
import Metal
import os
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
            ("Feedback WAV buffers", testSoundFeedback),
            ("Shared persistent HTTP session and parsing", testSharedDirectAPISessionAndParsing),
            ("Claude & ACP ordered JSONL framing", testPersistentSessionOrderedFraming),
            ("Voice capture hover & PTT re-warm", testVoicePrearmAndPushToTalk)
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

    static func testSharedDirectAPISessionAndParsing() async throws -> String {
        let s1 = DirectAPIHTTP.sharedSession
        let s2 = DirectAPIHTTP.sharedSession
        try check(s1 === s2, "DirectAPIHTTP.sharedSession must be a single persistent instance")

        let cfg = s1.configuration
        try check(cfg.urlCache == nil, "Persistent API session must keep urlCache nil (0 RAM overhead)")
        try check(cfg.httpCookieStorage == nil, "Persistent API session must disable cookie storage")
        try check(cfg.urlCredentialStorage == nil, "Persistent API session must disable credential storage")
        try check(cfg.httpShouldSetCookies == false, "Persistent API session must not set cookies")
        try check(cfg.requestCachePolicy == .reloadIgnoringLocalCacheData, "Persistent API session must bypass local cache")
        try check(cfg.waitsForConnectivity == false, "Persistent API session must fail fast instead of waiting for connectivity")
        try check(cfg.httpMaximumConnectionsPerHost == 6, "Persistent API session must cap at 6 connections per host")
        try check(cfg.tlsMinimumSupportedProtocolVersion == .TLSv12, "Persistent API session must enforce TLS 1.2+")
        try check(DirectAPIHTTP.userAgent.hasPrefix("Cloudglide/"), "Cached User-Agent must identify Cloudglide")

        // Verify per-request timeout propagation and NoRedirectDelegate enforcement using a real URLSession + URLProtocol.
        let testConfig = DirectAPIHTTP.makeSessionConfiguration()
        testConfig.protocolClasses = [DirectAPIStubURLProtocol.self]
        let stubSession = DirectAPIHTTP.makeSession(configuration: testConfig)
        defer { stubSession.invalidateAndCancel() }

        var okReq = URLRequest(url: URL(string: "https://stub.cloudglide.test/ok")!, timeoutInterval: 17)
        okReq.httpMethod = "POST"
        okReq.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
        let (okData, okStatus) = try await DirectAPIHTTP.send(okReq, using: stubSession)
        try check(okStatus == 200, "Expected 200 from URLProtocol stub")
        try check(String(decoding: okData, as: UTF8.self) == "timeout=17", "Per-request timeoutInterval must reach URLSession")

        var redirectReq = URLRequest(url: URL(string: "https://stub.cloudglide.test/redirect")!, timeoutInterval: 9)
        redirectReq.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
        DirectAPIStubURLProtocol.resetRedirectProbe()
        let (_, redirectStatus) = try await DirectAPIHTTP.send(redirectReq, using: stubSession)
        try check(redirectStatus == 302 && !DirectAPIStubURLProtocol.sawLeakedRedirect,
                  "NoRedirectDelegate must block HTTP redirects so auth headers never leak")

        // Verify cached token accounting & reasoning-part filtering in OpenAICompatibleProvider and OpenRouterProvider.
        let openAIBody = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": [
                        ["type": "text", "thought": true, "text": #"{"spokenReply":"LEAKED THOUGHT","done":true}"#],
                        ["type": "text", "text": #"{"actions":[],"spokenReply":"Clean reply","done":true,"needsVerification":false}"#]
                    ]
                ]
            ]],
            "usage": [
                "prompt_tokens": 500,
                "completion_tokens": 42,
                "prompt_tokens_details": ["cached_tokens": 320],
                "cost": 0.0012
            ]
        ])
        let parsedOpenAI = try OpenAICompatibleProvider.parseCompletion(openAIBody)
        try check(parsedOpenAI.spokenReply == "Clean reply", "OpenAICompatibleProvider must ignore thought blocks")
        try check(parsedOpenAI.usage?.inputTokens == 500 && parsedOpenAI.usage?.cachedInputTokens == 320 && parsedOpenAI.usage?.outputTokens == 42,
                  "OpenAICompatibleProvider must parse cached prompt tokens")

        let ctx = TurnContext(
            turnID: "http-opt",
            taskID: 1,
            taskTitle: "HTTP Opt",
            userInstruction: "Check",
            frame: makeFrame(jpegData: Data()),
            recentHistory: [],
            memoryContext: "",
            previousOutcomes: [],
            stepIndex: 0,
            maxSteps: 1,
            displayChangedSinceLastStep: false
        )
        let orProvider = OpenRouterProvider(apiKey: "fake-or-key") { _ in (openAIBody, 200) }
        let orDecision = try await orProvider.decide(context: ctx)
        try check(orDecision.spokenReply == "Clean reply", "OpenRouterProvider must filter thought blocks")

        let cancelledGo = OpenCodeGoProvider(key: "unit-test") { _ in throw URLError(.cancelled) }
        do {
            _ = try await cancelledGo.decide(context: ctx)
            throw Failure("URLError.cancelled must surface as CancellationError in OpenCodeGoProvider")
        } catch is CancellationError {}

        return "Single persistent HTTP/2+3 session, no-redirect, timeout & usage verified"
    }

    static func testPersistentSessionOrderedFraming() async throws -> String {
        let python = CancellableProcess.findExecutable("python3") ?? "/usr/bin/python3"

        let claudeScript = #"""
        import json, sys, time
        def emit(obj, eol="\r\n"):
            return (json.dumps(obj, ensure_ascii=False) + eol).encode("utf-8")
        def write(data):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        for _ in sys.stdin:
            parts = [
                '{"actions":[{"kind":"click","x":12,"y":34,"reason":"Step 1"}],',
                '"annotations":[],"statusLabel":"Café 🌍",',
                '"spokenReply":"Done Café 🌍","done":true,"needsVerification":false}'
            ]
            stream = b"".join(
                emit({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":p}}})
                for p in parts
            )
            full_text = "".join(parts)
            # Split right inside multi-byte UTF-8 sequences and CRLF boundaries
            idx1 = stream.index("é".encode()) + 1
            idx2 = stream.index("🌍".encode()) + 2
            write(stream[:idx1])
            time.sleep(0.004)
            write(stream[idx1:idx2])
            time.sleep(0.004)
            write(stream[idx2:])
            # Emit final result line WITHOUT trailing newline to test EOF flush
            write(emit({"type":"result","is_error":False,"result":full_text,"usage":{"input_tokens":100,"cache_read_input_tokens":80,"output_tokens":20}}, eol=""))
            break
        """#

        let acpScript = #"""
        import json, sys, time
        def emit(obj, eol="\r\n"):
            return (json.dumps(obj, ensure_ascii=False) + eol).encode("utf-8")
        def write(data):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        for line in sys.stdin:
            msg = json.loads(line)
            mid = msg.get("id")
            m = msg.get("method")
            if m == "initialize":
                write(emit({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}))
            elif m == "session/new":
                write(emit({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"s-frag"}}))
            elif m == "session/prompt":
                parts = [
                    '{"actions":[{"kind":"click","x":56,"y":78,"reason":"First"},',
                    '{"kind":"click","x":90,"y":12,"reason":"Second"}],',
                    '"spokenReply":"ACP Café 🌍","done":true,"needsVerification":false}'
                ]
                thought = emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-frag","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"{\"spokenReply\":\"WRONG\"}"}}}})
                updates = b"".join(
                    emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-frag","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":p}}}})
                    for p in parts
                )
                payload = thought + updates
                cut = payload.index("🌍".encode()) + 2
                write(payload[:cut])
                time.sleep(0.004)
                write(payload[cut:] + emit({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn","usage":{"inputTokens":90,"cachedReadTokens":50,"outputTokens":15}}}, eol=""))
                break
        """#

        async let claudeCheck: Void = {
            let session = ClaudePersistentSession(claudePath: python, model: "sonnet", overrideArguments: ["-u", "-c", claudeScript])
            let deltas = OSAllocatedUnfairLock(initialState: [String]())
            let res: ClaudePersistentSession.TurnResult
            do {
                res = try await session.sendTurn(userText: "Frag", imageBase64: "", timeoutSeconds: 5.0) { delta in
                    deltas.withLock { $0.append(delta) }
                }
            } catch {
                await session.shutdown()
                throw error
            }
            await session.shutdown()
            let received = deltas.withLock { $0 }
            try check(received.count == 3 && received.joined() == res.text, "Claude deltas lost or reordered under fragmented UTF-8/CRLF")
            let decision = try DecisionPrompt.parseDecision(from: res.text, usage: res.usage)
            try check(decision.spokenReply == "Done Café 🌍" && decision.actions.count == 1, "Claude EOF trailing-line result mismatch")
            try check(res.usage?.cachedInputTokens == 80, "Claude usage parse mismatch")
        }()

        async let acpCheck: Void = {
            let provider = ACPProvider(
                agentID: "mock-ordered",
                displayName: "Mock Ordered",
                commandPath: python,
                commandArgs: ["-u", "-c", acpScript]
            )
            let streamCtx = TurnContext(
                turnID: "acp-frag",
                taskID: 2,
                taskTitle: "ACP Frag",
                userInstruction: "Frag",
                frame: makeFrame(jpegData: Data()),
                recentHistory: [],
                memoryContext: "",
                previousOutcomes: [],
                stepIndex: 0,
                maxSteps: 1,
                displayChangedSinceLastStep: false
            )
            let streamedReasons = OSAllocatedUnfairLock(initialState: [String]())
            let decision: ModelDecision
            do {
                decision = try await provider.decideStreaming(context: streamCtx) { chunk in
                    if case .action(let action, let index) = chunk {
                        // Delay the first action longer than the second to prove strictly ordered AsyncStream drain.
                        if index == 0 {
                            try? await Task.sleep(for: .milliseconds(4))
                        }
                        streamedReasons.withLock { $0.append("\(index):\(action.reason)") }
                    }
                }
            } catch {
                await provider.shutdown()
                throw error
            }
            await provider.shutdown()
            try check(streamedReasons.withLock { $0 } == ["0:First", "1:Second"],
                      "ACP decideStreaming must drain actions strictly in wire order before returning")
            try check(decision.spokenReply == "ACP Café 🌍" && decision.actions.count == 2,
                      "ACP EOF trailing-line result or thought filtering mismatch")
            try check(decision.usage?.cachedInputTokens == 50, "ACP usage parse mismatch")
        }()

        _ = try await (claudeCheck, acpCheck)
        return "Claude & ACP fragmented UTF-8/CRLF deltas, ordered drain & EOF flush verified"
    }

    @MainActor
    static func testVoicePrearmAndPushToTalk() async throws -> String {
        let store = try MemoryStore(databasePath: ":memory:")
        let vm = CloudglideViewModel(memoryStore: store, initialProvider: StubUIModelProvider(), startBackgroundServices: false)
        let runs = OSAllocatedUnfairLock(initialState: 0)
        vm.voicePrearmHandlerForTesting = {
            runs.withLock { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(4))
        }

        // Hover while dragging must NOT trigger prearm.
        vm.isDraggingIsland = true
        vm.hovered = true
        try check(vm.voicePrearmScheduledCount == 0, "Dragging hover must not schedule voice prearm")
        vm.hovered = false
        vm.isDraggingIsland = false

        // First real hover schedules an async utility prearm.
        vm.hovered = true
        try check(vm.voicePrearmScheduledCount == 1, "Hovering island must schedule voice prearm")

        // Immediate re-hover while in-flight or within hover cooldown must coalesce.
        vm.hovered = false
        vm.hovered = true
        try check(vm.voicePrearmScheduledCount == 1, "Coalesced hover must not schedule duplicate prearm")

        try await Task.sleep(for: .milliseconds(15))
        try check(runs.withLock { $0 } == 1, "Hover prearm task must execute")

        // Re-hovering inside the 2s cooldown window stays suppressed.
        vm.hovered = false
        vm.hovered = true
        try check(vm.voicePrearmScheduledCount == 1, "Hover cooldown must suppress rapid repeat prearms")

        // Explicit prearmVoiceCapture() (used by PTT / voice start) bypasses hover cooldown immediately.
        vm.prearmVoiceCapture()
        try check(vm.voicePrearmScheduledCount == 2, "Explicit prearmVoiceCapture must bypass hover cooldown")
        try await Task.sleep(for: .milliseconds(15))
        try check(runs.withLock { $0 } == 2, "Explicit prearm task must execute")

        await vm.shutdown()
        return "Hover cooldown, drag guard, coalescing & PTT bypass verified"
    }
}

private final class DirectAPIStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let leakedLock = OSAllocatedUnfairLock(initialState: false)
    static var sawLeakedRedirect: Bool { leakedLock.withLock { $0 } }
    static func resetRedirectProbe() { leakedLock.withLock { $0 = false } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "stub.cloudglide.test" || request.url?.host == "evil.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == "evil.example" {
            Self.leakedLock.withLock { $0 = true }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("LEAKED".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.path == "/redirect" {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example/leak"]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://evil.example/leak")!), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body = Data("timeout=\(Int(request.timeoutInterval))".utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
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
