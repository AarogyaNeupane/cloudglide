import AppKit
@preconcurrency import AVFoundation
import CloudglideCore
import CloudglideMacOS
import CloudglideProviders
import Foundation

// Replays synthesized speech through the production voice detector and local recognizer,
// then measures the preparation steps the speculation controller can request on this Mac.
// Usage: cloudglide-speculation-bench --microbench (no speech model required)
//        cloudglide-speculation-bench [--json out.json] [--runs N] [--measure-launch [--launch-runs N]] [--launch-only]
// --measure-launch briefly opens Chess, Dictionary and Font Book; instances already running are left alone.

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

struct RecordingEffects: SpeculationEffects {
    func resolveApplication(_ name: String) async -> Bool { true }
    func resolveHost(_ host: String) async -> Bool { true }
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

    let controller = SpeculationController(effects: RecordingEffects())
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
}

@MainActor
func isRunning(_ bundleID: String) -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
}

/// Terminates only the process this benchmark launched, never another instance of the app.
@MainActor
func terminateOwned(_ app: NSRunningApplication?) async {
    guard let app else { return }
    let pid = app.processIdentifier
    app.terminate()
    _ = await waitUntil(5_000) { NSRunningApplication(processIdentifier: pid) == nil }
    try? await Task.sleep(for: .milliseconds(600))
}

/// Research only: what a hidden prelaunch would save. The product never launches apps speculatively.
@MainActor
func measureLaunch(appName: String, runs: Int) async -> [LaunchSample] {
    guard let app = try? await InstalledApplicationIndex.shared.resolveFlexible(appName) else {
        print("skip \(appName): not installed"); return []
    }
    let previous = NSWorkspace.shared.frontmostApplication
    let fresh = NSWorkspace.OpenConfiguration()
    fresh.activates = true
    fresh.addsToRecentItems = false
    fresh.createsNewApplicationInstance = true
    let hidden = NSWorkspace.OpenConfiguration()
    hidden.activates = false
    hidden.hides = true
    hidden.addsToRecentItems = false
    hidden.createsNewApplicationInstance = true
    let reopen = NSWorkspace.OpenConfiguration()
    reopen.activates = true
    reopen.addsToRecentItems = false
    var samples: [LaunchSample] = []
    for _ in 0..<runs {
        guard !isRunning(app.bundleID) else { print("skip \(appName): a user instance is running"); break }
        let t0 = MonotonicClock.nowMs()
        let cold = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: fresh)
        _ = await waitUntil(5_000) { cold?.isActive == true || NSWorkspace.shared.frontmostApplication?.processIdentifier == cold?.processIdentifier }
        let coldMs = MonotonicClock.nowMs() - t0
        await terminateOwned(cold)
        previous?.activate()

        guard !isRunning(app.bundleID) else { print("skip \(appName): a user instance is running"); break }
        let t1 = MonotonicClock.nowMs()
        let prepared = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: hidden)
        let hiddenMs = MonotonicClock.nowMs() - t1
        guard let prepared else { break }
        _ = await waitUntil(3_000) { prepared.isFinishedLaunching }
        try? await Task.sleep(for: .milliseconds(1200))
        let windows = onScreenWindowCount(pid: prepared.processIdentifier)
        let t2 = MonotonicClock.nowMs()
        prepared.unhide()
        prepared.activate(options: [.activateAllWindows])
        _ = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: reopen)
        _ = await waitUntil(5_000) { prepared.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == prepared.processIdentifier }
        let warmMs = MonotonicClock.nowMs() - t2
        await terminateOwned(prepared)
        previous?.activate()

        samples.append(LaunchSample(app: appName, coldVisibleLaunchMs: coldMs, hiddenLaunchMs: hiddenMs, windowsOnScreenWhileHidden: windows, activateAfterHiddenMs: warmMs))
        print("  \(appName): launch \(fmt(coldMs)) ms, hidden prelaunch \(fmt(hiddenMs)) ms (windows on screen \(windows)), activate prelaunched \(fmt(warmMs)) ms")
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

    if CommandLine.arguments.contains("--microbench") {
        try await Microbench.run(texts: corpus.map(\.text), scratch: scratch)
        return
    }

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
    if CommandLine.arguments.contains("--measure-launch") {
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

// MARK: - Core latency (no model, network, application launches or real input)

private enum Microbench {
    static func run(texts: [String], scratch: URL) async throws {
        let commands = texts + [
            "Open Ghostty", "Abre la consola", "Open iTerm 2", "Open Cursor", "Open VS Code",
            "Launch Antigravity", "Open Arc", "Open Codex", "Abre Chat GPT", "Open Claude", "Abre Figma",
            "Open Linear", "Open Notion", "Open Xcode", "Abre Google Docs", "Open Google Drive",
            "No abras Safari", "Don't open Mail", "When ready open Notes", "Open Slack, forget it",
            "Open Arc, actually open Chrome", "Where is my cursor?", "Check permissions",
            "Is Spotify open?", "What's on Chrome?", "Check if Slack is open", "¿Está abierto Safari?", "Qué hay en YouTube?",
            "Pulsa el botón 7", "Click the Save button", "Copy", "Type Hello and send it"
        ]
        let predictor = SpeculativeIntentPredictor()
        print("Core latency | \(commands.count) English and Spanish commands | warm averages")
        try calls("SpeculativeIntentPredictor.predict", commands) { predictor.predict($0) != nil }
        try calls("LocalIntent.parse", commands) { LocalIntent.parse($0) != nil }
        try calls("DesktopRequest.parse", commands) { DesktopRequest.parse($0) != nil }
        try windowRequests()
        try safetyPolicy()
        let drawJSON = drawing()
        let short = #"{"statusLabel":"Opening Notes","actions":[{"kind":"openApp","appName":"Notes","reason":"Open the notes window"}],"spokenReply":"","needsVerification":true,"done":false}"#
        for json in [drawJSON, short] {
            for width in [8, 32] { try stream(json, width: width) }
        }
        try parseBench(drawJSON, label: "12.4 KB drawPath")
        try parseBench(short, label: "168 B short")
        try await database(path: scratch.appendingPathComponent("latency.sqlite3").path)
        try calls("MemoryStore.containsLikelySecret (benign)", commands) { MemoryStore.containsLikelySecret($0) != nil }
        try await turns()
    }

    private static func calls<Input>(
        _ name: String, _ inputs: [Input], expectedMatches: Int? = nil, summary: String? = nil,
        _ test: (Input) -> Bool
    ) throws {
        let rounds = 1_000
        var matches = 0
        for input in inputs where test(input) { matches += 1 }
        if let expectedMatches, matches != expectedMatches {
            throw mismatch("\(name) expected \(expectedMatches) matches, got \(matches)")
        }
        var hits = 0
        let start = MonotonicClock.nowMs()
        for _ in 0..<rounds {
            for input in inputs where test(input) { hits += 1 }
        }
        let micros = (MonotonicClock.nowMs() - start) * 1_000 / Double(rounds * inputs.count)
        guard hits == matches * rounds else { throw mismatch("\(name) repeat count") }
        let details = summary ?? "\(matches)/\(inputs.count) matches"
        print("\(name)  \(rate(micros))  (\(details))")
    }

    private static func number(_ value: Double) -> String { String(format: "%.3f", value) }

    private static func rate(_ micros: Double) -> String {
        let ops = micros > 0
            ? (1_000_000 / micros).formatted(.number.locale(Locale(identifier: "en_US")).precision(.fractionLength(0)))
            : "n/a"
        return "\(number(micros)) µs/call  \(ops) ops/sec"
    }

    private static func windowRequests() throws {
        let fixtures: [(text: String, expected: WindowRequest?)] = [
            ("Close this window", .close),
            ("Please minimize the active window", .minimize),
            ("Tile window left", .tileLeft),
            ("Snap this window to the right half", .tileRight),
            ("Maximize this window", .maximize),
            ("Center the active window", .center),
            ("Cierra esta ventana", .close),
            ("Minimiza la ventana actual", .minimize),
            ("Pon esta ventana a la izquierda", .tileLeft),
            ("Pon esta ventana a la derecha", .tileRight),
            ("Maximiza esta ventana", .maximize),
            ("Centra esta ventana", .center),
            ("Don't close this window", nil),
            ("No cierres esta ventana", nil),
            ("Close this window and open Safari", nil),
            ("Cierra esta ventana y abre Notas", nil),
            ("Tile Safari window left", nil),
            ("When finished maximize this window", nil),
            ("Close all windows", nil),
            ("Close window; echo hi", nil)
        ]
        for (text, expected) in fixtures {
            guard WindowRequest.parse(text) == expected else { throw mismatch("WindowRequest.parse '\(text)'") }
        }
        try calls("WindowRequest.parse", fixtures.map(\.text), expectedMatches: fixtures.compactMap(\.expected).count) {
            WindowRequest.parse($0) != nil
        }
    }

    private static func safetyPolicy() throws {
        typealias Fixture = (action: DesktopAction, app: String, bundleID: String, instruction: String, expected: ActionRiskTier)
        let policy = SafetyPolicy()
        let ring = ScreenAnnotation(id: "ring", kind: .targetRing, point: Point2D(x: 40, y: 50))
        let click = DesktopAction(id: "click", kind: .click, x: 40, y: 50, reason: "Click the button")
        let enter = DesktopAction(id: "return", kind: .pressKey, key: "Return")
        let fixtures: [Fixture] = [
            (DesktopAction(id: "move", kind: .move, x: 40, y: 50), "Safari", "com.apple.Safari", "", .safe),
            (DesktopAction(id: "annotate", kind: .annotate, annotation: ring), "Safari", "com.apple.Safari", "", .safe),
            (click, "Safari", "com.apple.Safari", "", .reversible),
            (click, "1Password", "com.1password.1password", "", .forbidden),
            (DesktopAction(id: "open", kind: .openApp, appName: "Keychain Access"),
             "Finder", "com.apple.finder", "", .forbidden),
            (DesktopAction(id: "trash", kind: .pressKey, key: "Backspace", modifiers: ["Cmd"]),
             "Finder", "com.apple.finder", "", .consequential),
            (DesktopAction(id: "type", kind: .typeText, text: "rm -rf /tmp/demo"),
             "Terminal", "com.apple.Terminal", "", .consequential),
            (DesktopAction(id: "delete", kind: .click, x: 40, y: 50, reason: "Click Delete permanently"),
             "Safari", "com.apple.Safari", "", .consequential),
            (enter, "Slack", "com.tinyspeck.slackmacgap", "Send this message now", .reversible),
            (enter, "Slack", "com.tinyspeck.slackmacgap", "Only draft hello, don't send", .consequential),
            (enter, "Mail", "com.apple.mail", "Send this email", .consequential)
        ]
        func assess(_ fixture: Fixture) -> ActionRiskTier {
            policy.assess(action: fixture.action, targetApp: fixture.app, bundleID: fixture.bundleID,
                          userInstruction: fixture.instruction).tier
        }
        var counts: [ActionRiskTier: Int] = [:]
        for fixture in fixtures {
            let tier = assess(fixture)
            guard tier == fixture.expected else {
                throw mismatch("SafetyPolicy.assess \(fixture.action.id) in \(fixture.app) '\(fixture.instruction)' "
                    + "expected \(fixture.expected.rawValue), got \(tier.rawValue)")
            }
            counts[tier, default: 0] += 1
        }
        let tiers: [ActionRiskTier] = [.safe, .reversible, .consequential, .forbidden]
        let breakdown = tiers.map { "\($0.rawValue)=\(counts[$0, default: 0])" }.joined(separator: ", ")
        try calls("SafetyPolicy.assess", fixtures, expectedMatches: fixtures.count, summary: "\(fixtures.count) cases, \(breakdown)") {
            assess($0) == $0.expected
        }
    }

    // 25 strokes of 27 three-digit point pairs give the baseline's 12,441 bytes.
    private static func drawing() -> String {
        let strokes = (0..<25).map { row in
            let points = (0..<27).map { column in
                #"{"x":\#(100 + column * 10),"y":\#(100 + row * 24 + column % 5)}"#
            }
            return "[" + points.joined(separator: ",") + "]"
        }
        return """
        {"actions":[{"kind":"drawPath","strokes":[\(strokes.joined(separator: ","))],"reason":"Draw the rows"}],
         "annotations":[{"kind":"targetRing","point":{"x":100,"y":100}}],"statusLabel":"Drawing rows",
         "spokenReply":"","memoryUpdates":[],"needsVerification":true,"done":false}
        """
    }

    private static func stream(_ json: String, width: Int) throws {
        // Both fixtures are ASCII. Chunking and parity checks are outside the timed loop.
        let bytes = Array(json.utf8)
        let deltas = stride(from: 0, to: bytes.count, by: width).map {
            String(decoding: bytes[$0..<min($0 + width, bytes.count)], as: UTF8.self)
        }
        let full = try DecisionPrompt.parseDecision(from: json)
        var parser = StreamingDecisionParser()
        let chunks = deltas.flatMap { parser.feed($0) }
        var actions = 0, annotations = 0, labels = 0
        for chunk in chunks {
            switch chunk {
            case .action(let action, let index):
                guard index == actions, index < full.actions.count,
                      try fields(action) == fields(full.actions[index]) else { throw mismatch("action \(index)") }
                actions += 1
            case .annotation(let annotation, let index):
                guard index == annotations, index < full.annotations.count,
                      try fields(annotation) == fields(full.annotations[index]) else { throw mismatch("annotation \(index)") }
                annotations += 1
            case .statusLabel(let text):
                guard text == full.statusLabel else { throw mismatch("status label") }
                labels += 1
            }
        }
        guard actions == full.actions.count, annotations == full.annotations.count, labels == 1 else {
            throw mismatch("chunk counts")
        }
        let rounds = bytes.count > 1_000 ? 100 : 2_000
        var emitted = 0
        let start = MonotonicClock.nowMs()
        for _ in 0..<rounds {
            var parser = StreamingDecisionParser()
            for delta in deltas { emitted += parser.feed(delta).count }
        }
        let ms = (MonotonicClock.nowMs() - start) / Double(rounds)
        guard emitted == chunks.count * rounds else { throw mismatch("repeat count") }
        print("StreamingDecisionParser.feed  \(bytes.count) B / \(width) B (\(deltas.count) deltas, one per call)  "
            + "\(number(ms)) ms/stream  \(rate(ms * 1_000 / Double(deltas.count)))  "
            + "\(number(Double(bytes.count) / (ms * 1_000))) MB/s  parity OK")
    }

    private static func parseBench(_ json: String, label: String) throws {
        let rounds = json.utf8.count > 1_000 ? 200 : 5_000
        _ = try DecisionPrompt.parseDecision(from: json)
        var actionCount = 0
        let start = MonotonicClock.nowMs()
        for _ in 0..<rounds {
            actionCount += try DecisionPrompt.parseDecision(from: json).actions.count
        }
        let ms = (MonotonicClock.nowMs() - start) / Double(rounds)
        guard actionCount >= rounds else { throw mismatch("parseBench \(label)") }
        print("DecisionPrompt.parseDecision  \(label) (\(json.utf8.count) B)  "
            + "\(number(ms)) ms/parse  \(rate(ms * 1_000))  \(number(Double(json.utf8.count) / (ms * 1_000))) MB/s")
    }

    // Parsing generates a different UUID for each action and annotation.
    private static func fields<T: Encodable>(_ value: T) throws -> NSDictionary {
        let data = try JSONEncoder().encode(value)
        var object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        object?["id"] = nil
        guard let object else { throw mismatch("expected object") }
        return object as NSDictionary
    }

    private static func mismatch(_ detail: String) -> ProviderError {
        .invalidResponse("Microbench verification failed for \(detail)")
    }

    private static func database(path: String) async throws {
        let store = try MemoryStore(databasePath: path)
        var settings: [String] = []
        for key in ["journal_mode", "synchronous", "temp_store", "cache_size", "mmap_size", "foreign_keys", "busy_timeout"] {
            settings.append("\(key)=\(try await store.pragmaValue(key))")
        }
        print("SQLite on disk | " + settings.joined(separator: " "))
        let task = try await store.createTask(title: "Draft project report")
        let scopes: [MemoryScope] = [.preference, .global, .task(task.id)]
        try await operations("upsertNote") { index in
            let note = try await store.upsertNote(
                scope: scopes[index % scopes.count], key: "report-\(index % 24)",
                content: "Use the latest draft of section \(index % 24), revision \(index)."
            )
            return note.content.utf8.count
        }
        try await operations("appendHistory") { index in
            try await store.appendHistory(taskID: task.id, role: "user", text: "Check the report for revision \(index)")
            return 1
        }
        try await operations("renderContextBlock (24 notes + FTS hint)") { _ in
            try await store.renderContextBlock(forTaskID: task.id, queryHint: "draft").utf8.count
        }
        try await operations("searchNotes (FTS5)") { _ in
            try await store.searchNotes(query: "section").count
        }
    }

    private static func operations(_ name: String, _ operation: (Int) async throws -> Int) async throws {
        let rounds = 1_000
        for i in 0..<24 { _ = try await operation(i) }
        var total = 0
        let start = MonotonicClock.nowMs()
        for i in 0..<rounds { total += try await operation(i) }
        let us = (MonotonicClock.nowMs() - start) * 1_000 / Double(rounds)
        guard total > 0 else { throw mismatch(name) }
        print("MemoryStore.\(name)  \(rate(us))")
    }

    private static func turns() async throws {
        func measure(overlap: Bool) async throws -> (start: Double, cached: Double) {
            let store = try MemoryStore(databasePath: ":memory:")
            let stub = TurnProbe()
            let engine = TurnEngine(provider: stub, screen: stub, desktop: stub, memory: store)
            let start = MonotonicClock.nowMs()
            if overlap {
                // Wait only until the simulated synchronous DB operation owns the actor.
                await withCheckedContinuation { ready in
                    Task { await store.simulateBusyDatabase(ready: ready) }
                }
            } else {
                await store.simulateBusyDatabase(ready: nil)
            }
            let result = await engine.submitInstruction("Show and clear the target")
            let times = await stub.decisions
            let reads = await store.readCounts()
            guard result.succeeded, times.count == 3, reads.context == 1, reads.history == 1 else {
                throw mismatch("three decisions, one history and one context read")
            }
            return (times[0] - start, (times[2] - times[0]) / 2)
        }
        var sequential = [Double](), parallel = [Double](), cached = [Double]()
        for _ in 0..<5 {
            sequential.append(try await measure(overlap: false).start)
            let result = try await measure(overlap: true)
            parallel.append(result.start)
            cached.append(result.cached)
        }
        print("TurnEngine to first decision (median, 40 ms capture + 40 ms simulated busy store)")
        for (mode, samples) in [("sequential", sequential), ("overlapped", parallel)] {
            let ms = percentile(samples, 0.5)
            print("  \(number(ms)) ms \(mode)  \(rate(ms * 1_000))")
        }
        let cachedMs = percentile(cached, 0.5)
        print("TurnEngine cached step (instant frames)  \(number(cachedMs)) ms/step  \(rate(cachedMs * 1_000))  "
            + "3 decisions, 1 context read, 1 history read")
    }
}

private extension MemoryStore {
    // Deliberately synchronous to model a busy SQLite connection. Suspending
    // here would let the turn re-enter the actor and bypass the simulated work.
    func simulateBusyDatabase(ready: CheckedContinuation<Void, Never>?) {
        ready?.resume()
        Thread.sleep(forTimeInterval: 0.040)
    }
}

private actor TurnProbe: ModelProvider, ScreenCaptureProvider, DesktopToolExecutor {
    private(set) var decisions: [Double] = []
    private let display = DisplayDescriptor(
        displayID: 1, cgBounds: Rect2D(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2, isPrimary: true
    )
    nonisolated let capabilities = ProviderCapabilities(
        providerID: "bench", displayName: "Bench", authMode: .testDouble, streamingAudioInput: false,
        streamingAudioOutput: false, streamingVideoInput: false, supportsImages: true, supportsTools: true,
        supportsStructuredOutput: true, supportsCancellation: true, recommendedPipeline: .cascadedBatch,
        defaultModel: "bench", availableModels: ["bench"], notes: ""
    )
    func healthCheck() -> ProviderHealth {
        ProviderHealth(providerID: "bench", available: true, reason: "", capabilities: capabilities)
    }
    func decide(context: TurnContext) -> ModelDecision {
        decisions.append(MonotonicClock.nowMs())
        switch context.stepIndex {
        case 0:
            let ring = ScreenAnnotation(kind: .targetRing, point: Point2D(x: 40, y: 50))
            return ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .annotate, annotation: ring)])
        case 1:
            return ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .clearAnnotations)])
        default:
            return ModelDecision(spokenReply: "", done: true)
        }
    }
    func latestFrame() async throws -> ScreenFrame {
        try await Task.sleep(for: .milliseconds(40))
        return captureFreshFrame()
    }
    func captureFreshFrame() -> ScreenFrame {
        ScreenFrame(sequence: UInt64(decisions.count + 1), monotonicMs: MonotonicClock.nowMs(),
                    display: display, imageWidth: 1440, imageHeight: 900,
                    jpegData: Data(), perceptualHash: 0, frontmostApp: "Notes")
    }
    func currentDisplayTopology() -> [DisplayDescriptor] { [display] }
    func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) throws -> ActionOutcome {
        throw ProviderError.invalidResponse("Unexpected desktop action in latency benchmark")
    }
    func releaseAllHeldInputs() {}
}
