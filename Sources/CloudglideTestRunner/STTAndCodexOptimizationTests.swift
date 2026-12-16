import Foundation
import os
import CloudglideCore
import CloudglideProviders

enum STTAndCodexOptimizationTests {
    private typealias STT = CohereSTTProvider
    private typealias Codex = CodexSubscriptionProvider
    private typealias Server = CodexAppServerSession

    static func runAll() async throws {
        try pcmGainAndDCRemoval()
        try pcmSilencePaddingAndSanitization()
        try transcriptFiltering()
        try vocabularyPriorityAndLimits()
        try customVocabularyParsing()
        try await speechPreferences()
        try streamSnapshotCleanup()
        try vocabularyCorrectionAccuracyAndBench()
        try await unloadedSpeechRuntime()
        try executableResolution()
        try await installedCodexVersion()
        try fragmentedJSONL()
        try jsonlCompactionBoundaries()
        try jsonlDeltaStress()
        try modelSettings()
        try await registryReasoningEffort()
        try await astraRequestsAndStreamedDeltas()
        try await execFallbackSettingsAndCleanup()
        try await failedHandshakeRemovesWorkspace()
    }

    // MARK: - Local speech recognition

    // A balanced 200 Hz square wave gives exact DC, RMS and speech boundaries.
    private static func tone(amplitude: Float) -> [Float] {
        (0..<8_000).map { $0 % 80 < 40 ? amplitude : -amplitude }
    }

    private static func pcmGainAndDCRemoval() throws {
        func rms(_ samples: [Float]) -> Double {
            sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
        }
        let loud = tone(amplitude: 0.25)
        try expect(STT.preconditionPCM(loud) == loud, "Loud, centered speech should retain its gain")
        let centered = STT.preconditionPCM(loud.map { $0 + 0.0625 })
        try expectEqual(centered.count, loud.count)
        let mean = centered.reduce(0.0) { $0 + Double($1) } / Double(centered.count)
        try expectApprox(mean, 0, accuracy: 0.00001, "Remove microphone DC offset")
        try expectApprox(rms(centered), rms(loud), accuracy: 0.0001)

        let noiseFloor = tone(amplitude: 0.003)
        try expect(STT.preconditionPCM(noiseFloor) == noiseFloor, "AGC amplified background noise")
        var quiet = tone(amplitude: 0.02)
        let boosted = STT.preconditionPCM(quiet)
        try expectEqual(boosted.count, quiet.count)
        try expect(rms(boosted) > rms(quiet), "AGC should lift quiet speech")
        try expect(boosted.allSatisfy { abs($0) <= 0.88001 })
        // A brief transient would clip if gain were based on RMS alone.
        quiet[100] = 0.5
        quiet[140] = -0.5
        let limited = STT.preconditionPCM(quiet)
        try expectEqual(limited.count, quiet.count)
        try expect(rms(limited) > rms(quiet), "AGC lost all gain in the presence of brief peaks")
        try expect(limited.allSatisfy { abs($0) <= 0.88001 }, "AGC exceeded peak limit")

        // A loud 10 ms keyboard/mouse click (>= 0.55) must never disable quiet-speech AGC.
        var quietWithClick = tone(amplitude: 0.02)
        for i in 1_600..<1_760 {
            quietWithClick[i] = i % 2 == 0 ? 0.85 : -0.85
        }
        let impulseSafe = STT.preconditionPCM(quietWithClick)
        try expectEqual(impulseSafe.count, quietWithClick.count)
        try expect(impulseSafe.allSatisfy { abs($0) <= 0.88001 }, "Impulse soft limiter exceeded 0.88")
        let cleanSpeechGain = rms(Array(impulseSafe[3_200...])) / rms(Array(quietWithClick[3_200...]))
        try expect(cleanSpeechGain > 3.5, "Loud 10 ms click disabled quiet-speech AGC (gain=\(cleanSpeechGain))")
    }

    private static func pcmSilencePaddingAndSanitization() throws {
        let warmup = [Float](repeating: 0, count: 16_000)
        try expect(STT.preconditionPCM(warmup) == warmup, "Keep the entire silent decoder warmup")
        let speech = tone(amplitude: 0.25)
        let padded = Array(warmup.prefix(8_000)) + speech + Array(warmup.prefix(6_400))
        let trimmed = STT.preconditionPCM(padded, sampleRate: 16_000)
        let margin = [Float](repeating: 0, count: 1_920)
        try expectEqual(trimmed.count, speech.count + 2 * margin.count)
        try expect(trimmed == margin + speech + margin, "Preserve 120 ms of silence on each side of speech")

        var corrupt = speech
        corrupt.replaceSubrange(800..<805, with: [Float.nan, .infinity, -.infinity, 2, -2])
        let cleaned = STT.preconditionPCM(corrupt)
        try expectEqual(cleaned.count, speech.count)
        try expect(cleaned.allSatisfy(\.isFinite), "Non-finite PCM reached the decoder")
        try expect(cleaned.allSatisfy { (-1...1).contains($0) }, "PCM exceeded the decoder input range")
        try expect(cleaned.contains { abs($0) > 0.1 }, "Sanitizing a few samples discarded the speech")
    }

    private static func transcriptFiltering() throws {
        for marker in ["[BLANK_AUDIO]", "[blank_audio]", "(silence)", "[MUSIC]", "[applause]", "<|nospeech|>",
                       "♪", "♫", "(no speech)", "[BACKGROUND NOISE]", "[unintelligible]", "[CROSSTALK]", "(cough)",
                       "[inaudible]", "(speaking in foreign language)", "[speaking in foreign language]",
                       "(music playing)", "(indistinct chatter)"] {
            try expectEqual(STT.filterHallucinations(marker), "")
            try expectEqual(STT.filterHallucinations("open \(marker) Safari"), "open Safari")
        }
        for noise in ["Thank you for watching.", "Thanks for watching.", "Please subscribe", "...",
                      "you you you you you you", "go back go back go back",
                      "thank you very thank you very thank you very",
                      "open the app open the app open the app",
                      "i am sorry i am sorry i am sorry i",
                      "Subtitles by Amara.org", "Captions by ABC", "Transcribed by Bob"] {
            try expectEqual(STT.filterHallucinations(noise), "", "Unexpected transcript from \(noise)")
        }
        // Trailing hallucinated outro after silence tags or sentence boundaries.
        try expectEqual(STT.filterHallucinations("Open Safari [BLANK_AUDIO] Thanks for watching."), "Open Safari")
        try expectEqual(STT.filterHallucinations("Open Safari (silence) Thank you for watching!"), "Open Safari")
        try expectEqual(STT.filterHallucinations("Open Safari... Thanks for watching."), "Open Safari")
        try expectEqual(STT.filterHallucinations("Open Safari. Thanks for watching."), "Open Safari.")
        try expectEqual(STT.filterHallucinations("What is on my screen? Thank you for watching."), "What is on my screen?")

        // Legitimate commands, including intentional two-repeat commands, must be preserved strictly.
        for command in ["stop", "no", "yes", "cancel", "thank you", "click (Save) on item[0]",
                        "open Spotify", "open Xcode", "scroll down", "array[0]",
                        "scroll down scroll down", "zoom in zoom in", "page down page down",
                        "scroll down more scroll down more",
                        "Click the subscribe button", "Type thanks for watching",
                        "Type thanks for watching in the subject line"] {
            try expectEqual(STT.filterHallucinations(command), command)
        }
    }

    private static func vocabularyPriorityAndLimits() throws {
        let terms = ["  Cloudglide ", "cloudGLIDE", "Codex", "CODEX", "Swift"]
        try expectEqual(STT.normalizeVocabularyTerms(terms), ["Cloudglide", "Codex", "Swift"])
        try expectEqual(STT.normalizeVocabularyTerms(terms, maxTerms: 2), ["Cloudglide", "Codex"])
        let sanitized = STT.normalizeVocabularyTerms(["<|nospeech|>", "Xcode\nCloud", "<|en|>Metal"])
        try expectEqual(sanitized, ["Xcode Cloud", "Metal"])
        let many = (1...60).map { "word\($0)" }
        try expectEqual(STT.normalizeVocabularyTerms(many), Array(many.prefix(24)))
        try expectEqual(STT.formatVocabularyPrompt([]), nil)
        try expectEqual(STT.formatVocabularyPrompt(["  ", "\n"]), nil)
        try expectEqual(STT.formatVocabularyPrompt(terms, maxTerms: 0), nil)
        try expectEqual(STT.formatVocabularyPrompt(terms, maxCharacters: 0), nil)
        try expectEqual(STT.formatVocabularyPrompt([String(repeating: "x", count: 300)])?.count, 240)
        guard let prompt = STT.formatVocabularyPrompt(terms, maxTerms: 2),
              let short = STT.formatVocabularyPrompt(many, maxCharacters: 64) else {
            throw TestFailure(message: "Valid terms should produce a vocabulary prompt")
        }
        try expect(prompt.contains("Cloudglide") && prompt.contains("Codex") && !prompt.contains("Swift"))
        try expect(short.contains("word1") && short.count <= 64, "Respect the vocabulary character budget")
    }

    private static func customVocabularyParsing() throws {
        let raw = "  Cloudglide , cloudGLIDE; VS  Code\n<|en|>Ghostty\r\nXcode\tCloud ; <|nospeech|>, xcode cloud "
        try expectEqual(STT.parseCustomVocabulary(raw), ["Cloudglide", "VS Code", "Ghostty", "Xcode Cloud"])
        try expectEqual(STT.parseCustomVocabulary(raw, maxTerms: 2), ["Cloudglide", "VS Code"])
        try expectEqual(STT.parseCustomVocabulary(raw, maxTerms: 0), [])
        let many = (1...30).map { "term\($0)" }
        try expectEqual(STT.parseCustomVocabulary(many.joined(separator: ",")), Array(many.prefix(24)))
        try expectEqual(STT.parseCustomVocabulary(""), [])
        try expectEqual(STT.parseCustomVocabulary(" , ;\r\n\n\t<|nospeech|>"), [])
    }

    private static func speechPreferences() async throws {
        let provider = STT()
        await provider.setVocabularyHint(["Safari", "cloudglide"])
        await provider.setUserVocabularyTerms([" Cloudglide ", "VS Code", "vs code"])
        try expectEqual(await provider.effectiveVocabularyTerms(), ["Cloudglide", "VS Code", "Safari"])

        let apps = (1...30).map { "App\($0)" }
        await provider.setVocabularyHint(["VS CODE"] + apps)
        try expectEqual(await provider.effectiveVocabularyTerms(), ["Cloudglide", "VS Code"] + Array(apps.prefix(22)))
        await provider.setUserVocabularyTerms([])
        try expectEqual(await provider.effectiveVocabularyTerms(), ["VS CODE"] + Array(apps.prefix(23)))
        await provider.setVocabularyHint([])
        try expectEqual(await provider.effectiveVocabularyTerms(), [])

        try expectEqual(await provider.currentCleanTranscriptEnabled(), false)
        await provider.setCleanTranscript(true)
        try expectEqual(await provider.currentCleanTranscriptEnabled(), true)
        await provider.setCleanTranscript(false)
        try expectEqual(await provider.currentCleanTranscriptEnabled(), false)
    }

    private static func streamSnapshotCleanup() throws {
        func snapshot(_ committed: String, _ tentative: String) -> STTStreamSnapshot {
            STTStreamSnapshot(
                fullText: committed + tentative, committedText: committed, tentativeText: tentative,
                revision: 7, isFinal: false, resultChanged: true,
                inputReceivedMs: 1_200, audioCommittedMs: 900, bufferedMs: 300
            )
        }

        try expectEqual(STT.postProcessStreamSnapshot(snapshot("[MUSIC]", " <|nospeech|>")), snapshot("", ""))
        try expectEqual(STT.postProcessStreamSnapshot(snapshot("Thanks for", " watching.")), snapshot("", ""))
        try expectEqual(STT.postProcessStreamSnapshot(snapshot("Open Safari.", " Thanks for watching.")),
                        snapshot("Open Safari.", ""))

        let vocabulary = ["Cloudglide", "Ghostty"]
        try expectEqual(STT.postProcessStreamSnapshot(snapshot("Open [music]  ", "ghosty"), vocabulary: vocabulary),
                        snapshot("Open ", "Ghostty"))
        try expectEqual(STT.postProcessStreamSnapshot(snapshot("open cloudgli ", "de now"), vocabulary: vocabulary),
                        snapshot("open ", "Cloudglide now"))
        try expectEqual(STT.postProcessStreamSnapshot(snapshot("Open [MU", "SIC] Safari")),
                        snapshot("Open ", "Safari"))
        try expectEqual(STT.postProcessStreamSnapshot(snapshot("open ghosty and launch cloud glide", ""), vocabulary: vocabulary),
                        snapshot("open Ghostty and launch Cloudglide", ""))
        for (prefix, suffix, committed, tentative) in [
            ("[MUSIC] open", " (silence) Safari", "open", "Safari"),
            ("open cloud glide", " then launch ghosty", "open Cloudglide", "then launch Ghostty"),
            ("open ", "ghosty", "open", "Ghostty"),
            ("open cloud", " glide now", "open", "Cloudglide now")
        ] {
            let result = STT.postProcessStreamSnapshot(snapshot(prefix, suffix), vocabulary: vocabulary)
            try expectEqual(result.fullText, committed + " " + tentative, prefix + suffix)
            try expectEqual(result.committedText + result.tentativeText, result.fullText)
            // The space separating two words can belong to either side of the boundary.
            try expectEqual(result.committedText.trimmingCharacters(in: .whitespaces), committed, prefix + suffix)
            try expectEqual(result.tentativeText.trimmingCharacters(in: .whitespaces), tentative, prefix + suffix)
        }
    }

    private static func vocabularyCorrectionAccuracyAndBench() throws {
        let vocab = [
            "Cloudglide", "YouTube", "YouTube Studio", "Ghostty", "Spotify",
            "Safari", "VS Code", "Xcode", "Slack", "Finder", "Capture", "Mail", "Notes", "Terminal"
        ]

        // 1. Positive corrections across all 11 English & Spanish launch/focus/close command verbs.
        let positiveCases: [(String, String)] = [
            ("open cloud glide", "open Cloudglide"),
            ("launch you tube", "launch YouTube"),
            ("open you tube studio and upload", "open YouTube Studio and upload"),
            ("switch to vs code", "switch to VS Code"),
            ("open ghost y", "open Ghostty"),
            ("launch ghosty", "launch Ghostty"),
            ("switch to spotifai", "switch to Spotify"),
            ("focus cloud glide.", "focus Cloudglide."),
            ("close spotifai, please", "close Spotify, please"),
            ("quit ghosty", "quit Ghostty"),
            ("go to you tube", "go to YouTube"),
            ("abre cloud glide", "abre Cloudglide"),
            ("cierra ghosty", "cierra Ghostty"),
            ("cambia a spotifai", "cambia a Spotify"),
            ("abre spotifai y pon musica", "abre Spotify y pon musica"),
            ("ve a you tube", "ve a YouTube"),
            ("Open safary, then switch to ghosty", "Open Safari, then switch to Ghostty"),
            ("open x code", "open Xcode"),
            ("open xkode", "open Xcode")
        ]
        for (input, expected) in positiveCases {
            try expectEqual(STT.correctVocabularyTerms(input, vocabulary: vocab), expected, "input: \(input)")
        }
        // Unambiguous single-edit match when no competing term is within +1 edit.
        try expectEqual(STT.correctVocabularyTerms("open excode", vocabulary: ["Xcode", "Safari"]), "open Xcode")

        // 2. Strict ambiguity rejection: tied OR within 1 edit must NEVER rewrite.
        try expectEqual(STT.correctVocabularyTerms("open excode", vocabulary: ["Xcode", "VS Code"]), "open excode")
        try expectEqual(STT.correctVocabularyTerms("open lotion", vocabulary: ["Notion", "Motion"]), "open lotion")
        try expectEqual(STT.correctVocabularyTerms("open noton", vocabulary: ["Notion", "Motion"]), "open noton")
        try expectEqual(STT.correctVocabularyTerms("open ghosty", vocabulary: ["Ghostty", "Ghostly"]), "open ghosty")
        try expectEqual(STT.correctVocabularyTerms("open spotifi", vocabulary: ["Spotify", "Spotifly"]), "open spotifi")
        try expectEqual(STT.correctVocabularyTerms("open spotifai", vocabulary: ["Spotify", "Spotifly"]), "open spotifai")
        try expectEqual(STT.correctVocabularyTerms("open spotifai", vocabulary: ["Spotify", "Spotiffy"]), "open spotifai")
        try expectEqual(STT.correctVocabularyTerms("open cloud glide", vocabulary: ["Cloudglide", "Cloud Glide"]), "open cloud glide")

        // 3. Strict preservation of unrelated, non-verb, punctuated, short, and common dictionary phrases.
        let untouched = [
            "I love listening to spotifai music",
            "Type ghosty in the search bar",
            "The cloud glide animation is smooth",
            "have a ghosty day",
            "reopen ghosty",
            "open, ghosty",
            "open a terminal",
            "open folder",
            "open stack",
            "open picture",
            "open specify",
            "open main",
            "open note",
            "open ghost",
            "close window",
            "go to sleep now",
            "scroll down scroll down"
        ]
        for phrase in untouched {
            try expectEqual(STT.correctVocabularyTerms(phrase, vocabulary: vocab), phrase, "Must not mutate: \(phrase)")
        }
        try expectEqual(STT.correctVocabularyTerms("open ghosty", vocabulary: []), "open ghosty")
        try expectEqual(STT.correctVocabularyTerms("", vocabulary: vocab), "")

        // 4. Microbenchmark: post-processing must remain negligible (< 50 us/call in Release).
        let corpus = positiveCases.map(\.0) + untouched
        for text in corpus {
            _ = STT.filterHallucinations(text)
            _ = STT.correctVocabularyTerms(text, vocabulary: vocab)
        }
        let rounds = 200
        let t0 = DispatchTime.now().uptimeNanoseconds
        var sink = 0
        for _ in 0..<rounds {
            for text in corpus {
                let f = STT.filterHallucinations(text)
                let c = STT.correctVocabularyTerms(f, vocabulary: vocab)
                sink &+= c.utf8.count
            }
        }
        let usPerCall = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000 / Double(rounds * corpus.count)
        try expect(sink > 0, "Empty benchmark sink")
        let budgetUs: Double = _isDebugAssertConfiguration() ? 1_000 : 80
        try expect(usPerCall < budgetUs, String(format: "STT post-processing too slow: %.2f us/call", usPerCall))
        print(String(format: "STT post-processing (filter+vocab, %d phrases, %d terms): %.2f µs/call",
                     corpus.count, vocab.count, usPerCall))
    }

    private static func speechThreadScaling() throws {
        for (active, threads) in [(2, 2), (4, 2), (8, 4), (11, 5), (12, 6), (14, 7), (16, 8), (24, 8)] {
            try expectEqual(STT.optimalCPUThreadCount(activeProcessorCount: active), threads,
                            "Fallback with \(active) active processors")
        }

        let cases: [(String, Int?, Int, Int)] = [
            ("M1/M2", 4, 8, 4),
            ("M3 Pro", 6, 12, 6),
            ("12-core M4 Pro", 8, 12, 8),
            ("14-core M4 Pro", 10, 14, 8),
            ("M4 Max", 12, 16, 8),
            ("Unknown P-core count", nil, 12, 6),
            ("Zero P-cores", 0, 12, 6),
            ("Negative P-core count", -1, 12, 6),
            ("One P-core", 1, 12, 2)
        ]
        for (name, performance, active, threads) in cases {
            try expectEqual(STT.optimalCPUThreadCount(performanceCoreCount: performance, activeProcessorCount: active),
                            threads, name)
        }
    }

    private static func speechIdleUnloadScaling() throws {
        let gib: UInt64 = 1 << 30
        let cases: [(UInt64, UInt64)] = [
            (8 * gib, 600), (16 * gib, 600), (24 * gib - 1, 600),
            (24 * gib, 1_800), (36 * gib, 1_800), (48 * gib, 1_800), (64 * gib, 1_800)
        ]
        for (bytes, seconds) in cases {
            try expectEqual(STT.recommendedIdleUnloadSeconds(physicalMemoryBytes: bytes), seconds,
                            "Idle unload with \(bytes) bytes of memory")
        }
        let expected: UInt64 = ProcessInfo.processInfo.physicalMemory >= 24 * gib ? 1_800 : 600
        try expectEqual(STT.recommendedIdleUnloadSeconds(), expected)
    }

    private static func unloadedSpeechRuntime() async throws {
        try speechThreadScaling()
        try speechIdleUnloadScaling()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        let provider = STT(url: missing)
        try expectEqual(await provider.supportsNativeStreaming(), false)
        await provider.resetStream()
        try expectEqual(await provider.isModelLoaded(), false)
        let diagnostics = await provider.runtimeDiagnostics()
        let lowercased = diagnostics.lowercased()
        try expect(lowercased.contains("metal") && lowercased.contains("device"), diagnostics)
        try expect(lowercased.contains("unloaded") && lowercased.contains("f16"), diagnostics)
        let threads = STT.optimalCPUThreadCount()
        try expect((2...8).contains(threads), diagnostics)
        try expect(diagnostics.contains("CPU threads: \(threads)"), diagnostics)
        if let cores = STT.performanceCoreCount() {
            try expect(cores > 0, "Detected P-core count must be positive")
            try expect(diagnostics.contains("(\(cores) P-cores)"), diagnostics)
        }
        try expect(diagnostics.contains("Idle unload: \(STT.recommendedIdleUnloadSeconds())s"), diagnostics)
        await provider.setIdleUnloadTimeout(44.5)
        let custom = await provider.runtimeDiagnostics()
        try expect(custom.contains("Idle unload: 45s"), custom)
        let disabledTimeouts: [TimeInterval?] = [0, -1, .infinity, .nan, nil]
        for timeout in disabledTimeouts {
            await provider.setIdleUnloadTimeout(timeout)
            let disabled = await provider.runtimeDiagnostics()
            try expect(disabled.contains("Idle unload: disabled"), disabled)
        }
        try expectEqual(await provider.releaseIdleMemory(), false, "No model should have been loaded for diagnostics")
        try expectEqual(await provider.isModelLoaded(), false)
    }

    // MARK: - Codex executable selection

    private static func executableResolution() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cg-resolver-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        func script(_ relativePath: String, _ body: String, mode: Int = 0o700) throws -> String {
            let url = root.appendingPathComponent(relativePath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url.path
        }
        let working = """
        [ "$#" -eq 1 ] && [ "$1" = "--version" ] || exit 2
        echo codex-cli 1.0
        """
        let nonExecutable = try script("bin/disabled", working, mode: 0o600)
        // A fake npm shim claims success even though its native vendor package is missing.
        let shim = try script("lib/node_modules/@openai/codex/bin/codex.js", working)
        let link = root.appendingPathComponent("bin/codex").path
        try fm.createSymbolicLink(atPath: link, withDestinationPath: shim)
        let failing = try script("bin/broken", "echo codex-cli 1.0\nexit 1")
        let first = try script("bin/first", working)
        let second = try script("bin/second", working)
        let invalid = [root.appendingPathComponent("missing").path, nonExecutable, link, failing]
        try expectEqual(Codex.resolveCodexExecutable(candidates: invalid, useCache: false), nil)
        let explicit = Codex(codexPath: failing, usePersistentServer: false)
        try expectEqual(explicit.resolvedCodexPath, failing, "An explicit executable bypasses discovery")
        try expectEqual(Codex.resolveCodexExecutable(candidates: invalid + [first, second], useCache: false), first)
        try expectEqual(Codex.resolveCodexExecutable(candidates: [second, first], useCache: false), second)
        #if arch(arm64)
        let arch = "aarch64"
        #else
        let arch = "x86_64"
        #endif
        _ = try script("lib/node_modules/@openai/codex/vendor/\(arch)-apple-darwin/codex/codex", working)
        try expectEqual(Codex.resolveCodexExecutable(candidates: [link, first], useCache: false), link,
                        "Accept an npm shim once its platform binary is installed")
    }

    private static func installedCodexVersion() async throws {
        let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        guard FileManager.default.isExecutableFile(atPath: bundled) else { return }
        guard let path = Codex.resolveCodexExecutable(useCache: false) else {
            throw TestFailure(message: "Codex resolution failed with the ChatGPT CLI installed")
        }
        let homebrew = "/opt/homebrew/bin/codex"
        if !Codex.isUsableCodexExecutable(homebrew) {
            try expect(path != homebrew, "Selected the broken Homebrew shim")
        }
        if Codex.isUsableCodexExecutable(bundled) {
            try expectEqual(path, bundled, "Prefer the working ChatGPT CLI")
        }
        let version = try await CancellableProcess.run(executablePath: path, arguments: ["--version"], timeoutSeconds: 5)
        try expectEqual(version.exitCode, 0, "Selected an unusable Codex executable at \(path)")
        try expect((version.stdout + version.stderr).lowercased().contains("codex"), "Invalid Codex version from \(path)")
    }

    // MARK: - JSONL framing

    private static func fragmentedJSONL() throws {
        var framer = JSONLLineFramer()
        let first = Data(#"{"delta":"🌍"}"#.utf8)
        let second = Data(#"{"id":2}"#.utf8)
        let tail = Data(#"{"id":3}"#.utf8)
        guard let emoji = first.firstIndex(of: 0xF0) else { throw TestFailure(message: "Missing UTF-8 fixture") }
        let split = emoji + 2
        try expectEqual(framer.append(first.prefix(split)), [])
        try expectEqual(framer.append(Data()), [])
        try expectEqual(framer.unconsumedByteCount, split)
        try expectEqual(framer.append(first.suffix(from: split) + Data([13])), [])
        let rest = Data([10]) + second + Data([10]) + tail + Data([13])
        try expectEqual(framer.append(rest), [first, second])
        try expectEqual(framer.unconsumedByteCount, tail.count + 1)
        try expectEqual(framer.readCursorOffset, first.count + second.count + 3)
        try expectEqual(framer.storageByteCount, framer.readCursorOffset + tail.count + 1)
        try expectEqual(framer.finish(), tail)
        try expectEqual(framer.finish(), nil)
        try expectEqual(framer.storageByteCount, 0)
        try expectEqual(framer.append(Data("\n\r\n{}\n".utf8)), [Data(), Data(), Data("{}".utf8)])
        try expectEqual(framer.readCursorOffset, 0)
        try expectEqual(framer.storageByteCount, 0)
        _ = framer.append(Data("{}\npartial".utf8))
        framer.reset()
        try expectEqual(framer.unconsumedByteCount, 0)
        try expectEqual(framer.readCursorOffset, 0)
        try expectEqual(framer.storageByteCount, 0)
        try expectEqual(framer.finish(), nil)
    }

    private static func jsonlCompactionBoundaries() throws {
        for (consumed, remaining, expectedOffset) in [(4095, 1, 4095), (4096, 4097, 4096), (4096, 4096, 0)] {
            var framer = JSONLLineFramer()
            let line = Data(repeating: 65, count: consumed - 1)
            let tail = Data(repeating: 66, count: remaining)
            try expectEqual(framer.append(line + Data([10]) + tail), [line])
            try expectEqual(framer.readCursorOffset, expectedOffset, "Read \(consumed), remaining \(remaining)")
            try expectEqual(framer.storageByteCount, remaining + expectedOffset)
            try expectEqual(framer.unconsumedByteCount, remaining)
            try expectEqual(framer.append(Data([10])), [tail])
            try expectEqual(framer.storageByteCount, 0)
            try expectEqual(framer.readCursorOffset, 0)
        }
    }

    private static func jsonlDeltaStress() throws {
        var framer = JSONLLineFramer()
        var stream = Data()
        let expected = (0..<5_000).map { Data(#"{"method":"item/agentMessage/delta","params":{"delta":"café \#($0)"}}"#.utf8) }
        for line in expected {
            stream.append(line)
            stream.append(10)
        }
        var received = [Data]()
        let chunkSize = 997
        for start in stride(from: 0, to: stream.count, by: chunkSize) {
            received.append(contentsOf: framer.append(stream[start..<min(start + chunkSize, stream.count)]))
            try expect(framer.storageByteCount < 4096 + 128, "Small deltas retained old JSONL data")
        }
        try expectEqual(received.count, expected.count)
        try expect(received == expected, "Lost, reordered or corrupted streamed deltas")
        try expectEqual(framer.storageByteCount, 0)
        try expectEqual(framer.finish(), nil)
    }

    // MARK: - Codex app-server requests and lifecycle

    private static func modelSettings() throws {
        let sol = "gpt-6.2-sol"
        let astra = "gpt-6.3-astra"
        for (model, requested, effective) in [(sol, "ultrafast", "ultrafast"), (sol, "", "ultrafast"),
                                              (sol, " PRIORITY ", "priority"), (astra, "ultrafast", "priority"),
                                              (astra, "priority", "priority"), (astra, "", "priority"),
                                              (astra, " Flex ", "flex"), ("another", "default", "default")] {
            try expectEqual(Server.resolveServiceTier(for: model, requested: requested), effective)
            try expectEqual(Codex.resolveServiceTier(for: model, requested: requested), effective)
        }
        for effort in ["low", "medium", "high", "ultra"] {
            let padded = " \(effort.uppercased())\n"
            try expectEqual(Server.normalizeReasoningEffort(padded, for: astra), effort)
            try expectEqual(Codex.normalizeReasoningEffort(padded, for: astra), effort)
        }
        let fallback = Codex(model: astra, reasoningEffort: " Ultra ", codexPath: "/bin/false", usePersistentServer: false)
        try expect(fallback.capabilities.availableModels.contains(astra))
        try expectEqual(fallback.reasoningEffort, "ultra")
        try expectEqual(fallback.effectiveServiceTier, "priority")
    }

    private static func registryReasoningEffort() async throws {
        let key = ProviderRegistry.codexReasoningEffortKey
        try expectEqual(key, "codexReasoningEffort")
        for effort in ["low", "medium", "high", "ultra"] {
            try expectEqual(ProviderRegistry.normalizedCodexReasoningEffort(" \t\(effort.capitalized)\n"), effort)
        }
        let invalid: [String?] = [nil, "", " \t\n", "none", "unsupported"]
        for raw in invalid {
            try expectEqual(ProviderRegistry.normalizedCodexReasoningEffort(raw), "low")
        }

        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let id = "codex-subscription"
        defaults.removeObject(forKey: key)
        try expectEqual((ProviderRegistry.makeProvider(id: id) as? Codex)?.reasoningEffort, "low")
        defaults.set(" HiGh\n", forKey: key)
        let cases: [(String?, String)] = [(nil, "high"), ("  UlTra ", "ultra"), ("invalid", "low")]
        for (effort, expected) in cases {
            let made = ProviderRegistry.makeProvider(id: id, model: "gpt-6.3-astra", reasoningEffort: effort)
            try expectEqual((made as? Codex)?.reasoningEffort, expected, "makeProvider")
            let providers = ProviderRegistry.defaultProviders(reasoningEffort: effort)
            try expectEqual(providers.compactMap { ($0 as? Codex)?.reasoningEffort }, [expected], "defaultProviders")
            for preferredID in [id, nil] {
                let candidates = ProviderRegistry.selectionCandidates(
                    preferredID: preferredID, preferredModel: "gpt-6.3-astra", reasoningEffort: effort
                )
                let preferred = candidates.first as? Codex
                try expectEqual(preferred?.model, "gpt-6.3-astra")
                try expectEqual(preferred?.reasoningEffort, expected, "Preferred model")
            }
            // Exercise the Codex fallback without probing installed providers or requiring a login.
            let selected = await ProviderRegistry.selectBestProvider(from: [], reasoningEffort: effort)
            try expectEqual((selected.provider as? Codex)?.reasoningEffort, expected, "selectBestProvider")
        }
        defaults.set("invalid", forKey: key)
        try expectEqual((ProviderRegistry.makeProvider(id: id) as? Codex)?.reasoningEffort, "low")
    }

    private static func astraRequestsAndStreamedDeltas() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("cg-astra-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: log) }
        let script = #"""
        import json, sys, time
        def wire(**fields):
            return (json.dumps(dict(jsonrpc="2.0", **fields), ensure_ascii=False) + "\r\n").encode()
        def send(data):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        requests = {}
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg["method"]
            if method in ("thread/start", "turn/start"):
                requests[method] = msg["params"]
            if method == "initialize":
                send(wire(id=msg["id"], result={}))
            elif method == "thread/start":
                send(wire(id=msg["id"], result={"thread":{"id":"thread"}}))
            elif method == "turn/start":
                with open(sys.argv[1], "w") as f:
                    json.dump(requests, f)
                turn = {"id":"turn"}
                send(wire(id=msg["id"], result={"turn":turn}))
                data = b"".join(wire(method="item/agentMessage/delta", params={"delta":part})
                                for part in ("Open ", "Café", " 🌍"))
                split = data.index("é".encode()) + 1
                send(data[:split])
                time.sleep(0.01)
                send(data[split:] + wire(method="turn/completed", params={"turn":turn}))
        """#
        let python = CancellableProcess.findExecutable("python3") ?? "/usr/bin/python3"
        let session = Server(codexPath: python, model: "gpt-6.3-astra", reasoningEffort: "ultra",
                             serviceTier: "ultrafast", overrideArguments: ["-c", script, log.path])
        let deltas = OSAllocatedUnfairLock(initialState: [String]())
        let result: Server.TurnStreamResult
        do {
            result = try await session.decide(promptText: "Stream", imageURL: nil, timeoutSeconds: 5) { delta in
                deltas.withLock { $0.append(delta) }
            }
        } catch {
            await session.shutdown()
            throw error
        }
        await session.shutdown()
        try expectEqual(deltas.withLock { $0 }, ["Open ", "Café", " 🌍"])
        try expectEqual(result.text, "Open Café 🌍")
        let requests = try JSONSerialization.jsonObject(with: Data(contentsOf: log)) as? [String: [String: Any]]
        for method in ["thread/start", "turn/start"] {
            try expectEqual(requests?[method]?["model"] as? String, "gpt-6.3-astra", method)
            try expectEqual(requests?[method]?["serviceTier"] as? String, "priority", method)
        }
        try expectEqual(requests?["turn/start"]?["effort"] as? String, "ultra")
    }

    private static func execFallbackSettingsAndCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cg-exec-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let mock = root.appendingPathComponent("codex")
        let script = #"""
        #!/usr/bin/env python3
        import json, pathlib, sys, time
        if "--help" in sys.argv:
            print("--ephemeral -C --skip-git-repo-check")
            sys.exit(0)
        sys.stdin.read()
        args = sys.argv[1:]
        image = pathlib.Path(args[args.index("-i") + 1])
        assert image.is_file() and pathlib.Path.cwd().samefile(image.parent / "workspace")
        root = pathlib.Path(__file__).parent
        (root / "argv").write_text(json.dumps(args))
        if (root / "cancel").exists():
            (root / "started").touch()
            time.sleep(10)
        if (root / "fail").exists():
            sys.exit(7)
        reply = {"actions": [], "spokenReply": "OK", "done": True, "needsVerification": False}
        print(json.dumps({"type": "item.completed", "item": {"type": "agent_message",
                          "text": json.dumps(reply)}}), end="\r")
        """#
        try script.write(to: mock, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mock.path)
        let provider = Codex(model: "gpt-6.3-astra", reasoningEffort: "ultra", codexPath: mock.path, usePersistentServer: false)
        let context = TurnContext(turnID: "exec", taskID: 1, taskTitle: "", userInstruction: "Help",
                                  frame: makeFrame(), recentHistory: [], memoryContext: "", previousOutcomes: [],
                                  stepIndex: 0, maxSteps: 3, displayChangedSinceLastStep: false)
        try expectEqual(try await provider.decide(context: context).spokenReply, "OK")
        func checkArgumentsAndCleanup() throws {
            let log = root.appendingPathComponent("argv")
            let args = try JSONDecoder().decode([String].self, from: Data(contentsOf: log))
            try fm.removeItem(at: log)
            for value in ["service_tier=priority", "model_reasoning_effort=ultra"] {
                try expect(zip(args, args.dropFirst()).contains { $0 == "-c" && $1 == value }, value)
            }
            guard let i = args.firstIndex(of: "-i"), i + 1 < args.count else {
                throw TestFailure(message: "Missing screenshot argument")
            }
            let turnDirectory = URL(fileURLWithPath: args[i + 1]).deletingLastPathComponent()
            try expect(!fm.fileExists(atPath: turnDirectory.path), "Leaked exec turn directory or image")
        }
        try checkArgumentsAndCleanup()

        try Data().write(to: root.appendingPathComponent("fail"))
        do {
            _ = try await provider.decide(context: context)
            throw TestFailure(message: "Expected exec failure")
        } catch ProviderError.processFailed(7, _) {}
        try checkArgumentsAndCleanup()

        try Data().write(to: root.appendingPathComponent("cancel"))
        let started = root.appendingPathComponent("started").path
        let task = Task { try await provider.decide(context: context) }
        defer { task.cancel() }
        for _ in 0..<300 {
            if fm.fileExists(atPath: started) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do {
            _ = try await task.value
            throw TestFailure(message: "Cancelled exec returned a decision")
        } catch ProviderError.cancelled {}
        try expect(fm.fileExists(atPath: started), "Cancelled before mock exec read the screenshot")
        try checkArgumentsAndCleanup()
    }

    private static func failedHandshakeRemovesWorkspace() async throws {
        let fm = FileManager.default
        let marker = fm.temporaryDirectory.appendingPathComponent("cg-failed-handshake-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: marker) }
        // Record only this child's workspace. Other app-server sessions may be running.
        let session = Server(codexPath: "/bin/sh", model: "gpt-6.3-astra",
                             overrideArguments: ["-c", #"pwd -P > "$1"; exit 0"#, "mock", marker.path])
        var failed = false
        do {
            _ = try await session.decide(promptText: "Fail handshake", imageURL: nil, timeoutSeconds: 2)
        } catch {
            failed = true
        }
        let path = try? String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .newlines)
        let leaked = path.map { fm.fileExists(atPath: $0) }
        // Measure before explicit shutdown to catch a leak even if shutdown would hide it.
        await session.shutdown()
        try expect(failed, "A process exiting before initialize must fail the handshake")
        guard let path, URL(fileURLWithPath: path).lastPathComponent.hasPrefix("cloudglide-appserver-") else {
            throw TestFailure(message: "Handshake mock never recorded a session workspace")
        }
        try expectEqual(leaked, false, "Failed handshake leaked \(path)")
    }
}
