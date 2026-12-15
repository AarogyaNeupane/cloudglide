import Foundation

public enum OnboardingStep: String, CaseIterable, Identifiable, Sendable {
    case agent = "Agent"
    case permissions = "Permissions"
    case voice = "Voice"

    public var id: String { rawValue }

    public var stepIndex: Int {
        switch self {
        case .agent: 0
        case .permissions: 1
        case .voice: 2
        }
    }
}

public struct DetectedSubscriptionCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let defaultModel: String
    public let availableModels: [String]
    /// Sanitized, credential-free status string safe to render in the welcome assistant.
    public let safeStatusLabel: String

    public init(
        id: String,
        title: String,
        defaultModel: String,
        availableModels: [String],
        safeStatusLabel: String = "Signed in on this Mac"
    ) {
        self.id = id
        self.title = title
        self.defaultModel = defaultModel
        self.availableModels = availableModels
        self.safeStatusLabel = OnboardingEvaluator.sanitizeCredentialFreeStatus(safeStatusLabel)
    }
}

public enum OnboardingAgentFlow: Equatable, Sendable {
    case checking
    case detected([DetectedSubscriptionCandidate])
    case manual
}

/// Pure, credential-safe state evaluator for the first-run Welcome Assistant.
/// Separates Flow A (auto-detected compatible subscriptions awaiting 1-click user confirmation)
/// from Flow B (no compatible subscription detected or user-chosen manual setup).
public enum OnboardingEvaluator {
    public struct CatalogEntry: Sendable {
        public let id: String
        public let title: String
        public let defaultModel: String
        public let fallbackModels: [String]

        public init(id: String, title: String, defaultModel: String, fallbackModels: [String]) {
            self.id = id
            self.title = title
            self.defaultModel = defaultModel
            self.fallbackModels = fallbackModels
        }
    }

    /// Evaluates detected provider health snapshots into Flow A (`.detected`) or Flow B (`.manual`).
    public static func evaluate(
        healths: [ProviderHealth],
        hasCheckedDiagnostics: Bool,
        catalog: [CatalogEntry],
        preferManual: Bool
    ) -> OnboardingAgentFlow {
        if preferManual {
            return .manual
        }
        guard hasCheckedDiagnostics else {
            return .checking
        }
        var detected: [DetectedSubscriptionCandidate] = []
        for entry in catalog {
            guard let health = healths.first(where: { $0.providerID == entry.id }),
                  health.available else {
                continue
            }
            let models = health.capabilities.availableModels.isEmpty
                ? entry.fallbackModels
                : health.capabilities.availableModels
            let chosenModel = models.contains(health.capabilities.defaultModel)
                ? health.capabilities.defaultModel
                : (models.first ?? entry.defaultModel)
            detected.append(
                DetectedSubscriptionCandidate(
                    id: entry.id,
                    title: entry.title,
                    defaultModel: chosenModel,
                    availableModels: models,
                    safeStatusLabel: "Signed in on this Mac"
                )
            )
        }
        return detected.isEmpty ? .manual : .detected(detected)
    }

    /// Mandatory gate: Cohere Transcribe 2 Nano must be downloaded and verified locally before completing first-run setup.
    public static func canCompleteOnboarding(sttAvailable: Bool) -> Bool {
        sttAvailable
    }

    /// Strips any accidental credentials, tokens, API keys, JWTs, or email addresses before UI display.
    public static func sanitizeCredentialFreeStatus(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Ready" }
        let sensitivePatterns = [
            #"(?i)\b(?:sk|pk|rk|ghp|gho|ghu|ghs|glpat|xoxb|xoxp|AIza)[-_A-Za-z0-9]{8,}\b"#,
            #"(?i)\bBearer\s+[A-Za-z0-9._\-+/=]{8,}\b"#,
            #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b"#,
            #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#,
            #"(?i)(?:api[_-]?key|token|secret|password)\s*[:=]\s*\S+"#
        ]
        for pattern in sensitivePatterns {
            if trimmed.range(of: pattern, options: .regularExpression) != nil {
                return "Signed in on this Mac"
            }
        }
        return trimmed
    }
}
