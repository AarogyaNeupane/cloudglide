import CTranscribe
@preconcurrency import AVFoundation
import Foundation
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

/// A model and its reusable decoder belong to one serial executor.
/// The C API does not support overlapping runs on a shared Metal backend.
public actor CohereSTTProvider: STTProvider {
    public nonisolated let modelID = "cohere-transcribe-2.0-nano"
    public nonisolated let capabilities = STTCapabilities(
        engineID: "cloudglide-cohere", displayName: "Cohere Transcribe 2 Nano",
        isLocal: true, supportsStreamingPartials: false, supportsAutoLanguage: true,
        supportedLanguages: ["en","fr","de","es","it","pt","nl","pl","el","ar","ja","zh","vi","ko","auto"],
        notes: "In-process transcribe.cpp. One utterance per decode, no cloud audio.")
    public static let defaultURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Cloudglide/Models/cohere-transcribe-2.0-nano-Q8_0.gguf")
    let url: URL
    private var runtime: Runtime?

    private final class Runtime {
        let model: OpaquePointer
        let session: OpaquePointer
        init(_ path: String) throws {
            var m: OpaquePointer?
            var s: OpaquePointer?
            guard transcribe_model_load_file(path, nil, &m) == TRANSCRIBE_OK, let m else {
                throw ProviderError.invalidResponse("Could not load the local Cohere model.")
            }
            guard transcribe_session_init(m, nil, &s) == TRANSCRIBE_OK, let s else {
                transcribe_model_free(m)
                throw ProviderError.invalidResponse("Could not initialize speech recognition.")
            }
            model = m
            session = s
        }
        deinit {
            transcribe_session_free(session)
            transcribe_model_free(model)
        }
    }

    public init(url: URL = defaultURL) { self.url = url }
    public func isAvailable() async -> Bool { FileManager.default.isReadableFile(atPath: url.path) }

    @discardableResult public func prepare() throws -> String {
        if runtime == nil { runtime = try Runtime(url.path) }
        return String(cString: transcribe_model_backend(runtime!.model))
    }

    public func close() { runtime = nil }

    public func transcribe(samples: [Float], languageHint: String? = nil) throws -> STTResult {
        let start = MonotonicClock.nowMs()
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.count <= 16000 * 60 else { throw ProviderError.invalidResponse("Audio is empty or too long.") }
        try prepare()
        let session = runtime!.session
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = TRANSCRIBE_TIMESTAMPS_NONE
        let status = (languageHint ?? "auto").withCString { lang in
            if languageHint != nil && languageHint != "auto" { params.language = lang }
            return transcribe_run(session, samples, Int32(samples.count), &params)
        }
        try Task.checkCancellation()
        guard status == TRANSCRIBE_OK, let raw = transcribe_full_text(session) else {
            throw ProviderError.invalidResponse("Cohere could not transcribe the audio (\(status.rawValue)).")
        }
        let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return STTResult(text: text, latencyMs: MonotonicClock.nowMs() - start, engineID: capabilities.engineID, modelID: modelID)
    }

    public func transcribe(audioFileURL: URL, languageHint: String?) async throws -> STTResult {
        let file = try AVAudioFile(forReading: audioFileURL)
        let format = file.processingFormat
        guard file.length > 0, file.length <= Int64(format.sampleRate * 60),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(file.length) * 16000 / format.sampleRate + 128))
        else { throw ProviderError.invalidResponse("Unsupported audio format.") }
        try file.read(into: input)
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
        return try transcribe(samples: pcm, languageHint: languageHint)
    }
}

/// Discovers and instantiates available ModelProviders without assuming subscriptions include paid APIs.
public enum ProviderRegistry {
    public static func makeProvider(
        id: String,
        model: String? = nil,
        customACPCommand: String = "",
        customACPName: String = "ACP Agent"
    ) -> any ModelProvider {
        let nonEmptyModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (nonEmptyModel?.isEmpty == false) ? nonEmptyModel : nil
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
        case "gemini-api":
            return GeminiProvider(model: resolvedModel ?? "gemini-2.5-flash")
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
            ACPProvider.devin(model: "default")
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
                apiKey: env["OPENAI_API_KEY"],
                model: env["CLOUDGLIDE_OPENAI_MODEL"] ?? "gpt-4o",
                isLocal: false
            ))
        }

        list.append(GeminiProvider(apiKey: env["GEMINI_API_KEY"]))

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

        if let preferredID,
           let idx = providers.firstIndex(where: { $0.capabilities.providerID == preferredID }),
           healths[idx].available {
            return (providers[idx], healths)
        }

        if let idx = healths.firstIndex(where: { $0.available }) {
            return (providers[idx], healths)
        }

        return (providers[0], healths)
    }
}
