import Foundation
import Security
import CloudglideCore

/// Minimal macOS Keychain store for user-supplied API keys (never written to UserDefaults or logs).
public enum APIKeyKeychainStore {
    private static let service = "com.cloudglide.api-keys"

    public static func save(_ key: String, account: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update != errSecItemNotFound { return update == errSecSuccess }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    public static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    public static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func resolveOpenAIKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return load(account: "openai-api")
    }
}

/// Model-agnostic adapter for OpenAI API, OpenRouter, Ollama, LM Studio, vLLM, or any OpenAI-compatible vision endpoint.
public final class OpenAICompatibleProvider: ModelProvider, Sendable {
    public let providerID: String
    public let displayName: String
    public let baseURL: URL
    public let apiKey: String?
    public let model: String
    public let isLocal: Bool

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: providerID,
            displayName: displayName,
            authMode: isLocal ? .localModel : .apiKey,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: isLocal ? [model] : Array(Set(["gpt-4.1", "gpt-4.1-mini", "gpt-4o", "gpt-4o-mini", model])).sorted(),
            notes: "OpenAI-compatible /chat/completions endpoint with inline JPEG vision."
        )
    }

    public init(
        providerID: String = "openai-compatible",
        displayName: String = "OpenAI-Compatible API",
        baseURL: URL = URL(string: "https://api.openai.com/v1")!,
        apiKey: String? = APIKeyKeychainStore.resolveOpenAIKey(),
        model: String = "gpt-4.1",
        isLocal: Bool = false
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.isLocal = isLocal
    }

    public func healthCheck() async -> ProviderHealth {
        if !isLocal && (apiKey ?? "").isEmpty {
            return ProviderHealth(
                providerID: providerID,
                available: false,
                reason: "No API key configured (set OPENAI_API_KEY or CLOUDGLIDE_OPENAI_BASE_URL for local server)",
                capabilities: capabilities
            )
        }
        return ProviderHealth(
            providerID: providerID,
            available: true,
            reason: isLocal ? "Local OpenAI-compatible endpoint \(baseURL.absoluteString)" : "OpenAI API key configured",
            capabilities: capabilities
        )
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        if !isLocal && (apiKey ?? "").isEmpty {
            throw ProviderError.missingCredentials("OPENAI_API_KEY is not set")
        }

        let endpoint = baseURL.appendingPathComponent("chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let dataURL = "data:image/jpeg;base64,\(context.frame.jpegData.base64EncodedString())"
        let body: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": DecisionPrompt.buildSystemInstructions()],
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": DecisionPrompt.buildUserPrompt(context: context)],
                        ["type": "image_url", "image_url": ["url": dataURL, "detail": "high"]]
                    ]
                ]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(data: data, encoding: .utf8) ?? ""
            throw ProviderError.processFailed(Int32(status), text)
        }

        return try Self.parseCompletion(data)
    }

    static func parseCompletion(_ data: Data) throws -> ModelDecision {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ProviderError.invalidResponse("Missing choices[0].message.content")
        }

        var usage: TokenUsage?
        if let u = obj["usage"] as? [String: Any] {
            usage = TokenUsage(
                inputTokens: (u["prompt_tokens"] as? Int) ?? 0,
                cachedInputTokens: 0,
                outputTokens: (u["completion_tokens"] as? Int) ?? 0,
                estimatedCostUSD: nil
            )
        }
        return try DecisionPrompt.parseDecision(from: content, usage: usage)
    }
}

/// Google Gemini vision adapter (when GEMINI_API_KEY is supplied by the user).
public final class GeminiProvider: ModelProvider, Sendable {
    public let apiKey: String?
    public let model: String

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "gemini-api",
            displayName: "Google Gemini API",
            authMode: .apiKey,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: ["gemini-2.5-flash", "gemini-2.5-pro"],
            notes: "Uses Gemini generateContent REST API with inline JPEG vision and JSON MIME output. Requires GEMINI_API_KEY."
        )
    }

    public init(apiKey: String? = ProcessInfo.processInfo.environment["GEMINI_API_KEY"], model: String = "gemini-2.5-flash") {
        self.apiKey = apiKey
        self.model = model
    }

    public func healthCheck() async -> ProviderHealth {
        let ok = !(apiKey ?? "").isEmpty
        return ProviderHealth(
            providerID: capabilities.providerID,
            available: ok,
            reason: ok ? "GEMINI_API_KEY configured" : "GEMINI_API_KEY not set",
            capabilities: capabilities
        )
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        guard let apiKey, !apiKey.isEmpty else {
            throw ProviderError.missingCredentials("GEMINI_API_KEY is not set")
        }
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)") else {
            throw ProviderError.invalidResponse("Invalid Gemini model URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": DecisionPrompt.buildSystemInstructions()]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": DecisionPrompt.buildUserPrompt(context: context)],
                        [
                            "inlineData": [
                                "mimeType": "image/jpeg",
                                "data": context.frame.jpegData.base64EncodedString()
                            ]
                        ]
                    ]
                ]
            ],
            "generationConfig": [
                "responseMimeType": "application/json",
                "temperature": 0.1
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw ProviderError.processFailed(Int32(status), String(data: data, encoding: .utf8) ?? "")
        }

        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let text = parts.first?["text"] as? String else {
            throw ProviderError.invalidResponse("Missing Gemini candidate text")
        }

        var usage: TokenUsage?
        if let meta = obj["usageMetadata"] as? [String: Any] {
            usage = TokenUsage(
                inputTokens: (meta["promptTokenCount"] as? Int) ?? 0,
                cachedInputTokens: (meta["cachedContentTokenCount"] as? Int) ?? 0,
                outputTokens: (meta["candidatesTokenCount"] as? Int) ?? 0,
                estimatedCostUSD: nil
            )
        }
        return try DecisionPrompt.parseDecision(from: text, usage: usage)
    }
}
