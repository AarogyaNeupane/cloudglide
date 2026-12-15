import Foundation
import CloudglideCore
import CloudglideMacOS

enum SpeculativeIntentTests {
    actor RecordingEffects: SpeculationEffects {
        var resolvedApps: [String] = []
        var resolvedHosts: [String] = []
        var launched: [String] = []
        var rolledBack: [HiddenLaunchHandle] = []
        let delayMs: UInt64

        init(delayMs: UInt64 = 0) { self.delayMs = delayMs }

        private func pause() async {
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
        }

        func resolveApplication(_ name: String) async -> Bool {
            await pause()
            resolvedApps.append(name)
            return true
        }

        func resolveHost(_ host: String) async -> Bool {
            await pause()
            resolvedHosts.append(host)
            return true
        }

        func launchHidden(_ name: String) async -> HiddenLaunchHandle? {
            await pause()
            launched.append(name)
            return HiddenLaunchHandle(pid: Int32(100 + launched.count), bundleID: "test.\(name)", appName: name)
        }

        func rollback(_ handle: HiddenLaunchHandle) async -> Bool {
            rolledBack.append(handle)
            return true
        }
    }

    static func runAll() async throws {
        try predictor()
        try await controllerPreparesInvisibleWorkOnly()
        try await controllerRollsBackWrongHiddenLaunch()
        try await controllerKeepsCorrectHiddenLaunch()
        try await controllerNeverWaitsForEffects()
        try await controllerIgnoresStaleUtterances()
        try voiceDetectorEndpointCandidate()
        try prewarmerRefusesSensitiveApps()
    }

    static func predictor() throws {
        let p = SpeculativeIntentPredictor()
        let cases: [(String, String?)] = [
            ("Sube este video a YouTube Studio", "web:studio.youtube.com"),
            ("Súbeme el último video a YouTube Studio, por favor", "web:studio.youtube.com"),
            ("Upload this video to YouTube Studio", "web:studio.youtube.com"),
            ("Abre la calculadora", "app:calculator"),
            ("Open Calculator", "app:calculator"),
            ("Oye, ¿puedes abrir el ajedrez?", "app:chess"),
            ("Pon música relajante en Spotify", "app:spotify"),
            ("Busca en Google el clima de Bogotá", "web:www.google.com"),
            ("Search for cheap flights to Madrid", "web:www.google.com"),
            ("Abre Gmail y responde el último correo", "web:mail.google.com"),
            ("Abre YouTube Music", "web:music.youtube.com"),
            ("Pon la canción de Shakira en YouTube", "web:www.youtube.com"),
            ("Abre YouTube, no, mejor abre Spotify", "app:spotify"),
            ("Open Safari, actually open Chess instead", "app:chess"),
            ("Abre Figma", "app:figma"),
            ("¿Qué es YouTube Studio?", nil),
            ("What is on my screen right now?", nil),
            ("Open the calendar, actually, never mind", nil),
            ("No abras Spotify", nil),
            ("Cuando termine, abre Safari", nil),
            ("Haz scroll hacia abajo", nil),
            ("Escribe hola mundo", nil),
            ("", nil)
        ]
        for (text, expected) in cases {
            try expectEqual(p.predict(text)?.target.key, expected, "predict(\(text))")
        }
        let growing = try unwrap(p.predict("Sube este video a YouTube"))
        try expect(growing.targetMayGrow, "A trailing 'YouTube' can still become 'YouTube Studio'")
        let complete = try unwrap(p.predict("Sube este video a YouTube Studio"))
        try expect(!complete.targetMayGrow && complete.confidence > growing.confidence, "A complete target outranks a growing one")
        try expect(p.predict(String(repeating: "abre ", count: 80)) == nil, "Overlong transcripts are ignored")
    }

    static func controllerPreparesInvisibleWorkOnly() async throws {
        let effects = RecordingEffects()
        let controller = SpeculationController(effects: effects)
        await controller.beginUtterance(1)
        try expect(await controller.observePartial("Sube este video a", utterance: 1).isEmpty, "No target yet")
        let first = await controller.observePartial("Sube este video a YouTube Studio", utterance: 1)
        try expectEqual(first.map(\.action), [.resolveHost("studio.youtube.com")])
        let repeated = await controller.observePartial("Sube este video a YouTube Studio", utterance: 1)
        try expect(repeated.isEmpty, "The same preparation is dispatched once per utterance")
        await controller.beginUtterance(2)
        for _ in 0..<4 { await controller.observePartial("Abre la calculadora", utterance: 2) }
        await controller.drain()
        try expectEqual(await effects.launched, [], "Hidden launches stay off unless the policy allows them")
        try expectEqual(await effects.resolvedApps, ["Calculator"])
        try expectEqual(await controller.finalize("Abre la calculadora", utterance: 2), .hit(.application(name: "Calculator")))
    }

    static func controllerRollsBackWrongHiddenLaunch() async throws {
        let effects = RecordingEffects()
        let controller = SpeculationController(policy: SpeculationPolicy(allowBackgroundLaunch: true), effects: effects)
        await controller.beginUtterance(1)
        await controller.observePartial("Abre la calculadora", utterance: 1)
        try expect(await effects.launched.isEmpty, "One partial is not enough for a background launch")
        let second = await controller.observePartial("Abre la calculadora y", utterance: 1)
        try expect(second.contains { $0.action == .launchHidden("Calculator") }, "Stable high-confidence target launches hidden")
        let verdict = await controller.finalize("Abre la calculadora, no, mejor abre Notas", utterance: 1)
        guard case .miss(_, let final) = verdict else { throw TestFailure(message: "Expected miss, got \(verdict)") }
        try expectEqual(final, .application(name: "Notes"))
        await controller.drain()
        try expectEqual(await effects.rolledBack.map(\.appName), ["Calculator"])
        let ledger = await controller.ledger
        try expect(ledger.misses == 1 && ledger.rollbacks == 1 && ledger.wastedActions == 2, "Ledger counts waste: \(ledger)")

        await controller.beginUtterance(2)
        await controller.observePartial("Open Chess", utterance: 2)
        await controller.observePartial("Open Chess and", utterance: 2)
        await controller.cancel(utterance: 2)
        await controller.drain()
        try expectEqual(await effects.rolledBack.map(\.appName), ["Calculator", "Chess"], "Cancellation undoes hidden launches")
    }

    static func controllerKeepsCorrectHiddenLaunch() async throws {
        let effects = RecordingEffects()
        let controller = SpeculationController(policy: SpeculationPolicy(allowBackgroundLaunch: true), effects: effects)
        await controller.beginUtterance(7)
        await controller.observePartial("Open Chess", utterance: 7)
        await controller.observePartial("Open Chess and start", utterance: 7)
        try expectEqual(await controller.finalize("Open Chess and start a new game", utterance: 7), .hit(.application(name: "Chess")))
        await controller.beginUtterance(8)
        await controller.drain()
        try expectEqual(await effects.launched, ["Chess"])
        try expect(await effects.rolledBack.isEmpty, "A confirmed launch is handed to the committed turn")
    }

    static func controllerNeverWaitsForEffects() async throws {
        let effects = RecordingEffects(delayMs: 1_500)
        let controller = SpeculationController(policy: SpeculationPolicy(allowBackgroundLaunch: true), effects: effects)
        await controller.beginUtterance(1)
        let start = MonotonicClock.nowMs()
        await controller.observePartial("Open Chess", utterance: 1)
        await controller.observePartial("Open Chess now", utterance: 1)
        _ = await controller.finalize("Open Calculator", utterance: 1)
        let elapsed = MonotonicClock.nowMs() - start
        try expect(elapsed < 100, "Observing and finalizing must not wait for slow effects (took \(elapsed) ms)")
        await controller.drain()
        try expectEqual(await effects.rolledBack.map(\.appName), ["Chess"], "A launch still in flight at finalize is undone when it lands")
    }

    static func controllerIgnoresStaleUtterances() async throws {
        let effects = RecordingEffects()
        let controller = SpeculationController(effects: effects)
        await controller.beginUtterance(3)
        try expect(await controller.observePartial("Open Chess", utterance: 2).isEmpty, "Old utterance ids are ignored")
        try expectEqual(await controller.finalize("Open Chess", utterance: 2), .idle)
        try expectEqual(await controller.finalize("Open Chess", utterance: 3), .idle)
    }

    static func voiceDetectorEndpointCandidate() throws {
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        func noise(_ amp: Float) -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float((seed >> 33) & 0xFFFF) / 32768.0 - 1.0) * amp
        }
        func speech(_ count: Int, from start: Int) -> [[Float]] {
            (0..<count).map { f in
                (0..<SpeechVADEngine.frameSamples).map { i in
                    let t = Float((start + f) * SpeechVADEngine.frameSamples + i) / 16000
                    return (sin(2 * .pi * 155 * t) * 0.5 + sin(2 * .pi * 465 * t) * 0.35 + sin(2 * .pi * 930 * t) * 0.15) * 0.13 + noise(0.004)
                }
            }
        }
        func silence(_ count: Int) -> [[Float]] {
            (0..<count).map { _ in (0..<SpeechVADEngine.frameSamples).map { _ in noise(0.004) } }
        }
        func run(_ frames: [[Float]]) -> (candidates: [[Float]], revoked: Int, finals: [[Float]], candidateAt: [Int], finalAt: [Int]) {
            var vad = SpeechVADEngine()
            var out: ([[Float]], Int, [[Float]], [Int], [Int]) = ([], 0, [], [], [])
            for (i, f) in frames.enumerated() {
                for e in vad.processFrame(f[...], timestampMs: Double(i) * 10).events {
                    switch e {
                    case .endpointCandidate(let s): out.0.append(s); out.3.append(i)
                    case .endpointCandidateRevoked: out.1 += 1
                    case .utteranceCompleted(let s, _): out.2.append(s); out.4.append(i)
                    default: break
                    }
                }
            }
            return out
        }

        let plain = run(silence(20) + speech(90, from: 20) + silence(80))
        try expectEqual(plain.candidates.count, 1)
        try expectEqual(plain.finals.count, 1)
        try expect(plain.candidates[0] == plain.finals[0], "The candidate is exactly the clip the endpoint delivers")
        try expect(plain.finalAt[0] - plain.candidateAt[0] >= 20, "The candidate arrives at least 200 ms before the endpoint")

        let paused = run(silence(20) + speech(80, from: 20) + silence(28) + speech(80, from: 128) + silence(80))
        try expectEqual(paused.finals.count, 1, "A 280 ms pause stays one utterance")
        try expectEqual(paused.revoked, 1, "Resumed speech revokes the first candidate")
        try expectEqual(paused.candidates.count, 2)
        try expect(paused.candidates[0] != paused.finals[0], "The revoked candidate does not match the final clip")
        try expect(paused.candidates[1] == paused.finals[0], "The last candidate matches the final clip")
    }

    static func prewarmerRefusesSensitiveApps() throws {
        try expect(!SpeculativePrewarmer.mayLaunchHidden(appName: "Terminal", bundleID: "com.apple.Terminal"), "Terminals never launch speculatively")
        try expect(!SpeculativePrewarmer.mayLaunchHidden(appName: "Keychain Access", bundleID: "com.apple.keychainaccess"), "Credential apps never launch speculatively")
        try expect(!SpeculativePrewarmer.mayLaunchHidden(appName: "Cloudglide", bundleID: "dev.cloudglide.desktop"), "Cloudglide never launches itself")
        try expect(SpeculativePrewarmer.mayLaunchHidden(appName: "Chess", bundleID: "com.apple.Chess"), "Ordinary apps are eligible")
    }

    static func unwrap<T>(_ value: T?, file: String = #fileID, line: Int = #line) throws -> T {
        guard let value else { throw TestFailure(message: "\(file):\(line) - unexpected nil") }
        return value
    }
}
