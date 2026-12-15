import CTranscribe
@preconcurrency import AVFoundation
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

    private func options(for runtime: Runtime, languageHint: String?) -> RunOptions {
        RunOptions(
            language: languageHint == "auto" ? nil : languageHint,
            vocabulary: runtime.supportsVocabulary ? vocabularyTerms : [],
            prompt: !runtime.supportsVocabulary && runtime.supportsContextPrompt
                ? Self.formatVocabularyPrompt(vocabularyTerms) : nil,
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

    public func setCleanTranscript(_ enabled: Bool) { cleanTranscriptEnabled = enabled }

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
        let options = options(for: loaded, languageHint: languageHint)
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
            return (Self.filterHallucinations(String(cString: raw)), runtime.timings())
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
        let options = options(for: loaded, languageHint: languageHint)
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
        do {
            return try await compute(loaded) { runtime, flag in
                // Never trim individual chunks. That would lose pauses and move the audio cursors.
                let pcm = Self.conditionPCM(samples, sampleRate: 16_000, trimSilence: false)
                if flag.isCancelled { throw CancellationError() }
                var update = transcribe_stream_update()
                transcribe_stream_update_init(&update)
                let status = transcribe_stream_feed(runtime.session, pcm, count, &update)
                try runtime.check(status, flag)
                return try runtime.snapshot(update)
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
        do {
            let (text, timings) = try await compute(loaded) { runtime, flag in
                var update = transcribe_stream_update()
                transcribe_stream_update_init(&update)
                let status = transcribe_stream_finalize(runtime.session, &update)
                try runtime.check(status, flag)
                let snapshot = try runtime.snapshot(update)
                return (Self.filterHallucinations(snapshot.fullText), runtime.timings())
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
    private var idleUnloadTimeoutSeconds: TimeInterval? = 600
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
        var lines = [
            "\(activeOption.displayName) (\(activeOption.id)) · \(runtime == nil ? "unloaded" : "loaded")",
            "Backend: \(runtime?.backendName ?? "inactive") · Metal available: \(transcribe_backend_available(TRANSCRIBE_BACKEND_METAL))",
            "KV cache: F16 · CPU threads: \(Self.optimalCPUThreadCount())"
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

// MARK: - Audio conditioning and transcript cleanup

extension CohereSTTProvider {
    public static func optimalCPUThreadCount(activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        min(4, max(2, activeProcessorCount / 2))
    }

    public static func preconditionPCM(_ samples: [Float], sampleRate: Int = 16_000) -> [Float] {
        conditionPCM(samples, sampleRate: sampleRate, trimSilence: true)
    }

    private static func conditionPCM(_ samples: [Float], sampleRate: Int, trimSilence: Bool) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let mean = samples.reduce(0.0) { $0 + ($1.isFinite ? Double($1) : 0) } / Double(samples.count)
        var pcm = samples.map { sample -> Float in
            let centered = (sample.isFinite ? Double(sample) : 0) - mean
            return Float(max(-1, min(1, centered)))
        }

        let width = max(1, sampleRate / 100)
        var first = pcm.count
        var end = 0
        var peak: Float = 0
        for start in stride(from: 0, to: pcm.count, by: width) {
            let stop = min(start + width, pcm.count)
            var energy = 0.0
            var framePeak: Float = 0
            for i in start..<stop {
                let value = Double(pcm[i])
                energy += value * value
                framePeak = max(framePeak, abs(pcm[i]))
            }
            peak = max(peak, framePeak)
            if framePeak >= 0.018 || energy >= 0.006 * 0.006 * Double(stop - start) {
                first = min(start, first)
                end = stop
            }
        }

        // Silence (including the one-second Metal warmup) must reach the decoder intact.
        guard first < end else { return pcm }
        if peak >= 0.015 && peak < 0.55 {
            let energy = pcm[first..<end].reduce(0.0) { $0 + Double($1) * Double($1) }
            let rms = (energy / Double(end - first)).squareRoot()
            if rms >= 0.004 && rms < 0.075 {
                let gain = min(6, Float(0.085 / rms), 0.88 / peak)
                if gain > 1.05 {
                    for i in pcm.indices { pcm[i] = min(0.88, max(-0.88, pcm[i] * gain)) }
                }
            }
        }
        guard trimSilence else { return pcm }
        let margin = Int(Double(max(0, sampleRate)) * 0.12)
        let lower = max(0, first - margin)
        let upper = min(pcm.count, end + margin)
        return lower == 0 && upper == pcm.count ? pcm : Array(pcm[lower..<upper])
    }

    private static func stripControlTokens(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[\s\S]*?\|>"#, with: " ", options: .regularExpression)
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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

    private static let nonSpeechTag = #"(?i)(?:\[\s*|\(\s*)(?:blank[ _]+audio|silence|no[ _]+speech|inaudible|music|applause|laughter|noise|sound|audio|unintelligible|crosstalk|static|cough|sigh|breath|background[ _]+noise)\s*[\])]|[♪♫]"#

    public static func filterHallucinations(_ text: String) -> String {
        let clean = collapseWhitespace(stripControlTokens(text)
            .replacingOccurrences(of: nonSpeechTag, with: " ", options: .regularExpression))
        guard clean.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }

        let normalized = clean.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        switch normalized {
        case "thank you for watching", "thanks for watching", "please subscribe", "subscribe", "amara.org":
            return ""
        default:
            break
        }
        if ["subtitles by ", "captions by ", "transcribed by "].contains(where: normalized.hasPrefix) {
            return ""
        }

        // Only discard loops that account for the entire utterance.
        let words = normalized.split { !$0.isLetter && !$0.isNumber }
        if words.count >= 5, words.allSatisfy({ $0 == words[0] }) { return "" }
        if words.count >= 6, words.count.isMultiple(of: 2),
           words.indices.allSatisfy({ words[$0] == words[$0 % 2] }) { return "" }
        return clean
    }
}

/// Discovers and instantiates available ModelProviders without assuming subscriptions include paid APIs.
public enum ProviderRegistry {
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
        customACPName: String = "ACP Agent"
    ) -> any ModelProvider {
        let nonEmptyModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (nonEmptyModel?.isEmpty == false) ? nonEmptyModel : nil
        if let direct = DirectAPI(rawValue: id) {
            return makeDirectAPIProvider(direct, model: resolvedModel)
        }
        switch id {
        case "codex-subscription":
            return CodexSubscriptionProvider(model: resolvedModel ?? "gpt-6.2-sol", reasoningEffort: "low")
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

    public static func defaultProviders() -> [any ModelProvider] {
        var list: [any ModelProvider] = [
            CodexSubscriptionProvider(model: "gpt-6.2-sol", reasoningEffort: "low"),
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

    public static func selectBestProvider(preferredID: String? = nil, preferredModel: String? = nil) async -> (provider: any ModelProvider, healths: [ProviderHealth]) {
        var providers = defaultProviders()
        if let preferredID, !preferredID.isEmpty, let preferredModel, !preferredModel.isEmpty {
            let custom = makeProvider(id: preferredID, model: preferredModel)
            if let idx = providers.firstIndex(where: { $0.capabilities.providerID == preferredID }) {
                providers[idx] = custom
            } else {
                providers.insert(custom, at: 0)
            }
        } else if let preferredModel, !preferredModel.isEmpty {
            providers.insert(CodexSubscriptionProvider(model: preferredModel, reasoningEffort: "low"), at: 0)
        }

        return await selectBestProvider(preferredID: preferredID, from: providers)
    }

    /// Selects the best available provider from an explicit list without silently choosing metered API-key providers.
    public static func selectBestProvider(
        preferredID: String? = nil,
        from providers: [any ModelProvider]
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
        return (CodexSubscriptionProvider(), healths)
    }
}
