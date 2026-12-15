import Foundation
import CloudglideCore
import CloudglideMacOS

enum SpeculativeIntentTests {
    actor RecordingEffects: SpeculationEffects {
        var resolvedApps: [String] = []
        var resolvedHosts: [String] = []
        let delayMs: UInt64

        init(delayMs: UInt64 = 0) { self.delayMs = delayMs }

        func resolveApplication(_ name: String) async -> Bool {
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            guard !Task.isCancelled else { return false }
            resolvedApps.append(name)
            return true
        }

        func resolveHost(_ host: String) async -> Bool {
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            guard !Task.isCancelled else { return false }
            resolvedHosts.append(host)
            return true
        }
    }

    static func runAll() async throws {
        try predictor()
        try await controllerPreparesOncePerTarget()
        try await controllerClassifiesHitsAndMisses()
        try await controllerNeverWaitsForEffects()
        try await controllerRejectsLateAndOutOfOrderMessages()
        try await controllerReleasesFinishedEffects()
        try voiceDetectorEndpointCandidate()
        try prewarmerAcceptsOnlyHostnames()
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
            ("Search for Chess strategies", "web:www.google.com"),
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

    static func controllerPreparesOncePerTarget() async throws {
        let effects = RecordingEffects()
        let controller = SpeculationController(effects: effects)
        await controller.beginUtterance(1)
        try expect(await controller.observePartial("Sube este video a", utterance: 1).isEmpty, "No target yet")
        let first = await controller.observePartial("Sube este video a YouTube Studio", utterance: 1)
        try expectEqual(first.map(\.action), [.resolveHost("studio.youtube.com")])
        try expect(await controller.observePartial("Sube este video a YouTube Studio", utterance: 1).isEmpty,
                   "The same preparation is dispatched once per utterance")
        try expect(await controller.observePartial("Sube este video a YouTube", utterance: 1).isEmpty,
                   "A growing target below the threshold prepares nothing")
        await controller.drain()
        try expectEqual(await effects.resolvedHosts, ["studio.youtube.com"])
    }

    static func controllerClassifiesHitsAndMisses() async throws {
        let controller = SpeculationController(effects: RecordingEffects())
        await controller.beginUtterance(1)
        await controller.observePartial("Abre la calculadora", utterance: 1)
        try expectEqual(await controller.finalize("Abre la calculadora", utterance: 1), .hit(.application(name: "Calculator")))

        await controller.beginUtterance(2)
        await controller.observePartial("Abre la calculadora", utterance: 2)
        let verdict = await controller.finalize("Abre la calculadora, no, mejor abre Notas", utterance: 2)
        try expectEqual(verdict, .miss(predicted: [.application(name: "Calculator")], final: .application(name: "Notes")))

        await controller.beginUtterance(3)
        try expectEqual(await controller.finalize("Haz scroll hacia abajo", utterance: 3), .idle)
        let ledger = await controller.ledger
        try expect(ledger.hits == 1 && ledger.misses == 1 && ledger.idle == 1 && ledger.wastedActions == 1, "Ledger: \(ledger)")
    }

    static func controllerNeverWaitsForEffects() async throws {
        let effects = RecordingEffects(delayMs: 1_500)
        let controller = SpeculationController(effects: effects)
        await controller.beginUtterance(1)
        let start = MonotonicClock.nowMs()
        await controller.observePartial("Open Chess", utterance: 1)
        await controller.observePartial("Open GitHub", utterance: 1)
        _ = await controller.finalize("Open GitHub", utterance: 1)
        let elapsed = MonotonicClock.nowMs() - start
        try expect(elapsed < 100, "Observing and finalizing must not wait for slow effects (took \(elapsed) ms)")
        await controller.drain()
        try expectEqual(await effects.resolvedApps, [], "A lookup for a target the final transcript dropped is cancelled")
        try expectEqual(await effects.resolvedHosts, ["github.com"], "The confirmed target's lookup completes")

        await controller.beginUtterance(2)
        await controller.observePartial("Open Chess", utterance: 2)
        await controller.cancel(utterance: 2)
        await controller.drain()
        try expectEqual(await effects.resolvedApps, [], "Cancelling an utterance cancels its pending lookups")
    }

    static func controllerRejectsLateAndOutOfOrderMessages() async throws {
        let effects = RecordingEffects()
        let controller = SpeculationController(effects: effects)
        await controller.beginUtterance(1)
        await controller.cancel(utterance: 1)
        try expect(await controller.observePartial("Open Chess", utterance: 1).isEmpty, "A cancelled utterance accepts no partials")

        await controller.beginUtterance(2)
        _ = await controller.finalize("Open Chess", utterance: 2)
        try expect(await controller.observePartial("Open Chess", utterance: 2).isEmpty, "A finalized utterance accepts no partials")

        await controller.cancel(utterance: 5)
        await controller.beginUtterance(5)
        try expect(await controller.observePartial("Open Chess", utterance: 5).isEmpty, "A cancel delivered before its begin keeps the utterance closed")

        await controller.beginUtterance(7)
        await controller.beginUtterance(6)
        try expect(await controller.observePartial("Open Chess", utterance: 6).isEmpty, "A late begin cannot reopen an older utterance")
        try expectEqual(await controller.observePartial("Open Chess", utterance: 7).count, 1, "The newest utterance stays open")
        await controller.drain()
        try expectEqual(await effects.resolvedApps, ["Chess"])
    }

    static func controllerReleasesFinishedEffects() async throws {
        let controller = SpeculationController(effects: RecordingEffects())
        for id in UInt64(1)...200 {
            await controller.beginUtterance(id)
            await controller.observePartial("Open GitHub", utterance: id)
            _ = await controller.finalize("Open GitHub", utterance: id)
        }
        for _ in 0..<200 where await controller.pendingEffectCount > 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try expectEqual(await controller.pendingEffectCount, 0, "Completed effects must not be retained")
    }

    static func voiceDetectorEndpointCandidate() throws {
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        func noise(_ amp: Float) -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float((seed >> 33) & 0xFFFF) / 32768.0 - 1.0) * amp
        }
        func speech(_ count: Int, from start: Int, amp: Float = 0.13) -> [[Float]] {
            (0..<count).map { f in
                (0..<SpeechVADEngine.frameSamples).map { i in
                    let t = Float((start + f) * SpeechVADEngine.frameSamples + i) / 16000
                    return (sin(2 * .pi * 155 * t) * 0.5 + sin(2 * .pi * 465 * t) * 0.35 + sin(2 * .pi * 930 * t) * 0.15) * amp + noise(0.004)
                }
            }
        }
        func silence(_ count: Int) -> [[Float]] {
            (0..<count).map { _ in (0..<SpeechVADEngine.frameSamples).map { _ in noise(0.004) } }
        }
        struct Run {
            var candidates: [[Float]] = []
            var revoked = 0
            var finals: [[Float]] = []
            var candidateAt: [Int] = []
            var finalAt: [Int] = []
        }
        func run(_ frames: [[Float]], manualFinishAt: Int? = nil) -> Run {
            var vad = SpeechVADEngine()
            var out = Run()
            for (i, f) in frames.enumerated() {
                if i == manualFinishAt {
                    if case .utteranceCompleted(let s, _)? = vad.finishUtterance(extraSamples: Array(f)) {
                        out.finals.append(s)
                        out.finalAt.append(i)
                    }
                    break
                }
                for e in vad.processFrame(f[...], timestampMs: Double(i) * 10).events {
                    switch e {
                    case .endpointCandidate(let s): out.candidates.append(s); out.candidateAt.append(i)
                    case .endpointCandidateRevoked: out.revoked += 1
                    case .utteranceCompleted(let s, _): out.finals.append(s); out.finalAt.append(i)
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

        let manual = run(silence(20) + speech(90, from: 20) + silence(30), manualFinishAt: 135)
        try expectEqual(manual.candidates.count, 1)
        try expect(manual.finals.first == manual.candidates.first, "A manual finish after the candidate delivers the same clip")

        let weakTail = run(silence(20) + speech(100, from: 20) + speech(44, from: 120, amp: 0.043) + silence(80))
        try expectEqual(weakTail.finals.count, 1)
        try expect(weakTail.candidates.allSatisfy { $0 == weakTail.finals[0] },
                   "No candidate may be emitted for a clip the noise-deadlock trim will shorten")
    }

    static func prewarmerAcceptsOnlyHostnames() throws {
        try expect(SpeculativePrewarmer.isPlainHostname("studio.youtube.com"), "Ordinary hostnames resolve")
        for bad in ["", "localhost", "-a.com", "a..com", "a.com/x", "user@a.com", String(repeating: "a", count: 250) + ".com"] {
            try expect(!SpeculativePrewarmer.isPlainHostname(bad), "\(bad) must be rejected")
        }
    }

    static func unwrap<T>(_ value: T?, file: String = #fileID, line: Int = #line) throws -> T {
        guard let value else { throw TestFailure(message: "\(file):\(line) - unexpected nil") }
        return value
    }
}
