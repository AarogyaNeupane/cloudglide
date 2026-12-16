import CTranscribe
@preconcurrency import AVFoundation
import Darwin
@preconcurrency import Dispatch
import Foundation
import os
import CloudglideCore

public struct STTResult: Sendable, Equatable {
    public let text: String
    public let latencyMs: Double
    public let engineID: String
    public let modelID: String

    public init(text: String, latencyMs: Double, engineID: String, modelID: String) {
        self.text = text
        self.latencyMs = latencyMs
        self.engineID = engineID
        self.modelID = modelID
    }
}

public protocol STTProvider: Sendable {
    var capabilities: STTCapabilities { get }
    func isAvailable() async -> Bool
    func transcribe(audioFileURL: URL, languageHint: String?) async throws -> STTResult
}

public struct LocalVoiceModelOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let shortName: String
    public let badge: String
    public let fileName: String
    public let downloadURL: URL
    public let expectedBytes: Int64
    public let sizeLabel: String
    public let expectedSHA256: String
    public let isDefault: Bool
    public let supportedLanguages: [String]

    public init(
        id: String,
        displayName: String,
        shortName: String,
        badge: String,
        fileName: String,
        downloadURL: URL,
        expectedBytes: Int64,
        sizeLabel: String,
        expectedSHA256: String,
        isDefault: Bool,
        supportedLanguages: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.badge = badge
        self.fileName = fileName
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.sizeLabel = sizeLabel
        self.expectedSHA256 = expectedSHA256
        self.isDefault = isDefault
        self.supportedLanguages = supportedLanguages
    }

    public static var modelsDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["CLOUDGLIDE_MODELS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cloudglide/Models", isDirectory: true)
    }

    public func localURL(in directory: URL = Self.modelsDirectory) -> URL {
        directory.appendingPathComponent(fileName)
    }

    public var isInstalled: Bool {
        FileManager.default.isReadableFile(atPath: localURL().path)
    }

    public static let cohere2 = LocalVoiceModelOption(
        id: "cohere-transcribe-2.0-nano",
        displayName: "Cohere Transcribe 2 Nano",
        shortName: "Cohere 2",
        badge: "Default · 14 languages",
        fileName: "cohere-transcribe-2.0-nano-Q8_0.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf")!,
        expectedBytes: 527_797_280,
        sizeLabel: "~503 MB",
        expectedSHA256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89",
        isDefault: true,
        supportedLanguages: ["en", "fr", "de", "es", "it", "pt", "nl", "pl", "el", "ar", "ja", "zh", "vi", "ko", "auto"]
    )

    public static let parakeetV3 = LocalVoiceModelOption(
        id: "parakeet-tdt-0.6b-v3",
        displayName: "NVIDIA Parakeet TDT v3",
        shortName: "Parakeet v3",
        badge: "Fastest · 25 languages",
        fileName: "parakeet-tdt-0.6b-v3-Q5_K_M.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v3-gguf/resolve/d8d8c32cb2017c57e5307767343e97870f8a7f53/parakeet-tdt-0.6b-v3-Q5_K_M.gguf")!,
        expectedBytes: 548_946_272,
        sizeLabel: "~524 MB",
        expectedSHA256: "cc722e76adc1a629fc0b2535de879d99b8160d07ad4c0215e2ca7d7ea0ae4b8f",
        isDefault: false,
        supportedLanguages: ["en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk", "sv", "da", "fi", "cs", "ro", "hu", "auto"]
    )

    public static let whisperTurbo = LocalVoiceModelOption(
        id: "whisper-large-v3-turbo",
        displayName: "Whisper Large v3 Turbo",
        shortName: "Whisper Turbo",
        badge: "99+ languages",
        fileName: "whisper-large-v3-turbo-Q5_K_M.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/whisper-large-v3-turbo-gguf/resolve/18ada752005f5fddef499256f9a458d0b37a203a/whisper-large-v3-turbo-Q5_K_M.gguf")!,
        expectedBytes: 619_628_096,
        sizeLabel: "~591 MB",
        expectedSHA256: "06fc9923c09fb3ae878ea12c34d1be3ed18fad039ab14b4b045c7b6c40af56b2",
        isDefault: false,
        supportedLanguages: ["auto", "en", "es", "fr", "de", "it", "pt", "ja", "zh", "ko", "ar", "hi", "ru"]
    )

    public static let moonshineSmall = LocalVoiceModelOption(
        id: "moonshine-streaming-small",
        displayName: "Moonshine Streaming Small",
        shortName: "Moonshine",
        badge: "Ultra-light · English",
        fileName: "moonshine-streaming-small-Q8_0.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/moonshine-streaming-small-gguf/resolve/e53f28b0cb90308390c852068b950a1aadd238b0/moonshine-streaming-small-Q8_0.gguf")!,
        expectedBytes: 198_506_848,
        sizeLabel: "~189 MB",
        expectedSHA256: "d03670f69629b649085d0f44a63d97668b4119117cc9611a4e4ad94341713dfc",
        isDefault: false,
        supportedLanguages: ["en", "auto"]
    )

    public static let catalog: [LocalVoiceModelOption] = [
        .cohere2,
        .parakeetV3,
        .whisperTurbo,
        .moonshineSmall
    ]

    public static var defaultModel: LocalVoiceModelOption { .cohere2 }

    public static func option(id: String?) -> LocalVoiceModelOption {
        guard let id else { return defaultModel }
        return catalog.first(where: { $0.id == id }) ?? defaultModel
    }
}

/// A native partial hypothesis. Render fullText for the latest hypothesis or
/// committedText + tentativeText to keep the already displayed prefix stable.
public struct STTStreamSnapshot: Sendable, Equatable {
    public let fullText: String
    public let committedText: String
    public let tentativeText: String
    public let revision: Int
    public let isFinal: Bool
    public let resultChanged: Bool
    public let inputReceivedMs: Int64
    public let audioCommittedMs: Int64
    public let bufferedMs: Int64

    public init(
        fullText: String, committedText: String, tentativeText: String, revision: Int,
        isFinal: Bool, resultChanged: Bool, inputReceivedMs: Int64, audioCommittedMs: Int64, bufferedMs: Int64
    ) {
        self.fullText = fullText
        self.committedText = committedText
        self.tentativeText = tentativeText
        self.revision = revision
        self.isFinal = isFinal
        self.resultChanged = resultChanged
        self.inputReceivedMs = inputReceivedMs
        self.audioCommittedMs = audioCommittedMs
        self.bufferedMs = bufferedMs
    }
}

private final class AbortFlag: Sendable {
    private let state = OSAllocatedUnfairLock<Bool>(initialState: false)
    func cancel() { state.withLock { $0 = true } }
    func reset() { state.withLock { $0 = false } }
    var isCancelled: Bool { state.withLock { $0 } }
}

private let abortCallback: @convention(c) (UnsafeMutableRawPointer?) -> Bool = { userData in
    guard let userData else { return false }
    return Unmanaged<AbortFlag>.fromOpaque(userData).takeUnretainedValue().isCancelled
}

private func copiedString(_ pointer: UnsafePointer<CChar>?) -> String {
    pointer.map { String(cString: $0) } ?? ""
}

public actor CohereSTTProvider: STTProvider {
    public nonisolated let modelID = "cohere-transcribe-2.0-nano"
    public nonisolated let capabilities = STTCapabilities(
        engineID: "cloudglide-local-stt", displayName: "Cohere Transcribe 2 Nano",
        isLocal: true, supportsStreamingPartials: false, supportsAutoLanguage: true,
        supportedLanguages: ["en","fr","de","es","it","pt","nl","pl","el","ar","ja","zh","vi","ko","auto"],
        notes: "In-process transcribe.cpp on Metal. Supports Cohere 2, Parakeet v3, Whisper Turbo, and Moonshine with zero cloud audio.")
    public static var defaultURL: URL {
        LocalVoiceModelOption.defaultModel.localURL()
    }
    // Keep synchronous model loading, file conversion and cleanup off Swift's cooperative pool.
    // Decode has its own queue so the actor can still service cancellations and memory pressure.
    private nonisolated let controlQueue = DispatchSerialQueue(label: "com.cloudglide.stt.control", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { controlQueue.asUnownedSerialExecutor() }
    private let computeQueue = DispatchQueue(label: "com.cloudglide.stt.compute", qos: .userInteractive)
    private var activeOption: LocalVoiceModelOption
    private var url: URL
    private var runtime: Runtime?
    private var vocabularyTerms: [String] = []
    private var userVocabularyTerms: [String] = []
    private var cleanTranscriptEnabled = false
    private var streamStartedAt: Double?
    private var streamActive: Bool { streamStartedAt != nil }
    private var activeAbortFlag: AbortFlag?
    private var lastTimings: Timings?

    private struct Timings: Sendable {
        let loadMs, melMs, encodeMs, decodeMs: Float
    }

    // Only immutable model metadata can be queried concurrently. After initialization all
    // session access is confined to computeQueue, which holds a strong reference for each call.
    private final class Runtime: @unchecked Sendable {
        let model: OpaquePointer
        let session: OpaquePointer
        let backendName, arch, variant: String
        let maxAudioMs: Int64
        let supportsStreaming, supportsCancellation, supportsVocabulary: Bool
        let supportsContextPrompt, supportsTranscriptStyle: Bool

        init(_ path: String, displayName: String) throws {
            var loadParams = transcribe_model_load_params()
            transcribe_model_load_params_init(&loadParams)
            loadParams.no_mmap = false
            loadParams.backend = transcribe_backend_available(TRANSCRIBE_BACKEND_METAL)
                ? TRANSCRIBE_BACKEND_METAL : TRANSCRIBE_BACKEND_AUTO

            var m: OpaquePointer?
            var status = transcribe_model_load_file(path, &loadParams, &m)
            if status != TRANSCRIBE_OK && loadParams.backend == TRANSCRIBE_BACKEND_METAL {
                loadParams.backend = TRANSCRIBE_BACKEND_AUTO
                status = transcribe_model_load_file(path, &loadParams, &m)
            }
            guard status == TRANSCRIBE_OK, let m else {
                throw ProviderError.invalidResponse("Could not load the local \(displayName) model (\(status.rawValue)).")
            }

            var sessionParams = transcribe_session_params()
            transcribe_session_params_init(&sessionParams)
            sessionParams.n_threads = Int32(CohereSTTProvider.optimalCPUThreadCount())
            sessionParams.kv_type = TRANSCRIBE_KV_TYPE_F16
            var s: OpaquePointer?
            guard transcribe_session_init(m, &sessionParams, &s) == TRANSCRIBE_OK, let s else {
                transcribe_model_free(m)
                throw ProviderError.invalidResponse("Could not initialize speech recognition.")
            }
            model = m
            session = s
            backendName = copiedString(transcribe_model_backend(m))
            arch = copiedString(transcribe_model_arch_string(m))
            variant = copiedString(transcribe_model_variant_string(m))
            var caps = transcribe_capabilities()
            transcribe_capabilities_init(&caps)
            let hasCapabilities = transcribe_model_get_capabilities(m, &caps) == TRANSCRIBE_OK
            supportsStreaming = hasCapabilities && caps.supports_streaming
            maxAudioMs = hasCapabilities ? caps.max_audio_ms : 0
            supportsCancellation = transcribe_model_supports(m, TRANSCRIBE_FEATURE_CANCELLATION)
            supportsVocabulary = transcribe_model_supports(m, TRANSCRIBE_FEATURE_VOCABULARY)
            supportsContextPrompt = transcribe_model_supports(m, TRANSCRIBE_FEATURE_CONTEXT_PROMPT)
            supportsTranscriptStyle = transcribe_model_supports(m, TRANSCRIBE_FEATURE_TRANSCRIPT_STYLE)
        }

        deinit {
            transcribe_session_free(session)
            transcribe_model_free(model)
        }

        func timings() -> Timings? {
            var t = transcribe_timings()
            transcribe_timings_init(&t)
            guard transcribe_get_timings(session, &t) == TRANSCRIBE_OK else { return nil }
            return Timings(loadMs: t.load_ms, melMs: t.mel_ms, encodeMs: t.encode_ms, decodeMs: t.decode_ms)
        }

        func check(_ status: transcribe_status, _ flag: AbortFlag) throws {
            if status == TRANSCRIBE_ERR_ABORTED || transcribe_was_aborted(session) || flag.isCancelled {
                throw CancellationError()
            }
            guard status == TRANSCRIBE_OK else {
                throw ProviderError.invalidResponse("Speech recognition failed (\(status.rawValue)).")
            }
        }

        func snapshot(_ update: transcribe_stream_update) throws -> STTStreamSnapshot {
            var text = transcribe_stream_text()
            transcribe_stream_text_init(&text)
            guard transcribe_stream_get_text(session, &text) == TRANSCRIBE_OK else {
                throw ProviderError.invalidResponse("Could not read the streaming transcript.")
            }
            // Preserve the exact prefix/suffix boundary, including spaces, until finalization.
            return STTStreamSnapshot(
                fullText: copiedString(text.full_text), committedText: copiedString(text.committed_text),
                tentativeText: copiedString(text.tentative_text), revision: Int(update.revision),
                isFinal: update.is_final, resultChanged: update.result_changed,
                inputReceivedMs: update.input_received_ms, audioCommittedMs: update.audio_committed_ms,
                bufferedMs: update.buffered_ms
            )
        }
    }

    private struct RunOptions: Sendable {
        let language: String?
        let vocabulary: [String]
        let prompt: String?
        let clean: Bool

        // CTranscribe copies these strings during run/begin. Keep both the UTF-8 storage
        // and its pointer table pinned together for precisely that call.
        func withParams(_ call: (inout transcribe_run_params) -> transcribe_status) -> transcribe_status {
            var params = transcribe_run_params()
            transcribe_run_params_init(&params)
            params.timestamps = TRANSCRIBE_TIMESTAMPS_NONE
            if clean { params.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN }

            var bytes = [CChar]()
            let offsets = vocabulary.map { term in
                let offset = bytes.count
                bytes.append(contentsOf: term.utf8CString)
                return offset
            }
            return (language ?? "").withCString { lang in
                (prompt ?? "").withCString { context in
                    bytes.withUnsafeBufferPointer { storage in
                        let pointers: [UnsafePointer<CChar>?] = offsets.map { storage.baseAddress?.advanced(by: $0) }
                        return pointers.withUnsafeBufferPointer { table in
                            params.language = language == nil ? nil : lang
                            params.prompt = prompt == nil ? nil : context
                            params.vocabulary = table.isEmpty ? nil : table.baseAddress
                            params.n_vocabulary = Int32(table.count)
                            return call(&params)
                        }
                    }
                }
            }
        }
    }

    private func options(for runtime: Runtime, languageHint: String?, vocabulary: [String]) -> RunOptions {
        RunOptions(
            language: languageHint == "auto" ? nil : languageHint,
            vocabulary: runtime.supportsVocabulary ? vocabulary : [],
            prompt: !runtime.supportsVocabulary && runtime.supportsContextPrompt
                ? Self.formatVocabularyPrompt(vocabulary) : nil,
            clean: cleanTranscriptEnabled && runtime.supportsTranscriptStyle
        )
    }

    public init(url: URL = defaultURL, option: LocalVoiceModelOption = .defaultModel) {
        self.activeOption = option
        self.url = url
    }

    public init(option: LocalVoiceModelOption) {
        self.init(url: option.localURL(), option: option)
    }

    public func currentModelOption() -> LocalVoiceModelOption { activeOption }

    public func setModel(_ option: LocalVoiceModelOption) {
        let nextURL = option.localURL()
        if activeOption.id != option.id || url != nextURL {
            close()
            lastTimings = nil
            activeOption = option
            url = nextURL
        }
    }

    public func setVocabularyHint(_ terms: [String]) {
        vocabularyTerms = Self.normalizeVocabularyTerms(terms)
    }

    public func setUserVocabularyTerms(_ terms: [String]) {
        userVocabularyTerms = Self.normalizeVocabularyTerms(terms)
    }

    public func effectiveVocabularyTerms() -> [String] {
        Self.normalizeVocabularyTerms(userVocabularyTerms + vocabularyTerms)
    }

    public func setCleanTranscript(_ enabled: Bool) { cleanTranscriptEnabled = enabled }

    public func currentCleanTranscriptEnabled() -> Bool { cleanTranscriptEnabled }

    public func isAvailable() async -> Bool { FileManager.default.isReadableFile(atPath: url.path) }

    private func ensureRuntime() throws -> Runtime {
        if let runtime { return runtime }
        observeMemoryPressure()
        let loaded = try Runtime(url.path, displayName: activeOption.shortName)
        runtime = loaded
        scheduleIdleUnload()
        return loaded
    }

    @discardableResult public func prepare() throws -> String {
        if runtime != nil { scheduleIdleUnload() }
        return try ensureRuntime().backendName
    }

    public func close() {
        // A running call retains its own runtime until its callback has been cleared.
        // Identity checks prevent its result from changing a replacement model's state.
        activeAbortFlag?.cancel()
        idleTask?.cancel()
        idleTask = nil
        pendingUnloadAfterCompute = false
        streamStartedAt = nil
        runtime = nil
    }

    // MARK: - FIFO admission and cancellation

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []
    private var activeComputeCount = 0

    private func enterGate(cancellable: Bool = true) async -> Bool {
        if cancellable && Task.isCancelled { return false }
        if activeComputeCount == 0 {
            activeComputeCount = 1
            idleTask?.cancel()
            idleTask = nil
            return true
        }

        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancellable && Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            if cancellable { Task { await self.cancelWaiter(id) } }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    private func leaveGate() {
        activeComputeCount = 0
        if pendingUnloadAfterCompute && !streamActive { close() }
        if waiters.isEmpty {
            scheduleIdleUnload()
        } else {
            // Transfer ownership before resuming, so new arrivals cannot jump the queue.
            activeComputeCount = 1
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func compute<T: Sendable>(
        _ loaded: Runtime, _ operation: @escaping @Sendable (Runtime, AbortFlag) throws -> T
    ) async throws -> T {
        guard runtime === loaded else { throw CancellationError() }
        // One flag per operation, never shared with the next owner of the gate.
        let flag = AbortFlag()
        activeAbortFlag = flag
        defer { activeAbortFlag = nil }
        let value: T = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                computeQueue.async {
                    let result = Result<T, Error> {
                        if flag.isCancelled { throw CancellationError() }
                        transcribe_set_abort_callback(loaded.session, abortCallback, Unmanaged.passUnretained(flag).toOpaque())
                        defer {
                            transcribe_set_abort_callback(loaded.session, nil, nil)
                            withExtendedLifetime(flag) {}
                        }
                        return try operation(loaded, flag)
                    }
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            flag.cancel()
        }
        guard runtime === loaded, !flag.isCancelled, !Task.isCancelled else { throw CancellationError() }
        return value
    }

    public func transcribe(samples: [Float], languageHint: String? = nil) async throws -> STTResult {
        let start = MonotonicClock.nowMs()
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.count <= 16_000 * 60 else {
            throw ProviderError.invalidResponse("Audio is empty or too long.")
        }
        guard await enterGate() else { throw CancellationError() }
        defer { leaveGate() }
        try Task.checkCancellation()
        let loaded = try ensureRuntime()
        let modelID = activeOption.id
        let effectiveTerms = effectiveVocabularyTerms()
        let options = options(for: loaded, languageHint: languageHint, vocabulary: effectiveTerms)
        let postVocabulary = loaded.supportsVocabulary ? [] : effectiveTerms
        if streamActive { await resetSession(loaded) }
        let (text, timings) = try await compute(loaded) { runtime, flag in
            let pcm = Self.preconditionPCM(samples)
            if flag.isCancelled { throw CancellationError() }
            let status = options.withParams { params in
                transcribe_run(runtime.session, pcm, Int32(pcm.count), &params)
            }
            try runtime.check(status, flag)
            guard let raw = transcribe_full_text(runtime.session) else {
                throw ProviderError.invalidResponse("Missing transcription result.")
            }
            let corrected = Self.postProcessTranscript(String(cString: raw), vocabulary: postVocabulary)
            return (corrected, runtime.timings())
        }
        lastTimings = timings
        return STTResult(text: text, latencyMs: MonotonicClock.nowMs() - start,
                         engineID: capabilities.engineID, modelID: modelID)
    }

    // MARK: - Native streaming

    public func supportsNativeStreaming() -> Bool {
        if let runtime {
            scheduleIdleUnload()
            return runtime.supportsStreaming
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else { return false }
        return (try? ensureRuntime().supportsStreaming) ?? false
    }

    public func beginStream(languageHint: String? = nil) async throws {
        guard await enterGate() else { throw CancellationError() }
        defer { leaveGate() }
        try Task.checkCancellation()
        let start = MonotonicClock.nowMs()
        let loaded = try ensureRuntime()
        guard loaded.supportsStreaming else {
            throw ProviderError.invalidResponse("\(activeOption.shortName) does not support native streaming.")
        }
        let options = options(for: loaded, languageHint: languageHint, vocabulary: effectiveVocabularyTerms())
        if streamActive { await resetSession(loaded) }
        do {
            try await compute(loaded) { runtime, flag in
                var stream = transcribe_stream_params()
                transcribe_stream_params_init(&stream)
                let status = options.withParams { transcribe_stream_begin(runtime.session, &$0, &stream) }
                try runtime.check(status, flag)
            }
            streamStartedAt = start
        } catch {
            await resetSession(loaded)
            throw error
        }
    }

    public func feedStream(_ samples: [Float]) async throws -> STTStreamSnapshot {
        guard await enterGate() else { throw CancellationError() }
        defer { leaveGate() }
        try Task.checkCancellation()
        guard let loaded = runtime, streamActive else {
            throw ProviderError.invalidResponse("No active speech stream.")
        }
        guard !samples.isEmpty, let count = Int32(exactly: samples.count) else {
            throw ProviderError.invalidResponse("Invalid streaming audio chunk.")
        }
        let postVocabulary = loaded.supportsVocabulary ? [] : effectiveVocabularyTerms()
        do {
            return try await compute(loaded) { runtime, flag in
                // Never trim individual chunks. That would lose pauses and move the audio cursors.
                let pcm = SpeechVADEngine.conditionForSTT(samples, sampleRate: 16_000, trimSilence: false)
                if flag.isCancelled { throw CancellationError() }
                var update = transcribe_stream_update()
                transcribe_stream_update_init(&update)
                let status = transcribe_stream_feed(runtime.session, pcm, count, &update)
                try runtime.check(status, flag)
                let rawSnapshot = try runtime.snapshot(update)
                return Self.postProcessStreamSnapshot(rawSnapshot, vocabulary: postVocabulary)
            }
        } catch {
            await resetSession(loaded)
            throw error
        }
    }

    public func finalizeStream() async throws -> STTResult {
        guard await enterGate() else { throw CancellationError() }
        defer { leaveGate() }
        try Task.checkCancellation()
        guard let loaded = runtime, let start = streamStartedAt else {
            throw ProviderError.invalidResponse("No active speech stream.")
        }
        let modelID = activeOption.id
        let postVocabulary = loaded.supportsVocabulary ? [] : effectiveVocabularyTerms()
        do {
            let (text, timings) = try await compute(loaded) { runtime, flag in
                var update = transcribe_stream_update()
                transcribe_stream_update_init(&update)
                let status = transcribe_stream_finalize(runtime.session, &update)
                try runtime.check(status, flag)
                let snapshot = try runtime.snapshot(update)
                let corrected = Self.postProcessTranscript(snapshot.fullText, vocabulary: postVocabulary)
                return (corrected, runtime.timings())
            }
            streamStartedAt = nil
            lastTimings = timings
            return STTResult(text: text, latencyMs: MonotonicClock.nowMs() - start,
                             engineID: capabilities.engineID, modelID: modelID)
        } catch {
            await resetSession(loaded)
            throw error
        }
    }

    public func resetStream() async {
        guard await enterGate(cancellable: false) else { return }
        defer { leaveGate() }
        if let runtime { await resetSession(runtime) }
    }

    // Cleanup must run even when the calling task has already been cancelled.
    private func resetSession(_ loaded: Runtime) async {
        await withCheckedContinuation { continuation in
            computeQueue.async {
                transcribe_stream_reset(loaded.session)
                continuation.resume()
            }
        }
        if runtime === loaded { streamStartedAt = nil }
    }

    // MARK: - Memory pressure and diagnostics

    private final class PressureMonitor {
        private let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: DispatchQueue.global(qos: .utility)
        )

        init(handler: @escaping @Sendable (Bool) -> Void) {
            source.setEventHandler { [weak self] in
                guard let self else { return }
                handler(source.data.contains(.critical))
            }
            source.resume()
        }

        deinit { source.cancel() }
    }

    private var pressureMonitor: PressureMonitor?
    private var pendingUnloadAfterCompute = false
    private var idleUnloadTimeoutSeconds: TimeInterval? = TimeInterval(CohereSTTProvider.recommendedIdleUnloadSeconds())
    private var idleTask: Task<Void, Never>?

    private func observeMemoryPressure() {
        guard pressureMonitor == nil else { return }
        pressureMonitor = PressureMonitor { [weak self] critical in
            Task { await self?.handlePressure(critical: critical) }
        }
    }

    private func handlePressure(critical: Bool) {
        guard runtime != nil else { return }
        if activeComputeCount == 0 && !streamActive {
            close()
        } else if critical {
            pendingUnloadAfterCompute = true
        }
    }

    /// Pass nil or a nonpositive value to disable idle unloading. Memory pressure still applies.
    public func setIdleUnloadTimeout(_ seconds: TimeInterval?) {
        idleUnloadTimeoutSeconds = seconds
        scheduleIdleUnload()
    }

    private func scheduleIdleUnload() {
        idleTask?.cancel()
        idleTask = nil
        guard runtime != nil, !streamActive, activeComputeCount == 0,
              let seconds = idleUnloadTimeoutSeconds, seconds.isFinite, seconds > 0 else { return }
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            await self?.idleTimeoutElapsed()
        }
    }

    private func idleTimeoutElapsed() {
        // A newer call may have replaced this timer while it waited to re-enter the actor.
        if !Task.isCancelled { releaseIdleMemory() }
    }

    deinit { idleTask?.cancel() }

    @discardableResult public func releaseIdleMemory() -> Bool {
        guard runtime != nil, activeComputeCount == 0, !streamActive else { return false }
        close()
        return true
    }

    public func isModelLoaded() -> Bool { runtime != nil }

    private func deviceInfo(_ device: OpaquePointer?) -> transcribe_device_info? {
        guard let device else { return nil }
        var info = transcribe_device_info()
        transcribe_device_info_init(&info)
        return transcribe_device_get_info(device, &info) == TRANSCRIBE_OK ? info : nil
    }

    public func runtimeDiagnostics() -> String {
        let pCores = Self.performanceCoreCount()
        let threads = Self.optimalCPUThreadCount(
            performanceCoreCount: pCores, activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
        )
        let pCoreSummary = pCores.map { " (\($0) P-cores)" } ?? ""
        let idlePolicySummary: String
        if let seconds = idleUnloadTimeoutSeconds, seconds.isFinite, seconds > 0 {
            idlePolicySummary = String(format: "%.0fs", seconds.rounded())
        } else {
            idlePolicySummary = "disabled"
        }
        var lines = [
            "\(activeOption.displayName) (\(activeOption.id)) · \(runtime == nil ? "unloaded" : "loaded")",
            "Backend: \(runtime?.backendName ?? "inactive") · Metal available: \(transcribe_backend_available(TRANSCRIBE_BACKEND_METAL))",
            "KV cache: F16 · CPU threads: \(threads)\(pCoreSummary) · Idle unload: \(idlePolicySummary)"
        ]
        let current = runtime.flatMap { deviceInfo(transcribe_model_device($0.model)) }
        let needsScan = current == nil || current?.memory_total == 0 || copiedString(current?.description).isEmpty
        let devices = needsScan ? (0..<transcribe_device_count()).compactMap { deviceInfo(transcribe_device_get($0)) } : []
        let metal = devices.first { copiedString($0.kind) == "metal" }
        if let info = current ?? metal ?? devices.first {
            let kind = copiedString(info.kind)
            let description = copiedString(info.description)
            let name = [copiedString(info.name), description].filter { !$0.isEmpty }.joined(separator: " · ")
            lines.append("Device: \(name) · kind=\(kind)")
            let label = kind == "metal" ? "Unified memory working set" : "Device memory"
            // A zero field means this backend does not report it. CPU RAM and the Metal
            // working-set budget measure different things and must stay separately labelled.
            func bytes(_ n: UInt64) -> String { n == 0 ? "unreported" : "\(n) bytes" }
            lines.append("\(label): memory_free=\(bytes(info.memory_free)) / memory_total=\(bytes(info.memory_total))")
            if kind == "metal", description.isEmpty || info.memory_total == 0,
               let cpu = devices.first(where: { copiedString($0.kind) == "cpu" }) {
                lines.append("CPU: \(copiedString(cpu.description)) · system memory: \(bytes(cpu.memory_total))")
            }
        } else {
            lines.append("Device: unavailable")
        }
        if let r = runtime {
            lines.append("Architecture: \(r.arch) · variant: \(r.variant) · maxAudioMs=\(r.maxAudioMs)")
            lines.append("Streaming=\(r.supportsStreaming) · cancellation=\(r.supportsCancellation) · vocabulary=\(r.supportsVocabulary) · contextPrompt=\(r.supportsContextPrompt) · transcriptStyle=\(r.supportsTranscriptStyle)")
        }
        if let t = lastTimings {
            lines.append("Last timings: loadMs=\(t.loadMs) · melMs=\(t.melMs) · encodeMs=\(t.encodeMs) · decodeMs=\(t.decodeMs)")
        }
        return lines.joined(separator: "\n")
    }

    public func transcribe(audioFileURL: URL, languageHint: String?) async throws -> STTResult {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: audioFileURL)
        let format = file.processingFormat
        guard file.length > 0, file.length <= Int64(format.sampleRate * 60),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(file.length) * 16000 / format.sampleRate + 128))
        else { throw ProviderError.invalidResponse("Unsupported audio format.") }
        try file.read(into: input)
        try Task.checkCancellation()
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        if let error { throw error }
        let pcm = Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        return try await transcribe(samples: pcm, languageHint: languageHint)
    }
}

// MARK: - Hardware defaults

extension CohereSTTProvider {
    public static func performanceCoreCount() -> Int? {
        var count: Int32 = 0
        var size = MemoryLayout.size(ofValue: count)
        guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else { return nil }
        return Int(count)
    }

    public static func optimalCPUThreadCount(performanceCoreCount: Int?, activeProcessorCount: Int) -> Int {
        if let performanceCoreCount, performanceCoreCount > 0 {
            return min(8, max(2, performanceCoreCount))
        }
        return min(8, max(2, activeProcessorCount / 2))
    }

    public static func optimalCPUThreadCount() -> Int {
        optimalCPUThreadCount(
            performanceCoreCount: performanceCoreCount(),
            activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
        )
    }

    public static func optimalCPUThreadCount(activeProcessorCount: Int) -> Int {
        optimalCPUThreadCount(performanceCoreCount: nil, activeProcessorCount: activeProcessorCount)
    }

    public static func recommendedIdleUnloadSeconds(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> UInt64 {
        let threshold24GiB: UInt64 = 24 * 1_073_741_824
        return physicalMemoryBytes >= threshold24GiB ? 1_800 : 600
    }
}

// MARK: - Audio conditioning and transcript cleanup

extension CohereSTTProvider {
    public static func preconditionPCM(_ samples: [Float], sampleRate: Int = 16_000) -> [Float] {
        SpeechVADEngine.conditionForSTT(samples, sampleRate: sampleRate, trimSilence: true)
    }

    private static let controlTokenRegex = try! NSRegularExpression(pattern: #"<\|[\s\S]*?\|>"#)
    private static let nonSpeechInnerPattern =
        #"(?:blank[ _-]+audio|silence|no[ _-]+speech|inaudible(?:[ _-]+speech)?|speaking[ _-]+(?:in[ _-]+)?foreign[ _-]+language|foreign[ _-]+language|(?:background|soft|upbeat)[ _-]+music|music(?:[ _-]+playing)?|applause|clapping|cheering|laughter|laughing|noise|(?:background|ambient|static)[ _-]+noise|sound|audio|unintelligible|indistinct(?:[ _-]+chatter)?|crosstalk|static|muffled|cough|coughing|sigh|sighing|breath|breathing|humming|typing|clicking)"#
    private static let nonSpeechTagPattern =
        #"(?:\[\s*"# + nonSpeechInnerPattern + #"\.?\s*\]|\(\s*"# + nonSpeechInnerPattern + #"\.?\s*\))"#
    private static let nonSpeechTagRegex = try! NSRegularExpression(
        pattern: #"(?i)"# + nonSpeechTagPattern + #"|[♪♫]"#
    )
    private static let trailingHallucinationPhrase =
        #"(?:thank you for watching|thanks for watching|please subscribe|thanks for listening|thank you for listening)"#
    private static let trailingTaggedHallucinationRegex = try! NSRegularExpression(
        pattern: #"(?i)\s*(?:(?:<\|[^|]*\|>|"# + nonSpeechTagPattern + #"|\.{2,}|…)\s*)+"#
            + trailingHallucinationPhrase
            + #"(?:\s*(?:[.!]|<\|[^|]*\|>|"# + nonSpeechTagPattern + #"))*\s*$"#
    )
    private static let trailingSentenceHallucinationRegex = try! NSRegularExpression(
        pattern: #"(?i)(?<=[.!?])\s+"# + trailingHallucinationPhrase + #"[.!]*$"#
    )

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func stripControlTokens(_ text: String) -> String {
        guard text.utf8.contains(UInt8(ascii: "<")) else { return text }
        return replacing(controlTokenRegex, in: text, with: " ")
    }

    private static let trimCharacterSet = CharacterSet.punctuationCharacters.union(.whitespaces)

    private static func containsASCIICaseInsensitive(_ text: String, _ needleLowerASCII: StaticString) -> Bool {
        let haystack = text.utf8
        let needleLen = needleLowerASCII.utf8CodeUnitCount
        guard haystack.count >= needleLen, needleLen > 0 else { return false }
        return needleLowerASCII.withUTF8Buffer { needle in
            let first = needle[0]
            let firstUpper = first &- 32
            var i = haystack.startIndex
            let limit = haystack.index(haystack.endIndex, offsetBy: -(needleLen - 1))
            while i < limit {
                let b = haystack[i]
                if b == first || b == firstUpper {
                    var j = 1
                    var h = haystack.index(after: i)
                    var matched = true
                    while j < needleLen {
                        let hb = haystack[h]
                        let lowered = (hb >= 65 && hb <= 90) ? (hb | 0x20) : hb
                        if lowered != needle[j] {
                            matched = false
                            break
                        }
                        j += 1
                        h = haystack.index(after: h)
                    }
                    if matched { return true }
                }
                i = haystack.index(after: i)
            }
            return false
        }
    }

    private static func containsTrailingHallucinationKeyword(_ text: String) -> Bool {
        containsASCIICaseInsensitive(text, "watching")
            || containsASCIICaseInsensitive(text, "subscribe")
            || containsASCIICaseInsensitive(text, "listening")
    }

    private static func mayContainNonSpeechTag(_ text: String) -> Bool {
        for byte in text.utf8 {
            if byte == UInt8(ascii: "[") || byte == UInt8(ascii: "(") || byte == 0xE2 {
                return true
            }
        }
        return false
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func parseCustomVocabulary(_ raw: String, maxTerms: Int = 24) -> [String] {
        let terms = raw.split { $0 == "," || $0 == ";" || $0.isNewline }
        return normalizeVocabularyTerms(terms.map(String.init), maxTerms: maxTerms)
    }

    public static func normalizeVocabularyTerms(_ terms: [String], maxTerms: Int = 24) -> [String] {
        guard maxTerms > 0 else { return [] }
        var seen: Set<String> = []
        var result: [String] = []
        for term in terms {
            // Unmatched delimiters in different terms must not become a token when joined.
            let clean = collapseWhitespace(stripControlTokens(term)
                .replacingOccurrences(of: "<|", with: " ")
                .replacingOccurrences(of: "|>", with: " ")
                .replacingOccurrences(of: "\0", with: " "))
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            result.append(clean)
            if result.count == maxTerms { break }
        }
        return result
    }

    public static func formatVocabularyPrompt(
        _ terms: [String], maxTerms: Int = 24, maxCharacters: Int = 240
    ) -> String? {
        guard maxCharacters > 0 else { return nil }
        var prompt = ""
        for term in normalizeVocabularyTerms(terms, maxTerms: maxTerms) {
            if prompt.isEmpty {
                prompt = String(term.prefix(maxCharacters)).trimmingCharacters(in: .whitespaces)
            } else if prompt.count + 2 + term.count <= maxCharacters {
                prompt += ", " + term
            } else {
                break
            }
        }
        return prompt.isEmpty ? nil : prompt
    }

    public static func filterHallucinations(_ text: String) -> String {
        let hasTrailingKeyword = containsTrailingHallucinationKeyword(text)
        var working = text
        if hasTrailingKeyword {
            working = replacing(trailingTaggedHallucinationRegex, in: working, with: "")
        }
        let noControls = stripControlTokens(working)
        let noTags = mayContainNonSpeechTag(noControls)
            ? replacing(nonSpeechTagRegex, in: noControls, with: " ")
            : noControls
        var clean = collapseWhitespace(noTags)
        if hasTrailingKeyword && !clean.isEmpty {
            clean = replacing(trailingSentenceHallucinationRegex, in: clean, with: "")
        }
        guard clean.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }

        let normalized = clean.lowercased().trimmingCharacters(in: trimCharacterSet)
        switch normalized {
        case "thank you for watching", "thanks for watching", "please subscribe", "subscribe",
             "amara.org", "thank you for listening", "thanks for listening":
            return ""
        default:
            break
        }
        if ["subtitles by ", "captions by ", "transcribed by "].contains(where: normalized.hasPrefix) {
            return ""
        }

        // Only discard phantom loops that account for the entire utterance, while preserving
        // legitimate two-repeat commands such as "scroll down scroll down" or "zoom in zoom in".
        let words = normalized.split { !$0.isLetter && !$0.isNumber }
        if words.count >= 5, words.allSatisfy({ $0 == words[0] }) { return "" }
        if words.count >= 6, words.indices.allSatisfy({ words[$0] == words[$0 % 2] }) { return "" }
        if words.count >= 9, words.indices.allSatisfy({ words[$0] == words[$0 % 3] }) { return "" }
        return clean
    }

    private static func postProcessTranscript(_ text: String, vocabulary: [String]) -> String {
        let filtered = filterHallucinations(text)
        return vocabulary.isEmpty ? filtered : correctVocabularyTerms(filtered, vocabulary: vocabulary)
    }

    public static func postProcessStreamSnapshot(
        _ snapshot: STTStreamSnapshot, vocabulary: [String] = []
    ) -> STTStreamSnapshot {
        let filtered = filterHallucinations(snapshot.fullText)
        var committedCount: Int
        if filtered == snapshot.fullText && filtered == snapshot.committedText + snapshot.tentativeText {
            if vocabulary.isEmpty { return snapshot }
            committedCount = snapshot.committedText.count
        } else {
            // Filtering collapses whitespace and can remove a tag straddling the split.
            var prefix = filterHallucinations(snapshot.committedText)
            if snapshot.committedText.last?.isWhitespace == true { prefix.append(" ") }
            committedCount = 0
            for (a, b) in zip(filtered, prefix) {
                guard a == b else { break }
                committedCount += 1
            }
        }

        // Correct once in context. A replacement that uses any tentative words
        // must remain entirely tentative, even if its prefix was also a fuzzy match.
        let split = filtered.prefix(committedCount).endIndex
        let full = correctVocabularyTerms(filtered, vocabulary: vocabulary) { range, replacement in
            guard range.lowerBound < split else { return }
            committedCount -= filtered[range.lowerBound..<min(range.upperBound, split)].count
            if range.upperBound <= split { committedCount += replacement.count }
        }
        let boundary = full.prefix(max(0, committedCount)).endIndex
        return STTStreamSnapshot(
            fullText: full, committedText: String(full[..<boundary]), tentativeText: String(full[boundary...]),
            revision: snapshot.revision, isFinal: snapshot.isFinal, resultChanged: snapshot.resultChanged,
            inputReceivedMs: snapshot.inputReceivedMs, audioCommittedMs: snapshot.audioCommittedMs,
            bufferedMs: snapshot.bufferedMs
        )
    }

    // MARK: - Context-aware vocabulary correction

    private struct NormalizedVocabularyEntry {
        let original: String
        let collapsed: [UInt32]
    }

    private struct TranscriptToken {
        let range: Range<String.Index>
        let lower: String
        let scalars: [UInt32]
        let joinedByWhitespaceOnly: Bool
    }

    private static let singleWordCommandVerbs: Set<String> = [
        "open", "launch", "focus", "close", "quit", "abre", "cierra"
    ]

    private static let leadingGlueWords: Set<String> = [
        "a", "an", "the", "to", "in", "on", "at", "of", "by", "my", "no", "or", "and",
        "el", "la", "los", "las", "un", "una", "de", "en", "al", "su", "mi", "tu", "y", "o"
    ]

    private static let trailingGlueWords: Set<String> = [
        "and", "or", "to", "in", "on", "at", "of", "by", "for", "with", "the",
        "now", "then", "please", "de", "en", "el", "la", "con", "por", "para"
    ]

    // Common desktop/dictionary words that must never be fuzzy-mutated into a different app name.
    private static let protectedCommonWords: Set<String> = [
        "about", "above", "account", "after", "again", "ahead", "always", "another", "apple",
        "archive", "article", "audio", "below", "black", "block", "border", "branch", "browser",
        "button", "camera", "channel", "chart", "check", "click", "client", "clock", "close",
        "cloud", "command", "comment", "commit", "company", "contact", "content", "current",
        "default", "desktop", "details", "dialog", "dinner", "display", "document", "documents",
        "draft", "drawer", "element", "email", "evening", "every", "example", "feature", "file",
        "files", "first", "focus", "folder", "folders", "footer", "front", "gallery", "general",
        "ghost", "glide", "header", "hello", "history", "image", "inbox", "invoice", "journal",
        "letter", "library", "light", "links", "meeting", "message", "modal", "monitor", "morning",
        "music", "network", "never", "night", "notes", "nothing", "other", "package", "pages",
        "panel", "payment", "photo", "picture", "please", "podcast", "popup", "power", "printer",
        "private", "problem", "process", "product", "profile", "program", "project", "receipt",
        "records", "report", "request", "results", "reviews", "right", "running", "sandbox",
        "scale", "scanner", "scope", "score", "screen", "search", "second", "section", "server",
        "service", "session", "setting", "settings", "shape", "share", "sheet", "shell", "shift",
        "short", "sidebar", "sleep", "slide", "small", "smart", "snippet", "sorry", "sound",
        "south", "space", "speak", "speaker", "specify", "speed", "split", "sport", "stack",
        "staff", "stage", "stand", "start", "state", "station", "steam", "steel", "steps",
        "still", "stock", "stone", "storage", "store", "story", "stream", "strip", "style",
        "subject", "suite", "summary", "super", "support", "surface", "table", "tasks", "teacher",
        "terms", "thanks", "theater", "theme", "there", "thing", "think", "third", "thread",
        "three", "tickets", "title", "today", "tonight", "toolbar", "tools", "topic", "total",
        "touch", "track", "tracker", "trade", "traffic", "trailer", "train", "trash", "treat",
        "trend", "trial", "trust", "truth", "turns", "types", "under", "union", "units",
        "until", "upper", "usage", "users", "using", "usual", "valid", "value", "version",
        "video", "views", "visit", "voice", "watch", "water", "weather", "website", "weeks",
        "welcome", "where", "which", "while", "white", "whole", "whose", "width", "window",
        "windows", "woman", "words", "working", "works", "world", "worry", "worse", "worst",
        "worth", "would", "write", "writing", "wrong", "wrote", "years", "young", "yours",
        "archivo", "carpeta", "comando", "correos", "cuentas", "documento", "enlaces", "escuela",
        "fotos", "historia", "mensaje", "musica", "paginas", "pantalla", "proyecto", "sistema",
        "trabajo", "ventana", "videos"
    ]

    private static func foldAlphanumeric(_ text: Substring) -> (lower: String, scalars: [UInt32]) {
        var isASCII = true
        for byte in text.utf8 where byte >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            var lowerBytes: [UInt8] = []
            var scalars: [UInt32] = []
            lowerBytes.reserveCapacity(text.utf8.count)
            scalars.reserveCapacity(text.utf8.count)
            for byte in text.utf8 {
                if byte >= 65 && byte <= 90 {
                    let lowered = byte | 0x20
                    lowerBytes.append(lowered)
                    scalars.append(UInt32(lowered))
                } else if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                    lowerBytes.append(byte)
                    scalars.append(UInt32(byte))
                }
            }
            return (String(decoding: lowerBytes, as: UTF8.self), scalars)
        }
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var scalars: [UInt32] = []
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars where scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
            scalars.append(scalar.value)
        }
        return (folded, scalars)
    }

    private static func tokenizeTranscript(_ text: String) -> [TranscriptToken] {
        var tokens: [TranscriptToken] = []
        var idx = text.startIndex
        var previousEnd: String.Index?
        while idx < text.endIndex {
            while idx < text.endIndex, !(text[idx].isLetter || text[idx].isNumber) {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let tokenStart = idx
            let joinedByWhitespaceOnly: Bool
            if let prev = previousEnd {
                var wsOnly = prev < tokenStart
                var scan = prev
                while scan < tokenStart {
                    let ch = text[scan]
                    if !ch.isWhitespace || ch.isNewline {
                        wsOnly = false
                        break
                    }
                    scan = text.index(after: scan)
                }
                joinedByWhitespaceOnly = wsOnly
            } else {
                joinedByWhitespaceOnly = false
            }
            while idx < text.endIndex, (text[idx].isLetter || text[idx].isNumber) {
                idx = text.index(after: idx)
            }
            let slice = text[tokenStart..<idx]
            let folded = foldAlphanumeric(slice)
            tokens.append(TranscriptToken(
                range: tokenStart..<idx,
                lower: folded.lower,
                scalars: folded.scalars,
                joinedByWhitespaceOnly: joinedByWhitespaceOnly
            ))
            previousEnd = idx
        }
        return tokens
    }

    /// Banded early-exit Levenshtein distance capped at `maxDistance + 1`.
    private static func boundedLevenshtein(_ a: [UInt32], _ b: [UInt32], maxDistance: Int) -> Int {
        let n = a.count
        let m = b.count
        let inf = maxDistance + 1
        if abs(n - m) > maxDistance { return inf }
        if n == 0 { return m }
        if m == 0 { return n }
        if a == b { return 0 }
        if maxDistance == 0 { return inf }
        if n < m { return boundedLevenshtein(b, a, maxDistance: maxDistance) }

        return withUnsafeTemporaryAllocation(of: Int.self, capacity: (m + 1) * 2) { buf in
            var prev = buf.baseAddress!
            var curr = buf.baseAddress! + (m + 1)
            for j in 0...m {
                prev[j] = j
                curr[j] = inf
            }
            for i in 1...n {
                let ai = a[i - 1]
                let jStart = max(1, i - maxDistance)
                let jEnd = min(m, i + maxDistance)
                curr[0] = i
                if jStart > 1 { curr[jStart - 1] = inf }
                var rowMin = inf
                for j in jStart...jEnd {
                    let cost = ai == b[j - 1] ? 0 : 1
                    let val = min(prev[j] + 1, min(curr[j - 1] + 1, prev[j - 1] + cost))
                    curr[j] = val
                    if val < rowMin { rowMin = val }
                }
                if jEnd < m { curr[jEnd + 1] = inf }
                if rowMin > maxDistance { return inf }
                swap(&prev, &curr)
            }
            return min(prev[m], inf)
        }
    }

    private static func commandVerbTargetStart(in tokens: [TranscriptToken], at index: Int) -> Int? {
        let word = tokens[index].lower
        if index + 1 < tokens.count, tokens[index + 1].joinedByWhitespaceOnly {
            let next = tokens[index + 1].lower
            if (word == "switch" && next == "to")
                || (word == "go" && next == "to")
                || (word == "cambia" && next == "a")
                || (word == "ve" && next == "a") {
                return index + 2
            }
        }
        if singleWordCommandVerbs.contains(word) {
            return index + 1
        }
        return nil
    }

    /// Context-aware, ultra-conservative vocabulary correction for models without native
    /// `TRANSCRIBE_FEATURE_VOCABULARY` support.
    /// Only rewrites app/target phrases immediately following explicit launch/focus/close
    /// command verbs, strictly rejects ambiguous matches (tied or within 1 edit), and never
    /// mutates unrelated or common dictionary phrases.
    public static func correctVocabularyTerms(_ text: String, vocabulary: [String]) -> String {
        correctVocabularyTerms(text, vocabulary: vocabulary) { _, _ in }
    }

    private static func correctVocabularyTerms(
        _ text: String, vocabulary: [String], onReplacement: (Range<String.Index>, String) -> Void
    ) -> String {
        guard !text.isEmpty, !vocabulary.isEmpty else { return text }

        let tokens = tokenizeTranscript(text)
        guard tokens.count >= 2 else { return text }

        // Fast-path exit when no launch/focus/close command verb is present (avoids normalizing vocabulary).
        var hasCommandVerb = false
        for i in 0..<(tokens.count - 1) {
            if let targetStart = commandVerbTargetStart(in: tokens, at: i),
               targetStart < tokens.count,
               tokens[targetStart].joinedByWhitespaceOnly {
                hasCommandVerb = true
                break
            }
        }
        guard hasCommandVerb else { return text }

        let cleanedVocab = normalizeVocabularyTerms(vocabulary, maxTerms: vocabulary.count)
        guard !cleanedVocab.isEmpty else { return text }

        var entries: [NormalizedVocabularyEntry] = []
        entries.reserveCapacity(cleanedVocab.count)
        for term in cleanedVocab {
            let folded = foldAlphanumeric(term[...])
            guard folded.scalars.count >= 2 else { continue }
            entries.append(NormalizedVocabularyEntry(original: term, collapsed: folded.scalars))
        }
        guard !entries.isEmpty else { return text }

        var replacements: [(range: Range<String.Index>, replacement: String)] = []
        var candScalars: [UInt32] = []
        candScalars.reserveCapacity(48)

        var i = 0
        while i < tokens.count - 1 {
            guard let targetStart = commandVerbTargetStart(in: tokens, at: i),
                  targetStart < tokens.count,
                  tokens[targetStart].joinedByWhitespaceOnly else {
                i += 1
                continue
            }

            let maxSpan = min(4, tokens.count - targetStart)
            var chosen: (spanLen: Int, dist: Int, replacement: String)?
            candScalars.removeAll(keepingCapacity: true)

            for spanLen in 1...maxSpan {
                let tokenIdx = targetStart + spanLen - 1
                if spanLen > 1 && !tokens[tokenIdx].joinedByWhitespaceOnly {
                    break
                }
                candScalars.append(contentsOf: tokens[tokenIdx].scalars)
                guard candScalars.count >= 2 else { continue }

                let firstWord = tokens[targetStart].lower
                let lastWord = tokens[tokenIdx].lower
                let fuzzyAllowed: Bool
                if spanLen == 1 {
                    fuzzyAllowed = !protectedCommonWords.contains(firstWord)
                } else {
                    fuzzyAllowed = !leadingGlueWords.contains(firstWord) && !trailingGlueWords.contains(lastWord)
                }

                var bestEntry: NormalizedVocabularyEntry?
                var bestDist = Int.max
                var bestMaxAllowed = 0
                var secondBestDist = Int.max

                for entry in entries {
                    let vocabLen = entry.collapsed.count
                    let candLen = candScalars.count
                    let maxAllowed: Int
                    if vocabLen >= 7 && candLen >= 6 {
                        maxAllowed = 2
                    } else if vocabLen >= 5 && candLen >= 5 {
                        maxAllowed = 1
                    } else {
                        maxAllowed = 0
                    }

                    // Compute up to 3 edits so runner-up terms within +1 edit of a distance-2
                    // match are always detected and rejected as ambiguous.
                    let dist = boundedLevenshtein(candScalars, entry.collapsed, maxDistance: 3)
                    if dist < bestDist {
                        secondBestDist = bestDist
                        bestDist = dist
                        bestEntry = entry
                        bestMaxAllowed = maxAllowed
                    } else if dist < secondBestDist {
                        secondBestDist = dist
                    }
                }

                guard let matched = bestEntry, bestDist <= bestMaxAllowed else { continue }
                if bestDist == 0 {
                    guard secondBestDist > 0 else { continue }
                } else {
                    guard fuzzyAllowed, secondBestDist >= bestDist + 2 else { continue }
                }

                if let existing = chosen {
                    // Prefer strictly lower edit distance; only extend span on tie for exact matches
                    // so fuzzy matches never swallow trailing tokens like Spanish "y".
                    if bestDist < existing.dist || (bestDist == 0 && existing.dist == 0 && spanLen > existing.spanLen) {
                        chosen = (spanLen, bestDist, matched.original)
                    }
                } else {
                    chosen = (spanLen, bestDist, matched.original)
                }
            }

            if let match = chosen {
                let replaceRange = tokens[targetStart].range.lowerBound..<tokens[targetStart + match.spanLen - 1].range.upperBound
                if text[replaceRange] != match.replacement {
                    replacements.append((replaceRange, match.replacement))
                }
                i = targetStart + match.spanLen
            } else {
                i = targetStart
            }
        }

        guard !replacements.isEmpty else { return text }

        var output = ""
        output.reserveCapacity(text.count + 16)
        var cursor = text.startIndex
        for item in replacements {
            onReplacement(item.range, item.replacement)
            output.append(contentsOf: text[cursor..<item.range.lowerBound])
            output.append(item.replacement)
            cursor = item.range.upperBound
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return output
    }
}

/// Discovers and instantiates available ModelProviders without assuming subscriptions include paid APIs.
public enum ProviderRegistry {
    public static let codexReasoningEffortKey = "codexReasoningEffort"

    public static func normalizedCodexReasoningEffort(_ raw: String?) -> String {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch value {
        case "low", "medium", "high", "ultra": return value
        default: return "low"
        }
    }

    public static func resolvedCodexReasoningEffort(
        _ reasoningEffort: String?, userDefaults: UserDefaults = .standard
    ) -> String {
        normalizedCodexReasoningEffort(reasoningEffort ?? userDefaults.string(forKey: codexReasoningEffortKey))
    }

    public static func makeDirectAPIProvider(
        _ api: DirectAPI,
        model: String? = nil,
        loadKeychain: (String) -> String? = { APIKeyKeychainStore.load(account: $0) },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeoutSeconds: Double = 40,
        transport: DirectAPITransport? = nil
    ) -> any ModelProvider {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (trimmed?.isEmpty == false) ? trimmed! : api.defaultModel
        let key = api.resolveSavedKey(loadKeychain: loadKeychain, environment: environment)
        switch api {
        case .openRouter:
            return OpenRouterProvider(
                model: resolvedModel,
                apiKey: key,
                timeoutSeconds: timeoutSeconds,
                transport: transport
            )
        case .anthropic:
            return AnthropicProvider(
                model: resolvedModel,
                apiKey: key,
                timeoutSeconds: timeoutSeconds,
                transport: transport
            )
        case .gemini:
            return GeminiProvider(
                apiKey: key,
                model: resolvedModel,
                timeoutSeconds: timeoutSeconds,
                transport: transport
            )
        }
    }

    public static func makeProvider(
        id: String,
        model: String? = nil,
        customACPCommand: String = "",
        customACPName: String = "ACP Agent",
        reasoningEffort: String? = nil
    ) -> any ModelProvider {
        let nonEmptyModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (nonEmptyModel?.isEmpty == false) ? nonEmptyModel : nil
        if let direct = DirectAPI(rawValue: id) {
            return makeDirectAPIProvider(direct, model: resolvedModel)
        }
        switch id {
        case "codex-subscription":
            let resolvedEffort = resolvedCodexReasoningEffort(reasoningEffort)
            return CodexSubscriptionProvider(model: resolvedModel ?? "gpt-6.2-sol", reasoningEffort: resolvedEffort)
        case "claude-subscription":
            return ClaudeSubscriptionProvider(model: resolvedModel ?? "sonnet")
        case "acp-opencode":
            return ACPProvider.openCode(model: resolvedModel ?? "opencode/nemotron-3.5-super-vl-free")
        case "acp-antigravity":
            return ACPProvider.antigravity(model: resolvedModel ?? "gemini-4-neon-low")
        case "acp-cursor":
            return ACPProvider.cursor(model: resolvedModel ?? "default")
        case "acp-devin":
            return ACPProvider.devin(model: resolvedModel ?? "default")
        case OpenCodeGoProvider.id:
            return OpenCodeGoProvider(model: resolvedModel ?? OpenCodeGoProvider.defaultModel)
        case "openai-api":
            return OpenAICompatibleProvider(
                providerID: "openai-api",
                displayName: "OpenAI API",
                baseURL: URL(string: "https://api.openai.com/v1")!,
                apiKey: APIKeyKeychainStore.resolveOpenAIKey(),
                model: resolvedModel ?? "gpt-4.1",
                isLocal: false
            )
        case "acp-custom":
            let parts = customACPCommand.split(separator: " ").map(String.init)
            return ACPProvider(
                agentID: "custom",
                displayName: customACPName.isEmpty ? "ACP Agent" : customACPName,
                commandPath: parts.first ?? "/usr/bin/env",
                commandArgs: Array(parts.dropFirst()),
                modelID: resolvedModel ?? "default"
            )
        default:
            return OpenAICompatibleProvider(model: resolvedModel ?? "gpt-4o")
        }
    }

    public static func defaultProviders(reasoningEffort: String? = nil) -> [any ModelProvider] {
        let resolvedEffort = resolvedCodexReasoningEffort(reasoningEffort)
        var list: [any ModelProvider] = [
            CodexSubscriptionProvider(model: "gpt-6.2-sol", reasoningEffort: resolvedEffort),
            ClaudeSubscriptionProvider(model: "sonnet"),
            ACPProvider.openCode(model: "opencode/nemotron-3.5-super-vl-free"),
            ACPProvider.antigravity(model: "gemini-4-neon-low"),
            ACPProvider.cursor(model: "default"),
            ACPProvider.devin(model: "default"),
            OpenCodeGoProvider(),
            makeDirectAPIProvider(.openRouter),
            makeDirectAPIProvider(.anthropic)
        ]

        let env = ProcessInfo.processInfo.environment
        if let customBase = env["CLOUDGLIDE_OPENAI_BASE_URL"], let url = URL(string: customBase) {
            list.append(OpenAICompatibleProvider(
                providerID: "local-openai-compatible",
                displayName: "Local OpenAI-Compatible",
                baseURL: url,
                apiKey: env["OPENAI_API_KEY"],
                model: env["CLOUDGLIDE_MODEL"] ?? "llava",
                isLocal: true
            ))
        } else {
            list.append(OpenAICompatibleProvider(
                providerID: "openai-api",
                displayName: "OpenAI API",
                baseURL: URL(string: "https://api.openai.com/v1")!,
                apiKey: APIKeyKeychainStore.resolveOpenAIKey(),
                model: env["CLOUDGLIDE_OPENAI_MODEL"] ?? "gpt-4.1",
                isLocal: false
            ))
        }

        list.append(makeDirectAPIProvider(.gemini, environment: env))

        // Discover optional user-configured ACP agent (same ACP standard used by T3 Code)
        if let acpCmd = env["CLOUDGLIDE_ACP_COMMAND"], !acpCmd.isEmpty {
            let parts = acpCmd.split(separator: " ").map(String.init)
            if let bin = parts.first {
                list.append(ACPProvider(
                    agentID: "custom",
                    displayName: env["CLOUDGLIDE_ACP_NAME"] ?? "Custom ACP Agent",
                    commandPath: bin,
                    commandArgs: Array(parts.dropFirst()),
                    modelID: env["CLOUDGLIDE_MODEL"] ?? "default"
                ))
            }
        }
        return list
    }

    public static func selectBestProvider(
        preferredID: String? = nil, preferredModel: String? = nil, reasoningEffort: String? = nil
    ) async -> (provider: any ModelProvider, healths: [ProviderHealth]) {
        let providers = selectionCandidates(
            preferredID: preferredID, preferredModel: preferredModel, reasoningEffort: reasoningEffort
        )
        return await selectBestProvider(preferredID: preferredID, from: providers, reasoningEffort: reasoningEffort)
    }

    /// Build the preferred model list independently of CLI availability and login state.
    package static func selectionCandidates(
        preferredID: String?, preferredModel: String?, reasoningEffort: String?
    ) -> [any ModelProvider] {
        let resolvedEffort = resolvedCodexReasoningEffort(reasoningEffort)
        var providers = defaultProviders(reasoningEffort: resolvedEffort)
        if let preferredID, !preferredID.isEmpty, let preferredModel, !preferredModel.isEmpty {
            let custom = makeProvider(id: preferredID, model: preferredModel, reasoningEffort: resolvedEffort)
            if let idx = providers.firstIndex(where: { $0.capabilities.providerID == preferredID }) {
                providers[idx] = custom
            } else {
                providers.insert(custom, at: 0)
            }
        } else if let preferredModel, !preferredModel.isEmpty {
            providers.insert(CodexSubscriptionProvider(model: preferredModel, reasoningEffort: resolvedEffort), at: 0)
        }
        return providers
    }

    /// Selects the best available provider from an explicit list without silently choosing metered API-key providers.
    public static func selectBestProvider(
        preferredID: String? = nil,
        from providers: [any ModelProvider],
        reasoningEffort: String? = nil
    ) async -> (provider: any ModelProvider, healths: [ProviderHealth]) {
        let healths: [ProviderHealth] = await withTaskGroup(of: (Int, ProviderHealth).self) { group in
            for (idx, p) in providers.enumerated() {
                group.addTask { (idx, await p.healthCheck()) }
            }
            var ordered = Array<ProviderHealth?>(repeating: nil, count: providers.count)
            for await (idx, health) in group {
                ordered[idx] = health
            }
            return ordered.compactMap { $0 }
        }

        if let preferredID, !preferredID.isEmpty,
           let idx = providers.firstIndex(where: { $0.capabilities.providerID == preferredID }),
           healths[idx].available {
            return (providers[idx], healths)
        }

        if let idx = healths.firstIndex(where: { $0.available && $0.capabilities.authMode != .apiKey }) {
            return (providers[idx], healths)
        }

        if let fallback = healths.firstIndex(where: { $0.capabilities.authMode != .apiKey }) {
            return (providers[fallback], healths)
        }

        // An empty or API-only candidate list cannot authorize metered requests.
        let resolvedEffort = resolvedCodexReasoningEffort(reasoningEffort)
        return (CodexSubscriptionProvider(reasoningEffort: resolvedEffort), healths)
    }
}
