import AppKit
@preconcurrency import AVFoundation
import CloudglideCore
import CloudglideMacOS
import CloudglideProviders
import Foundation

// Replays synthesized speech through the production voice detector and local recognizer,
// then measures the preparation steps the speculation controller can request on this Mac.
// Usage: cloudglide-speculation-bench [--json out.json] [--skip-launch] [--runs N]

struct Scenario {
    let id: String
    let voice: String
    let text: String
    let expected: String?
}

let corpus: [Scenario] = [
    Scenario(id: "studio-es-1", voice: "Mónica", text: "Sube este video a YouTube Studio", expected: "web:studio.youtube.com"),
    Scenario(id: "studio-es-2", voice: "Paulina", text: "Súbeme el último video a YouTube Studio, por favor", expected: "web:studio.youtube.com"),
    Scenario(id: "studio-en", voice: "Samantha", text: "Upload this video to YouTube Studio", expected: "web:studio.youtube.com"),
    Scenario(id: "studio-pause-es", voice: "Paulina", text: "Abre YouTube [[slnc 300]] Studio y sube el video", expected: "web:studio.youtube.com"),
    Scenario(id: "calc-es", voice: "Mónica", text: "Abre la calculadora", expected: "app:calculator"),
    Scenario(id: "calc-en", voice: "Samantha", text: "Open Calculator", expected: "app:calculator"),
    Scenario(id: "chess-es", voice: "Paulina", text: "Abre el ajedrez", expected: "app:chess"),
    Scenario(id: "chess-en", voice: "Samantha", text: "Open Chess and start a new game", expected: "app:chess"),
    Scenario(id: "notes-es", voice: "Mónica", text: "Abre Notas y escribe la lista del mercado", expected: "app:notes"),
    Scenario(id: "spotify-es", voice: "Paulina", text: "Pon música relajante en Spotify", expected: "app:spotify"),
    Scenario(id: "search-es", voice: "Mónica", text: "Busca en Google el clima de Bogotá", expected: "web:www.google.com"),
    Scenario(id: "search-en", voice: "Samantha", text: "Search Google for cheap flights to Madrid", expected: "web:www.google.com"),
    Scenario(id: "gmail-es", voice: "Paulina", text: "Abre Gmail y responde el último correo", expected: "web:mail.google.com"),
    Scenario(id: "github-en", voice: "Samantha", text: "Open GitHub and show my pull requests", expected: "web:github.com"),
    Scenario(id: "ytmusic-es", voice: "Mónica", text: "Abre YouTube Music", expected: "web:music.youtube.com"),
    Scenario(id: "yt-song-es", voice: "Paulina", text: "Pon la canción de Shakira en YouTube", expected: "web:www.youtube.com"),
    Scenario(id: "correction-es", voice: "Mónica", text: "Abre YouTube [[slnc 350]] no, mejor abre Spotify", expected: "app:spotify"),
    Scenario(id: "correction-en", voice: "Samantha", text: "Open Safari [[slnc 300]] actually open Chess instead", expected: "app:chess"),
    Scenario(id: "question-es", voice: "Mónica", text: "¿Qué es YouTube Studio?", expected: nil),
    Scenario(id: "abandon-en", voice: "Samantha", text: "Open the calendar [[slnc 300]] actually, never mind", expected: nil),
    Scenario(id: "scroll-es", voice: "Paulina", text: "Haz scroll hacia abajo", expected: nil),
    Scenario(id: "dictation-es", voice: "Mónica", text: "Escribe hola mundo", expected: nil),
    Scenario(id: "safari-en", voice: "Samantha", text: "Open Safari and look up the weather in Bogota", expected: "app:safari"),
    Scenario(id: "question-en", voice: "Samantha", text: "What is on my screen right now?", expected: nil)
]

func flag(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    let rank = max(1, Int((p * Double(sorted.count)).rounded(.up)))
    return sorted[min(rank, sorted.count) - 1]
}

func fmt(_ v: Double) -> String { v.isNaN ? "n/a" : String(format: "%.1f", v) }

func synthesize(_ scenario: Scenario, to url: URL) throws -> [Float] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", scenario.voice, "-o", url.path, "--data-format=LEF32@16000", "--file-format=WAVE", scenario.text]
    try p.run()
    p.waitUntilExit()
    let file = try AVAudioFile(forReading: url)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
}

struct Noise {
    var state: UInt64 = 0x9E3779B97F4A7C15
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (Float(state >> 40) / Float(1 << 24) - 0.5) * 0.002
    }
}

final class RecordingEffects: SpeculationEffects, @unchecked Sendable {
    func resolveApplication(_ name: String) async -> Bool { true }
    func resolveHost(_ host: String) async -> Bool { true }
    func launchHidden(_ name: String) async -> HiddenLaunchHandle? { nil }
    func rollback(_ handle: HiddenLaunchHandle) async -> Bool { true }
}

struct UtteranceResult: Codable {
    let id: String
    let text: String
    let expected: String?
    let finalTranscript: String
    let partialTranscripts: [String]
    let endpointDelayMs: Double
    let baselineFinalReadyMs: Double
    let speculativeFinalReadyMs: Double
    let candidateReused: Bool
    let candidatesRevoked: Int
    let candidateDecodes: Int
    let firstDispatchLeadMs: Double?
    let firstCorrectDispatchLeadMs: Double?
    let dispatchedTargets: [String]
    let verdict: String
    let outcome: String
}

struct TimedText {
    let availableAtMs: Double
    let text: String
}

@MainActor
func replay(_ scenario: Scenario, stt: CohereSTTProvider, scratch: URL) async throws -> UtteranceResult {
    let speech = try synthesize(scenario, to: scratch.appendingPathComponent("\(scenario.id).wav"))
    var noise = Noise()
    let lead = (0..<12_800).map { _ in noise.next() }
    let tail = (0..<24_000).map { _ in noise.next() }
    let audio = lead + speech.map { $0 + noise.next() } + tail

    var vad = SpeechVADEngine()
    var nowMs = 0.0
    var baseBusy = 0.0
    var specBusy = 0.0
    var partialBusyUntil = 0.0
    var partials: [TimedText] = []
    var candidate: (samples: [Float], readyAtMs: Double, text: String)?
    var candidatesRevoked = 0
    var candidateDecodes = 0
    var completion: (samples: [Float], atMs: Double, voiceEndMs: Double)?

    func decode(_ samples: [Float]) async throws -> (String, Double) {
        let r = try await stt.transcribe(samples: samples, languageHint: nil)
        return (r.text, r.latencyMs)
    }

    var offset = 0
    while offset + SpeechVADEngine.frameSamples <= audio.count, completion == nil {
        nowMs += SpeechVADEngine.frameDurationMs
        let frame = audio[offset..<(offset + SpeechVADEngine.frameSamples)]
        offset += SpeechVADEngine.frameSamples
        let (_, events) = vad.processFrame(frame, timestampMs: nowMs)
        for event in events {
            switch event {
            case .speechStarted:
                break
            case .previewReady(let samples):
                guard nowMs >= partialBusyUntil else { continue }
                let (text, ms) = try await decode(samples)
                let start = max(nowMs, baseBusy)
                baseBusy = start + ms
                let specStart = max(nowMs, specBusy)
                specBusy = specStart + ms
                partialBusyUntil = start + ms
                partials.append(TimedText(availableAtMs: specStart + ms, text: text))
            case .endpointCandidate(let samples):
                let (text, ms) = try await decode(samples)
                candidateDecodes += 1
                let start = max(nowMs, specBusy)
                specBusy = start + ms
                candidate = (samples, start + ms, text)
                partials.append(TimedText(availableAtMs: start + ms, text: text))
            case .endpointCandidateRevoked:
                candidatesRevoked += 1
                candidate = nil
            case .utteranceCompleted(let samples, let voiceEndMs):
                completion = (samples, nowMs, voiceEndMs)
            }
        }
    }
    guard let completion else { throw NSError(domain: "bench", code: 1, userInfo: [NSLocalizedDescriptionKey: "No utterance for \(scenario.id)"]) }

    let (finalText, finalMs) = try await decode(completion.samples)
    let baselineReady = max(completion.atMs, baseBusy) + finalMs
    let reused = candidate.map { $0.samples == completion.samples } ?? false
    let specReady = reused ? max(completion.atMs, candidate!.readyAtMs) : max(completion.atMs, specBusy) + finalMs
    let finalTranscript = reused ? candidate!.text : finalText

    let controller = SpeculationController(policy: SpeculationPolicy(allowBackgroundLaunch: true), effects: RecordingEffects())
    await controller.beginUtterance(1)
    var firstLead: Double?
    var firstCorrectLead: Double?
    var dispatched: [String] = []
    for partial in partials.sorted(by: { $0.availableAtMs < $1.availableAtMs }) where partial.availableAtMs <= specReady {
        let out = await controller.observePartial(partial.text, utterance: 1)
        for d in out {
            let lead = specReady - partial.availableAtMs
            if firstLead == nil { firstLead = lead }
            if d.target.key == scenario.expected, firstCorrectLead == nil { firstCorrectLead = lead }
            dispatched.append("\(d.action.label)@\(Int(lead))ms")
        }
    }
    let verdict = await controller.finalize(finalTranscript, utterance: 1)
    let ledger = await controller.ledger
    let verdictText: String
    switch verdict {
    case .idle: verdictText = "idle"
    case .hit(let t): verdictText = "hit:\(t.key)"
    case .miss(let p, let f): verdictText = "miss:\(p.map(\.key).joined(separator: ","))->\(f?.key ?? "none")"
    }
    let outcome: String
    if scenario.expected == nil {
        outcome = ledger.actionsDispatched == 0 ? "correct-abstain" : "false-prewarm"
    } else if firstCorrectLead != nil {
        outcome = ledger.wastedActions > 0 ? "hit-with-waste" : "hit"
    } else {
        outcome = ledger.actionsDispatched == 0 ? "missed-opportunity" : "wrong-prewarm"
    }
    return UtteranceResult(
        id: scenario.id, text: scenario.text, expected: scenario.expected, finalTranscript: finalTranscript,
        partialTranscripts: partials.map(\.text),
        endpointDelayMs: completion.atMs - completion.voiceEndMs,
        baselineFinalReadyMs: baselineReady - completion.voiceEndMs,
        speculativeFinalReadyMs: specReady - completion.voiceEndMs,
        candidateReused: reused, candidatesRevoked: candidatesRevoked, candidateDecodes: candidateDecodes,
        firstDispatchLeadMs: firstLead, firstCorrectDispatchLeadMs: firstCorrectLead,
        dispatchedTargets: dispatched, verdict: verdictText, outcome: outcome
    )
}

// MARK: - Real preparation costs on this Mac


@MainActor
func waitUntil(_ timeoutMs: Double, _ condition: () -> Bool) async -> Bool {
    let t0 = MonotonicClock.nowMs()
    while MonotonicClock.nowMs() - t0 < timeoutMs {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(4))
    }
    return condition()
}

@MainActor
func onScreenWindowCount(pid: pid_t) -> Int {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return 0 }
    return info.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }.count
}

struct LaunchSample: Codable {
    let app: String
    let coldVisibleLaunchMs: Double
    let hiddenLaunchMs: Double
    let windowsOnScreenWhileHidden: Int
    let activateAfterHiddenMs: Double
    let rollbackTerminated: Bool
    let rollbackMs: Double
}

@MainActor
func terminateAndWait(_ bundleID: String) async {
    for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) { app.terminate() }
    _ = await waitUntil(5_000) { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }
    try? await Task.sleep(for: .milliseconds(600))
}

@MainActor
func measureLaunch(appName: String, runs: Int) async -> [LaunchSample] {
    guard let app = try? await InstalledApplicationIndex.shared.resolveFlexible(appName) else {
        print("skip \(appName): not installed"); return []
    }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty else {
        print("skip \(appName): already running, not touching the user's app"); return []
    }
    let previous = NSWorkspace.shared.frontmostApplication
    var samples: [LaunchSample] = []
    let prewarmer = SpeculativePrewarmer()
    for _ in 0..<runs {
        let visible = NSWorkspace.OpenConfiguration()
        visible.activates = true
        visible.addsToRecentItems = false
        let t0 = MonotonicClock.nowMs()
        let running = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: visible)
        _ = await waitUntil(5_000) { running?.isActive == true || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == app.bundleID }
        let cold = MonotonicClock.nowMs() - t0
        await terminateAndWait(app.bundleID)
        previous?.activate()

        let start1 = MonotonicClock.nowMs()
        let handle = await prewarmer.launchHidden(appName)
        let hiddenMs = MonotonicClock.nowMs() - start1
        guard let handle else { print("hidden launch refused for \(appName)"); break }
        _ = await waitUntil(3_000) { NSRunningApplication(processIdentifier: handle.pid)?.isFinishedLaunching == true }
        try? await Task.sleep(for: .milliseconds(1200))
        let windows = onScreenWindowCount(pid: handle.pid)
        let t1 = MonotonicClock.nowMs()
        let running2 = NSRunningApplication(processIdentifier: handle.pid)
        running2?.unhide()
        running2?.activate(options: [.activateAllWindows])
        _ = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: visible)
        _ = await waitUntil(5_000) { running2?.isActive == true || NSWorkspace.shared.frontmostApplication?.processIdentifier == handle.pid }
        let warm = MonotonicClock.nowMs() - t1
        await terminateAndWait(app.bundleID)
        previous?.activate()

        let handle2 = await prewarmer.launchHidden(appName)
        var terminated = false
        var rollbackMs = Double.nan
        if let handle2 {
            _ = await waitUntil(3_000) { NSRunningApplication(processIdentifier: handle2.pid)?.isFinishedLaunching == true }
            let probe = NSRunningApplication(processIdentifier: handle2.pid)
            let state = "hidden=\(probe?.isHidden == true) active=\(probe?.isActive == true) finished=\(probe?.isFinishedLaunching == true)"
            let t2 = MonotonicClock.nowMs()
            let accepted = await prewarmer.rollback(handle2)
            terminated = await waitUntil(5_000) { NSRunningApplication.runningApplications(withBundleIdentifier: handle2.bundleID).allSatisfy { $0.processIdentifier != handle2.pid } }
            rollbackMs = MonotonicClock.nowMs() - t2
            print("  rollback accepted=\(accepted) \(state)")
        }
        await terminateAndWait(app.bundleID)
        samples.append(LaunchSample(app: appName, coldVisibleLaunchMs: cold, hiddenLaunchMs: hiddenMs, windowsOnScreenWhileHidden: windows, activateAfterHiddenMs: warm, rollbackTerminated: terminated, rollbackMs: rollbackMs))
        print("  \(appName): cold \(fmt(cold)) ms, hidden \(fmt(hiddenMs)) ms (windows on screen \(windows)), activate prepared \(fmt(warm)) ms, rollback \(terminated ? "ok" : "FAILED") \(fmt(rollbackMs)) ms")
    }
    return samples
}

struct Report: Codable {
    let machine: String
    let date: String
    let utterances: [UtteranceResult]
    let predictorMicrosPerCall: Double
    let indexColdMs: [Double]
    let indexWarmMs: [Double]
    let dnsFirstMs: [String: Double]
    let dnsRepeatMs: [String: Double]
    let launches: [LaunchSample]
}

@MainActor
func main() async throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cg-spec-bench-\(getpid())")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }

    let stt = CohereSTTProvider()
    guard await stt.isAvailable() else { print("Local voice model missing"); exit(2) }
    let backend = try await stt.prepare()
    let warm = try synthesize(corpus[0], to: scratch.appendingPathComponent("warm.wav"))
    _ = try await stt.transcribe(samples: warm, languageHint: nil)
    print("Recognizer: \(await stt.currentModelOption().displayName) on \(backend)")

    let runs = CommandLine.arguments.contains("--launch-only") ? 0 : Int(flag("--runs") ?? "1") ?? 1
    var results: [UtteranceResult] = []
    for _ in 0..<runs {
        for scenario in corpus {
            let r = try await replay(scenario, stt: stt, scratch: scratch)
            results.append(r)
            print("\(r.id): \(r.outcome) | final '\(r.finalTranscript)' | endpoint \(fmt(r.endpointDelayMs)) | ready base \(fmt(r.baselineFinalReadyMs)) spec \(fmt(r.speculativeFinalReadyMs)) reused=\(r.candidateReused) revoked=\(r.candidatesRevoked) | lead \(r.firstCorrectDispatchLeadMs.map(fmt) ?? "-") | \(r.verdict) | \(r.dispatchedTargets.joined(separator: " "))")
        }
    }

    let predictor = SpeculativeIntentPredictor()
    let texts = results.flatMap(\.partialTranscripts) + results.map(\.finalTranscript)
    let loops = 200
    let t0 = MonotonicClock.nowMs()
    var sink = 0
    for _ in 0..<loops { for t in texts { if predictor.predict(t) != nil { sink += 1 } } }
    let micros = (MonotonicClock.nowMs() - t0) * 1_000 / Double(loops * max(texts.count, 1))
    print("Predictor: \(fmt(micros)) µs per transcript (n=\(loops * texts.count), sink \(sink))")

    var indexCold: [Double] = []
    var indexWarm: [Double] = []
    for _ in 0..<5 {
        let index = InstalledApplicationIndex(roots: [
            "/System/Applications", "/System/Applications/Utilities", "/System/Cryptexes/App/System/Applications",
            "/Applications", "/Applications/Utilities", NSHomeDirectory() + "/Applications",
            "/System/Library/CoreServices", "/System/Library/CoreServices/Applications"
        ].map { URL(fileURLWithPath: $0, isDirectory: true) })
        let start3 = MonotonicClock.nowMs()
        _ = try? await index.resolveFlexible("Calculator")
        let cold = MonotonicClock.nowMs() - start3
        let start4 = MonotonicClock.nowMs()
        _ = try? await index.resolveFlexible("Calculator")
        let warmMs = MonotonicClock.nowMs() - start4
        indexCold.append(cold)
        indexWarm.append(warmMs)
    }
    print("App index resolve: cold p50 \(fmt(percentile(indexCold, 0.5))) ms, warm p50 \(fmt(percentile(indexWarm, 0.5))) ms")

    let prewarmer = SpeculativePrewarmer()
    var dnsFirst: [String: Double] = [:]
    var dnsRepeat: [String: Double] = [:]
    for host in ["studio.youtube.com", "music.youtube.com", "mail.google.com", "github.com", "www.google.com"] {
        let start5 = MonotonicClock.nowMs()
        let _ = await prewarmer.resolveHost(host)
        let first = MonotonicClock.nowMs() - start5
        let start6 = MonotonicClock.nowMs()
        let _ = await prewarmer.resolveHost(host)
        let again = MonotonicClock.nowMs() - start6
        dnsFirst[host] = first
        dnsRepeat[host] = again
        print("DNS \(host): first \(fmt(first)) ms, repeat \(fmt(again)) ms")
    }

    var launches: [LaunchSample] = []
    if !CommandLine.arguments.contains("--skip-launch") {
        let launchRuns = Int(flag("--launch-runs") ?? "3") ?? 3
        for name in ["Chess", "Dictionary", "Font Book"] {
            launches += await measureLaunch(appName: name, runs: launchRuns)
        }
    }

    let report = Report(
        machine: ProcessInfo.processInfo.hostName, date: ISO8601DateFormatter().string(from: Date()),
        utterances: results, predictorMicrosPerCall: micros, indexColdMs: indexCold, indexWarmMs: indexWarm,
        dnsFirstMs: dnsFirst, dnsRepeatMs: dnsRepeat, launches: launches
    )
    if let out = flag("--json") {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: URL(fileURLWithPath: out))
        print("Wrote \(out)")
    }
}

try await main()
