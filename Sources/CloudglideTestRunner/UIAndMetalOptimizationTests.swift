import Combine
import Foundation
import Metal
import os
import CloudglideCore
import CloudglideMacOS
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
            ("Composer history, draft and persistence", testPromptHistory),
            ("Local actions, sound, vocabulary and reasoning preferences", testPowerPreferences),
            ("Safety mode preferences and diagnostics", testSafetyModePreferences),
            ("Local action safety, permissions and confirmation", testLocalActionRouting),
            ("Safety mode desktop execution", testSafetyModeDesktopExecution),
            ("Action audit retention, redaction and export", testActionAuditLog),
            ("Agent action audit events", testAgentActionAudit),
            ("Private diagnostics summary", testDiagnosticsSummary),
            ("Native speech queue and partials", testStreamingQueue),
            ("Speech fallback and cancellation", testStreamingRecovery),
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
        // The outer runner reports only the first failure in this group.
        let failures = results.filter { !$0.passed }
        print("UI and Metal checks: \(results.count - failures.count)/\(results.count) passed")
        for failure in failures { print("  \(failure.name) — \(failure.detail)") }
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

    @MainActor
    private static func withIsolatedPreferences(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let keys = [
            "composerPromptHistory", "fastLocalActionsEnabled", "soundEffectsEnabled", "cleanTranscriptEnabled",
            "customVoiceVocabulary", "codexReasoningEffort", "selectedVoiceModelID", "speculativePrewarm",
            CloudglideViewModel.safetyModeKey
        ]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let sound = SoundFeedback.shared.isEnabled
        defer {
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            SoundFeedback.shared.isEnabled = sound
        }
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.set(false, forKey: "speculativePrewarm")
        defaults.set(LocalVoiceModelOption.moonshineSmall.id, forKey: "selectedVoiceModelID")
        try await body(defaults)
    }

    @MainActor
    private static func withModel(
        _ speech: TestVoiceTranscriber = TestVoiceTranscriber(),
        _ body: @MainActor (CloudglideViewModel) async throws -> Void
    ) async throws {
        let vm = CloudglideViewModel(
            memoryStore: try MemoryStore(databasePath: ":memory:"), initialProvider: StubUIModelProvider(),
            startBackgroundServices: false, sttProvider: speech
        )
        do { try await body(vm) }
        catch {
            await speech.releaseAll()
            await vm.shutdown()
            throw error
        }
        await vm.shutdown()
    }

    @MainActor
    static func testPromptHistory() async throws -> String {
        try await withIsolatedPreferences { defaults in
            let newest = (5..<55).map { "prompt \($0)" }
            try await withModel { vm in
                try check(vm.promptHistory.isEmpty && vm.navigatePromptHistory(direction: -1) == nil, "Empty history")
                for text in [" \n ", "  first ", "first", "second", "first"] {
                    vm.recordPromptHistory(text)
                }
                try check(vm.promptHistory == ["first", "second", "first"], "Only consecutive duplicates should be dropped")

                let draft = " unfinished\nsecond line "
                vm.composerText = draft
                let steps: [(Int, String?)] = [
                    (1, nil), (-1, "first"), (-1, "second"), (-1, "first"), (-1, nil),
                    (1, "second"), (1, "first"), (1, draft), (1, nil)
                ]
                for (index, step) in steps.enumerated() {
                    let selected = vm.navigatePromptHistory(direction: step.0)
                    try check(selected == step.1, "History navigation failed at step \(index)")
                    if let selected { vm.composerText = selected }
                }
                _ = vm.navigatePromptHistory(direction: -1)
                vm.resetPromptHistoryNavigation()
                vm.composerText = "edited"
                try check(vm.navigatePromptHistory(direction: -1) == "first", "Edits must restart at newest prompt")
                try check(vm.navigatePromptHistory(direction: 1) == "edited", "Reset kept an obsolete draft")

                for index in 0..<55 { vm.recordPromptHistory("prompt \(index)") }
                try check(CloudglideViewModel.maxPromptHistoryEntries == 50 && vm.promptHistory == newest, "History cap or order")
                try check(defaults.stringArray(forKey: "composerPromptHistory") == newest, "Persisted history cap or order")
            }
            try await withModel { vm in
                try check(vm.promptHistory == newest, "History must survive model recreation")
                for reply in ["yes", "no", "maybe"] {
                    vm.pendingConfirmation = PendingConfirmation(
                        action: DesktopAction(kind: .click, x: 0, y: 0, reason: "Send message"),
                        riskReason: "Requires confirmation", targetApp: "Mail"
                    )
                    vm.composerText = reply
                    vm.submitComposerText()
                    try check(vm.composerText.isEmpty && vm.promptHistory == newest,
                              "Confirmation \(reply) must be consumed without entering history")
                }
                // Cancel synchronously before the submitted instruction can perform any action.
                vm.composerText = "Open Safari"
                vm.submitComposerText()
                vm.stopOrPause()
                try check(vm.promptHistory.last == "Open Safari", "New instruction during confirmation was lost")
                vm.composerText = "  Describe this page  "
                vm.submitComposerText()
                vm.stopOrPause()
                try check(vm.promptHistory.last == "Describe this page", "Typed instruction was not saved")
            }
        }
        return "Draft restored, bounds respected, latest 50 prompts reloaded in order"
    }

    @MainActor
    static func testPowerPreferences() async throws -> String {
        for effort in ["low", "medium", "high", "ultra"] {
            try check(CloudglideViewModel.normalizedCodexReasoningEffort(effort.uppercased()) == effort, "Rejected \(effort)")
        }
        for invalid in [nil, "", "maximum"] {
            try check(CloudglideViewModel.normalizedCodexReasoningEffort(invalid) == "low", "Invalid effort fallback")
        }
        let terms = "  SwiftUI, \nGhostty, swiftui\r\n VS Code ,GHOSTTY, "
        try check(CloudglideViewModel.parseCustomVocabulary(terms) == ["SwiftUI", "Ghostty", "VS Code"],
                  "Vocabulary must trim, deduplicate and preserve first spelling")
        try await withIsolatedPreferences { defaults in
            SoundFeedback.shared.isEnabled = false
            let speech = TestVoiceTranscriber()
            try await withModel(speech) { vm in
                try check(vm.fastLocalActionsEnabled && vm.soundEffectsEnabled && SoundFeedback.shared.isEnabled
                          && !vm.cleanTranscriptEnabled && vm.customVoiceVocabulary.isEmpty && vm.codexReasoningEffort == "low",
                          "Incorrect preference defaults or unsynchronised sound")
                vm.setFastLocalActionsEnabled(false)
                vm.setSoundEffectsEnabled(false)
                vm.setCleanTranscriptEnabled(true)
                vm.customVoiceVocabulary = terms
                vm.setCodexReasoningEffort("HIGH")
                try check(!SoundFeedback.shared.isEnabled, "Sound switch did not mute cues")
                try check(defaults.object(forKey: "fastLocalActionsEnabled") as? Bool == false
                          && defaults.object(forKey: "soundEffectsEnabled") as? Bool == false
                          && defaults.object(forKey: "cleanTranscriptEnabled") as? Bool == true
                          && defaults.string(forKey: "customVoiceVocabulary") == terms
                          && defaults.string(forKey: "codexReasoningEffort") == "high", "Preference setters did not persist")
                let hints = vm.effectiveSTTVocabularyHints(runningApps: ["Mail", "ghostty", "CloudGlide", "Safari"])
                try check(hints == ["SwiftUI", "Ghostty", "VS Code", "Cloudglide", "Mail", "Safari"],
                          "Vocabulary priority or deduplication across apps")
                try await waitFor("Live settings did not reach speech recognizer") {
                    await speech.configured(clean: true, terms: ["SwiftUI", "Ghostty", "VS Code", "Cloudglide"])
                }
            }
            SoundFeedback.shared.isEnabled = true
            let reloaded = TestVoiceTranscriber()
            try await withModel(reloaded) { vm in
                try check(!vm.fastLocalActionsEnabled && !vm.soundEffectsEnabled && !SoundFeedback.shared.isEnabled
                          && vm.cleanTranscriptEnabled && vm.customVoiceVocabulary == terms && vm.codexReasoningEffort == "high",
                          "Stored preferences were not reapplied")
                try await waitFor("Stored settings did not reach speech recognizer") {
                    await reloaded.configured(clean: true, terms: ["SwiftUI", "Ghostty", "VS Code", "Cloudglide"])
                }
                vm.fastLocalActionsEnabled = true
                vm.soundEffectsEnabled = true
                vm.cleanTranscriptEnabled = false
                vm.customVoiceVocabulary = "Metal"
                vm.codexReasoningEffort = "ULTRA"
                try check(SoundFeedback.shared.isEnabled && defaults.object(forKey: "fastLocalActionsEnabled") as? Bool == true
                          && defaults.object(forKey: "soundEffectsEnabled") as? Bool == true
                          && defaults.object(forKey: "cleanTranscriptEnabled") as? Bool == false
                          && defaults.string(forKey: "customVoiceVocabulary") == "Metal"
                          && defaults.string(forKey: "codexReasoningEffort") == "ultra", "Direct preference changes were lost")
                vm.codexReasoningEffort = "unknown"
                try check(vm.codexReasoningEffort == "low" && defaults.string(forKey: "codexReasoningEffort") == "low",
                          "Invalid reasoning effort must be normalized on write")
                try await waitFor("Direct settings changes did not reach speech recognizer") {
                    await reloaded.configured(clean: false, terms: ["Metal", "Cloudglide"])
                }
            }
        }
        return "Defaults, setters, direct changes, reload, sound, vocabulary priority and reasoning levels"
    }

    @MainActor
    static func testSafetyModePreferences() async throws -> String {
        let cases: [(String?, String)] = [
            ("observeOnly", "observeOnly"), (" \nObSeRvEoNlY\t", "observeOnly"),
            ("observe-only", "observeOnly"), ("OBSERVE_ONLY", "observeOnly"), ("observe", "observeOnly"),
            (" StRiCt\n", "strict"), (" BALANCED ", "balanced"),
            (nil, "balanced"), ("", "balanced"), ("strictly", "balanced"), ("unknown", "balanced")
        ]
        for (raw, expected) in cases {
            try check(CloudglideViewModel.normalizedSafetyMode(raw) == expected,
                      "Incorrect safety mode for \(raw ?? "nil")")
        }
        try await withIsolatedPreferences { defaults in
            let key = CloudglideViewModel.safetyModeKey
            try await withModel { vm in
                try check(vm.safetyModeRaw == "balanced", "New users must start in balanced mode")
                try check(await vm.engine.currentSafetyMode() == .balanced, "Engine must start in balanced mode")
                vm.safetyModeRaw = " \tSTRICT "
                try check(vm.safetyModeRaw == "strict" && defaults.string(forKey: key) == "strict",
                          "Direct safety mode changes must normalize and persist")
                vm.safetyModeRaw = "invalid"
                try check(vm.safetyModeRaw == "balanced" && defaults.string(forKey: key) == "balanced",
                          "Invalid writes must restore balanced mode")
                vm.setSafetyMode("  Observe-Only\n")
                try check(vm.safetyModeRaw == "observeOnly" && defaults.string(forKey: key) == "observeOnly",
                          "Safety setter did not persist the canonical value")
                try await waitFor("Engine did not sync observeOnly mode") {
                    await vm.engine.currentSafetyMode() == .observeOnly
                }
            }
            try await withModel { vm in
                try check(vm.safetyModeRaw == "observeOnly", "Stored safety mode was not restored")
                try check(await vm.engine.currentSafetyMode() == .observeOnly, "Engine did not initialize in stored observeOnly mode")
                try check(vm.diagnosticsSummary().split(separator: "\n").contains("Safety mode · observeOnly"),
                          "Missing current safety mode in diagnostics")
            }
            defaults.set("  StRiCt\n", forKey: key)
            try await withModel { vm in
                try check(vm.safetyModeRaw == "strict", "Stored values must be normalized on load")
                try check(await vm.engine.currentSafetyMode() == .strict, "Engine did not initialize in normalized strict mode")
            }
        }
        return "Aliases, fallback, direct writes, setter, reload and diagnostics"
    }

    @MainActor
    static func testLocalActionRouting() async throws -> String {
        typealias Route = (String, CloudglideViewModel.FastLocalAction, [String])
        let allModes = ["observeOnly", "strict", "balanced"]
        let interactive = ["strict", "balanced"]
        let independent: [Route] = [
            ("open Safari", .local(.launch("Safari")), interactive),
            ("search for Karol G on YouTube", .local(.youtube("Karol G")), interactive),
            ("where is my cursor", .local(.locatePointer), allModes)
        ]
        let requiresAccessibility: [Route] = [
            ("new tab", .keyboard(.shortcut(.newTab)), interactive),
            ("close tab", .keyboard(.shortcut(.closeTab)), ["balanced"]),
            ("look for Metal on this page", .keyboard(.findInPage(query: "Metal")), interactive),
            ("pause Spotify", .music(.pause), interactive), ("resume Spotify", .music(.resume), interactive),
            ("close this window", .window(.close), ["balanced"]),
            ("minimize window", .window(.minimize), interactive),
            ("tile window left", .window(.tileLeft), interactive), ("tile window right", .window(.tileRight), interactive),
            ("maximize this window", .window(.maximize), interactive), ("center window", .window(.center), interactive)
        ]
        try check(
            CloudglideViewModel.windowStatus(.tileLeft) == "Tiling window left"
                && CloudglideViewModel.windowStatus(.tileRight) == "Tiling window right"
                && CloudglideViewModel.windowStatus(.maximize) == "Maximizing window"
                && CloudglideViewModel.windowStatus(.center) == "Centering window",
            "Window status labels must cover all tiling and sizing requests"
        )
        try await withIsolatedPreferences { _ in
            try await withModel { vm in
                for (text, action, _) in independent {
                    try check(vm.fastLocalAction(for: text) == action, "Unexpected permission requirement for \(text)")
                }
                for (text, _, _) in requiresAccessibility {
                    try check(vm.fastLocalAction(for: text) == nil, "Missing Accessibility guard for \(text)")
                }
                vm.permissions = PermissionStatus(screenRecording: false, accessibility: true, microphone: "denied")
                for (text, action, _) in requiresAccessibility {
                    try check(vm.fastLocalAction(for: text) == action, "Wrong route with Accessibility for \(text)")
                }
                vm.permissions = PermissionStatus(screenRecording: true, accessibility: true, microphone: "denied")
                for mode in allModes {
                    vm.setSafetyMode(mode)
                    for (text, action, allowedModes) in independent + requiresAccessibility {
                        let expected = allowedModes.contains(mode) ? action : nil
                        try check(vm.fastLocalAction(for: text) == expected, "Wrong \(mode) route for \(text)")
                    }
                    try check(vm.fastLocalAction(for: "check permissions") == nil
                              && vm.fastLocalAction(for: "check permissions", sharing: true) == .local(.inspectDesktop),
                              "Desktop inspection must require sharing in \(mode)")
                    try check(vm.actionAuditLog.isEmpty, "Routing alone must not report execution or a block")
                }
                vm.setSafetyMode("balanced")
                for text in ["play Karol G on YouTube", "play Provenza on Spotify", "click the blue icon"] {
                    try check(vm.fastLocalAction(for: text) == nil, "Visual instruction bypassed screen consent for \(text)")
                }
                vm.fastLocalActionsEnabled = false
                for (text, _, _) in independent + requiresAccessibility {
                    try check(vm.fastLocalAction(for: text) == nil, "Disabled local action routed for \(text)")
                }
                vm.fastLocalActionsEnabled = true
                vm.pendingConfirmation = PendingConfirmation(
                    action: DesktopAction(kind: .click, x: 0, y: 0), riskReason: "Confirm", targetApp: "Mail"
                )
                for (text, _, _) in independent + requiresAccessibility {
                    try check(vm.fastLocalAction(for: text) == nil, "Pending confirmation bypassed for \(text)")
                }
            }
        }
        return "Three safety modes, Accessibility, screen consent, opt-out and confirmation guards"
    }

    static func testSafetyModeDesktopExecution() async throws -> String {
        let passiveKinds: [DesktopActionKind] = [
            .move, .scroll, .wait, .annotate, .clearAnnotations, .systemNotify, .finish
        ]
        let activeKinds: [DesktopActionKind] = [
            .click, .doubleClick, .rightClick, .drag, .drawPath, .typeText, .openApp, .focusApp
        ]
        let passive = passiveKinds.map { DesktopAction(kind: $0) }
        let active = activeKinds.map { DesktopAction(kind: $0) } + [
            DesktopAction(kind: .pressKey, key: "w"),
            DesktopAction(kind: .pressKey, key: "w", modifiers: ["control"]),
            DesktopAction(kind: .pressKey, key: "t", modifiers: ["command"])
        ]
        let close = ["cmd", "Command", "META", "SuPeR"].map {
            DesktopAction(kind: .pressKey, key: "W", modifiers: [$0])
        } + [
            DesktopAction(kind: .pressKey, key: "w", modifiers: ["shift", "cmd"]),
            DesktopAction(kind: .pressKey, key: "Command + w")
        ]
        let all = passive + active + close
        let frame = makeFrame()
        let mapper = CoordinateMapper(primaryDisplayHeight: frame.display.cgBounds.height)
        for (mode, allowed) in [("observeOnly", passive), ("strict", all), ("balanced", all)] {
            let desktop = FakeDesktopExecutor()
            let executor = SafetyModeDesktopExecutor(desktop: desktop, mode: mode)
            for action in all {
                let outcome = try await executor.execute(action: action, frame: frame, mapper: mapper)
                let expected = allowed.contains(action)
                try check(outcome.actionID == action.id && outcome.kind == action.kind
                          && outcome.succeeded == expected && (expected || outcome.detail.hasPrefix("Blocked")),
                          "Wrong \(mode) outcome for \(action.kind) \(action.modifiers ?? [])")
            }
            try check(await desktop.executedActions == allowed, "Incorrect actions reached the desktop in \(mode)")
            await executor.releaseAllHeldInputs()
            try check(await desktop.releaseCount == 1, "Input release was blocked in \(mode)")
        }
        return "Observe Only blocks mutations; Strict/Balanced forward approved actions; input release always allowed"
    }

    @MainActor
    static func testActionAuditLog() async throws -> String {
        try await withIsolatedPreferences { _ in
            try await withModel { vm in
                let emptyLog = vm.formattedAuditLog()
                try check(vm.actionAuditLog.isEmpty && !emptyLog.isEmpty, "Expected a new session's empty audit message")
                vm.recordAudit(source: "Agent", targetApp: "  TextEdit\t", summary: "Updated\n a  \r\n draft", status: "Done")
                try check(vm.actionAuditLog.first?.targetApp == "TextEdit" && vm.actionAuditLog.first?.summary == "Updated a draft"
                          && !vm.formattedAuditLog().contains("\n"), "Each audit record should fit on one line")
                let start = Date()
                for index in 0..<125 {
                    vm.recordAudit(source: "Local", targetApp: "Notes", summary: "Entry \(index)", status: "Done")
                }
                let log = vm.actionAuditLog
                try check(CloudglideViewModel.maxAuditEntries == 100
                          && log.map(\.summary) == (25..<125).reversed().map { "Entry \($0)" },
                          "Audit log must keep the newest 100 entries in reverse insertion order")
                let ids: Set<UUID> = Set(log.map(\.id))
                let end = Date()
                try check(ids.count == log.count && log.allSatisfy {
                    $0.source == "Local" && $0.targetApp == "Notes" && $0.status == "Done"
                        && $0.timestamp >= start && $0.timestamp <= end
                }, "Missing or incorrect audit metadata")
                let exported = vm.formattedAuditLog()
                guard let newest = exported.range(of: "Entry 124"), let oldest = exported.range(of: "Entry 25") else {
                    throw Failure("Audit export omitted retained entries")
                }
                try check(newest.lowerBound < oldest.lowerBound && !exported.contains("Entry 24")
                          && exported.split(separator: "\n").count == log.count
                          && exported.contains(log[0].timestamp.ISO8601Format())
                          && exported.contains("Local") && exported.contains("Notes") && exported.contains("Done"),
                          "Audit export did not preserve order, retention or metadata")
                vm.clearAuditLog()
                try check(vm.actionAuditLog.isEmpty && vm.formattedAuditLog() == emptyLog,
                          "Cleared audit entries were still visible or exportable")

                let samples = [
                    "sk-" + String(repeating: "a", count: 20),
                    "ghp_" + String(repeating: "b", count: 20),
                    "AIza" + String(repeating: "c", count: 30),
                    "-----BEGIN RSA PRIVATE KEY-----\nsynthetic-key-body\n-----END RSA PRIVATE KEY-----"
                ]
                for (index, sample) in samples.enumerated() {
                    try check(MemoryStore.containsLikelySecret(sample) != nil, "Invalid audit redaction fixture")
                    // The first token straddles the summary's truncation boundary.
                    let prefix = index == 0 ? String(repeating: "x", count: 230) : "🔑"
                    vm.recordAudit(source: "Local", targetApp: "Mail", summary: "\(prefix) \(sample) here", status: "Done")
                }
                vm.recordAudit(source: samples[0], targetApp: samples[1], summary: "Test", status: samples[2])
                let stored = vm.actionAuditLog.flatMap { [$0.source, $0.targetApp, $0.summary, $0.status] }
                try check(vm.actionAuditLog.count == samples.count + 1
                          && vm.actionAuditLog.dropFirst().allSatisfy { $0.summary.contains("[redacted sensitive content]") },
                          "Redaction must retain action records with a safe summary")
                for text in [stored.joined(separator: "\n"), vm.formattedAuditLog()] {
                    try check(MemoryStore.containsLikelySecret(text) == nil && !text.contains("synthetic-key-body"),
                              "Audit contained sensitive data")
                }
            }
            try await withModel { vm in
                try check(vm.actionAuditLog.isEmpty, "Audit entries persisted across sessions")
            }
        }
        return "Newest 100, timestamps, unique IDs, export, clearing, four secret patterns and session isolation"
    }

    @MainActor
    static func testAgentActionAudit() async throws -> String {
        try await withIsolatedPreferences { _ in
            try await withModel { vm in
                let outcomes = [
                    (true, false, "Opened Notes", "Done"),
                    (false, false, "Blocked by Observe Only mode.", "Blocked"),
                    (false, false, "Denied by user", "Denied"),
                    (false, true, "Stopped", "Cancelled"),
                    (false, false, "Application unavailable", "Failed")
                ]
                for (success, cancelled, detail, expected) in outcomes {
                    let count = vm.actionAuditLog.count
                    let action = DesktopAction(kind: .openApp, appName: "Notes", reason: "Open Notes")
                    vm.handleEngineEvent(.actionStarted(action, screenPoint: nil))
                    try check(vm.actionAuditLog.count == count, "Unfinished action was logged as complete")
                    vm.handleEngineEvent(.actionCompleted(ActionOutcome(
                        actionID: action.id, kind: action.kind, succeeded: success,
                        detail: detail, durationMs: 2, cancelled: cancelled
                    )))
                    let latest = vm.actionAuditLog.first
                    try check(vm.actionAuditLog.count == count + 1 && latest?.source == "Agent"
                              && latest?.status == expected && latest?.targetApp == "Notes",
                              "Incorrect agent audit entry for \(expected)")
                }

                // The engine reports policy blocks and user denials without starting the action.
                vm.clearAuditLog()
                let secret = "ghp_" + String(repeating: "t", count: 30)
                let blocked = DesktopAction(kind: .click, appName: "Preview", reason: "Click toolbar")
                vm.handleEngineEvent(.modelDecision(ModelDecision(spokenReply: "", actions: [blocked]), latencyMs: 1))
                vm.handleEngineEvent(.actionCompleted(ActionOutcome(
                    actionID: blocked.id, kind: blocked.kind, succeeded: false, detail: "Blocked: \(secret)", durationMs: 0
                )))
                try check(vm.actionAuditLog.map(\.status) == ["Blocked"] && vm.actionAuditLog.first?.targetApp == "Preview",
                          "Missing policy block or lost the planned target")
                let action = DesktopAction(kind: .typeText, text: secret, reason: "Enter token")
                let pending = PendingConfirmation(action: action, riskReason: "Confirm \(secret)", targetApp: "Mail")
                vm.handleEngineEvent(.confirmationRequired(pending))
                try check(vm.actionAuditLog.count == 1, "Confirmation request must wait for an outcome")
                vm.handleEngineEvent(.actionCompleted(ActionOutcome(
                    actionID: action.id, kind: action.kind, succeeded: false, detail: "Denied by user", durationMs: 0
                )))
                try check(vm.actionAuditLog.map(\.status) == ["Denied", "Blocked"]
                          && vm.actionAuditLog.first?.targetApp == "Mail",
                          "Denial must be logged once and attributed to the confirmation target")
                try check(vm.actionAuditLog.first?.summary.contains("[redacted sensitive content]") == true,
                          "Denied sensitive action must retain a redaction marker")
                vm.handleEngineEvent(.interrupted(reason: "Stopped \(secret)", cancelLatencyMs: 1))
                try check(vm.actionAuditLog.map(\.status) == ["Cancelled", "Denied", "Blocked"]
                          && vm.actionAuditLog.first?.source == "Agent", "Missing agent interruption")
                let approved = DesktopAction(kind: .click, appName: "Stale target", reason: "Click \(secret)")
                vm.handleEngineEvent(.confirmationRequired(PendingConfirmation(
                    action: approved, riskReason: "Confirm", targetApp: "Messages"
                )))
                vm.handleEngineEvent(.actionStarted(approved, screenPoint: nil))
                vm.handleEngineEvent(.actionCompleted(ActionOutcome(
                    actionID: approved.id, kind: approved.kind, succeeded: true, detail: "Clicked", durationMs: 1
                )))
                try check(vm.actionAuditLog.first?.targetApp == "Messages"
                          && vm.actionAuditLog.first?.summary == "[redacted sensitive content]",
                          "Action start must preserve the confirmed app and redact the reason")
                vm.handleEngineEvent(.interrupted(reason: "  Manual \n control  ", cancelLatencyMs: 1))
                try check(vm.actionAuditLog.first?.summary == "Manual control", "Interruption reason lost")
                try check(vm.actionAuditLog.allSatisfy {
                    ![$0.source, $0.targetApp, $0.summary, $0.status].joined().contains(secret)
                } && !vm.formattedAuditLog().contains(secret), "Agent audit exposed sensitive content")
            }
        }
        return "Completion statuses, policy blocks, confirmation target, denial, interruption and privacy"
    }

    @MainActor
    static func testDiagnosticsSummary() async throws -> String {
        try await withIsolatedPreferences { _ in
            try await withModel { vm in
                vm.selectedProviderID = "codex-subscription"
                vm.selectedModel = "test-model"
                vm.openAIAPIKeyInput = "private-openai"
                vm.directKeyDrafts = ["provider": "private-direct"]
                vm.goKeyInput = "private-go"
                vm.customACPCommand = "private-command"
                vm.composerText = "private-draft"
                vm.customVoiceVocabulary = "private-term"
                vm.appendActivity(role: "user", text: "private-activity")
                vm.recordAudit(source: "Local", targetApp: "private-target", summary: "private-audit", status: "Done")
                let initial = vm.diagnosticsSummary()
                vm.metrics = await vm.engine.metricsSnapshot()
                let empty = vm.diagnosticsSummary()
                for summary in [initial, empty] {
                    try check(summary.contains("Ready") && summary.contains("0 turns"), "Missing diagnostics idle state")
                }
                vm.metrics = SessionMetricsSnapshot(
                    voiceToIntent: .compute(from: [123.2, 321]),
                    intentToFirstAction: .compute(from: [456.8, 654]),
                    actionToVerification: .compute(from: [89, 199]), cancellation: .compute(from: []),
                    totalTurns: 7, succeededTurns: 5, cancelledTurns: 1, staleFrameRejections: 1,
                    totalInputTokens: 412, totalOutputTokens: 137
                )
                let active = vm.diagnosticsSummary()
                for summary in [initial, empty, active] {
                    for field in ["Cloudglide", "Hardware", "macOS", "GB", "Agent", vm.selectedProviderID,
                                  vm.selectedModel, "Voice", vm.activeVoiceModel.displayName] {
                        try check(summary.contains(field), "Missing diagnostic field \(field)")
                    }
                    try check(!summary.contains("private-"), "Diagnostics included credentials or private user content")
                }
                for field in ["7 turns", "Voice → Intent p50", "123 ms", "Intent → Action p50", "457 ms",
                              "Verify p50", "89 ms", "Tokens", "549"] {
                    try check(active.contains(field), "Missing metric \(field)")
                }
                vm.selectedProviderID = "acp-custom"
                vm.customACPName = "private-agent"
                vm.selectedModel = "sk-private-test-identifier"
                try check(!vm.diagnosticsSummary().contains("private-"), "Unsafe custom agent or model leaked")
            }
        }
        return "Hardware, agent, speech, empty and populated metrics, and sensitive data exclusion"
    }

    @MainActor
    private static func waitFor(_ message: String, until predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw Failure(message) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @MainActor
    static func testStreamingQueue() async throws -> String {
        try await withIsolatedPreferences { _ in
            let speech = TestVoiceTranscriber(paused: [.probe, .feed])
            try await withModel(speech) { vm in
                vm.userBeganSpeaking()
                vm.handleStreamingAudioChunk([1, 2])
                try await waitFor("Missing streaming probe") { await speech.waiting(.probe) }
                vm.preview([1, 2])
                vm.startEndpointCandidate([1, 2])
                vm.handleStreamingAudioChunk([3])
                await speech.release(.probe)
                try await waitFor("Initial speech chunks were dropped") { await speech.waiting(.feed) }
                vm.handleStreamingAudioChunk([4])
                await speech.release(.feed)
                try await waitFor("Native partial did not reach the UI") {
                    vm.partialTranscript.hasPrefix("partial ") && vm.state == .listening(partialTranscript: vm.partialTranscript)
                }
                vm.preview([1, 2, 3, 4])
                vm.startEndpointCandidate([1, 2, 3, 4])
                await speech.pause(.feed)
                vm.handleStreamingAudioChunk([5])
                try await waitFor("Next feed did not start") { await speech.waiting(.feed) }
                vm.handleStreamingAudioChunk([6])
                let completion = vm.decode([1, 2, 3, 4, 5, 6], end: MonotonicClock.nowMs())
                await speech.release(.feed)
                await completion.value
                let session = await speech.events.filter { $0 != .probe }
                try check(await speech.fed == [1, 2, 3, 4, 5, 6], "Queued audio was dropped, duplicated or reordered")
                try check(session.first == .begin && session.last == .finalize
                          && session.dropFirst().dropLast().allSatisfy { $0 == .feed },
                          "Native stream was interrupted by a preview, endpoint or premature finalization")
                try check(vm.partialTranscript.isEmpty && vm.state == .idle && vm.activity.isEmpty, "Stale UI after decode")
            }
            let cumulative = TestVoiceTranscriber()
            try await withModel(cumulative) { vm in
                vm.userBeganSpeaking()
                vm.preview([1, 2])
                try await waitFor("Cumulative preview produced no partial") { vm.partialTranscript == "partial 1" }
                vm.preview([1, 2, 3])
                vm.startEndpointCandidate([1, 2, 3, 4])
                await vm.decode([1, 2, 3, 4, 5], end: MonotonicClock.nowMs()).value
                try check(await cumulative.fed == [1, 2, 3, 4, 5], "Cumulative VAD clips replayed or dropped audio")
                try check(await cumulative.offline.isEmpty, "Cumulative events reset the native stream")
            }
        }
        return "Audio queued during probe and feed, partial rendered, one native finalization"
    }

    @MainActor
    static func testStreamingRecovery() async throws -> String {
        try await withIsolatedPreferences { _ in
            let clip: [Float] = [1, 2, 3]
            let trimmed = TestVoiceTranscriber()
            try await withModel(trimmed) { vm in
                vm.userBeganSpeaking()
                vm.preview(clip + [4])
                await vm.decode(clip, end: MonotonicClock.nowMs()).value
                try check(await trimmed.offline == [clip], "A shortened final clip must not use a longer preview")
            }
            for mode in [TestVoiceTranscriber.Mode.unsupported, .emptyFinal, .feedError, .finalizeError] {
                let speech = TestVoiceTranscriber(mode: mode, paused: [.probe])
                try await withModel(speech) { vm in
                    vm.userBeganSpeaking()
                    vm.handleStreamingAudioChunk(clip)
                    try await waitFor("Missing capability check for \(mode)") { await speech.waiting(.probe) }
                    let completion = vm.decode(clip, end: MonotonicClock.nowMs())
                    await speech.release(.probe)
                    await completion.value
                    let events = await speech.events
                    try check(await speech.offline == [clip], "\(mode) must decode the full clip offline exactly once")
                    if mode == .unsupported {
                        try check(!events.contains(.begin), "Unsupported recognizer started a stream")
                    } else {
                        try check(events.contains(.feed) && (mode == .feedError || events.contains(.finalize)),
                                  "\(mode) skipped the native path")
                    }
                    try check(vm.partialTranscript.isEmpty && vm.state == .idle && vm.activity.isEmpty, "\(mode) left stale UI")
                }
            }

            let speech = TestVoiceTranscriber(paused: [.feed])
            try await withModel(speech) { vm in
                var partials: [String] = []
                let subscription = vm.$partialTranscript.sink { partials.append($0) }
                defer { subscription.cancel() }
                vm.userBeganSpeaking()
                vm.handleStreamingAudioChunk([1])
                try await waitFor("Missing first feed") { await speech.waiting(.feed) }
                await speech.pause(.reset)
                vm.userBeganSpeaking()
                vm.handleStreamingAudioChunk([2])
                await speech.release(.feed)
                try await waitFor("Cancelled stream was not reset") { await speech.waiting(.reset) }
                await speech.release(.reset)
                try await waitFor("Replacement partial missing") { vm.partialTranscript == "partial 2" }
                await vm.decode([2], end: MonotonicClock.nowMs()).value
                let events = await speech.events
                let lifecycle = events.filter { $0 != .probe && $0 != .feed && $0 != .reset }
                try check(lifecycle == [.begin, .resetDone, .begin, .finalize], "Reset must finish before replacement stream")
                try check(!partials.contains("partial 1") && vm.partialTranscript.isEmpty, "Cancelled feed published a late partial")
            }

            let switching = TestVoiceTranscriber(paused: [.feed])
            try await withModel(switching) { vm in
                vm.userBeganSpeaking()
                vm.handleStreamingAudioChunk(clip)
                try await waitFor("Model switch needs an active stream") { await switching.waiting(.feed) }
                vm.selectVoiceModel(.cohere2)
                vm.preview(clip)
                vm.startEndpointCandidate(clip)
                await switching.release(.feed)
                try await waitFor("Model switch was not applied") { await switching.events.contains(.setModel) }
                try check(await switching.events.suffix(2) == [.resetDone, .setModel], "Model changed before reset")
                try check(vm.partialTranscript.isEmpty && vm.state == .idle, "Model switch left a stale partial")
                vm.userBeganSpeaking()
                vm.handleStreamingAudioChunk([4])
                try await waitFor("Model switch stopped new recognition") { vm.partialTranscript == "partial 4" }
            }
            try check(await switching.events.suffix(2) == [.resetDone, .close], "Shutdown closed a live stream")
            try check(await switching.offline.isEmpty, "Retired speech restarted after model change")

            // Some capture sources only deliver the final clip. Stop while its result is still pending.
            let stopping = TestVoiceTranscriber(mode: .emptyFinal, paused: [.finalize])
            try await withModel(stopping) { vm in
                vm.userBeganSpeaking()
                let completion = vm.decode(clip, end: MonotonicClock.nowMs())
                try await waitFor("Whole clip did not reach native finalization") { await stopping.waiting(.finalize) }
                try check(await stopping.fed == clip, "Whole utterance must be fed once when no chunks arrived")
                vm.stopListening()
                await stopping.release(.finalize)
                await completion.value
                let events = await stopping.events
                try check(events.last == .resetDone && !events.contains(.offline), "Stopped finalization restarted recognition")
                try check(vm.state == .idle && vm.partialTranscript.isEmpty && vm.activity.isEmpty, "Late result after stop")
            }
        }
        return "Full-clip fallback on unsupported, failed or empty streams and ordered reset on interruption"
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

/// Paused calls deliberately complete even after cancellation to exercise stale-result handling.
private actor TestVoiceTranscriber: VoiceTranscriber {
    enum Mode { case normal, unsupported, emptyFinal, feedError, finalizeError }
    enum Event: Hashable { case probe, begin, feed, reset, resetDone, finalize, offline, setModel, close }

    private let mode: Mode
    private var paused: Set<Event>
    private var waiters: [Event: [CheckedContinuation<Void, Never>]] = [:]
    private var cleanTranscript: Bool?
    private var userVocabulary: [String] = []
    private var vocabulary: [String] = []
    private(set) var events: [Event] = []
    private(set) var fed: [Float] = []
    private(set) var offline: [[Float]] = []

    init(mode: Mode = .normal, paused: Set<Event> = []) {
        self.mode = mode
        self.paused = paused
    }

    func pause(_ event: Event) { paused.insert(event) }
    func waiting(_ event: Event) -> Bool { waiters[event] != nil }
    func release(_ event: Event) {
        paused.remove(event)
        waiters.removeValue(forKey: event)?.forEach { $0.resume() }
    }
    func releaseAll() {
        for event in paused { release(event) }
    }
    private func record(_ event: Event) async {
        events.append(event)
        if paused.contains(event) {
            await withCheckedContinuation { waiters[event, default: []].append($0) }
        }
    }

    func isAvailable() async -> Bool { true }
    func isModelLoaded() -> Bool { true }
    func prepare() throws -> String { "test" }
    func setModel(_ model: LocalVoiceModelOption) { events.append(.setModel) }
    func close() { events.append(.close) }
    func setCleanTranscript(_ enabled: Bool) { cleanTranscript = enabled }
    func setVocabularyHint(_ terms: [String]) { vocabulary = terms }
    func setUserVocabularyTerms(_ terms: [String]) { userVocabulary = terms }
    func configured(clean: Bool, terms: [String]) -> Bool {
        let combined = CohereSTTProvider.normalizeVocabularyTerms(userVocabulary + vocabulary)
        return cleanTranscript == clean && combined.starts(with: terms)
    }

    func supportsNativeStreaming() async -> Bool {
        await record(.probe)
        return mode != .unsupported
    }
    func beginStream(languageHint: String?) async throws { await record(.begin) }
    func feedStream(_ samples: [Float]) async throws -> STTStreamSnapshot {
        fed.append(contentsOf: samples)
        await record(.feed)
        if mode == .feedError { throw URLError(.cannotDecodeContentData) }
        let text = "partial \(Int(samples.first ?? 0))"
        return STTStreamSnapshot(
            fullText: text, committedText: "", tentativeText: text, revision: fed.count,
            isFinal: false, resultChanged: true, inputReceivedMs: 1, audioCommittedMs: 0, bufferedMs: 1
        )
    }
    func resetStream() async {
        await record(.reset)
        events.append(.resetDone)
    }
    func finalizeStream() async throws -> STTResult {
        await record(.finalize)
        if mode == .finalizeError { throw URLError(.cannotDecodeContentData) }
        return result(mode == .emptyFinal ? "  \n" : "cancel")
    }
    func transcribe(samples: [Float], languageHint: String?) async throws -> STTResult {
        offline.append(samples)
        await record(.offline)
        return result("cancel")
    }
    private func result(_ text: String) -> STTResult {
        STTResult(text: text, latencyMs: 1, engineID: "test", modelID: "test")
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
