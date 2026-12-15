import Foundation
import CloudglideCore
import CloudglideMacOS

enum VoiceOptimizationTests {
    private typealias VAD = SpeechVADEngine
    private static let frameSize = VAD.frameSamples

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func check(_ passed: Bool, _ message: @autoclosure () -> String, line: Int = #line) throws {
        if !passed { throw Failure(description: "Line \(line) — \(message())") }
    }

    static func runAll() async throws -> [(name: String, passed: Bool, durationMs: Double, detail: String)] {
        var results: [(String, Bool, Double, String)] = []
        func run<T>(_ name: String, _ test: () async throws -> T) async {
            let start = DispatchTime.now().uptimeNanoseconds
            let passed: Bool
            let detail: String
            do {
                detail = try await test() as? String ?? "OK"
                passed = true
            } catch {
                detail = String(describing: error)
                passed = false
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            results.append((name, passed, ms, detail))
        }
        await run("testRingBufferVADCorrectness", testRingBufferVADCorrectness)
        await run("testPitchPeriodicityParityAndBenchmark", testPitchPeriodicityParityAndBenchmark)
        await run("testPushToTalkImmediateEndpointing", testPushToTalkImmediateEndpointing)
        await run("testPushToTalkMidHoldPauseImmunity", testPushToTalkMidHoldPauseImmunity)
        await run("testConditionForSTT", testConditionForSTT)
        await run("testGlobalHotkeyManagerModesAndStateMachine", testGlobalHotkeyManagerModesAndStateMachine)
        await run("testAudioCaptureServicePushToTalkAndIdleState", testAudioCaptureServicePushToTalkAndIdleState)
        return results
    }

    private static func tone(_ hz: Float, frames: Int, amplitude: Float = 0.14) -> [Float] {
        let step = 2 * Float.pi * hz / Float(VAD.sampleRate)
        return (0..<(frames * frameSize)).map { amplitude * sin(Float($0) * step) }
    }

    private struct Noise {
        var seed: UInt64 = 0x5EED_CAFE_1234_5678

        mutating func sample(_ amplitude: Float) -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float((seed >> 33) & 0xFFFF) / 32768 - 1) * amplitude
        }
    }

    // Count events as they arrive so a long hold never retains all of its preview buffers.
    private struct Stream {
        var vad = VAD()
        var timeMs = 0.0
        var starts = 0, candidates = 0, revocations = 0, finals = 0, previews = 0

        mutating func feed(_ samples: [Float]) {
            for i in stride(from: 0, to: samples.count, by: frameSize) {
                timeMs += VAD.frameDurationMs
                for event in vad.processFrame(samples[i..<(i + frameSize)], timestampMs: timeMs).events {
                    switch event {
                    case .speechStarted: starts += 1
                    case .endpointCandidate: candidates += 1
                    case .endpointCandidateRevoked: revocations += 1
                    case .utteranceCompleted: finals += 1
                    case .previewReady: previews += 1
                    }
                }
            }
        }
    }

    private static func completion(_ event: VAD.Event?, line: Int = #line) throws -> (samples: [Float], endMs: Double) {
        guard case .utteranceCompleted(let samples, let endMs)? = event else {
            throw Failure(description: "Line \(line) — expected immediate utterance completion")
        }
        return (samples, endMs)
    }

    static func testRingBufferVADCorrectness() async throws {
        let idle = (0..<(73 * frameSize)).map { Float($0) * 1e-7 }
        let speech = tone(200, frames: 16)
        for falseStart in [false, true] {
            var stream = Stream()
            var history = idle
            stream.feed(idle)
            try check(!stream.vad.inSpeech, "Idle samples opened speech")
            if falseStart {
                let click = tone(310, frames: 2)
                let pause = Array(idle.prefix(22 * frameSize))
                stream.feed(click)
                try check(stream.vad.inSpeech && !stream.vad.triggered, "Missing tentative speech")
                stream.feed(pause)
                try check(!stream.vad.inSpeech && stream.starts == 0, "False start was not aborted")
                history += click + pause
            }
            stream.feed(speech)
            let clip = try completion(stream.vad.finishUtterance())
            // Automatic VAD includes the onset frame in the rolling 300 ms window.
            history += speech.prefix(frameSize)
            let expected = Array(history.suffix(4_800)) + speech.dropFirst(frameSize)
            try check(stream.starts == 1 && clip.samples == expected, "Pre-roll mismatch, falseStart=\(falseStart)")
        }

        var stream = Stream()
        let frame = tone(200, frames: 1) // two complete periods, exact lag 80
        for i in 0..<4_000 {
            if i == 2_000 {
                stream.vad.resetUtterance()
                try check(!stream.vad.inSpeech && !stream.vad.triggered, "Utterance reset left speech active")
            }
            stream.feed(frame)
            let pitch = stream.vad.lastPitchPeriodicity
            try check(i < 2 ? pitch == 0 : (0.99...1).contains(pitch), "Pitch \(pitch) at frame \(i)")
        }
        stream.vad.pushToTalkActive = true
        stream.vad.resetAll()
        try check(!stream.vad.pushToTalkActive && !stream.vad.inSpeech && !stream.vad.triggered, "Incomplete reset")
        stream.feed(frame)
        try check(stream.vad.lastPitchPeriodicity == 0, "Pitch history survived resetAll")
        stream.vad.resetUtterance()
        stream.feed(idle)
        stream.vad.resetAll()
        _ = stream.vad.beginPushToTalk(timestampMs: 0)
        try check(stream.vad.endPushToTalk() == nil, "Pre-roll survived resetAll")
    }

    // Independent scalar oracle using the original filter, window, lag grid and normalization.
    private struct ScalarPitch {
        var previous: Float = 0, high: Float = 0, band: Float = 0
        var history: [Float] = []

        mutating func process(_ frame: ArraySlice<Float>) -> (level: Float, pitch: Float) {
            var energy: Float = 0
            for value in frame {
                let x = value.isFinite ? value : 0
                high = 0.918 * (high + x - previous)
                band += 0.57 * (high - band)
                previous = x
                energy += band * band
                history.append(band)
            }
            if history.count > 400 { history.removeFirst(history.count - 400) }
            let rms = sqrt(energy / 160)
            let level = min(1, rms * 10)
            guard rms > 0.0055, history.count >= 348 else { return (level, 0) }
            let base = history.count - 160
            var reference: Float = 0, best: Float = 0
            for i in stride(from: base, to: history.count, by: 2) {
                reference += history[i] * history[i]
            }
            guard reference > 1e-7 else { return (level, 0) }
            for lag in stride(from: 50, through: 188, by: 3) {
                var dot: Float = 0, shifted: Float = 0
                for i in stride(from: base, to: history.count, by: 2) {
                    let b = history[i - lag]
                    dot += history[i] * b
                    shifted += b * b
                }
                let norm = sqrt(reference * shifted)
                if norm > 1e-7 { best = max(best, dot / norm) }
            }
            return (level, min(1, best))
        }
    }

    @discardableResult
    static func testPitchPeriodicityParityAndBenchmark() async throws -> String {
        var noise = Noise()
        var signals = [Float(95), 155, 240, 310].map { ("\($0) Hz", tone($0, frames: 64)) }
        signals.append(("broadband", (0..<(100 * frameSize)).map { _ in noise.sample(0.1) }))
        signals.append(("silence", [Float](repeating: 0, count: 32 * frameSize)))
        var vad = VAD()
        var scalar = ScalarPitch()
        var timeMs = 0.0
        var worst: Float = 0
        for (name, samples) in signals {
            for i in stride(from: 0, to: samples.count, by: frameSize) {
                let frame = samples[i..<(i + frameSize)]
                let expected = scalar.process(frame)
                let actual = vad.processFrame(frame, timestampMs: timeMs)
                timeMs += VAD.frameDurationMs
                let error = abs(vad.lastPitchPeriodicity - expected.pitch)
                try check(error < 1e-4 && abs(actual.level - expected.level) < 1e-4,
                          "\(name) frame \(i / frameSize) expected \(expected), got \(actual.level), \(vad.lastPitchPeriodicity)")
                worst = max(worst, error)
            }
        }

        var source = Noise()
        let mixed = try benchmark(speechOnly: false, noise: &source)
        let voiced = try benchmark(speechOnly: true, noise: &source)
        let detail = String(format: "MIXED_10K %.3f us/frame, SPEECH_10K %.3f us/frame, max pitch error %.3g",
                            mixed, voiced, worst)
        // Direct swiftc -Onone builds need the debug budget even when DEBUG isn't defined.
        let slowest = max(mixed, voiced)
        try check(slowest < 3 || (_isDebugAssertConfiguration() && slowest < 50), detail)
        return detail
    }

    private static func benchmark(speechOnly: Bool, noise: inout Noise) throws -> Double {
        // Match the original 10,000-frame workload, including its seeded noise sequence.
        let frames: [[Float]] = (0..<10_000).map { f in
            let speaking = speechOnly || (40..<160).contains(f % 200)
            return (0..<frameSize).map { i in
                guard speaking else { return noise.sample(0.015) }
                let t = Float(f * frameSize + i) / 16_000
                let v = sin(2 * .pi * 155 * t) * 0.50
                      + sin(2 * .pi * 465 * t) * 0.35
                      + sin(2 * .pi * 930 * t) * 0.15
                return v * 0.14 + noise.sample(speechOnly ? 0.008 : 0.01)
            }
        }
        var warm = VAD()
        for i in 0..<500 { _ = warm.processFrame(frames[i][...], timestampMs: Double(i) * 10) }
        let start = DispatchTime.now().uptimeNanoseconds
        var vad = VAD()
        var levels: Float = 0
        var finals = 0
        for i in frames.indices {
            let (level, events) = vad.processFrame(frames[i][...], timestampMs: Double(i) * 10)
            levels += level
            for event in events {
                if case .utteranceCompleted = event { finals += 1 }
            }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        try check(levels > 0 && finals > 0, "Benchmark did not produce speech")
        return Double(elapsed) / 1_000 / Double(frames.count)
    }

    static func testPushToTalkImmediateEndpointing() async throws {
        let idle = (0..<(40 * frameSize)).map { Float($0) * 1e-7 }
        let speech = tone(200, frames: 1)
        let extra: [Float] = [0.01, -0.02, 0.03]
        var stream = Stream()
        stream.feed(idle)
        guard case .speechStarted? = stream.vad.beginPushToTalk(timestampMs: stream.timeMs) else {
            throw Failure(description: "Missing immediate start on key-down")
        }
        try check(stream.vad.inSpeech && stream.vad.triggered && stream.vad.pushToTalkActive, "Inactive after key-down")
        stream.feed(speech)
        let clip = try completion(stream.vad.endPushToTalk(extraSamples: extra))
        try check(clip.samples == Array(idle.suffix(4_800)) + speech + extra, "Lost pre-roll or partial frame")
        try check(clip.endMs == stream.timeMs && stream.starts == 0, "Wrong voice timestamp or duplicate start")
        try check(!stream.vad.pushToTalkActive && !stream.vad.inSpeech && !stream.vad.triggered, "Still active on release")
        try check(stream.vad.endPushToTalk() == nil, "Duplicate completion")

        stream = Stream()
        stream.vad.pushToTalkActive = true
        stream.feed(idle)
        try check(stream.starts == 0 && !stream.vad.inSpeech, "Armed silence triggered speech")
        stream.feed(speech)
        try check(stream.starts == 1 && stream.vad.triggered, "Armed speech waited for normal VAD onset")
        let direct = try completion(stream.vad.endPushToTalk())
        try check(direct.samples == Array(idle.suffix(4_800)) + speech, "Armed pre-roll mismatch")

        stream = Stream()
        let soft = tone(200, frames: 65, amplitude: 0.002)
        _ = stream.vad.beginPushToTalk(timestampMs: 0)
        stream.feed(soft)
        let quiet = try completion(stream.vad.endPushToTalk())
        try check(quiet.samples == soft && quiet.endMs == stream.timeMs, "Soft speech was trimmed or mistimed")

        stream = Stream()
        stream.feed(speech)
        try check(stream.vad.inSpeech && !stream.vad.triggered, "Expected an unconfirmed onset")
        guard case .speechStarted? = stream.vad.beginPushToTalk(timestampMs: stream.timeMs) else {
            throw Failure(description: "Push-to-talk did not promote tentative speech")
        }
        let promoted = try completion(stream.vad.endPushToTalk())
        try check(promoted.samples == speech, "Promotion lost the tentative frame")

        stream = Stream()
        stream.feed(speech)
        stream.vad.pushToTalkActive = true
        stream.feed(speech)
        try check(stream.starts == 1 && stream.vad.triggered, "Direct flag did not promote tentative speech")

        stream = Stream()
        stream.feed(tone(200, frames: 40))
        stream.feed([Float](repeating: 0, count: 25 * frameSize))
        try check(stream.candidates == 1 && stream.finals == 0, "Expected an open endpoint candidate")
        guard case .endpointCandidateRevoked? = stream.vad.beginPushToTalk(timestampMs: stream.timeMs) else {
            throw Failure(description: "Push-to-talk left a stale endpoint candidate")
        }
        try check(stream.vad.beginPushToTalk(timestampMs: stream.timeMs) == nil, "Repeated start or revocation")
        stream.feed(speech)
        let resumed = try completion(stream.vad.endPushToTalk())
        try check(resumed.samples.count == 66 * frameSize && stream.revocations == 0, "Lost resumed speech")
    }

    static func testPushToTalkMidHoldPauseImmunity() async throws {
        var stream = Stream()
        _ = stream.vad.beginPushToTalk(timestampMs: 0)
        let speech = tone(200, frames: 105)
        var noise = Noise()
        let room = (0..<(125 * frameSize)).map { _ in noise.sample(0.032) }
        var samples = speech
        for count in [150, 300] {
            samples += [Float](repeating: 0, count: count * frameSize)
            samples += speech
        }
        samples += room + speech
        stream.feed(samples)
        let voicedEnd = stream.timeMs
        stream.feed([Float](repeating: 0, count: 60 * frameSize))
        try check(stream.vad.triggered && stream.previews > 0, "Hold lost speech or previews")
        try check(stream.starts == 0 && stream.candidates == 0 && stream.finals == 0, "A pause split the hold")
        let clip = try completion(stream.vad.endPushToTalk())
        try check(clip.endMs == voicedEnd, "Release changed the last voiced timestamp")
        try check(clip.samples == samples + [Float](repeating: 0, count: 3_200), "Incorrect pause or acoustic tail")

        stream = Stream()
        _ = stream.vad.beginPushToTalk(timestampMs: 0)
        let long = tone(200, frames: 2_510)
        stream.feed(long)
        try check(stream.vad.pushToTalkActive && stream.finals == 0 && stream.candidates == 0, "Cap ended the hold")
        let capped = try completion(stream.vad.endPushToTalk(extraSamples: [0.5]))
        try check(capped.samples.elementsEqual(long.prefix(400_000)), "Expected exactly the first 25 seconds")
    }

    static func testConditionForSTT() async throws {
        func rms(_ samples: [Float]) -> Float {
            sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count)))
        }
        try check(VAD.conditionForSTT([]).isEmpty, "Empty input produced audio")
        let dc = VAD.conditionForSTT([Float](repeating: 0.25, count: 16_000))
        try check(rms(dc) < 1e-5, "Constant DC produced a transient")
        let voice = tone(200, frames: 400)
        let drift = voice.enumerated().map { $0.element + 0.25 + Float($0.offset) / 800_000 }
        let clean = VAD.conditionForSTT(drift)
        try check(clean.count == voice.count && rms(clean) > 0.08, "DC removal lost voiced audio")
        for i in stride(from: 0, to: clean.count, by: 16_000) {
            let mean = clean[i..<(i + 16_000)].reduce(0, +) / 16_000
            try check(abs(mean) < 0.002, "Residual microphone drift \(mean)")
        }

        let quiet = tone(200, frames: 50, amplitude: 0.015 * sqrt(2))
        let gain = rms(VAD.conditionForSTT(quiet)) / rms(quiet)
        try check(gain > 2.5 && gain < 6.1, "Unexpected quiet speech gain \(gain)")
        let loud = VAD.conditionForSTT(tone(200, frames: 50, amplitude: 2.3))
        try check(loud.allSatisfy { abs($0) < 0.98 } && rms(loud) > 0.4, "Limiter clipped or muted hot audio")
        let silence = [Float](repeating: 0, count: 16_000)
        let padded = VAD.conditionForSTT(silence + quiet + silence)
        try check(padded.count == quiet.count + 2 * 1_920, "Unexpected trimmed length \(padded.count)")
        try check(padded.prefix(1_920).allSatisfy { $0 == 0 } && abs(padded[1_921]) > 0.003, "Shifted leading pad")
        try check(padded.suffix(1_920).allSatisfy { abs($0) < 0.005 }, "Missing trailing pad")
        try check(rms(VAD.conditionForSTT(silence)) == 0, "Silence introduced noise")
        let floor = tone(200, frames: 25, amplitude: 0.0004)
        try check(rms(VAD.conditionForSTT(floor)) <= 1.01 * rms(floor), "Boosted the noise floor")
        var dirty = quiet
        dirty[0] = .nan
        dirty[300] = .infinity
        dirty[600] = -.infinity
        let finite = VAD.conditionForSTT(dirty)
        try check(finite.allSatisfy(\.isFinite) && rms(finite) > 0.01, "Non-finite samples spoiled the clip")
    }

    @MainActor
    static func testGlobalHotkeyManagerModesAndStateMachine() async throws {
        var hybrid = VoiceHotkeyStateMachine(hasHoldCallbacks: true)
        try check(hybrid.keyDown(at: 1) == .scheduleHoldTimer(0.24), "Hybrid timer missing")
        try check(hybrid.keyUp(at: 1.10) == .triggerToggle, "Short tap failed")
        _ = hybrid.keyDown(at: 1.15)
        try check(hybrid.keyUp(at: 1.20) == .none, "Double tap bypassed debounce")
        try check(hybrid.holdTimerFired(at: 1.39) == .none, "Timer acted after release")
        _ = hybrid.keyDown(at: 2)
        try check(hybrid.keyDown(at: 2.2) == .none && hybrid.holdTimerFired(at: 2.2) == .none, "Early hold")
        try check(hybrid.holdTimerFired(at: 2.24) == .startHold, "Hold did not start")
        try check(hybrid.holdTimerFired(at: 2.3) == .none && hybrid.keyUp(at: 2.5) == .endHold, "Hold release")
        _ = hybrid.keyDown(at: 3)
        try check(hybrid.keyUp(at: 3.3) == .triggerToggle, "Delayed timer lost the shortcut")
        _ = hybrid.keyDown(at: 4)
        _ = hybrid.holdTimerFired(at: 4.24)
        hybrid.cancelActiveHold()
        try check(hybrid.holdTimerFired(at: 4.4) == .none && hybrid.keyUp(at: 4.5) == .none, "Escape leaked a release")
        _ = hybrid.keyDown(at: 5)
        hybrid.cancelActiveHold()
        try check(hybrid.holdTimerFired(at: 5.24) == .none && hybrid.keyUp(at: 5.3) == .none, "Escape leaked a tap")

        var ptt = VoiceHotkeyStateMachine(mode: .pushToTalk, hasHoldCallbacks: true)
        try check(ptt.keyDown(at: 1) == .startHold && ptt.keyDown(at: 1.3) == .none, "Immediate or repeated hold")
        try check(ptt.keyUp(at: 1.4) == .endHold && ptt.keyUp(at: 1.5) == .none, "Duplicate or missing hold release")
        _ = ptt.keyDown(at: 2)
        ptt.cancelActiveHold()
        try check(ptt.keyUp(at: 2.5) == .none, "Cancelled push-to-talk emitted an action")

        for mode in VoiceHotkeyMode.allCases {
            var key = VoiceHotkeyStateMachine(mode: mode, hasHoldCallbacks: mode == .toggle)
            try check(key.keyDown(at: 1) == .triggerToggle && key.keyUp(at: 1.05) == .none, "\(mode) toggle fallback")
            try check(key.keyDown(at: 1.17) == .none && key.keyUp(at: 1.18) == .none, "\(mode) debounce")
            try check(key.keyDown(at: 1.19) == .triggerToggle && key.keyDown(at: 2) == .none, "\(mode) repeat")
        }

        let suite = "VoiceOptimizationTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "Missing defaults suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GlobalHotkeyManager(userDefaults: defaults)
        try check(manager.voiceHotkeyMode == .hybrid, "Incorrect default mode")
        manager.voiceHotkeyMode = .pushToTalk
        try check(defaults.string(forKey: "voiceHotkeyMode") == "pushToTalk", "Incorrect persisted key or mode")
        try check(GlobalHotkeyManager(userDefaults: defaults).voiceHotkeyMode == .pushToTalk, "Mode was not restored")
        let ephemeral = GlobalHotkeyManager(userDefaults: nil)
        ephemeral.voiceHotkeyMode = .toggle
        try check(ephemeral.voiceHotkeyMode == .toggle && GlobalHotkeyManager(userDefaults: nil).voiceHotkeyMode == .hybrid,
                  "Nil defaults leaked mode between instances")
    }

    @MainActor
    static func testAudioCaptureServicePushToTalkAndIdleState() async throws {
        let service = AudioCaptureService()
        try check(!service.isPushToTalkActive && !service.assistantBusy, "Capture started busy")
        service.assistantBusy = true
        try check(service.assistantBusy, "Busy update failed")
        service.assistantBusy = false
        try check(!service.assistantBusy, "Busy flag did not clear")
        try check(!service.endPushToTalk() && !service.finishUtterance(), "Idle capture produced audio")
        service.stop()
        service.stop()
        try check(!service.isPushToTalkActive && !service.finishUtterance(), "Repeated stop left capture active")

        let ring = AudioRingBuffer(maxQueuedSamples: 5)
        func enqueue(_ values: [Float], token: Int = 1) -> Bool {
            ring.enqueue(samples: values, count: values.count, token: token)
        }
        ring.reset(token: 1)
        var output: [Float] = [-1]
        try check(enqueue([1, 2, 3]) && !enqueue([4, 5, 6, 7]), "Expected one scheduled drain")
        try check(ring.drain(into: &output, token: 1) && output == [-1, 3, 4, 5, 6, 7], "FIFO wrap or overflow")
        try check(!ring.drain(into: &output, token: 1), "Empty ring drained twice")
        try check(enqueue([8, 9]), "Drain did not rearm scheduling")
        ring.reset(token: 2)
        try check(!enqueue([10]) && enqueue([11, 12], token: 2), "Stale enqueue or missing reschedule")
        try check(!ring.drain(into: &output, token: 1), "Stale drain accepted")
        try check(ring.drain(into: &output, token: 2) && output == [-1, 3, 4, 5, 6, 7, 11, 12], "Token isolation")
        output.removeAll(keepingCapacity: true)
        try check(enqueue([1, 2, 3, 4, 5, 6, 7], token: 2), "Oversized write not scheduled")
        try check(ring.drain(into: &output, token: 2) && output == [3, 4, 5, 6, 7], "Oversized write lost newest samples")
    }
}
