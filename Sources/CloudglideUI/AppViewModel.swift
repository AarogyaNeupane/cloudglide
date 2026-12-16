import Foundation
import AppKit
import os
import SwiftUI
import CloudglideCore
import CloudglideProviders
import CloudglideMacOS

/// The file-based STTProvider interface does not cover live microphone recognition.
package protocol VoiceTranscriber: Actor {
    func isAvailable() async -> Bool
    func isModelLoaded() -> Bool
    func prepare() throws -> String
    func setModel(_ model: LocalVoiceModelOption)
    func setCleanTranscript(_ enabled: Bool)
    func setVocabularyHint(_ terms: [String])
    func setUserVocabularyTerms(_ terms: [String])
    func supportsNativeStreaming() async -> Bool
    func beginStream(languageHint: String?) async throws
    func feedStream(_ samples: [Float]) async throws -> STTStreamSnapshot
    func finalizeStream() async throws -> STTResult
    func resetStream() async
    func transcribe(samples: [Float], languageHint: String?) async throws -> STTResult
    func close()
}

extension CohereSTTProvider: VoiceTranscriber {}

public enum CloudglideTab: String, CaseIterable, Identifiable {
    case access = "Permissions"
    case live = "Live"
    case models = "Agent"
    case general = "General"
    case memory = "Memory"

    public var id: String { rawValue }
    public var systemImage: String {
        switch self {
        case .access: return "lock"
        case .live: return "waveform"
        case .models: return "sparkles"
        case .general: return "gearshape"
        case .memory: return "brain"
        }
    }
}

public enum IslandPositionPreset: String, CaseIterable, Identifiable, Sendable {
    case bottomCenter = "Bottom Center"
    case bottomLeft = "Bottom Left"
    case bottomRight = "Bottom Right"
    case topCenter = "Top Center"
    case custom = "Custom"

    public var id: String { rawValue }

    public static var selectablePresets: [IslandPositionPreset] {
        [.bottomCenter, .bottomLeft, .bottomRight, .topCenter]
    }
}

public struct ActivityEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let role: String // "user", "assistant", "action", "system"
    public let text: String
    public let detail: String?

    public init(timestamp: Date = Date(), role: String, text: String, detail: String? = nil) {
        self.timestamp = timestamp
        self.role = role
        self.text = text
        self.detail = detail
    }
}

public struct ActionAuditEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let source: String
    public let targetApp: String
    public let summary: String
    public let status: String

    public init(
        id: UUID = UUID(), timestamp: Date = Date(), source: String,
        targetApp: String, summary: String, status: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.targetApp = targetApp
        self.summary = summary
        self.status = status
    }
}

/// Both streamed and final decisions pass through this boundary before macOS receives input.
package final class SafetyModeDesktopExecutor: DesktopToolExecutor {
    private let desktop: any DesktopToolExecutor
    private let mode: OSAllocatedUnfairLock<String>

    package init(desktop: any DesktopToolExecutor, mode: String) {
        self.desktop = desktop
        self.mode = OSAllocatedUnfairLock(initialState: CloudglideViewModel.normalizedSafetyMode(mode))
    }

    fileprivate func updateMode(_ value: String) {
        mode.withLock { $0 = value }
    }

    package func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
        try Task.checkCancellation()
        let currentMode = mode.withLock { $0 }
        let observeOnlyAllowed: Set<DesktopActionKind> = [
            .move, .scroll, .wait, .annotate, .clearAnnotations, .systemNotify, .finish
        ]
        if currentMode == "observeOnly", !observeOnlyAllowed.contains(action.kind) {
            return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false,
                                 detail: "Blocked by Observe Only mode.", durationMs: 0)
        }
        return try await desktop.execute(action: action, frame: frame, mapper: mapper)
    }

    package func releaseAllHeldInputs() async {
        await desktop.releaseAllHeldInputs()
    }
}

@MainActor
public final class AudioMeterModel: ObservableObject {
    @Published public var level: Float = 0

    public init() {}

    public func update(_ rawLevel: Float) {
        let effective: Float = rawLevel < 0.03 ? 0 : rawLevel
        if abs(level - effective) >= 0.012 || (effective == 0 && level != 0) {
            level = effective
        }
    }

    public func reset() {
        if level != 0 { level = 0 }
    }
}

@MainActor
public final class CloudglideViewModel: ObservableObject {
    public static let maxActivityEntries = 200
    @Published public var state: AssistantState = .idle {
        didSet {
            guard state != oldValue else { return }
            switch state {
            case .thinking, .acting, .verifying:
                audioCapture.assistantBusy = true
            default:
                audioCapture.assistantBusy = false
            }
            if case .acting(let label) = state {
                holdActivityLabel(label)
            }
        }
    }
    @Published public private(set) var recentActivityLabel: String?
    private var activityLabelTask: Task<Void, Never>?

    // A fast local action can finish before the island finishes expanding.
    // Keep its label readable without delaying execution or the next utterance.
    private func holdActivityLabel(_ label: String?) {
        activityLabelTask?.cancel()
        recentActivityLabel = isListening ? label : nil
        guard recentActivityLabel != nil else { return }
        activityLabelTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(760)) } catch { return }
            self?.recentActivityLabel = nil
        }
    }

    @Published public var isExpanded: Bool = false
    @Published public var updateButtonTitle = "Check for Updates…"
    @Published public var checkingForUpdates = false
    public var onCheckForUpdates: (() -> Void)?
    public var onAutomaticUpdatesChanged: ((Bool) -> Void)?
    @Published public var selectedTab: CloudglideTab = .live
    @Published public var isListening: Bool = false
    public let audioMeter = AudioMeterModel()
    public var audioLevel: Float {
        get { audioMeter.level }
        set { audioMeter.level = newValue }
    }
    @Published public var isPushToTalkActive: Bool = false
    @Published public var voiceHotkeyModeRaw: String
    public var onVoiceHotkeyModeChanged: ((String) -> Void)?
    public var onStopOrPause: (() -> Void)?
    private var enteredViaPushToTalk = false
    @Published public var partialTranscript: String = ""
    @Published public var composerText: String = ""
    public static let maxPromptHistoryEntries = 50
    @Published public private(set) var promptHistory: [String]
    private var historyNavigation: (index: Int, draft: String)?

    @Published public var fastLocalActionsEnabled: Bool = UserDefaults.standard.object(forKey: "fastLocalActionsEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fastLocalActionsEnabled, forKey: "fastLocalActionsEnabled") }
    }
    nonisolated public static let safetyModeKey = "safetyMode"
    @Published public var safetyModeRaw: String {
        didSet {
            let mode = Self.normalizedSafetyMode(safetyModeRaw)
            if mode != safetyModeRaw { safetyModeRaw = mode }
            UserDefaults.standard.set(mode, forKey: Self.safetyModeKey)
            safetyDesktop.updateMode(mode)
            syncSafetyModeToEngine()
            // A shortcut or launch may still be resolving its target off the main actor.
            if let activeLocalAction, !activeLocalAction.isAllowed(in: mode) {
                cancelExecutionKeepMic()
                Task { [inputController] in await inputController.releaseAllHeldInputs() }
            }
        }
    }
    @Published public var soundEffectsEnabled: Bool = UserDefaults.standard.object(forKey: "soundEffectsEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(soundEffectsEnabled, forKey: "soundEffectsEnabled")
            SoundFeedback.shared.isEnabled = soundEffectsEnabled
        }
    }
    @Published public var cleanTranscriptEnabled: Bool = UserDefaults.standard.bool(forKey: "cleanTranscriptEnabled") {
        didSet {
            UserDefaults.standard.set(cleanTranscriptEnabled, forKey: "cleanTranscriptEnabled")
            configureSTT { [cleanTranscriptEnabled] provider in
                await provider.setCleanTranscript(cleanTranscriptEnabled)
            }
        }
    }
    @Published public var customVoiceVocabulary: String = UserDefaults.standard.string(forKey: "customVoiceVocabulary") ?? "" {
        didSet {
            UserDefaults.standard.set(customVoiceVocabulary, forKey: "customVoiceVocabulary")
            refreshSTTVocabularyHints()
        }
    }
    public static let codexReasoningEfforts = ["low", "medium", "high", "ultra"]
    @Published public var codexReasoningEffort: String {
        didSet {
            let effort = Self.normalizedCodexReasoningEffort(codexReasoningEffort)
            if effort != codexReasoningEffort { codexReasoningEffort = effort }
            UserDefaults.standard.set(effort, forKey: "codexReasoningEffort")
            guard oldValue != effort, selectedProviderID == "codex-subscription" else { return }
            replaceProvider(CodexSubscriptionProvider(model: selectedModel, reasoningEffort: effort))
        }
    }

    @Published public var hovered = false {
        didSet {
            if hovered && !oldValue && !isDraggingIsland {
                prearmVoiceCapture(bypassCooldown: false)
            }
        }
    }
    @Published public var islandPosition: IslandPositionPreset = {
        if let raw = UserDefaults.standard.string(forKey: "islandPositionPreset"),
           let preset = IslandPositionPreset(rawValue: raw) {
            return preset
        }
        return .bottomCenter
    }()
    @Published public var isDraggingIsland: Bool = false
    @Published public var isSnappedToCenter: Bool = false
    @Published public var islandNearTopEdge: Bool = false
    @Published var voicePreviewOffset: CGFloat = 0
    @Published public var islandExpandedAnchorTop: Bool = false
    @Published public var activeTaskTitle: String = "Cloudglide"
    @Published public var ambientToast: String?
    @Published public var pendingConfirmation: PendingConfirmation?
    @Published public var confirmationNeedsClarification: Bool = false
    @Published public var prefersSpanishUI: Bool = Locale.preferredLanguages.first?.lowercased().hasPrefix("es") == true
    @Published public var activity: [ActivityEntry] = []
    public static let maxAuditEntries = 100
    @Published public private(set) var actionAuditLog: [ActionAuditEntry] = []
    private var agentAuditContext: [String: (targetApp: String?, summary: String)] = [:]

    public var confirmationVoiceHint: String {
        ConfirmationIntentClassifier.confirmationPromptHint(
            spanish: prefersSpanishUI,
            needsClarification: confirmationNeedsClarification
        )
    }

    // Providers & Subscriptions
    @Published public var providerHealths: [ProviderHealth] = []
    @Published public var selectedProviderID: String = "codex-subscription"
    @Published public var selectedModel: String = "gpt-6.2-sol"
    @Published public var sttAvailable: Bool = false
    @Published public var selectedVoiceModelID: String = {
        let saved = UserDefaults.standard.string(forKey: "selectedVoiceModelID")
        return LocalVoiceModelOption.option(id: saved).id
    }()
    @Published public var installedVoiceModelIDs: Set<String> = []
    @Published public var downloadingVoiceModelID: String? = nil
    @Published public var customACPCommand: String = UserDefaults.standard.string(forKey: "customACPCommand") ?? ""
    @Published public var customACPName: String = "ACP Agent"
    @Published public var openAIAPIKeyInput: String = ""
    @Published public var directKeyDrafts: [String: String] = [:]
    @Published public private(set) var storedDirectKeys: Set<String> = []
    @Published public var goKeyInput = ""
    @Published public private(set) var hasGoKey = false
    @Published public var hasOpenAIAPIKey = false
    private var keychainMutationEpoch = 0
    @Published public var permissions = PermissionStatus(screenRecording: false, accessibility: false, microphone: "notDetermined")

    // First-Run Welcome Assistant & Voice Model Downloader
    @Published public var hasCompletedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
    @Published public var showingWelcome: Bool = false
    @Published public var onboardingStep: OnboardingStep = .agent
    @Published public var onboardingPreferManual: Bool = false
    @Published public var hasCheckedDiagnostics: Bool = false
    @Published public var modelDownloadProgress: Double? = nil
    @Published public var modelDownloadError: String? = nil
    private var modelDownloadTask: Task<Void, Never>?
    private var modelDownloadAttempt: UUID?
    private var retiringModelDownloadTask: Task<Void, Never>?

    // Memory
    @Published public var preferenceNotes: [MemoryRecord] = []
    @Published public var globalNotes: [MemoryRecord] = []
    @Published public var taskNotes: [MemoryRecord] = []
    @Published public var recentTasks: [TaskRecord] = []
    @Published public var newMemoryKey: String = ""
    @Published public var newMemoryValue: String = ""
    @Published public var newMemoryScope: String = "preference"

    // Metrics
    @Published public var metrics: SessionMetricsSnapshot?

    public let memoryStore: MemoryStore
    public let screenService: ScreenCaptureService
    public let inputController: MacOSInputController
    private let safetyDesktop: SafetyModeDesktopExecutor
    public let audioCapture: AudioCaptureService
    public let physicalMonitor: PhysicalInputMonitor
    public let engine: TurnEngine
    public var onAnnotationsChanged: (([ScreenAnnotation], DisplayDescriptor, (Int, Int)) -> Void)?
    public var onCursorMoveRequested: ((Point2D, String?, Bool) -> Void)?
    public var onCursorChatBubble: ((String) -> Void)?
    public var onExpandStateChanged: ((Bool) -> Void)?
    public var onIslandPositionPresetChanged: ((IslandPositionPreset) -> Void)?
    public var onCenterIslandRequested: (() -> Void)?
    public var onHideIslandRequested: (() -> Void)?

    private var toastDismissTask: Task<Void, Never>?

    package static let hoverPrearmCooldownSeconds: TimeInterval = 2.0
    private var startupWarmupTask: Task<Void, Never>?
    private var voicePrearmTask: Task<Void, Never>?
    private var voicePrearmToken: UUID?
    private var lastVoicePrearmUptime: TimeInterval = -.infinity
    package private(set) var voicePrearmScheduledCount: Int = 0
    package var voicePrearmHandlerForTesting: (@Sendable () async -> Void)?

    private let sttProvider: any VoiceTranscriber
    private var sttBarrier: Task<Void, Never>?
    private var safetySyncTask: Task<Void, Never>?
    /// Prepares likely targets while the user speaks. Nil when `speculativePrewarm` is turned off.
    private let speculation: SpeculationController?
    private var activeProvider: any ModelProvider
    private var eventBridge: BridgeListener?
    private var permissionPollTask: Task<Void, Never>?
    private var didBecomeActiveObserver: (any NSObjectProtocol)?

    public convenience init(
        memoryStore: MemoryStore,
        initialProvider: any ModelProvider,
        startBackgroundServices: Bool = true
    ) {
        let option = LocalVoiceModelOption.option(id: UserDefaults.standard.string(forKey: "selectedVoiceModelID"))
        self.init(memoryStore: memoryStore, initialProvider: initialProvider,
                  startBackgroundServices: startBackgroundServices, sttProvider: CohereSTTProvider(option: option))
    }

    package init(
        memoryStore: MemoryStore,
        initialProvider: any ModelProvider,
        startBackgroundServices: Bool,
        sttProvider: any VoiceTranscriber
    ) {
        let savedPrompts = UserDefaults.standard.stringArray(forKey: "composerPromptHistory") ?? []
        var recent: [String] = []
        for text in savedPrompts.reversed() {
            let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty, recent.last != prompt else { continue }
            recent.append(prompt)
            if recent.count == Self.maxPromptHistoryEntries { break }
        }
        self.promptHistory = recent.reversed()
        let safetyMode = Self.normalizedSafetyMode(UserDefaults.standard.string(forKey: Self.safetyModeKey))
        self.safetyModeRaw = safetyMode
        let effort = Self.normalizedCodexReasoningEffort(UserDefaults.standard.string(forKey: "codexReasoningEffort"))
        self.codexReasoningEffort = effort
        let provider: any ModelProvider
        if let codex = initialProvider as? CodexSubscriptionProvider, codex.reasoningEffort != effort {
            provider = CodexSubscriptionProvider(
                model: codex.model,
                reasoningEffort: effort,
                serviceTier: codex.serviceTier,
                codexPath: codex.resolvedCodexPath.isEmpty ? nil : codex.resolvedCodexPath,
                timeoutSeconds: codex.timeoutSeconds
            )
        } else {
            provider = initialProvider
        }
        self.voiceHotkeyModeRaw = Self.normalizedVoiceHotkeyMode(UserDefaults.standard.string(forKey: "voiceHotkeyMode"))
        self.memoryStore = memoryStore
        self.screenService = ScreenCaptureService()
        self.inputController = MacOSInputController()
        self.safetyDesktop = SafetyModeDesktopExecutor(desktop: inputController, mode: safetyMode)
        self.audioCapture = AudioCaptureService()
        self.physicalMonitor = PhysicalInputMonitor()
        self.sttProvider = sttProvider
        self.speculation = Self.makeSpeculationController()
        self.selectedProviderID = provider.capabilities.providerID
        self.selectedModel = provider.capabilities.defaultModel
        self.activeProvider = provider

        self.engine = TurnEngine(
            provider: provider,
            screen: screenService,
            desktop: safetyDesktop,
            memory: memoryStore,
            safety: SafetyPolicy(mode: SafetyMode.normalized(safetyMode)),
            config: TurnEngineConfig()
        )

        SoundFeedback.shared.isEnabled = soundEffectsEnabled
        configureSTT { [cleanTranscriptEnabled] provider in
            await provider.setCleanTranscript(cleanTranscriptEnabled)
        }
        if !customVoiceVocabulary.isEmpty { refreshSTTVocabularyHints() }
        if startBackgroundServices {
            refreshKeychainFlags()
            startPermissionWatcher()
            SoundFeedback.shared.prewarm()
            Task(priority: .utility) { await InstalledApplicationIndex.shared.warmUp() }
            Task(priority: .utility) { await provider.warmUp() }
            startupWarmupTask = Task(priority: .utility) { [sttProvider, sttBarrier] in
                await sttBarrier?.value
                guard !Task.isCancelled else { return }
                guard (try? await sttProvider.prepare()) != nil else { return }
                guard !Task.isCancelled else { return }
                _ = try? await sttProvider.transcribe(samples: Array(repeating: 0, count: 16000), languageHint: nil)
            }
            let bridge = BridgeListener(owner: self)
            self.eventBridge = bridge

            Task {
                _ = await engine.addListener(bridge)

                await refreshDiagnostics()
                await refreshMemory()
                if let resumed = await engine.resumeLastTaskIfAvailable() {
                    self.activeTaskTitle = resumed.title
                }
            }

            // Refresh TCC permissions automatically whenever app activates or while any core permission is still pending
            didBecomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshAccess()
                }
            }
        }
    }

    private func refreshKeychainFlags() {
        let epoch = keychainMutationEpoch
        let lookup = Task.detached(priority: .userInitiated) {
            let direct = Set(DirectAPI.allCases.compactMap { provider in
                APIKeyKeychainStore.load(account: provider.rawValue) == nil ? nil : provider.rawValue
            })
            let go = APIKeyKeychainStore.load(account: OpenCodeGoProvider.id) != nil
            let openAI = APIKeyKeychainStore.resolveOpenAIKey() != nil
            return (direct, go, openAI)
        }
        Task { @MainActor [weak self] in
            let (direct, go, openAI) = await lookup.value
            guard let self else { return }
            // A save or removal raced the snapshot. Read again so untouched accounts also hydrate.
            guard epoch == keychainMutationEpoch else { refreshKeychainFlags(); return }
            if storedDirectKeys != direct { storedDirectKeys = direct }
            if hasGoKey != go { hasGoKey = go }
            if hasOpenAIAPIKey != openAI { hasOpenAIAPIKey = openAI }
        }
    }

    private func startPermissionWatcher() {
        permissionPollTask?.cancel()
        permissionPollTask = Task { @MainActor [weak self] in
            self?.installMonitor()
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshAccess()
                let allGranted = self.permissions.screenRecording
                    && self.permissions.accessibility
                    && self.permissions.microphone == "authorized"
                // Poll briskly only while onboarding/missing permissions; once all permissions
                // are granted, rely on NSApplication.didBecomeActiveNotification + a quiet 30s check.
                let intervalNs: UInt64 = allGranted ? 30_000_000_000 : 1_500_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    public func toggleExpanded() {
        if isExpanded {
            collapseComposer()
        } else {
            openComposer(tab: .live)
        }
    }

    public func openComposer(tab: CloudglideTab = .live) {
        if showingWelcome && onboardingStep == .permissions {
            restorePermissionsStep()
            return
        }
        if showingWelcome && !canCompleteWelcome {
            onboardingStep = .voice
            return
        }
        showingWelcome = false
        selectedTab = tab
        isExpanded = true
        onExpandStateChanged?(true)
        Task {
            if tab == .models { await refreshDiagnostics() }
            if tab == .memory { await refreshMemory() }
            if tab == .general {
                let snapshot = await engine.metricsSnapshot()
                if metrics != snapshot { metrics = snapshot }
            }
        }
    }

    public func collapseComposer() {
        if showingWelcome && !canCompleteWelcome {
            onboardingStep = .voice
            return
        }
        clearConsentState()
        showingWelcome = false
        isExpanded = false
        onExpandStateChanged?(false)
    }

    public func openSettings(tab: CloudglideTab = .models) {
        openComposer(tab: tab)
    }

    public var onboardingAgentFlow: OnboardingAgentFlow {
        let catalog = Self.allSubscriptionProviders.map {
            OnboardingEvaluator.CatalogEntry(
                id: $0.id,
                title: $0.title,
                defaultModel: $0.defaultModel,
                fallbackModels: $0.fallbackModels
            )
        }
        return OnboardingEvaluator.evaluate(
            healths: providerHealths,
            hasCheckedDiagnostics: hasCheckedDiagnostics,
            catalog: catalog,
            preferManual: onboardingPreferManual
        )
    }

    public var allCorePermissionsGranted: Bool {
        permissions.screenRecording && permissions.accessibility && permissions.microphone == "authorized"
    }

    public func openWelcome(step: OnboardingStep = .agent, preferManual: Bool = false) {
        pendingPermissionPane = nil
        onboardingStep = step
        onboardingPreferManual = preferManual
        showingWelcome = true
        selectedTab = .live
        isExpanded = true
        onExpandStateChanged?(true)
        Task { await refreshDiagnostics() }
    }

    public func switchOnboardingToManual() {
        onboardingPreferManual = true
    }

    public func switchOnboardingToDetected() {
        onboardingPreferManual = false
    }

    public func confirmDetectedSubscription(_ candidate: DetectedSubscriptionCandidate) {
        selectProvider(id: candidate.id, model: candidate.defaultModel)
        advanceAfterAgentSelection()
    }

    public func confirmManualCustomACP() {
        let trimmed = customACPCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return }
        customACPCommand = trimmed
        selectProvider(id: "acp-custom", model: "default")
        advanceAfterAgentSelection()
    }

    public static let openAIAPIModels: [String] = ["gpt-4.1", "gpt-4.1-mini", "gpt-4o", "gpt-4o-mini"]

    public func saveOpenAIAPIKey(advanceOnboarding: Bool = false) {
        let trimmed = openAIAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("sk-"), trimmed.count >= 16 else {
            loginMessage = "Enter a valid OpenAI API key starting with sk-."
            return
        }
        guard APIKeyKeychainStore.save(trimmed, account: "openai-api") else {
            loginMessage = "Could not store the OpenAI API key in Keychain."
            return
        }
        openAIAPIKeyInput = ""
        keychainMutationEpoch &+= 1
        hasOpenAIAPIKey = true
        let targetModel = Self.openAIAPIModels.contains(selectedModel) ? selectedModel : "gpt-4.1"
        selectProvider(id: "openai-api", model: targetModel)
        loginMessage = "OpenAI API saved in Keychain."
        Task { await refreshDiagnostics() }
        if advanceOnboarding && showingWelcome {
            advanceAfterAgentSelection()
        }
    }

    public func removeOpenAIAPIKey() {
        guard APIKeyKeychainStore.delete(account: "openai-api") else {
            loginMessage = "Could not remove the OpenAI key from Keychain."
            return
        }
        openAIAPIKeyInput = ""
        keychainMutationEpoch &+= 1
        hasOpenAIAPIKey = APIKeyKeychainStore.resolveOpenAIKey() != nil
        if selectedProviderID == "openai-api" {
            stopOrPause()
            selectProvider(id: "openai-api", model: selectedModel)
        }
        loginMessage = hasOpenAIAPIKey ? "Keychain entry removed. OPENAI_API_KEY is still set."
                                     : "Removed OpenAI API key from Keychain."
    }

    public func connectDirectAPI(_ provider: DirectAPI, onboarding: Bool) {
        let id = provider.rawValue
        let key = directKeyDrafts[id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard signingIn == nil, !key.isEmpty, let model = provider.models.first else { return }
        signingIn = id
        loginMessage = "Checking " + provider.title + " access…"
        let epoch = providerEpoch
        loginTask = Task { [weak self] in
            do {
                try await provider.verify(key: key)
                guard let self, !Task.isCancelled, signingIn == id else { return }
                signingIn = nil
                guard providerEpoch == epoch else { loginMessage = nil; return }
                guard APIKeyKeychainStore.save(key, account: id) else {
                    loginMessage = "Could not save the key in Keychain."
                    return
                }
                keychainMutationEpoch &+= 1
                storedDirectKeys.insert(id)
                directKeyDrafts.removeValue(forKey: id)
                selectProvider(id: id, model: model)
                if onboarding && showingWelcome { advanceAfterAgentSelection() }
                await refreshDiagnostics()
            } catch {
                guard let self, !Task.isCancelled, signingIn == id else { return }
                signingIn = nil
                loginMessage = (error as? LocalizedError)?.errorDescription ?? "Could not verify access. Check the key and connection."
            }
        }
    }

    public func removeDirectKey(_ provider: DirectAPI) {
        let id = provider.rawValue
        if signingIn == id { cancelLogin() }
        guard APIKeyKeychainStore.delete(account: id) else {
            loginMessage = "Could not remove the key from Keychain."
            return
        }
        keychainMutationEpoch &+= 1
        storedDirectKeys.remove(id)
        directKeyDrafts.removeValue(forKey: id)
        if selectedProviderID == id {
            stopOrPause()
            selectProvider(id: id, model: selectedModel)
        }
        loginMessage = "Removed " + provider.title + " key from Keychain."
    }

    public func usesEnvironmentKey(_ provider: DirectAPI) -> Bool {
        provider == .gemini && !storedDirectKeys.contains(provider.rawValue) &&
            ProcessInfo.processInfo.environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    public func connectGo(onboarding: Bool) {
        let key = goKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard signingIn == nil, !key.isEmpty else { return }
        signingIn = OpenCodeGoProvider.id
        loginMessage = "Checking your Go subscription…"
        let epoch = providerEpoch
        loginTask = Task { [weak self] in
            do {
                try await OpenCodeGoProvider(key: key).verifySubscription()
                guard let self, !Task.isCancelled else { return }
                signingIn = nil
                guard providerEpoch == epoch else { loginMessage = nil; return }
                guard APIKeyKeychainStore.save(key, account: OpenCodeGoProvider.id) else {
                    loginMessage = "Could not save the Go key in Keychain."
                    return
                }
                goKeyInput = ""
                keychainMutationEpoch &+= 1
                hasGoKey = true
                selectProvider(id: OpenCodeGoProvider.id, model: OpenCodeGoProvider.defaultModel)
                if onboarding && showingWelcome { advanceAfterAgentSelection() }
                await refreshDiagnostics()
            } catch {
                guard let self, !Task.isCancelled else { return }
                signingIn = nil
                loginMessage = error.localizedDescription
            }
        }
    }

    public func removeGoKey() {
        guard APIKeyKeychainStore.delete(account: OpenCodeGoProvider.id) else {
            loginMessage = "Could not remove the Go key from Keychain."
            return
        }
        keychainMutationEpoch &+= 1
        hasGoKey = APIKeyKeychainStore.load(account: OpenCodeGoProvider.id) != nil
        guard !hasGoKey else { loginMessage = "Could not remove the Go key."; return }
        goKeyInput = ""
        if selectedProviderID == OpenCodeGoProvider.id {
            stopOrPause()
            selectProvider(id: OpenCodeGoProvider.id, model: selectedModel)
        }
        loginMessage = "Go key removed. Choose another agent or reconnect."
    }

    private func advanceAfterAgentSelection() {
        refreshAccess()
        if !allCorePermissionsGranted {
            onboardingStep = .permissions
        } else if !sttAvailable {
            onboardingStep = .voice
        } else {
            completeOnboarding()
        }
    }

    public var canCompleteWelcome: Bool {
        OnboardingEvaluator.canCompleteOnboarding(sttAvailable: sttAvailable)
    }

    public func advanceOnboardingStep() {
        switch onboardingStep {
        case .agent:
            advanceAfterAgentSelection()
        case .permissions:
            if !sttAvailable {
                onboardingStep = .voice
            } else {
                completeOnboarding()
            }
        case .voice:
            if canCompleteWelcome {
                completeOnboarding()
            } else if modelDownloadTask == nil {
                downloadVoiceModel()
            }
        }
    }

    public func completeOnboarding() {
        guard canCompleteWelcome else {
            onboardingStep = .voice
            return
        }
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        showingWelcome = false
        collapseComposer()
    }

    public var voiceModels: [LocalVoiceModelOption] {
        LocalVoiceModelOption.catalog
    }

    public var activeVoiceModel: LocalVoiceModelOption {
        LocalVoiceModelOption.option(id: selectedVoiceModelID)
    }

    public func isVoiceModelInstalled(_ model: LocalVoiceModelOption) -> Bool {
        installedVoiceModelIDs.contains(model.id) || model.isInstalled
    }

    public func refreshVoiceModels() {
        let installed = Set(LocalVoiceModelOption.catalog.filter(\.isInstalled).map(\.id))
        installedVoiceModelIDs = installed
        sttAvailable = installed.contains(activeVoiceModel.id)
    }

    public func selectVoiceModel(_ model: LocalVoiceModelOption) {
        cancelVoicePrearm(resetCooldown: true)
        if model.id != selectedVoiceModelID {
            cancelVoiceRecognition()
            finishOneShotVisionIfNeeded()
        }
        selectedVoiceModelID = model.id
        UserDefaults.standard.set(model.id, forKey: "selectedVoiceModelID")
        refreshVoiceModels()
        configureSTT { provider in
            await provider.setModel(model)
            if model.isInstalled { _ = try? await provider.prepare() }
        }
    }

    public func cancelVoiceModelDownload() {
        modelDownloadTask?.cancel()
        if let modelDownloadTask { retiringModelDownloadTask = modelDownloadTask }
        endModelDownload()
    }

    public func downloadVoiceModel() {
        downloadVoiceModel(activeVoiceModel)
    }

    public func downloadVoiceModel(_ model: LocalVoiceModelOption) {
        guard modelDownloadTask == nil else { return }
        selectVoiceModel(model)
        downloadingVoiceModelID = model.id
        modelDownloadError = nil
        modelDownloadProgress = 0.0

        let attempt = UUID()
        modelDownloadAttempt = attempt
        let previous = retiringModelDownloadTask
        retiringModelDownloadTask = nil

        modelDownloadTask = Task { [weak self] in
            await previous?.value
            do {
                if !model.isInstalled {
                    try await VoiceModelDownloader.download(model) { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            guard let self, self.modelDownloadAttempt == attempt else { return }
                            self.modelDownloadProgress = fraction
                        }
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                if self.selectedVoiceModelID == model.id {
                    self.configureSTT { provider in _ = try? await provider.prepare() }
                    await self.sttBarrier?.value
                }
                guard self.modelDownloadAttempt == attempt || self.modelDownloadAttempt == nil else { return }
                self.refreshVoiceModels()
                if self.modelDownloadAttempt == attempt { self.endModelDownload() }
            } catch is CancellationError {
                if self?.modelDownloadAttempt == attempt { self?.endModelDownload() }
            } catch {
                guard let self, self.modelDownloadAttempt == attempt else { return }
                self.endModelDownload(error: error.localizedDescription)
            }
        }
    }

    private func endModelDownload(error: String? = nil) {
        modelDownloadAttempt = nil
        modelDownloadTask = nil
        downloadingVoiceModelID = nil
        modelDownloadProgress = nil
        modelDownloadError = error
    }

    public func setIslandPosition(_ preset: IslandPositionPreset) {
        islandPosition = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "islandPositionPreset")
        if preset != .custom {
            UserDefaults.standard.removeObject(forKey: "islandCustomXRatio")
            UserDefaults.standard.removeObject(forKey: "islandCustomYRatio")
        }
        onIslandPositionPresetChanged?(preset)
    }

    public func centerIsland() {
        setIslandPosition(.bottomCenter)
        onCenterIslandRequested?()
    }

    public func hideToBackground() {
        pendingPermissionPane = nil
        stopOrPause()
        clearConsentState()
        hovered = false
        isExpanded = false
        onHideIslandRequested?()
    }

    public var activeAgentDisplayName: String {
        if let item = Self.allSubscriptionProviders.first(where: { $0.id == selectedProviderID }) {
            return item.title
        }
        if let api = DirectAPI(rawValue: selectedProviderID) { return api.title }
        if selectedProviderID == "openai-api" { return "OpenAI API" }
        if selectedProviderID == OpenCodeGoProvider.id { return "OpenCode Go" }
        return selectedProviderID == "acp-custom" ? (customACPName.isEmpty ? "Custom ACP" : customACPName) : "Agent"
    }

    public func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        ambientToast = nil
    }

    @Published public var voiceShortcut: String?
    @Published public var composerRegistered = false
    @Published public var hasAudio = false
    @Published public var needsConsent = false
    @Published public var consentNotice: String?
    @Published public private(set) var pendingVisionInstruction: String?
    @Published public var accessNotice: String?
    @Published public private(set) var sharing = false
    @Published private var subscriptionVision: Bool = {
        if UserDefaults.standard.object(forKey: "liveSubscriptionVision") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "liveSubscriptionVision")
    }()
    @Published public private(set) var observationCount = 0
    @Published public private(set) var observationAttempts = 0
    private var liveVisionTask: Task<Void, Never>?
    private var visionEpoch = 0
    private var providerEpoch = 0
    private var changingProvider = false

    public var supportsRememberedVision: Bool { true }
    public var remembersVision: Bool { supportsRememberedVision && subscriptionVision }

    public func rememberVision(_ enabled: Bool) {
        guard supportsRememberedVision, signingIn == nil else { return }
        subscriptionVision = enabled
        UserDefaults.standard.set(enabled, forKey: "liveSubscriptionVision")
        if enabled {
            if isListening || needsConsent { allowScreenForSession(fromVoice: isListening) }
        } else {
            revokeScreenInternal(silent: true)
        }
    }

    private static var pointerDisplayID: UInt32? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?
            .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
    }

    // Keep local ScreenCaptureKit frames hot in RAM (zero cloud tokens) at 5 FPS (200 ms,
    // staying strictly within the 250 ms fresh-frame window while halving WindowServer/GPU work).
    private func startLiveVision() {
        guard live, isListening, sharing, !changingProvider, signingIn == nil, liveVisionTask == nil else { return }
        visionEpoch &+= 1
        let epoch = visionEpoch
        liveVisionTask = Task { [weak self, screenService] in
            await screenService.selectDisplay(Self.pointerDisplayID)
            guard !Task.isCancelled, self?.visionEpoch == epoch else { return }
            await screenService.startContinuousCapture(intervalMs: 200)
            guard !Task.isCancelled, self?.visionEpoch == epoch else { return }
            while !Task.isCancelled, self?.visionEpoch == epoch {
                let multiDisplay = NSScreen.screens.count > 1
                do { try await Task.sleep(for: .milliseconds(multiDisplay ? 500 : 3_000)) } catch { return }
                if multiDisplay, self?.turn == nil, let current = Self.pointerDisplayID {
                    await screenService.selectDisplay(current)
                }
            }
        }
    }

    private func stopLiveVision() {
        visionEpoch &+= 1
        liveVisionTask?.cancel()
        liveVisionTask = nil
        observationCount = 0
        observationAttempts = 0
        let stoppedEpoch = visionEpoch
        Task { [weak self, engine, screenService] in
            await engine.stopLiveObservation()
            if let self, self.visionEpoch != stoppedEpoch { return }
            await screenService.stopContinuousCapture()
        }
    }

    // A one-shot voice request can still need the last frames after the mic closes.
    // Only the last owner (decode, then possibly a turn) releases the stream.
    private func finishOneShotVisionIfNeeded() {
        guard !live, !isListening, decodeTask == nil, turn == nil, liveVisionTask != nil else { return }
        sharing = false
        stopLiveVision()
    }

    @Published public var microphoneStarting = false
    public var onClearOverlay: (() -> Void)?
    public var onClickCompleted: (() -> Void)?
    private var turn: Task<Void, Never>?
    private var decodeTask: Task<Void, Never>?
    private var micStart: Task<Void, Never>?
    private var consentDismissTask: Task<Void, Never>?
    private var pendingVisionVoiceMs: Double?
    // Bound to the exact consent request. Resuming it must not repeat a completed local step.
    private var pendingLocalProgress: String?
    private var pendingConfirmationGeneration: Int?
    private var activeEngineTurnGeneration: Int?
    private var lastOverlayReply: String?
    private var activeLocalAction: FastLocalAction?
    private var lastTurnWasVoice = false
    private var generation = 0

    public func refreshAccess() {
        let status = PermissionsManager.currentStatus()
        if let pane = pendingPermissionPane,
           (pane == "Privacy_Accessibility" && status.accessibility) ||
           (pane == "Privacy_ScreenCapture" && status.screenRecording) ||
           (pane == "Privacy_Microphone" && status.microphone == "authorized") {
            restorePermissionsStep()
        }
        guard status != permissions else { return }
        let changedAX = permissions.accessibility != status.accessibility
        permissions = status
        if changedAX { installMonitor() }
        if status.microphone != "authorized" && isListening { stopOrPause() }
        if status.screenRecording && status.accessibility { accessNotice = nil }
        else if sharing { revokeScreenInternal(silent: false) }
    }

    private func installMonitor() {
        physicalMonitor.start { [weak self] escape in
            guard let self else { return }
            if escape {
                if self.turn != nil || self.decodeTask != nil || self.sharing || self.isListening || self.microphoneStarting || self.pendingConfirmation != nil || self.needsConsent || self.pendingVisionInstruction != nil || self.consentNotice != nil || self.state != .idle {
                    SoundFeedback.shared.playCancel()
                    self.stopOrPause()
                    if self.isExpanded { self.collapseComposer() }
                } else {
                    self.dismissToast()
                    self.onClearOverlay?()
                    if self.isExpanded { self.collapseComposer() }
                }
            } else {
                if self.activeLocalAction != nil || self.turn != nil || self.pendingConfirmation != nil || self.activeEngineTurnGeneration != nil {
                    self.cancelExecutionKeepMic()
                }
                Task {
                    await self.engine.notifyPhysicalUserInput()
                    await self.inputController.releaseAllHeldInputs()
                }
            }
        }
    }

    public func showModelFolder() {
        let models = CohereSTTProvider.defaultURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
            collapseComposer()
            NSWorkspace.shared.open(models)
        } catch {
            accessNotice = "Could not open the local Models folder."
        }
    }

    private var pendingPermissionPane: String?

    private func restorePermissionsStep() {
        pendingPermissionPane = nil
        guard showingWelcome, onboardingStep == .permissions, !isExpanded else { return }
        isExpanded = true
        onExpandStateChanged?(true)
    }

    public func requestAccess(_ pane: String) {
        // Yield space to TCC without treating Allow as completion or dismissal.
        if showingWelcome && onboardingStep == .permissions {
            pendingPermissionPane = pane
            isExpanded = false
            onExpandStateChanged?(false)
        } else if isExpanded {
            collapseComposer()
        }
        refreshAccess()
        if pane == "Privacy_ScreenCapture", !permissions.screenRecording {
            PermissionsManager.requestScreenRecording()
        } else if pane == "Privacy_Accessibility", !permissions.accessibility {
            PermissionsManager.requestAccessibilityPrompt()
        } else if pane == "Privacy_Microphone", permissions.microphone == "notDetermined" {
            Task {
                _ = await PermissionsManager.requestMicrophone()
                refreshAccess()
                if pendingPermissionPane == pane { restorePermissionsStep() }
            }
            return
        }
        PermissionsManager.openPrivacyPane(pane)
    }

    public func shutdown() async {
        modelDownloadTask?.cancel()
        stopOrPause()
        startupWarmupTask?.cancel()
        startupWarmupTask = nil
        safetySyncTask?.cancel()
        safetySyncTask = nil
        cancelVoicePrearm(resetCooldown: false)
        permissionPollTask?.cancel()
        permissionPollTask = nil
        activityLabelTask?.cancel()
        activityLabelTask = nil
        toastDismissTask?.cancel()
        toastDismissTask = nil
        consentDismissTask?.cancel()
        consentDismissTask = nil
        if let observer = didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            didBecomeActiveObserver = nil
        }
        physicalMonitor.stop()
        await engine.stopLiveObservation()
        cancelLogin()
        if await engine.currentState() != .idle { await engine.interrupt(reason: "Cloudglide quit") }
        await activeProvider.shutdown()
        await sttBarrier?.value
        await sttProvider.close()
    }

    public func restart() {
        stopOrPause()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["gui", "--after-restart", String(ProcessInfo.processInfo.processIdentifier)]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, _ in
            if app != nil { terminateAfterRelaunch() }
        }
    }

    @Published public private(set) var live = false
    private var partialJob: Task<Void, Never>?
    private var heldSpeech: (samples: [Float], end: Double)?
    private var holdExceededLimit = false
    private var speechID = 0
    private var speechCancelled = false
    private var nativeStreamSession: NativeStreamSession?

    /// One producer on the main actor and one consumer for the lifetime of an utterance.
    /// Installing the session synchronously also protects the provider during the capability probe.
    private struct NativeStreamSession {
        let speechID: Int
        let input: AsyncStream<[Float]>.Continuation
        let worker: Task<STTResult?, Error>
        var chunkSampleCount = 0
        var capturePrefix: [Float] = []
    }

    deinit {
        nativeStreamSession?.worker.cancel()
        nativeStreamSession?.input.finish()
    }

    // Settings, model changes and stream teardown must be applied in submission order.
    // Actor isolation alone does not serialize operations across their suspension points.
    private func configureSTT(_ update: @escaping @Sendable (any VoiceTranscriber) async -> Void) {
        sttBarrier = Task { [sttBarrier, sttProvider] in
            await sttBarrier?.value
            await update(sttProvider)
        }
    }

    private func startNativeStream() {
        cancelNativeStream()
        startupWarmupTask?.cancel()
        startupWarmupTask = nil
        let id = speechID
        let (chunks, input) = AsyncStream<[Float]>.makeStream()
        let worker = Task<STTResult?, Error> { [weak self, sttProvider, sttBarrier] in
            defer {
                if self?.nativeStreamSession?.speechID == id { self?.nativeStreamSession = nil }
            }
            await sttBarrier?.value
            do {
                try Task.checkCancellation()
                let supported = await sttProvider.supportsNativeStreaming()
                try Task.checkCancellation()
                guard supported else { return nil }
                try await sttProvider.beginStream(languageHint: nil)
                for await chunk in chunks {
                    try Task.checkCancellation()
                    let snapshot = try await sttProvider.feedStream(chunk)
                    try Task.checkCancellation()
                    guard let self, self.speechID == id else { throw CancellationError() }
                    let text = snapshot.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if self.decodeTask == nil, text != self.partialTranscript {
                        self.publishPartial(text)
                    }
                }
                try Task.checkCancellation()
                let final = try await sttProvider.finalizeStream()
                try Task.checkCancellation()
                return final.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : final
            } catch {
                await sttProvider.resetStream()
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                return nil
            }
        }
        nativeStreamSession = NativeStreamSession(speechID: id, input: input, worker: worker)
    }

    package func handleStreamingAudioChunk(_ samples: [Float]) {
        guard !samples.isEmpty, let session = nativeStreamSession, session.speechID == speechID,
              session.capturePrefix.isEmpty, decodeTask == nil else { return }
        // Never finalize truncated audio if a producer exceeds the VAD's utterance budget.
        guard samples.count <= SpeechVADEngine.maxUtteranceSamples - session.chunkSampleCount else {
            cancelNativeStream()
            return
        }
        nativeStreamSession?.chunkSampleCount += samples.count
        session.input.yield(samples)
    }

    /// The current VAD emits cumulative previews, candidates and a final clip. Feed only
    /// their new suffix until capture provides incremental chunks. Never mix the two sources.
    private func offerCaptureSnapshot(_ samples: [Float]) {
        guard let session = nativeStreamSession, session.speechID == speechID,
              session.chunkSampleCount == 0, decodeTask == nil else { return }
        let prefix = session.capturePrefix
        guard samples.count <= SpeechVADEngine.maxUtteranceSamples,
              samples.count >= prefix.count, samples.prefix(prefix.count) == prefix[...] else {
            // A trimmed/revised clip must be decoded from scratch.
            cancelNativeStream()
            return
        }
        guard samples.count > prefix.count else { return }
        nativeStreamSession?.capturePrefix = samples
        session.input.yield(prefix.isEmpty ? samples : Array(samples.dropFirst(prefix.count)))
    }

    private func cancelNativeStream() {
        guard let session = nativeStreamSession else { return }
        nativeStreamSession = nil
        session.worker.cancel()
        session.input.finish()
        // The worker resets even if cancelled mid-feed. The next begin waits for that reset.
        configureSTT { _ in _ = await session.worker.result }
    }

    private func publishPartial(_ text: String) {
        if !text.isEmpty { observeSpeculative(text) }
        if partialTranscript != text { partialTranscript = text }
        if pendingConfirmation == nil, decodeTask == nil, state != .listening(partialTranscript: text) {
            state = .listening(partialTranscript: text)
        }
    }

    private var speculationUtterance: UInt64 = 0
    private var endpointCandidate: EndpointCandidate?

    private var endpointCandidateToken = 0

    /// A transcription of the audio the voice detector expects to finalize, started at the
    /// first 200 ms of trailing silence instead of the 420-560 ms endpoint.
    private struct EndpointCandidate {
        let token: Int
        let speechID: Int
        let samples: [Float]
        let job: Task<STTResult?, Never>
    }

    static let speculativePrewarmKey = "speculativePrewarm"

    private static func makeSpeculationController() -> SpeculationController? {
        guard UserDefaults.standard.object(forKey: speculativePrewarmKey) as? Bool ?? true else { return nil }
        return SpeculationController(effects: SpeculativePrewarmer())
    }

    private func beginSpeculation() {
        guard let speculation else { return }
        speculationUtterance &+= 1
        let id = speculationUtterance
        Task { await speculation.beginUtterance(id) }
    }

    private func observeSpeculative(_ text: String) {
        guard let speculation, pendingConfirmation == nil else { return }
        let id = speculationUtterance
        Task { await speculation.observePartial(text, utterance: id) }
    }

    private func finalizeSpeculation(_ text: String) {
        guard let speculation else { return }
        let id = speculationUtterance
        Task { await speculation.finalize(text, utterance: id) }
    }

    private func cancelSpeculation() {
        discardEndpointCandidate()
        guard let speculation else { return }
        let id = speculationUtterance
        Task { await speculation.cancel(utterance: id) }
    }

    /// Re-warms the local Metal STT runtime asynchronously at `.utility` priority if it was
    /// unloaded during idle memory pressure, so weights are hot before speech ends.
    public func prearmVoiceCapture() {
        prearmVoiceCapture(bypassCooldown: true)
    }

    private func prearmVoiceCapture(bypassCooldown: Bool) {
        guard voicePrearmTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !bypassCooldown && (now - lastVoicePrearmUptime) < Self.hoverPrearmCooldownSeconds {
            return
        }
        lastVoicePrearmUptime = now
        voicePrearmScheduledCount &+= 1
        let token = UUID()
        voicePrearmToken = token
        let testHandler = voicePrearmHandlerForTesting
        voicePrearmTask = Task(priority: .utility) { [weak self, sttProvider] in
            defer {
                if let self, self.voicePrearmToken == token {
                    self.voicePrearmTask = nil
                    self.voicePrearmToken = nil
                }
            }
            if let testHandler {
                await testHandler()
                return
            }
            guard !Task.isCancelled else { return }
            guard await sttProvider.isAvailable() else { return }
            guard !Task.isCancelled else { return }
            if !(await sttProvider.isModelLoaded()) {
                _ = try? await sttProvider.prepare()
            }
        }
    }

    private func cancelVoicePrearm(resetCooldown: Bool) {
        voicePrearmTask?.cancel()
        voicePrearmTask = nil
        voicePrearmToken = nil
        if resetCooldown {
            lastVoicePrearmUptime = -.infinity
        }
    }

    package func startEndpointCandidate(_ samples: [Float]) {
        guard !speechCancelled, decodeTask == nil else { return }
        offerCaptureSnapshot(samples)
        guard nativeStreamSession?.speechID != speechID else { return }
        // Abort any obsolete partial preview immediately so the Metal STT queue
        // prioritizes the full endpoint candidate instead of finishing an older clip.
        partialJob?.cancel()
        partialJob = nil
        discardEndpointCandidate()
        endpointCandidateToken &+= 1
        let token = endpointCandidateToken
        let job = Task<STTResult?, Never> { [sttProvider, sttBarrier] in
            await sttBarrier?.value
            guard !Task.isCancelled else { return nil }
            return try? await sttProvider.transcribe(samples: samples, languageHint: nil)
        }
        endpointCandidate = EndpointCandidate(token: token, speechID: speechID, samples: samples, job: job)
        Task { [weak self] in
            guard let text = await job.value?.text, !text.isEmpty,
                  let self, self.endpointCandidate?.token == token else { return }
            if self.decodeTask == nil { self.publishPartial(text) }
        }
    }

    /// Cancelling before the recognizer picks the job up skips the decode entirely.
    private func discardEndpointCandidate() {
        endpointCandidate?.job.cancel()
        endpointCandidate = nil
    }

    /// The candidate's transcript when the final clip is exactly the audio it already decoded.
    private func takeEndpointCandidate(matching samples: [Float]) -> Task<STTResult?, Never>? {
        guard let candidate = endpointCandidate,
              candidate.speechID == speechID,
              candidate.samples.count == samples.count,
              candidate.samples == samples else {
            discardEndpointCandidate()
            return nil
        }
        endpointCandidate = nil
        return candidate.job
    }

    public func startLive() {
        prearmVoiceCapture()
        refreshAccess()
        guard permissions.screenRecording, permissions.accessibility else { return }
        clearConsentState()
        cancelWork()
        live = true
        sharing = true
        beginMic()
    }

    package static func normalizedVoiceHotkeyMode(_ raw: String?) -> String {
        switch raw {
        case "pushToTalk": "pushToTalk"
        case "toggle": "toggle"
        default: "hybrid"
        }
    }

    public func setVoiceHotkeyMode(_ raw: String) {
        let normalized = Self.normalizedVoiceHotkeyMode(raw)
        guard normalized != voiceHotkeyModeRaw else { return }
        voiceHotkeyModeRaw = normalized
        UserDefaults.standard.set(normalized, forKey: "voiceHotkeyMode")
        onVoiceHotkeyModeChanged?(normalized)
    }

    public func setFastLocalActionsEnabled(_ enabled: Bool) {
        fastLocalActionsEnabled = enabled
    }

    nonisolated package static func normalizedSafetyMode(_ raw: String?) -> String {
        SafetyMode.normalized(raw).rawValue
    }

    public func setSafetyMode(_ mode: String) {
        safetyModeRaw = Self.normalizedSafetyMode(mode)
    }

    private func syncSafetyModeToEngine() {
        let mode = SafetyMode.normalized(safetyModeRaw)
        let previous = safetySyncTask
        safetySyncTask = Task { [engine] in
            await previous?.value
            await engine.setSafetyMode(mode)
        }
    }

    public func setSoundEffectsEnabled(_ enabled: Bool) {
        soundEffectsEnabled = enabled
    }

    public func setCleanTranscriptEnabled(_ enabled: Bool) {
        cleanTranscriptEnabled = enabled
    }

    package static func normalizedCodexReasoningEffort(_ raw: String?) -> String {
        guard let effort = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              codexReasoningEfforts.contains(effort) else { return "low" }
        return effort
    }

    public func setCodexReasoningEffort(_ effort: String) {
        codexReasoningEffort = Self.normalizedCodexReasoningEffort(effort)
    }

    public func toggleVoiceListening() {
        // If user presses Ctrl+Space right as they finish speaking, immediately flush & send their utterance
        // instead of discarding it; pressing again while idle stops listening cleanly.
        if isListening, audioCapture.finishUtterance() {
            return
        }
        if live || microphoneStarting || isListening { stopOrPause(); return }
        startVoiceSession(forPushToTalk: false)
    }

    private func makeAudioCallbacks() -> AudioCaptureService.Callbacks {
        AudioCaptureService.Callbacks(
            onAudioLevel: { [weak self] level in
                guard let self else { return }
                if !self.hasAudio { self.hasAudio = true }
                self.audioMeter.update(level)
            },
            onSpeechStart: { [weak self] in self?.userBeganSpeaking() },
            onPreview: { [weak self] samples in self?.preview(samples) },
            onEndpointCandidate: { [weak self] samples in self?.startEndpointCandidate(samples) },
            onEndpointCandidateRevoked: { [weak self] in self?.discardEndpointCandidate() },
            onUtteranceAudioReady: { [weak self] samples, end in self?.receiveUtterance(samples, end: end) },
            onStreamingAudioChunk: { [weak self] samples in self?.handleStreamingAudioChunk(samples) }
        )
    }

    package static func parseCustomVocabulary(_ raw: String) -> [String] {
        CohereSTTProvider.parseCustomVocabulary(raw)
    }

    package func effectiveSTTVocabularyHints(runningApps: [String]? = nil) -> [String] {
        let apps = runningApps ?? NSWorkspace.shared.runningApplications
            .filter { running in
                running.activationPolicy == .regular
                    && !running.isTerminated
                    && !AccessibilityService.isForbiddenBundleID(running.bundleIdentifier ?? "")
            }
            .compactMap(\.localizedName)
        let terms = Self.parseCustomVocabulary(customVoiceVocabulary) + ["Cloudglide"] + apps
        return CohereSTTProvider.normalizeVocabularyTerms(terms)
    }

    private func refreshSTTVocabularyHints() {
        let userTerms = Self.parseCustomVocabulary(customVoiceVocabulary)
        let runningApps = NSWorkspace.shared.runningApplications
            .filter { running in
                running.activationPolicy == .regular
                    && !running.isTerminated
                    && !AccessibilityService.isForbiddenBundleID(running.bundleIdentifier ?? "")
            }
            .compactMap(\.localizedName)
        let dynamicTerms = ["Cloudglide"] + runningApps
        configureSTT { sttProvider in
            await sttProvider.setUserVocabularyTerms(userTerms)
            await sttProvider.setVocabularyHint(dynamicTerms)
        }
    }

    public func beginPushToTalk() {
        guard !isPushToTalkActive else { return }
        prearmVoiceCapture()
        refreshSTTVocabularyHints()
        if isListening {
            heldSpeech = nil
            holdExceededLimit = false
            isPushToTalkActive = true
            enteredViaPushToTalk = false
            try? audioCapture.beginPushToTalk(callbacks: makeAudioCallbacks())
            if isExpanded { collapseComposer() }
            SoundFeedback.shared.playPushToTalkStart()
            return
        }
        if microphoneStarting {
            isPushToTalkActive = true
            enteredViaPushToTalk = true
            return
        }
        startVoiceSession(forPushToTalk: true)
    }

    private func startVoiceSession(forPushToTalk: Bool) {
        prearmVoiceCapture()
        refreshAccess()
        clearConsentState()
        cancelWork()
        if forPushToTalk {
            isPushToTalkActive = true
            enteredViaPushToTalk = true
        }
        live = true
        if remembersVision && permissions.screenRecording && permissions.accessibility && signingIn == nil {
            sharing = true
        }
        beginMic(forPushToTalk: forPushToTalk)
    }

    private func receiveUtterance(_ samples: [Float], end: Double) {
        // The VAD can finish a phrase during a pause with the key still down.
        // Keep it until release, bounded by the same limit as a single utterance.
        guard !speechCancelled, !holdExceededLimit else { return }
        guard isPushToTalkActive || heldSpeech != nil else {
            decode(samples, end: end)
            return
        }
        if (heldSpeech?.samples.count ?? 0) + samples.count > SpeechVADEngine.maxUtteranceSamples {
            // Never send a truncated command or close a borrowed continuous session.
            heldSpeech = nil
            holdExceededLimit = true
        } else if heldSpeech == nil {
            heldSpeech = (samples, end)
        } else {
            // The current native session covers only the last phrase of this hold.
            cancelNativeStream()
            heldSpeech?.samples.append(contentsOf: samples)
            heldSpeech?.end = end
        }
    }

    public func endPushToTalk() {
        guard isPushToTalkActive || enteredViaPushToTalk else { return }
        let shouldStopMic = enteredViaPushToTalk
        isPushToTalkActive = false
        enteredViaPushToTalk = false
        if microphoneStarting {
            micStart?.cancel()
            micStart = nil
            microphoneStarting = false
            SoundFeedback.shared.playPushToTalkEnd()
            if shouldStopMic {
                endLive()
                stopListening(silent: true)
                state = .idle
            }
            return
        }
        SoundFeedback.shared.playPushToTalkEnd()
        // endPushToTalk delivers the final clip synchronously with 0 ms silence wait.
        // Closing the input must leave that decode, its generation and speculation intact.
        let flushed = audioCapture.endPushToTalk()
        let buffered = heldSpeech
        heldSpeech = nil
        if let buffered { decode(buffered.samples, end: buffered.end) }
        if shouldStopMic {
            stopCapture()
            live = false
        }
        if holdExceededLimit || (shouldStopMic && !flushed && buffered == nil) {
            cancelVoiceRecognition()
            if shouldStopMic {
                sharing = false
                stopLiveVision()
                if case .listening = state { state = .idle }
            }
            if holdExceededLimit {
                holdExceededLimit = false
                fail("That recording was too long. Try a shorter request.")
            }
        }
    }

    private func beginMic(forPushToTalk: Bool = false) {
        let token = generation
        if isExpanded { collapseComposer() }
        microphoneStarting = true
        state = .thinking(label: "Starting microphone")
        micStart = Task { [weak self] in
            guard let self else { return }
            defer {
                if token == generation && !Task.isCancelled {
                    microphoneStarting = false
                    micStart = nil
                    if !isListening { resetPushToTalk() }
                }
            }
            let currentState = await engine.currentState()
            guard token == generation, !Task.isCancelled else { return }
            if currentState != .idle { await engine.interrupt(reason: "New instruction") }
            guard token == generation, !Task.isCancelled else { return }
            await sttBarrier?.value
            let available = await sttProvider.isAvailable()
            guard token == generation, !Task.isCancelled else { return }
            guard available else {
                endLive()
                fail("Voice model missing. Press ⌘⇧J to type.")
                return
            }
            refreshAccess()
            if permissions.microphone == "notDetermined" {
                _ = await PermissionsManager.requestMicrophone()
                guard token == generation, !Task.isCancelled else { return }
                refreshAccess()
            }
            if (forPushToTalk || enteredViaPushToTalk) && !isPushToTalkActive {
                endLive()
                state = .idle
                return
            }
            guard permissions.microphone == "authorized" else {
                endLive()
                fail("Allow microphone access in System Settings.")
                PermissionsManager.openPrivacyPane("Privacy_Microphone")
                return
            }
            do {
                refreshSTTVocabularyHints()
                let callbacks = makeAudioCallbacks()
                if forPushToTalk || isPushToTalkActive {
                    try audioCapture.beginPushToTalk(callbacks: callbacks)
                } else {
                    try audioCapture.start(callbacks: callbacks)
                }
                isListening = true
                if forPushToTalk || enteredViaPushToTalk {
                    SoundFeedback.shared.playPushToTalkStart()
                } else {
                    SoundFeedback.shared.playVoiceStart()
                }
                state = .listening(partialTranscript: "")
                startLiveVision()
            } catch {
                endLive()
                fail("Microphone unavailable. Check your audio input.")
            }
        }
    }

    package func userBeganSpeaking() {
        holdActivityLabel(nil)
        speechID &+= 1
        speechCancelled = false
        discardEndpointCandidate()
        beginSpeculation()
        if sharing { Task { [engine] in await engine.pauseLiveObservationForSpeech() } }
        partialJob?.cancel()
        partialJob = nil
        decodeTask?.cancel()
        decodeTask = nil
        partialTranscript = ""
        if heldSpeech == nil {
            startNativeStream()
        } else {
            cancelNativeStream()
        }
        if pendingConfirmation != nil {
            return
        }
        if needsConsent || pendingVisionInstruction != nil {
            dismissToast()
            state = .listening(partialTranscript: "")
            return
        }
        generation &+= 1
        turn?.cancel()
        turn = nil
        activeLocalAction = nil
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        dismissToast()
        onClearOverlay?()
        state = .listening(partialTranscript: "")
        Task {
            if await engine.currentState() != .idle { await engine.interrupt(reason: "New speech") }
            await inputController.releaseAllHeldInputs()
        }
    }

    package func preview(_ samples: [Float]) {
        guard !speechCancelled, partialJob == nil, endpointCandidate == nil, decodeTask == nil else { return }
        offerCaptureSnapshot(samples)
        guard nativeStreamSession?.speechID != speechID else { return }
        let id = speechID
        partialJob = Task {
            await sttBarrier?.value
            guard !Task.isCancelled, id == speechID else { return }
            let partial = try? await sttProvider.transcribe(samples: samples, languageHint: nil)
            guard !Task.isCancelled, id == speechID else { return }
            partialJob = nil
            if let text = partial?.text, !text.isEmpty { publishPartial(text) }
        }
    }

    private static let shareScreenCommands: Set<String> = [
        "compartir pantalla", "comparte pantalla",
        "comparte mi pantalla", "comparte la pantalla",
        "compartir mi pantalla", "compartir la pantalla",
        "activar compartir pantalla", "activa compartir pantalla",
        "empezar a compartir pantalla", "empieza a compartir pantalla",
        "share screen", "share my screen", "start sharing"
    ]

    private static let stopSharingCommands: Set<String> = [
        "dejar de compartir", "deja de compartir",
        "dejar de compartir pantalla", "deja de compartir pantalla",
        "deja de ver mi pantalla", "deja de ver la pantalla",
        "no compartas pantalla", "no compartas mi pantalla",
        "no compartir pantalla", "no compartir", "no compartas",
        "para de compartir", "para de compartir pantalla",
        "stop sharing", "stop sharing screen"
    ]

    private static let cancelCommands: Set<String> = [
        "cancel", "cancel action", "cancelar", "cancela",
        "cancelar accion", "cancelar la accion", "cancela la accion",
        "stop", "para", "detente",
        "no", "no confirmo", "no permitir", "no permitas",
        "denegar", "deniega", "rechazar", "rechaza",
        "abortar", "aborta", "no gracias"
    ]

    private static let voiceWhitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)
    private static let voiceLeadingFillerRegex = try! NSRegularExpression(
        pattern: #"(?i)^(?:(?:hey|ey|oye|eh|cloudglide|please|por favor|porfa)[,\s]+)+"#
    )
    private static let voiceTrailingFillerRegex = try! NSRegularExpression(
        pattern: #"(?i)[,\s]+(?:please|por favor|porfa)$"#
    )
    private static let voiceTrimCharacterSet = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)

    private static func replaceMatches(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func normalizeVoiceCommand(_ text: String) -> String {
        var normalized = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .trimmingCharacters(in: voiceTrimCharacterSet)
        normalized = replaceMatches(voiceWhitespaceRegex, in: normalized, with: " ")
        normalized = replaceMatches(voiceLeadingFillerRegex, in: normalized, with: "")
        normalized = replaceMatches(voiceTrailingFillerRegex, in: normalized, with: "")
        normalized = normalized.trimmingCharacters(in: voiceTrimCharacterSet)
        return replaceMatches(voiceWhitespaceRegex, in: normalized, with: " ")
    }

    @discardableResult
    package func decode(_ samples: [Float], end: Double) -> Task<Void, Never> {
        partialJob?.cancel()
        partialJob = nil
        decodeTask?.cancel()
        decodeTask = nil
        let currentSpeechID = speechID
        let confirmSnapshot = pendingConfirmation
        let confirmGenSnapshot = pendingConfirmationGeneration
        let token = generation
        let candidateJob = takeEndpointCandidate(matching: samples)
        offerCaptureSnapshot(samples)
        let stream = nativeStreamSession?.speechID == currentSpeechID ? nativeStreamSession : nil
        stream?.input.finish()
        if confirmSnapshot == nil {
            state = .thinking(label: "Transcribing")
        }
        let task = Task { [weak self, sttBarrier] in
            guard let self else { return }
            defer {
                if currentSpeechID == self.speechID && !Task.isCancelled {
                    self.decodeTask = nil
                    self.finishOneShotVisionIfNeeded()
                }
            }
            do {
                let early: STTResult? = try await withTaskCancellationHandler {
                    if let result = try await stream?.worker.value { return result }
                    try Task.checkCancellation()
                    return await candidateJob?.value
                } onCancel: {
                    stream?.worker.cancel()
                    candidateJob?.cancel()
                }
                try Task.checkCancellation()
                let result: STTResult
                if let early {
                    result = early
                } else {
                    await sttBarrier?.value
                    try Task.checkCancellation()
                    result = try await self.sttProvider.transcribe(samples: samples, languageHint: nil)
                }
                guard !Task.isCancelled, currentSpeechID == self.speechID, self.generation == token else { return }
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                self.finalizeSpeculation(text)
                if !self.partialTranscript.isEmpty { self.partialTranscript = "" }
                guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
                    if self.pendingConfirmation == nil {
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    }
                    return
                }
                let command = Self.normalizeVoiceCommand(text)
                if VoiceSleepClassifier.shouldStopVoiceSession(text) {
                    self.stopOrPause()
                    return
                }
                if let activePending = self.pendingConfirmation, let activeGen = self.pendingConfirmationGeneration {
                    let matchesPending = confirmSnapshot?.id == activePending.id
                        && confirmGenSnapshot == activeGen
                        && activeGen == self.generation
                    if Self.stopSharingCommands.contains(command) {
                        self.revokeScreen()
                        return
                    }
                    switch ConfirmationIntentClassifier.classify(text, pending: activePending) {
                    case .approve:
                        self.confirmationNeedsClarification = false
                        if matchesPending {
                            self.respondToConfirmation(approved: true, expectedID: activePending.id, expectedGeneration: activeGen)
                        }
                        return
                    case .deny:
                        self.confirmationNeedsClarification = false
                        if matchesPending {
                            self.respondToConfirmation(approved: false, expectedID: activePending.id, expectedGeneration: activeGen)
                        } else {
                            self.pendingConfirmation = nil
                            self.pendingConfirmationGeneration = nil
                            self.cancelExecutionKeepMic()
                            Task { await self.engine.interrupt(reason: "Action canceled") }
                        }
                        return
                    case .ambiguous:
                        // Ask for clarification without executing or cancelling the pending action.
                        self.prefersSpanishUI = ConfirmationIntentClassifier.looksSpanish(text)
                        self.confirmationNeedsClarification = true
                        return
                    case .newInstruction:
                        if Self.shareScreenCommands.contains(command) {
                            return
                        }
                        self.confirmationNeedsClarification = false
                        self.pendingConfirmation = nil
                        self.pendingConfirmationGeneration = nil
                        self.send(text, voiceMs: MonotonicClock.nowMs() - end, fromVoice: true)
                        return
                    }
                }
                if Self.shareScreenCommands.contains(command) {
                    self.allowScreenForSession(fromVoice: true)
                    return
                }
                if Self.stopSharingCommands.contains(command) {
                    if self.sharing {
                        self.revokeScreen()
                    } else if self.needsConsent || self.pendingVisionInstruction != nil {
                        self.clearConsentState()
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                        self.showAmbientToast("Canceled. Still listening.")
                    } else {
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    }
                    return
                }
                if Self.cancelCommands.contains(command) {
                    if self.needsConsent || self.pendingVisionInstruction != nil {
                        self.clearConsentState()
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                        self.showAmbientToast("Canceled. Still listening.")
                    } else if self.activeLocalAction != nil || self.turn != nil || self.activeEngineTurnGeneration != nil {
                        self.cancelExecutionKeepMic()
                        Task {
                            await self.engine.interrupt(reason: "Canceled by voice")
                            await self.inputController.releaseAllHeldInputs()
                        }
                    } else {
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    }
                    return
                }
                if (self.needsConsent || self.pendingVisionInstruction != nil),
                   ConfirmationIntentClassifier.classify(text) == .approve {
                    self.showConsentNotice("Screen off")
                    self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    return
                }
                if ["open keyboard", "text mode", "start typing", "escribir", "abre el teclado", "modo texto"].contains(command) {
                    self.clearConsentState()
                    self.stopOrPause()
                    self.openComposer()
                    return
                }
                self.send(text, voiceMs: MonotonicClock.nowMs() - end, fromVoice: true)
            } catch is CancellationError {
                guard !Task.isCancelled, currentSpeechID == self.speechID, self.generation == token else { return }
                self.cancelSpeculation()
                self.partialTranscript = ""
                if self.pendingConfirmation == nil {
                    self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                }
            } catch {
                guard !Task.isCancelled, currentSpeechID == self.speechID, self.generation == token else { return }
                self.cancelSpeculation()
                self.partialTranscript = ""
                if self.pendingConfirmation == nil {
                    self.fail("I couldn't hear that clearly. Try again.")
                }
            }
        }
        decodeTask = task
        return task
    }

    private func endLive() {
        sharing = false
        live = false
        stopLiveVision()
    }

    private func resetPushToTalk() {
        if isPushToTalkActive { isPushToTalkActive = false }
        enteredViaPushToTalk = false
        heldSpeech = nil
        holdExceededLimit = false
    }

    private func stopCapture() {
        partialJob?.cancel()
        partialJob = nil
        audioCapture.stop()
        isListening = false
        hasAudio = false
        audioMeter.reset()
    }

    public func stopListening() {
        endLive()
        stopListening(silent: false)
    }

    private func stopListening(silent: Bool) {
        let wasListening = isListening
        resetPushToTalk()
        micStart?.cancel()
        micStart = nil
        microphoneStarting = false
        stopCapture()
        cancelVoiceRecognition()
        if wasListening && !silent { SoundFeedback.shared.playVoiceStop() }
    }

    private func cancelVoiceRecognition() {
        // Capture may still deliver the end of a cancelled utterance while the mic stays open.
        speechCancelled = true
        heldSpeech = nil
        let wasDecoding = decodeTask != nil
        partialJob?.cancel()
        partialJob = nil
        decodeTask?.cancel()
        decodeTask = nil
        cancelNativeStream()
        cancelSpeculation()
        partialTranscript = ""
        let resting: AssistantState = isListening ? .listening(partialTranscript: "") : .idle
        if case .listening = state {
            state = resting
        } else if pendingConfirmation == nil, wasDecoding {
            state = resting
        }
    }

    private func cancelExecutionKeepMic() {
        holdActivityLabel(nil)
        cancelVoiceRecognition()
        generation &+= 1
        turn?.cancel()
        turn = nil
        activeLocalAction = nil
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        onClearOverlay?()
        state = isListening ? .listening(partialTranscript: "") : .idle
        finishOneShotVisionIfNeeded()
    }

    private func cancelWork(keepMic: Bool = false, completingDecode: Bool = false) {
        holdActivityLabel(nil)
        generation &+= 1
        micStart?.cancel()
        micStart = nil
        microphoneStarting = false
        turn?.cancel()
        turn = nil
        activeLocalAction = nil
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        if completingDecode {
            // The one-shot mic is already closed. Let the final transcript's
            // speculative work finish while ownership passes to the turn.
            decodeTask = nil
        } else if !keepMic {
            stopListening(silent: false)
        } else {
            cancelVoiceRecognition()
        }
        dismissToast()
        onClearOverlay?()
    }

    public func clearConsentState() {
        consentDismissTask?.cancel()
        consentDismissTask = nil
        needsConsent = false
        consentNotice = nil
        pendingVisionInstruction = nil
        pendingVisionVoiceMs = nil
        pendingLocalProgress = nil
    }

    private func showConsentNotice(_ text: String, expireAfterSeconds: UInt64 = 15) {
        consentDismissTask?.cancel()
        consentNotice = text
        let expectedOrder = pendingVisionInstruction
        consentDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: expireAfterSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.isExpanded && self.needsConsent { return }
            if self.pendingVisionInstruction == expectedOrder {
                self.clearConsentState()
            } else {
                self.consentNotice = nil
            }
        }
    }

    public func recordPromptHistory(_ text: String) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        resetPromptHistoryNavigation()
        guard !prompt.isEmpty, promptHistory.last != prompt else { return }
        var updated = promptHistory
        updated.append(prompt)
        if updated.count > Self.maxPromptHistoryEntries { updated.removeFirst() }
        promptHistory = updated
        UserDefaults.standard.set(updated, forKey: "composerPromptHistory")
    }

    public func resetPromptHistoryNavigation() {
        historyNavigation = nil
    }

    public func navigatePromptHistory(direction: Int) -> String? {
        guard direction == -1 || direction == 1 else { return nil }
        let index = (historyNavigation?.index ?? promptHistory.endIndex) + direction
        if index == promptHistory.endIndex {
            let draft = historyNavigation?.draft
            resetPromptHistoryNavigation()
            return draft
        }
        guard promptHistory.indices.contains(index) else { return nil }
        historyNavigation = (index, historyNavigation?.draft ?? composerText)
        return promptHistory[index]
    }

    public func submitComposerText() {
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let activePending = pendingConfirmation {
            resetPromptHistoryNavigation()
            switch ConfirmationIntentClassifier.classify(text, pending: activePending) {
            case .approve:
                composerText = ""
                confirmationNeedsClarification = false
                respondToConfirmation(approved: true)
                return
            case .deny:
                composerText = ""
                confirmationNeedsClarification = false
                respondToConfirmation(approved: false)
                return
            case .ambiguous:
                composerText = ""
                prefersSpanishUI = ConfirmationIntentClassifier.looksSpanish(text)
                confirmationNeedsClarification = true
                return
            case .newInstruction:
                confirmationNeedsClarification = false
                pendingConfirmation = nil
                pendingConfirmationGeneration = nil
            }
        }
        recordPromptHistory(text)
        send(text, voiceMs: nil, fromVoice: false)
    }

    public func allowScreenForSession() {
        allowScreenForSession(fromVoice: false)
    }

    private func allowScreenForSession(fromVoice: Bool) {
        refreshAccess()
        guard permissions.screenRecording && permissions.accessibility else {
            let missing = [permissions.screenRecording ? nil : "Screen Recording", permissions.accessibility ? nil : "Accessibility"]
                .compactMap { $0 }.joined(separator: " and ")
            accessNotice = "Allow \(missing) in System Settings."
            if fromVoice {
                showConsentNotice("Check permissions")
                state = isListening ? .listening(partialTranscript: "") : .idle
            } else {
                openComposer(tab: .access)
            }
            return
        }
        let queuedOrder: String?
        let queuedVoiceMs: Double?
        if fromVoice {
            queuedOrder = pendingVisionInstruction
            queuedVoiceMs = pendingVisionVoiceMs
        } else {
            let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            queuedOrder = typed.isEmpty ? pendingVisionInstruction : typed
            queuedVoiceMs = typed.isEmpty ? pendingVisionVoiceMs : nil
        }
        let progress = queuedOrder == pendingVisionInstruction ? pendingLocalProgress : nil
        sharing = true
        clearConsentState()
        startLiveVision()
        if let order = queuedOrder, !order.isEmpty {
            send(order, voiceMs: queuedVoiceMs, fromVoice: fromVoice, resuming: progress)
        } else {
            if isExpanded { collapseComposer() }
            state = isListening ? .listening(partialTranscript: "") : .idle
        }
    }

    public func revokeScreen() {
        if remembersVision {
            subscriptionVision = false
            UserDefaults.standard.set(false, forKey: "liveSubscriptionVision")
        }
        revokeScreenInternal(silent: false)
    }

    private func revokeScreenInternal(silent: Bool) {
        sharing = false
        clearConsentState()
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        if activeEngineTurnGeneration != nil {
            generation &+= 1
            turn?.cancel()
            turn = nil
            activeEngineTurnGeneration = nil
            onClearOverlay?()
        }
        stopLiveVision()
        Task {
            if await engine.currentState() != .idle { await engine.interrupt(reason: "Screen sharing stopped") }
            await inputController.releaseAllHeldInputs()
        }
        if activeLocalAction == nil {
            state = isListening ? .listening(partialTranscript: "") : .idle
        }
        if !silent {
            showAmbientToast(isListening ? "Sharing stopped. Still listening." : "Screen sharing stopped.")
        }
    }

    private func musicActionLabel(for request: MusicRequest) -> String {
        switch request {
        case .pause: return "Pausing Spotify"
        case .resume: return "Resuming Spotify"
        case .search(let query, _): return "Finding “\(query)”"
        }
    }

    package enum FastLocalAction: Equatable {
        case keyboard(DesktopRequest)
        case window(WindowRequest)
        case local(LocalIntent)
        case music(MusicRequest)

        func isAllowed(in mode: String) -> Bool {
            switch mode {
            case "observeOnly": self == .local(.locatePointer) || self == .local(.inspectDesktop)
            case "strict": self != .window(.close) && self != .keyboard(.shortcut(.closeTab))
            default: true
            }
        }
    }

    package func fastLocalAction(for text: String) -> FastLocalAction? {
        fastLocalAction(for: text, sharing: sharing)
    }

    package func fastLocalAction(for text: String, sharing: Bool) -> FastLocalAction? {
        guard fastLocalActionsEnabled, pendingConfirmation == nil,
              let action = recognizedLocalAction(for: text), action.isAllowed(in: safetyModeRaw) else { return nil }
        // Permission to capture a frame does not itself grant consent for this session.
        if action == .local(.inspectDesktop) && !sharing { return nil }
        return action
    }

    private func recognizedLocalAction(for text: String) -> FastLocalAction? {
        if permissions.accessibility {
            if let request = DesktopRequest.parse(text) {
                switch request {
                case .findInPage, .shortcut: return .keyboard(request)
                default: break
                }
            }
            if let window = WindowRequest.parse(text) { return .window(window) }
        }
        if let intent = LocalIntent.parse(text), !intent.requiresVisualContinuation(for: text) {
            return .local(intent)
        }
        if permissions.accessibility, let music = MusicRequest.parse(text), music == .pause || music == .resume {
            return .music(music)
        }
        return nil
    }

    private var currentAppName: String {
        NSWorkspace.shared.frontmostApplication?.localizedName ?? "Desktop"
    }

    private func localAuditTarget(_ action: FastLocalAction) -> String {
        switch action {
        case .keyboard, .window: currentAppName
        case .music: "Spotify"
        case .local(.launch(let name)): name
        case .local(.youtube): "YouTube"
        case .local(.inspectDesktop), .local(.locatePointer): "Desktop"
        }
    }

    private static func localFailureStatus(_ error: Error) -> String {
        switch error {
        case WindowControlError.accessibilityDenied, WindowControlError.blockedByPolicy,
             WindowControlError.blockedByPrivacy, WindowControlError.blockedBySheet,
             WindowControlError.controlOccluded, WindowControlError.targetChanged,
             ScreenCaptureError.permissionDenied, ScreenCaptureError.blockedForSensitiveContent,
             InputControlError.accessibilityDenied, SpotifyControllerError.accessibilityDenied,
             SpotifyControllerError.focusLost, SpotifyControllerError.targetInvalidated:
            "Blocked"
        default: "Failed"
        }
    }

    /// Only a verified reply completes the turn. A window failure may occur after dispatch,
    /// so it must never be retried by the model.
    private func performFastLocalAction(
        _ action: FastLocalAction, text: String, fromVoice: Bool, token: Int
    ) async -> Bool {
        activeLocalAction = action
        let targetApp = localAuditTarget(action)
        var auditStatus: String?
        var auditSummary = text
        defer {
            if token == generation { activeLocalAction = nil }
            if let auditStatus {
                recordAudit(source: "Local", targetApp: targetApp, summary: auditSummary, status: auditStatus)
            }
        }
        let onMove: @MainActor @Sendable (Point2D, String) -> Void = { [weak self] point, label in
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.onCursorMoveRequested?(point, label, true)
        }
        let onClick: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.onClickCompleted?()
        }
        let reply: String?
        do {
            switch action {
            case .keyboard(let request):
                state = .acting(label: Self.desktopStatus(request))
                reply = try await AccessibleDesktop.performIfRecognized(
                    text, input: inputController, onMove: onMove, onClick: onClick
                )
            case .window(let windowReq):
                state = .acting(label: Self.windowStatus(windowReq))
                reply = try await WindowControl.perform(
                    windowReq, input: inputController, onMove: onMove, onClick: onClick
                )
            case .local(let intent):
                if intent == .inspectDesktop, !permissions.screenRecording || !permissions.accessibility {
                    auditStatus = "Blocked"
                }
                reply = try await performLocal(intent, fromVoice: fromVoice)
            case .music(let musicReq):
                state = .acting(label: musicActionLabel(for: musicReq))
                reply = try await SpotifyController.perform(musicReq, onMove: onMove, onClick: onClick)
            }
        } catch is CancellationError {
            auditStatus = "Cancelled"
            if token == generation { state = isListening ? .listening(partialTranscript: "") : .idle }
            return true
        } catch {
            guard token == generation, !Task.isCancelled else {
                auditStatus = "Cancelled"
                return true
            }
            auditStatus = Self.localFailureStatus(error)
            auditSummary = "\(text) · \(error.localizedDescription)"
            if case .window = action {
                fail(error.localizedDescription)
                return true
            }
            reply = nil
        }
        guard token == generation, !Task.isCancelled else {
            auditStatus = "Cancelled"
            return true
        }
        // A nil reply without an error is a pre-dispatch handoff, not a blocked action.
        guard let reply else {
            holdActivityLabel(nil)
            state = .thinking(label: "Understanding")
            return false
        }
        auditStatus = auditStatus ?? "Done"
        auditSummary = MemoryStore.containsLikelySecret(text) == nil ? reply : Self.redactedAuditText
        appendActivity(role: "user", text: text)
        appendActivity(role: "action", text: reply)
        SoundFeedback.shared.playComplete()
        state = isListening ? .listening(partialTranscript: "") : .idle
        return true
    }

    private func send(_ text: String, voiceMs: Double? = nil, fromVoice: Bool = false, resuming: String? = nil) {
        let hadPendingConfirmation = pendingConfirmation != nil
        prefersSpanishUI = ConfirmationIntentClassifier.looksSpanish(text)
        confirmationNeedsClarification = false
        cancelWork(keepMic: live, completingDecode: fromVoice && !live && decodeTask != nil)
        clearConsentState()
        let token = generation
        lastTurnWasVoice = fromVoice
        refreshAccess()
        if !fromVoice { composerText = "" }
        accessNotice = nil
        let restoringFocus = isExpanded
        if restoringFocus { collapseComposer() }
        state = .thinking(label: "Understanding")
        turn = Task { [self] in
            defer {
                if token == generation {
                    turn = nil
                    activeLocalAction = nil
                    activeEngineTurnGeneration = nil
                    finishOneShotVisionIfNeeded()
                }
            }
            if await engine.currentState() != .idle { await engine.interrupt(reason: "New instruction") }
            if restoringFocus { try? await Task.sleep(for: .milliseconds(95)) }
            guard token == generation, !Task.isCancelled else { return }

            if !hadPendingConfirmation, let action = fastLocalAction(for: text),
               await performFastLocalAction(action, text: text, fromVoice: fromVoice, token: token) { return }
            guard token == generation, !Task.isCancelled else { return }

            guard !changingProvider, signingIn == nil else {
                fail("Finish connecting your model first.")
                return
            }
            if !sharing && remembersVision && signingIn == nil && permissions.screenRecording && permissions.accessibility {
                sharing = true
                startLiveVision()
                guard token == generation, !Task.isCancelled else { return }
            }
            guard permissions.screenRecording && permissions.accessibility && sharing else {
                pendingVisionInstruction = text
                pendingLocalProgress = resuming
                pendingVisionVoiceMs = voiceMs
                needsConsent = true
                state = isListening ? .listening(partialTranscript: "") : .idle
                if !fromVoice { composerText = text }
                let ready = permissions.screenRecording && permissions.accessibility
                showConsentNotice(ready ? "Screen off" : "Check permissions")
                return
            }
            appendActivity(role: "user", text: text)
            await screenService.selectDisplay(Self.pointerDisplayID)
            guard token == generation, !Task.isCancelled else { return }
            agentAuditContext.removeAll(keepingCapacity: true)
            activeEngineTurnGeneration = token
            let result = await engine.submitInstruction(text, voiceToIntentMs: voiceMs)
            guard token == generation else { return }
            activeEngineTurnGeneration = nil
            if !result.cancelled && !result.succeeded {
                let reason = result.finalReply.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reason.isEmpty && reason == lastOverlayReply {
                    // The reply is already shown in the floating on-screen card; do not duplicate it in the island.
                    holdActivityLabel(nil)
                    turn = nil
                    activeLocalAction = nil
                    activeEngineTurnGeneration = nil
                    state = isListening ? .listening(partialTranscript: "") : .idle
                } else {
                    if !fromVoice { composerText = text }
                    if reason.contains("Model error") {
                        fail("Couldn't connect to " + selectedModel + ". Check Settings → Agent.")
                    } else if reason.contains("Screen capture") {
                        fail("Screen unavailable. Check Permissions.")
                    } else { fail(reason) }
                }
            } else {
                if result.succeeded && !result.cancelled {
                    SoundFeedback.shared.playComplete()
                }
                if isListening {
                    state = .listening(partialTranscript: "")
                }
            }
            metrics = await engine.metricsSnapshot()
            await refreshMemory()
        }
    }

    private func performDirectedDesktop(
        _ directed: DirectedDesktopRequest,
        token: Int
    ) async throws -> DirectedDesktopExecutionOutcome {
        actor ResolvedApplicationBox {
            private var stored: InstalledApplicationIndex.Application?
            func store(_ app: InstalledApplicationIndex.Application) { stored = app }
            func get() -> InstalledApplicationIndex.Application? { stored }
        }
        let resolvedBox = ResolvedApplicationBox()

        let environment = DirectedDesktopEnvironment(
            isStillActive: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.generation == token && !Task.isCancelled
                }
            },
            resolveApp: { name in
                guard let application = try await InstalledApplicationIndex.shared.resolve(name) else {
                    return nil
                }
                await resolvedBox.store(application)
                let displayName = application.url.deletingPathExtension().lastPathComponent
                return DirectedDesktopResolvedApp(
                    displayName: displayName,
                    bundleID: application.bundleID,
                    bundlePath: application.url.path
                )
            },
            launchApp: { [inputController] resolved in
                guard let application = await resolvedBox.get() else {
                    throw InputControlError.appLaunchFailed(resolved.displayName)
                }
                return try await inputController.launchSnapshot(application, fallbackName: resolved.displayName)
            },
            frontmostApp: {
                await MainActor.run {
                    guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
                    return DirectedDesktopRunningApp(
                        pid: front.processIdentifier,
                        displayName: front.localizedName ?? "",
                        bundleID: front.bundleIdentifier ?? "",
                        isActive: front.isActive,
                        isTerminated: front.isTerminated
                    )
                }
            },
            isAccessibilityTrusted: {
                AXIsProcessTrusted()
            },
            onStatusChange: { [weak self] label in
                await MainActor.run {
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.state = .acting(label: label)
                }
            },
            performAction: { [weak self] request, expectedApp in
                guard let self else { throw CancellationError() }
                return try await self.performDirectedAccessibleAction(
                    request,
                    expectedApp: expectedApp,
                    token: token
                )
            }
        )

        return try await DirectedDesktopExecutor.execute(
            directed,
            environment: environment
        )
    }

    private func performDirectedAccessibleAction(
        _ request: DirectedDesktopRequest,
        expectedApp: DirectedDesktopRunningApp,
        token: Int
    ) async throws -> DirectedDesktopActionAttempt {
        guard generation == token, !Task.isCancelled else {
            throw CancellationError()
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == expectedApp.pid,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !front.isTerminated,
              front.bundleIdentifier == expectedApp.bundleID else {
            return .notDispatched(emittedVisualPreview: false)
        }

        @MainActor
        final class PreviewFlag {
            var shown = false
        }
        let previewFlag = PreviewFlag()
        let action = request.action
        let reply = try await AccessibleDesktop.performIfRecognized(
            request.actionCommand,
            input: inputController,
            onMove: { [weak self] point, label in
                previewFlag.shown = true
                guard let self, self.generation == token, !Task.isCancelled else { return }
                switch action {
                case .point(_, _, false):
                    self.showTargetRing(at: point, label: label)
                case .point(_, _, true), .click:
                    self.onCursorMoveRequested?(point, label, true)
                default:
                    break
                }
            },
            onClick: { [weak self] in
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.onClickCompleted?()
            }
        )

        guard generation == token, !Task.isCancelled else {
            throw CancellationError()
        }
        if let reply {
            return .completed(reply)
        }
        return .notDispatched(emittedVisualPreview: previewFlag.shown)
    }

    private func performLocal(_ intent: LocalIntent, fromVoice: Bool) async throws -> String? {
        switch intent {
        case .inspectDesktop:
            guard permissions.screenRecording, permissions.accessibility else {
                accessNotice = "Allow access to " + [permissions.screenRecording ? nil : "Screen Recording", permissions.accessibility ? nil : "Accessibility"].compactMap { $0 }.joined(separator: " and ")
                if !fromVoice { openComposer(tab: .access) }
                return accessNotice
            }
            let frame = try await screenService.captureFreshFrame()
            let access = PermissionsManager.currentStatus()
            let ax = access.accessibility ? "Accessibility allowed" : "Accessibility off"
            let mic = access.microphone == "authorized" ? "Microphone allowed" : "Microphone off"
            return "Local capture \(frame.imageWidth) × \(frame.imageHeight) · \(ax) · \(mic)"
        case .locatePointer:
            guard let point = CGEvent(source: nil)?.location else { return nil }
            let p = Point2D(x: point.x, y: point.y)
            guard showTargetRing(at: p, label: "Your cursor", ttlSeconds: 3) else { return nil }
            return "Your cursor"
        case .youtube(let query):
            state = .acting(label: query.isEmpty ? "Opening YouTube" : "YouTube · \(query)")
            try Task.checkCancellation()
            return try await BrowserLauncher.openYouTube(query: query)
        case .launch(let name):
            guard let application = try await InstalledApplicationIndex.shared.resolve(name) else { return nil }
            try Task.checkCancellation()
            let app = application.url.deletingPathExtension().lastPathComponent
            state = .acting(label: "Opening \(app)")
            try Task.checkCancellation()
            let running = try await inputController.launchSnapshot(application, fallbackName: app)
            try Task.checkCancellation()
            return "\(running.displayName) is active"
        }
    }

    package static func windowStatus(_ request: WindowRequest) -> String {
        switch request {
        case .close: return "Closing window"
        case .minimize: return "Minimizing window"
        case .tileLeft: return "Tiling window left"
        case .tileRight: return "Tiling window right"
        case .maximize: return "Maximizing window"
        case .center: return "Centering window"
        }
    }

    private static func desktopStatus(_ request: DesktopRequest) -> String {
        switch request {
        case .click(let name, _): return "Clicking \(name)"
        case .point(let name, _, let move): return move ? "Moving to \(name)" : "Pointing to \(name)"
        case .typeText: return NSWorkspace.shared.frontmostApplication?.localizedName.map { "Typing in \($0)" } ?? "Typing"
        case .scroll(let direction, _):
            switch direction {
            case .up: return "Scrolling up"
            case .down: return "Scrolling down"
            case .left: return "Scrolling left"
            case .right: return "Scrolling right"
            }
        case .shortcut(let shortcut):
            switch shortcut {
            case .copy: return "Copying selection"
            case .selectAll: return "Selecting all"
            case .nextTab, .previousTab: return "Switching tabs"
            case .newTab: return "Opening new tab"
            case .closeTab: return "Closing tab"
            case .reload: return "Reloading page"
            case .addressBar: return "Focusing address bar"
            case .goBack: return "Going back"
            case .goForward: return "Going forward"
            case .save: return "Saving"
            case .zoomIn: return "Zooming in"
            case .zoomOut: return "Zooming out"
            case .tabKey, .shiftTabKey: return "Moving focus"
            case .escape: return "Pressing Escape"
            case .undo: return "Undoing"
            case .redo: return "Redoing"
            case .find: return "Opening Find"
            }
        case .findInPage(let query):
            return "Finding \"\(query)\""
        }
    }

    @discardableResult
    private func showTargetRing(at point: Point2D, label: String?, ttlSeconds: Double = 4.0) -> Bool {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard let screen = displays.first(where: {
            point.x >= $0.cgBounds.minX && point.x < $0.cgBounds.maxX &&
            point.y >= $0.cgBounds.minY && point.y < $0.cgBounds.maxY
        }) ?? displays.first(where: {
            point.x >= $0.cgBounds.minX && point.x <= $0.cgBounds.maxX &&
            point.y >= $0.cgBounds.minY && point.y <= $0.cgBounds.maxY
        }) else { return false }
        let local = Point2D(x: point.x - screen.cgBounds.minX, y: point.y - screen.cgBounds.minY)
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = (trimmed?.isEmpty == false) ? trimmed : nil
        let annotation = ScreenAnnotation(
            kind: .targetRing,
            point: local,
            label: cleanLabel,
            colorHex: "#F7E4AC",
            ttlSeconds: ttlSeconds
        )
        onAnnotationsChanged?([annotation], screen, (Int(screen.cgBounds.width), Int(screen.cgBounds.height)))
        return true
    }

    private func fail(_ message: String) {
        holdActivityLabel(nil)
        turn = nil
        activeLocalAction = nil
        activeEngineTurnGeneration = nil
        state = isListening ? .listening(partialTranscript: "") : .idle
        appendActivity(role: "system", text: message)
        showAmbientToast(String(message.prefix(180)))
    }

    public func stopOrPause() {
        onStopOrPause?()
        endLive()
        cancelWork()
        clearConsentState()
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        activeLocalAction = nil
        state = .idle
        Task {
            if await engine.currentState() != .idle { await engine.interrupt(reason: "Stopped") }
            await inputController.releaseAllHeldInputs()
        }
    }

    public func respondToConfirmation(approved: Bool) {
        guard let pending = pendingConfirmation, let expectedGen = pendingConfirmationGeneration else { return }
        respondToConfirmation(approved: approved, expectedID: pending.id, expectedGeneration: expectedGen)
    }

    private func respondToConfirmation(approved: Bool, expectedID: String, expectedGeneration: Int) {
        guard let current = pendingConfirmation,
              current.id == expectedID,
              pendingConfirmationGeneration == expectedGeneration,
              generation == expectedGeneration else { return }
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        let wasExpanded = isExpanded
        if wasExpanded { collapseComposer() }
        Task { [weak self] in
            if approved && wasExpanded { try? await Task.sleep(for: .milliseconds(120)) }
            guard let self, self.generation == expectedGeneration else { return }
            await self.engine.respondToConfirmation(approved: approved, id: expectedID)
        }
    }

    // MARK: - Providers & In-App Subscription Connect (T3 Code Compatible)

    public struct SubscriptionProviderItem: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let subtitle: String
        public let defaultModel: String
        public let fallbackModels: [String]
        public let cliName: String
        public let loginArgs: [String]
        public let usesTerminalLogin: Bool
    }

    public static let allSubscriptionProviders: [SubscriptionProviderItem] = [
        SubscriptionProviderItem(
            id: "claude-subscription",
            title: "Claude",
            subtitle: "Claude Code CLI",
            defaultModel: "sonnet",
            fallbackModels: ["sonnet", "haiku", "opus"],
            cliName: "claude",
            loginArgs: ["auth", "login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "codex-subscription",
            title: "ChatGPT",
            subtitle: "Codex app-server",
            defaultModel: "gpt-6.2-sol",
            fallbackModels: ["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6-luna"],
            cliName: "codex",
            loginArgs: ["login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "acp-opencode",
            title: "OpenCode",
            subtitle: "OpenCode ACP",
            defaultModel: "opencode/nemotron-3.5-super-vl-free",
            fallbackModels: [
                "opencode/nemotron-3.5-super-vl-free",
                "opencode/big-pickle",
                "opencode/deepseek-v4.1-flash-free",
                "opencode/mimo-v2.6-flash-free"
            ],
            cliName: "opencode",
            loginArgs: ["auth", "login"],
            usesTerminalLogin: true
        ),
        SubscriptionProviderItem(
            id: "acp-antigravity",
            title: "Antigravity",
            subtitle: "Gemini 4 & Claude ACP",
            defaultModel: "gemini-4-neon-low",
            fallbackModels: [
                "gemini-4-neon-low",
                "gemini-4-neon-medium",
                "gemini-4-neon-high",
                "gemini-4-carbon-medium",
                "claude-sonnet-5-5-low",
                "claude-sonnet-5-5-medium"
            ],
            cliName: "agy",
            loginArgs: ["login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "acp-cursor",
            title: "Cursor",
            subtitle: "Cursor Agent ACP",
            defaultModel: "default",
            fallbackModels: ["default", "auto", "sonnet-4.5", "gpt-5"],
            cliName: "cursor-agent",
            loginArgs: ["login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "acp-devin",
            title: "Devin",
            subtitle: "Devin ACP",
            defaultModel: "default",
            fallbackModels: ["default"],
            cliName: "devin",
            loginArgs: ["auth", "login"],
            usesTerminalLogin: false
        )
    ]

    public var subscriptionProviders: [SubscriptionProviderItem] {
        Self.allSubscriptionProviders
    }

    public func providerHealth(for id: String) -> ProviderHealth? {
        providerHealths.first { $0.providerID == id }
    }

    public func modelsForProvider(_ item: SubscriptionProviderItem) -> [String] {
        if let discovered = providerHealth(for: item.id)?.capabilities.availableModels, !discovered.isEmpty {
            guard item.id == "codex-subscription" else { return discovered }
            var seen = Set<String>()
            return (discovered + ["gpt-6.3-astra"]).filter { seen.insert($0).inserted }
        }
        return item.fallbackModels
    }

    private static let hardwareSummary: String = {
        var bytes = [UInt8](repeating: 0, count: 256)
        var size = bytes.count
        let chip = sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0
            ? String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            : "Mac"
        let info = ProcessInfo.processInfo
        let version = info.operatingSystemVersion
        let memoryGB = info.physicalMemory / (1 << 30)
        return "\(chip) · \(info.processorCount) cores · \(memoryGB) GB · macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }()

    public func diagnosticsSummary() -> String {
        // Only include identifiers and aggregate measurements. The custom agent name,
        // command, health messages, vocabulary and conversation can contain private data.
        func identifier(_ raw: String) -> String {
            guard !raw.isEmpty, raw.count <= 128,
                  !raw.contains(where: \.isWhitespace),
                  OnboardingEvaluator.sanitizeCredentialFreeStatus(raw) == raw else { return "redacted" }
            return raw
        }
        let agent = selectedProviderID == "acp-custom" ? "Custom ACP" : activeAgentDisplayName
        var lines = [
            "Cloudglide Diagnostics",
            "Hardware · \(Self.hardwareSummary)",
            "Agent · \(agent) (\(identifier(selectedProviderID))) · \(identifier(selectedModel))",
            "Voice · \(activeVoiceModel.displayName) · \(sttAvailable ? "available" : "unavailable") · \(Self.normalizedVoiceHotkeyMode(voiceHotkeyModeRaw))",
            "Clean filler words · \(cleanTranscriptEnabled ? "on" : "off")",
            "Safety mode · \(safetyModeRaw)",
            "Instant local actions · \(fastLocalActionsEnabled ? "on" : "off")"
        ]
        if selectedProviderID == "codex-subscription" {
            lines.append("Reasoning effort · \(codexReasoningEffort)")
        }
        if let metrics, metrics.totalTurns > 0 {
            func latency(_ value: LatencySummary) -> String {
                value.count > 0 ? String(format: "%.0f ms", value.p50Ms) : "—"
            }
            lines += [
                "Session · \(metrics.totalTurns) \(metrics.totalTurns == 1 ? "turn" : "turns") · \(metrics.succeededTurns) succeeded · \(metrics.cancelledTurns) cancelled",
                "Voice → Intent p50 · \(latency(metrics.voiceToIntent))",
                "Intent → Action p50 · \(latency(metrics.intentToFirstAction))",
                "Verify p50 · \(latency(metrics.actionToVerification))",
                "Tokens · \(metrics.totalInputTokens + metrics.totalOutputTokens) (\(metrics.totalInputTokens) input, \(metrics.totalOutputTokens) output)"
            ]
        } else {
            lines.append("Ready · 0 turns")
        }
        return lines.joined(separator: "\n")
    }

    private static let diagnosticsCopied = "Diagnostics copied"
    private static let diagnosticsCopyFailed = "Couldn’t copy diagnostics"

    var diagnosticsCopyFeedback: String? {
        guard ambientToast == Self.diagnosticsCopied || ambientToast == Self.diagnosticsCopyFailed else { return nil }
        return ambientToast
    }

    public func copyDiagnosticsSummary() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copied = pasteboard.setString(diagnosticsSummary(), forType: .string)
        showAmbientToast(copied ? Self.diagnosticsCopied : Self.diagnosticsCopyFailed)
    }

    public func refreshDiagnostics() async {
        refreshAccess()
        let epoch = providerEpoch
        let (best, healths) = await ProviderRegistry.selectBestProvider(
            preferredID: selectedProviderID,
            preferredModel: selectedModel,
            reasoningEffort: codexReasoningEffort
        )
        guard epoch == providerEpoch else { return }
        self.providerHealths = healths
        if hasCheckedDiagnostics { refreshKeychainFlags() }
        self.hasCheckedDiagnostics = true
        self.refreshVoiceModels()
        self.sttAvailable = await sttProvider.isAvailable()
        self.metrics = await engine.metricsSnapshot()

        // Zero-setup auto-detection: outside the Welcome Assistant (where the user explicitly confirms
        // detected subscriptions), switch automatically to the first signed-in subscription.
        let currentAvailable = healths.first(where: { $0.providerID == selectedProviderID })?.available ?? false
        let bestHealth = healths.first(where: { $0.providerID == best.capabilities.providerID })
        if !showingWelcome,
           epoch == providerEpoch,
           selectedProviderID != OpenCodeGoProvider.id,
           DirectAPI(rawValue: selectedProviderID) == nil,
           best.capabilities.authMode == .subscriptionCLI,
           !currentAvailable,
           !changingProvider,
           signingIn == nil,
           bestHealth?.available == true,
           best.capabilities.providerID != selectedProviderID {
            selectProvider(
                id: best.capabilities.providerID,
                model: bestHealth?.capabilities.defaultModel ?? best.capabilities.defaultModel
            )
        }
    }

    public func selectProvider(id: String, model: String) {
        if sharing || needsConsent || pendingVisionInstruction != nil {
            revokeScreenInternal(silent: true)
        }
        UserDefaults.standard.set(id, forKey: "provider")
        UserDefaults.standard.set(model, forKey: "model")
        if id == "acp-custom" {
            UserDefaults.standard.set(customACPCommand, forKey: "customACPCommand")
        }
        selectedProviderID = id
        selectedModel = model
        replaceProvider(ProviderRegistry.makeProvider(
            id: id,
            model: model,
            customACPCommand: customACPCommand,
            customACPName: customACPName,
            reasoningEffort: codexReasoningEffort
        ))
    }

    private func replaceProvider(_ newProvider: any ModelProvider) {
        providerEpoch &+= 1
        let epoch = providerEpoch
        changingProvider = true
        let id = selectedProviderID
        let model = selectedModel
        let previousProvider = activeProvider
        activeProvider = newProvider
        Task {
            async let retired: Void = previousProvider.shutdown()
            guard epoch == providerEpoch else { return }
            await engine.setProvider(newProvider)
            guard epoch == providerEpoch else { return }
            Task(priority: .utility) { await newProvider.warmUp() }
            changingProvider = false
            if remembersVision, live, isListening, permissions.screenRecording, permissions.accessibility {
                sharing = true
                startLiveVision()
            }
            if let api = DirectAPI(rawValue: id), !storedDirectKeys.contains(id), !usesEnvironmentKey(api) {
                loginMessage = api.title + " disconnected. Choose another agent or reconnect."
            } else if id == "openai-api" && !hasOpenAIAPIKey {
                loginMessage = "OpenAI disconnected. Choose another agent or reconnect."
            } else if id == "openai-api" && ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.isEmpty == false {
                loginMessage = "OpenAI is using OPENAI_API_KEY from the environment."
            } else if id == OpenCodeGoProvider.id && !hasGoKey {
                loginMessage = "Go key removed. Choose another agent or reconnect."
            } else {
                loginMessage = "Now using " + model
            }
            await retired
        }
    }

    @Published public private(set) var signingIn: String?
    @Published public private(set) var loginMessage: String?
    private var loginTask: Task<Void, Never>?

    public func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        signingIn = nil
        loginMessage = nil
    }

    /// Let each provider own the OAuth exchange and its credential store.
    public func launchSubscriptionLogin(for providerID: String) {
        guard let item = Self.allSubscriptionProviders.first(where: { $0.id == providerID }) else { return }
        guard let path = CancellableProcess.findExecutable(item.cliName) else {
            loginMessage = "Install \(item.cliName) CLI to connect \(item.title)."
            return
        }
        cancelLogin()
        if sharing || needsConsent || pendingVisionInstruction != nil {
            revokeScreenInternal(silent: true)
        }

        if item.usesTerminalLogin {
            let escapedCmd = ([path] + item.loginArgs)
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
            let script = """
            tell application "Terminal"
                activate
                do script "\(escapedCmd)"
            end tell
            """
            let appleScript = NSAppleScript(source: script)
            var errorDict: NSDictionary?
            appleScript?.executeAndReturnError(&errorDict)
            loginMessage = "Complete \(item.title) sign-in in Terminal, then switch back to refresh models."
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await refreshDiagnostics()
            }
            return
        }

        signingIn = providerID
        loginMessage = "Finish signing in through your browser. \(item.title) CLI keeps your credentials."
        loginTask = Task {
            defer { if !Task.isCancelled { signingIn = nil } }
            do {
                let result = try await CancellableProcess.run(executablePath: path, arguments: item.loginArgs, timeoutSeconds: 240)
                guard !Task.isCancelled else { return }
                await refreshDiagnostics()
                guard !Task.isCancelled else { return }
                let ok = result.exitCode == 0 && providerHealths.contains { $0.providerID == providerID && $0.available }
                loginMessage = ok ? "Connected \(item.title)." : "Account not verified. Try reconnecting."
                if ok {
                    let chosenModel = modelsForProvider(item).first ?? item.defaultModel
                    selectProvider(id: providerID, model: chosenModel)
                    if showingWelcome {
                        advanceAfterAgentSelection()
                    }
                }
            } catch {
                if !Task.isCancelled { loginMessage = "Couldn't start \(item.title) sign-in." }
            }
        }
    }

    // MARK: - Memory Inspection, Edit & Forget

    public func refreshMemory() async {
        do {
            preferenceNotes = try await memoryStore.listNotes(scope: .preference)
            globalNotes = try await memoryStore.listNotes(scope: .global)
            recentTasks = try await memoryStore.listTasks(limit: 12)
            if let task = await engine.currentTaskRecord() {
                activeTaskTitle = task.title
                taskNotes = try await memoryStore.listNotes(scope: .task(task.id))
            } else if let latest = recentTasks.first {
                taskNotes = try await memoryStore.listNotes(scope: .task(latest.id))
            }
        } catch {
            appendActivity(role: "system", text: "Memory load error: \(error.localizedDescription)")
        }
    }

    public func addMemoryEntry() {
        let k = newMemoryKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = newMemoryValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !v.isEmpty else { return }
        newMemoryKey = ""
        newMemoryValue = ""

        Task {
            do {
                let scope: MemoryScope
                switch newMemoryScope {
                case "global": scope = .global
                case "task":
                    let taskID = (await engine.currentTaskRecord())?.id ?? recentTasks.first?.id ?? 1
                    scope = .task(taskID)
                default: scope = .preference
                }
                _ = try await memoryStore.upsertNote(scope: scope, key: k, content: v)
                await refreshMemory()
            } catch {
                appendActivity(role: "system", text: error.localizedDescription)
            }
        }
    }

    public func forgetMemory(_ record: MemoryRecord) {
        Task {
            try? await memoryStore.forgetNote(id: record.id)
            await refreshMemory()
        }
    }

    public func clearMemoryScope(_ scope: MemoryScope) {
        Task {
            try? await memoryStore.clearScope(scope)
            await refreshMemory()
        }
    }

    // MARK: - Action audit

    private static let redactedAuditText = "[redacted sensitive content]"

    private static func auditText(_ raw: String) -> String {
        // Check the entire field before shortening it, including multi-line private keys.
        guard MemoryStore.containsLikelySecret(raw) == nil else { return redactedAuditText }
        let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line == raw || MemoryStore.containsLikelySecret(line) == nil else { return redactedAuditText }
        return line.count > 240 ? String(line.prefix(239)) + "…" : line
    }

    public func recordAudit(source: String, targetApp: String, summary: String, status: String) {
        let entry = ActionAuditEntry(
            source: Self.auditText(source), targetApp: Self.auditText(targetApp),
            summary: Self.auditText(summary), status: Self.auditText(status)
        )
        actionAuditLog = [entry] + actionAuditLog.prefix(Self.maxAuditEntries - 1)
    }

    public func clearAuditLog() {
        actionAuditLog.removeAll()
    }

    public func formattedAuditLog() -> String {
        guard !actionAuditLog.isEmpty else { return "No actions recorded yet." }
        return actionAuditLog.map { entry in
            "\(entry.timestamp.ISO8601Format()) · \(entry.source) · \(entry.status) · \(entry.targetApp) · \(entry.summary)"
        }.joined(separator: "\n")
    }

    private static let auditCopied = "Log copied"
    private static let auditCopyFailed = "Couldn’t copy log"

    var auditCopyFeedback: String? {
        guard ambientToast == Self.auditCopied || ambientToast == Self.auditCopyFailed else { return nil }
        return ambientToast
    }

    public func copyAuditLog() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copied = pasteboard.setString(formattedAuditLog(), forType: .string)
        showAmbientToast(copied ? Self.auditCopied : Self.auditCopyFailed)
    }

    private func trackAgentAction(_ action: DesktopAction, targetApp: String? = nil, started: Bool = false) {
        // Never cache the typed payload. Resolve an unspecified app at dispatch, since an
        // earlier action in the same proposal may have switched the foreground app.
        let proposedApp = targetApp ?? agentAuditContext[action.id]?.targetApp ?? action.appName
        let app = Self.auditText(proposedApp ?? "")
        let target = app.isEmpty ? (started ? Self.auditText(currentAppName) : nil) : app
        let summary = action.text.flatMap(MemoryStore.containsLikelySecret) == nil
            ? Self.auditText(action.reason)
            : Self.redactedAuditText
        agentAuditContext[action.id] = (target, summary.isEmpty ? action.kind.rawValue : summary)
    }

    private func auditAgentOutcome(_ outcome: ActionOutcome) {
        let context = agentAuditContext.removeValue(forKey: outcome.actionID)
        let status: String
        if outcome.succeeded { status = "Done" }
        else if outcome.cancelled { status = "Cancelled" }
        else if outcome.detail.localizedCaseInsensitiveContains("blocked") { status = "Blocked" }
        else if outcome.detail.localizedCaseInsensitiveContains("denied") { status = "Denied" }
        else { status = "Failed" }

        let action = context?.summary ?? outcome.kind.rawValue
        let detail = Self.auditText(outcome.detail)
        let summary: String
        if action == Self.redactedAuditText || detail == Self.redactedAuditText {
            summary = Self.redactedAuditText
        } else if detail.isEmpty || detail == action || (outcome.succeeded && action != outcome.kind.rawValue) {
            summary = action
        } else {
            summary = "\(action) · \(detail)"
        }
        recordAudit(source: "Agent", targetApp: context?.targetApp ?? currentAppName, summary: summary, status: status)
    }

    // MARK: - Event Handling

    package func handleEngineEvent(_ event: TurnEvent) {
        let isCurrentTurn = activeEngineTurnGeneration == generation
        switch event {
        case .stateChanged(let newState):
            if case .idle = newState { agentAuditContext.removeAll(keepingCapacity: true) }
            guard isCurrentTurn else { return }
            if case .idle = newState, isListening {
                self.state = .listening(partialTranscript: "")
            } else {
                self.state = newState
            }
            if case .awaitingConfirmation(let c) = newState {
                if self.pendingConfirmation?.id != c.id {
                    self.pendingConfirmation = c
                    self.pendingConfirmationGeneration = self.generation
                    self.confirmationNeedsClarification = false
                }
            } else {
                self.pendingConfirmation = nil
                self.pendingConfirmationGeneration = nil
                self.confirmationNeedsClarification = false
            }
        case .partialTranscript(let text):
            self.partialTranscript = text
        case .finalTranscript:
            break
        case .modelDecision(let decision, let latencyMs):
            // The policy can reject a proposal without ever emitting actionStarted.
            for action in decision.actions where agentAuditContext[action.id] == nil {
                trackAgentAction(action)
            }
            guard isCurrentTurn else { return }
            if let title = decision.taskTitle, !title.isEmpty {
                self.activeTaskTitle = title
            }
            let reply = decision.spokenReply.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
                appendActivity(role: "assistant", text: reply, detail: "\(Int(latencyMs)) ms")
            }
        case .actionStarted(let action, let screenPoint):
            trackAgentAction(action, started: true)
            guard isCurrentTurn else { return }
            if let pt = screenPoint {
                let chip = action.reason.isEmpty ? action.kind.rawValue : String(action.reason.prefix(34))
                let hasExplicitCoords = action.x != nil && action.y != nil
                let moves = hasExplicitCoords && [.click, .doubleClick, .rightClick, .drag, .move].contains(action.kind)
                onCursorMoveRequested?(pt, chip, moves)
            }
            appendActivity(role: "action", text: action.reason.isEmpty ? action.kind.rawValue : action.reason)
        case .actionCompleted(let outcome):
            // Denials also arrive here. Recording at the outcome avoids counting the prompt twice.
            auditAgentOutcome(outcome)
            guard isCurrentTurn else { return }
            if outcome.succeeded, [.click, .rightClick, .doubleClick].contains(outcome.kind) { onClickCompleted?() }
            if !outcome.succeeded { onClearOverlay?() }
        case .annotationsUpdated(let annotations, let display, let imageSize):
            guard isCurrentTurn else { return }
            onAnnotationsChanged?(annotations, display, imageSize)
        case .staleFrameDetected:
            onClearOverlay?()
        case .spokenOutput(let text):
            guard isCurrentTurn else { return }
            let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reply.isEmpty, reply != lastOverlayReply else { return }
            lastOverlayReply = reply
            dismissToast()
            onCursorChatBubble?(reply)
        case .interrupted(let reason, _):
            agentAuditContext.removeAll(keepingCapacity: true)
            recordAudit(source: "Agent", targetApp: currentAppName, summary: reason, status: "Cancelled")
            onClearOverlay?()
        case .confirmationRequired(let pending):
            trackAgentAction(pending.action, targetApp: pending.targetApp)
            guard isCurrentTurn else { return }
            self.pendingConfirmation = pending
            self.pendingConfirmationGeneration = self.generation
            self.state = .awaitingConfirmation(pending)
            if !self.live && !self.lastTurnWasVoice {
                openComposer()
            }
        case .log: break
        }
    }

    private func showAmbientToast(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastOverlayReply else { return }
        toastDismissTask?.cancel()
        ambientToast = trimmed
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 5_500_000_000)
            if !Task.isCancelled {
                self.ambientToast = nil
            }
        }
    }

    package func appendActivity(role: String, text: String, detail: String? = nil) {
        activity.append(ActivityEntry(role: role, text: text, detail: detail))
        if activity.count > Self.maxActivityEntries {
            activity.removeFirst(activity.count - Self.maxActivityEntries)
        }
    }
}

// NSRunningApplication isn't Sendable in the macOS 14 SDK. Return a value
// snapshot from the same actor that verified the application.
private extension MacOSInputController {
    func launchSnapshot(_ application: InstalledApplicationIndex.Application,
                        fallbackName: String) async throws -> DirectedDesktopRunningApp {
        let running = try await launchVerifiedApplication(application)
        return DirectedDesktopRunningApp(
            pid: running.processIdentifier,
            displayName: running.localizedName ?? fallbackName,
            bundleID: running.bundleIdentifier ?? "",
            isActive: running.isActive,
            isTerminated: running.isTerminated
        )
    }
}

private final class BridgeListener: TurnEventListener, @unchecked Sendable {
    weak var owner: CloudglideViewModel?
    init(owner: CloudglideViewModel) { self.owner = owner }
    func onEvent(_ event: TurnEvent) async {
        await MainActor.run { [weak owner] in
            owner?.handleEngineEvent(event)
        }
    }
}
