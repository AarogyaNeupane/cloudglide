import Foundation

public enum AuthMode: String, Codable, Sendable {
    case subscriptionCLI
    case apiKey
    case localModel
    case testDouble
}

public enum PipelineMode: String, Codable, Sendable {
    /// Native bidirectional streaming audio + video + tools (e.g. Realtime/Live WebRTC or WebSocket).
    case fullDuplexRealtime
    /// Native audio-to-audio turn-based model.
    case turnBasedRealtime
    /// Progressive local partial STT + accurate local/cloud STT + streaming vision LLM + interruptible TTS.
    case hybridProgressiveCascaded
    /// Batch utterance STT + request/response vision LLM + TTS.
    case cascadedBatch
}

public struct ProviderCapabilities: Codable, Sendable, Equatable {
    public let providerID: String
    public let displayName: String
    public let authMode: AuthMode
    public let streamingAudioInput: Bool
    public let streamingAudioOutput: Bool
    public let streamingVideoInput: Bool
    public let supportsImages: Bool
    public let supportsTools: Bool
    public let supportsStructuredOutput: Bool
    public let supportsCancellation: Bool
    public let recommendedPipeline: PipelineMode
    public let defaultModel: String
    public let availableModels: [String]
    public let notes: String

    public init(
        providerID: String,
        displayName: String,
        authMode: AuthMode,
        streamingAudioInput: Bool,
        streamingAudioOutput: Bool,
        streamingVideoInput: Bool,
        supportsImages: Bool,
        supportsTools: Bool,
        supportsStructuredOutput: Bool,
        supportsCancellation: Bool,
        recommendedPipeline: PipelineMode,
        defaultModel: String,
        availableModels: [String],
        notes: String
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.authMode = authMode
        self.streamingAudioInput = streamingAudioInput
        self.streamingAudioOutput = streamingAudioOutput
        self.streamingVideoInput = streamingVideoInput
        self.supportsImages = supportsImages
        self.supportsTools = supportsTools
        self.supportsStructuredOutput = supportsStructuredOutput
        self.supportsCancellation = supportsCancellation
        self.recommendedPipeline = recommendedPipeline
        self.defaultModel = defaultModel
        self.availableModels = availableModels
        self.notes = notes
    }
}

public struct STTCapabilities: Codable, Sendable, Equatable {
    public let engineID: String
    public let displayName: String
    public let isLocal: Bool
    public let supportsStreamingPartials: Bool
    public let supportsAutoLanguage: Bool
    public let supportedLanguages: [String]
    public let realtimeFactor: Double?
    public let notes: String

    public init(
        engineID: String,
        displayName: String,
        isLocal: Bool,
        supportsStreamingPartials: Bool,
        supportsAutoLanguage: Bool,
        supportedLanguages: [String],
        realtimeFactor: Double? = nil,
        notes: String
    ) {
        self.engineID = engineID
        self.displayName = displayName
        self.isLocal = isLocal
        self.supportsStreamingPartials = supportsStreamingPartials
        self.supportsAutoLanguage = supportsAutoLanguage
        self.supportedLanguages = supportedLanguages
        self.realtimeFactor = realtimeFactor
        self.notes = notes
    }
}

public struct ProviderHealth: Codable, Sendable, Equatable {
    public let providerID: String
    public let available: Bool
    public let reason: String
    public let capabilities: ProviderCapabilities

    public init(providerID: String, available: Bool, reason: String, capabilities: ProviderCapabilities) {
        self.providerID = providerID
        self.available = available
        self.reason = reason
        self.capabilities = capabilities
    }
}
