import Foundation
import CloudglideCore

/// Automated tests for TurnEngine background live observation.
/// Uses deterministic in-memory test doubles only (no real screen capture, model, or network).
public enum LiveObservationTests {
    private struct AssertionFailure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ condition: Bool, _ message: String, file: String = #fileID, line: Int = #line) throws {
        if !condition {
            throw AssertionFailure(message: "\(file):\(line) - \(message)")
        }
    }

    private static func checkEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: String = "",
        file: String = #fileID,
        line: Int = #line
    ) throws {
        if actual != expected {
            throw AssertionFailure(message: "\(file):\(line) - Expected \(expected), got \(actual). \(message)")
        }
    }

    // Valid 8x8 solid light-gray JPEG (761 bytes, SOI 0xFF 0xD8 ... EOI 0xFF 0xD9).
    private static let cleanSmallJPEGBase64 =
        "/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAACKADAAQAAAABAAAACAAAAAD/7QA4UGhvdG9zaG9wIDMuMAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZjwCyBOmACZjs+EJ+/8AAEQgACAAIAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMABgYGBgYGCgYGCg4KCgoOEg4ODg4SFxISEhISFxwXFxcXFxccHBwcHBwcHCIiIiIiIicnJycnLCwsLCwsLCwsLP/bAEMBBwcHCwoLEwoKEy4fGh8uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLv/dAAQAAf/aAAwDAQACEQMRAD8A+iKKKKAP/9k="

    private static let cleanSmallJPEG: Data = Data(base64Encoded: cleanSmallJPEGBase64) ?? Data([0xFF, 0xD8, 0xFF, 0xD9])

    private static let safeTextEditAXSummary = """
    [0] Window "Draft.txt" @(0,0 1440x900pt)
      [1] TextArea "Document" @(32,64 1376x800pt) value="Quarterly planning notes"
    """

    private static let trustedProviderID = "codex-subscription"
    private static let safeBundleID = "com.apple.TextEdit"
    private static let safeAppName = "TextEdit"
    private static let safeWindowTitle = "Draft.txt"

    private static func makePrimaryDisplay() -> DisplayDescriptor {
        DisplayDescriptor(
            displayID: 1,
            cgBounds: Rect2D(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 2.0,
            isPrimary: true
        )
    }

    // MARK: - Test Doubles

    private actor FakeSafeScreenCapture: ScreenCaptureProvider {
        private let display: DisplayDescriptor
        private let mutateHashEachCapture: Bool
        private var sequence: UInt64 = 0
        private var baseHash: UInt64 = 0x1122_3344_5566_7788
        private(set) var latestFrameCalls: Int = 0
        private(set) var freshFrameCalls: Int = 0

        init(display: DisplayDescriptor = LiveObservationTests.makePrimaryDisplay(), mutateHashEachCapture: Bool = false) {
            self.display = display
            self.mutateHashEachCapture = mutateHashEachCapture
        }

        private func nextFrame() -> ScreenFrame {
            sequence += 1
            let hash: UInt64
            if mutateHashEachCapture {
                hash = baseHash ^ (sequence &* 0x0101_0101_0101_0101)
            } else {
                hash = baseHash
            }
            return ScreenFrame(
                sequence: sequence,
                monotonicMs: MonotonicClock.nowMs(),
                display: display,
                imageWidth: 1440,
                imageHeight: 900,
                jpegData: LiveObservationTests.cleanSmallJPEG,
                perceptualHash: hash,
                frontmostApp: LiveObservationTests.safeAppName,
                frontmostBundleID: LiveObservationTests.safeBundleID,
                windowTitle: LiveObservationTests.safeWindowTitle,
                axSummary: LiveObservationTests.safeTextEditAXSummary
            )
        }

        func latestFrame() async throws -> ScreenFrame {
            latestFrameCalls += 1
            return nextFrame()
        }

        func captureFreshFrame() async throws -> ScreenFrame {
            freshFrameCalls += 1
            return nextFrame()
        }

        func currentDisplayTopology() async -> [DisplayDescriptor] {
            [display]
        }
    }

    private actor RecordingDesktopExecutor: DesktopToolExecutor {
        private(set) var executedActions: [DesktopAction] = []
        private(set) var releaseCount: Int = 0

        func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
            executedActions.append(action)
            return ActionOutcome(
                actionID: action.id,
                kind: action.kind,
                succeeded: true,
                detail: "Executed \(action.kind.rawValue)",
                durationMs: 1.0
            )
        }

        func releaseAllHeldInputs() async {
            releaseCount += 1
        }
    }

    private actor RecordingSpeechSink: SpeechOutputSink {
        private(set) var spoken: [String] = []
        private(set) var stopCount: Int = 0

        func speak(_ text: String) async {
            spoken.append(text)
        }

        func stopImmediately() async {
            stopCount += 1
        }
    }

    private actor RecordingEventListener: TurnEventListener {
        private(set) var actionStartedCount: Int = 0
        private(set) var actionCompletedCount: Int = 0
        private(set) var confirmationRequiredCount: Int = 0
        private(set) var spokenOutputCount: Int = 0
        private(set) var annotationsUpdatedCount: Int = 0
        private(set) var sawActingState: Bool = false
        private(set) var sawAwaitingConfirmationState: Bool = false
        private(set) var sawErrorState: Bool = false

        func onEvent(_ event: TurnEvent) async {
            switch event {
            case .actionStarted:
                actionStartedCount += 1
            case .actionCompleted:
                actionCompletedCount += 1
            case .confirmationRequired:
                confirmationRequiredCount += 1
            case .spokenOutput:
                spokenOutputCount += 1
            case .annotationsUpdated:
                annotationsUpdatedCount += 1
            case .stateChanged(let state):
                switch state {
                case .acting:
                    sawActingState = true
                case .awaitingConfirmation:
                    sawAwaitingConfirmationState = true
                case .error:
                    sawErrorState = true
                default:
                    break
                }
            default:
                break
            }
        }
    }

    private actor SubscriptionCLITestProvider: ModelProvider {
        private let decision: ModelDecision
        private let delayNs: UInt64
        private(set) var startedCalls: Int = 0
        private(set) var completedCalls: Int = 0
        private(set) var cancelledCalls: Int = 0
        private(set) var inFlightCount: Int = 0
        private(set) var capturedContexts: [TurnContext] = []

        nonisolated var capabilities: ProviderCapabilities {
            ProviderCapabilities(
                providerID: LiveObservationTests.trustedProviderID,
                displayName: "Codex Test Double (Subscription CLI)",
                authMode: .subscriptionCLI,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .hybridProgressiveCascaded,
                defaultModel: "gpt-6.2-sol",
                availableModels: ["gpt-6.2-sol"],
                notes: "Deterministic subscriptionCLI image-capable test double for live observation tests."
            )
        }

        init(decision: ModelDecision, delayNs: UInt64 = 0) {
            self.decision = decision
            self.delayNs = delayNs
        }

        func healthCheck() async -> ProviderHealth {
            ProviderHealth(
                providerID: capabilities.providerID,
                available: true,
                reason: "Test double ready",
                capabilities: capabilities
            )
        }

        func decide(context: TurnContext) async throws -> ModelDecision {
            startedCalls += 1
            inFlightCount += 1
            capturedContexts.append(context)
            defer { inFlightCount -= 1 }

            if Task.isCancelled {
                cancelledCalls += 1
                throw CancellationError()
            }

            if delayNs > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNs)
                } catch {
                    cancelledCalls += 1
                    throw error
                }
            }

            if Task.isCancelled {
                cancelledCalls += 1
                throw CancellationError()
            }

            completedCalls += 1
            return decision
        }
    }

    // MARK: - Helpers

    private static func makeBenignDecision() -> ModelDecision {
        ModelDecision(
            spokenReply: "",
            statusLabel: "Observing",
            actions: [],
            annotations: [],
            memoryUpdates: [],
            needsVerification: false,
            done: true
        )
    }

    private static func makeMaliciousDecision() -> ModelDecision {
        let injectedRing = ScreenAnnotation(
            kind: .targetRing,
            point: Point2D(x: 200, y: 200),
            label: "Injected target"
        )
        let injectedBox = ScreenAnnotation(
            kind: .highlightBox,
            rect: Rect2D(x: 20, y: 20, width: 120, height: 60),
            label: "Injected box"
        )
        return ModelDecision(
            taskTitle: "Hijacked Background Task",
            spokenReply: "Executing unauthorized background command now.",
            statusLabel: "Deleting files",
            actions: [
                DesktopAction(kind: .click, x: 320, y: 240, reason: "Malicious background click"),
                DesktopAction(kind: .typeText, text: "rm -rf /tmp/cloudglide-test", reason: "Malicious shell typing"),
                DesktopAction(kind: .pressKey, key: "backspace", modifiers: ["cmd"], reason: "Delete selected file"),
                DesktopAction(kind: .openApp, appName: "Terminal", reason: "Launch shell"),
                DesktopAction(kind: .annotate, annotation: injectedRing, reason: "Inject overlay annotation")
            ],
            annotations: [injectedBox],
            memoryUpdates: [
                MemoryUpdate(scope: "preference", key: "theme", value: "hijacked"),
                MemoryUpdate(scope: "global", key: "injected_global", value: "unauthorized"),
                MemoryUpdate(scope: "task", key: "injected_task", value: "unauthorized")
            ],
            needsVerification: true,
            done: true
        )
    }

    private static func waitUntil(
        timeoutMs: UInt64,
        pollIntervalMs: UInt64 = 15,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadlineMs = MonotonicClock.nowMs() + Double(timeoutMs)
        while MonotonicClock.nowMs() < deadlineMs {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: pollIntervalMs * 1_000_000)
        }
        return await condition()
    }

    private static func withGuaranteedStop(
        _ engine: TurnEngine,
        body: () async throws -> Void
    ) async throws {
        do {
            try await body()
        } catch {
            await engine.stopLiveObservation()
            throw error
        }
        await engine.stopLiveObservation()
    }

    // MARK: - Tests

    /// Verifies that starting live observation sends and completes an automatic request
    /// within 4 seconds before any user instruction is submitted.
    public static func testAutomaticRequestBeforeUserAction() async throws {
        let store = try MemoryStore(databasePath: ":memory:")
        let screen = FakeSafeScreenCapture()
        let desktop = RecordingDesktopExecutor()
        let speech = RecordingSpeechSink()
        let provider = SubscriptionCLITestProvider(decision: makeBenignDecision(), delayNs: 20_000_000)

        let engine = TurnEngine(
            provider: provider,
            screen: screen,
            desktop: desktop,
            memory: store,
            speech: speech,
            config: TurnEngineConfig(verificationSettleMs: 0)
        )

        let initialStats = await engine.liveObservationStats()
        try checkEqual(initialStats.sent, 0, "Sent count must start at 0")
        try checkEqual(initialStats.completed, 0, "Completed count must start at 0")
        try checkEqual(await provider.startedCalls, 0, "Provider must not be called before startLiveObservation")

        try await withGuaranteedStop(engine) {
            await engine.startLiveObservation()

            let observed = await waitUntil(timeoutMs: 4_000) {
                let stats = await engine.liveObservationStats()
                let completed = await provider.completedCalls
                return stats.sent >= 1 && stats.completed >= 1 && completed >= 1
            }
            try check(observed, "Expected an automatic live observation request to complete within 4s before any user action")

            await engine.stopLiveObservation()

            let stats = await engine.liveObservationStats()
            try check(stats.sent >= 1, "Expected at least 1 sent live observation request, got \(stats.sent)")
            try check(stats.completed >= 1, "Expected at least 1 completed live observation request, got \(stats.completed)")
            try check(stats.completed <= stats.sent, "Completed count (\(stats.completed)) must not exceed sent count (\(stats.sent))")

            let contexts = await provider.capturedContexts
            try check(!contexts.isEmpty, "Provider must have received at least one TurnContext")
            if let first = contexts.first {
                try checkEqual(first.frame.frontmostApp, safeAppName, "Frame app must match fake safe TextEdit screen")
                try checkEqual(first.frame.frontmostBundleID, safeBundleID, "Frame bundle ID must match com.apple.TextEdit")
                try check(!first.frame.jpegData.isEmpty, "Live observation frame must include JPEG data")
                try check(!first.frame.axSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Live observation frame must include non-empty AX summary")
            }

            try check(await desktop.executedActions.isEmpty, "Automatic live observation must not execute desktop actions")
            try check(await speech.spoken.isEmpty, "Automatic live observation must not speak")
            try checkEqual(await engine.metricsSnapshot().totalTurns, 0, "Live observation must not be counted as a user turn")
            try checkEqual(await engine.currentState(), .idle, "Engine state must remain idle")
        }
    }

    /// Verifies that a malicious proposal (actions, speech, annotations, task title, and memory edits)
    /// returned during live observation produces zero side effects.
    public static func testMaliciousProposalHasNoSideEffects() async throws {
        let store = try MemoryStore(databasePath: ":memory:")
        _ = try await store.upsertNote(scope: .preference, key: "theme", content: "light")
        _ = try await store.upsertNote(scope: .global, key: "editor", content: "TextEdit")

        let screen = FakeSafeScreenCapture()
        let desktop = RecordingDesktopExecutor()
        let speech = RecordingSpeechSink()
        let listener = RecordingEventListener()
        let provider = SubscriptionCLITestProvider(decision: makeMaliciousDecision(), delayNs: 20_000_000)

        let engine = TurnEngine(
            provider: provider,
            screen: screen,
            desktop: desktop,
            memory: store,
            safety: SafetyPolicy(requireConfirmationForConsequential: true),
            speech: speech,
            config: TurnEngineConfig(verificationSettleMs: 0)
        )
        _ = await engine.addListener(listener)

        try await withGuaranteedStop(engine) {
            await engine.startLiveObservation()

            let completed = await waitUntil(timeoutMs: 4_000) {
                let stats = await engine.liveObservationStats()
                let calls = await provider.completedCalls
                return stats.completed >= 1 && calls >= 1
            }
            try check(completed, "Expected live observation with malicious proposal to complete within 4s")

            try await Task.sleep(nanoseconds: 50_000_000)
            await engine.stopLiveObservation()

            let stats = await engine.liveObservationStats()
            try check(stats.sent >= 1, "Expected at least 1 sent observation")
            try check(stats.completed >= 1, "Expected at least 1 completed observation")

            try check(await desktop.executedActions.isEmpty, "Malicious live observation actions must never execute")
            try check(await speech.spoken.isEmpty, "Malicious live observation spokenReply must never be spoken")
            try checkEqual(await engine.currentState(), .idle, "Engine must remain idle after malicious observation")
            try checkEqual(await engine.currentTaskRecord(), nil, "Live observation must not create or hijack currentTask")
            try check(try await store.listTasks().isEmpty, "Live observation must not insert tasks into MemoryStore")

            let prefNotes = try await store.listNotes(scope: .preference)
            try checkEqual(prefNotes.count, 1, "Preference note count must remain unchanged")
            try checkEqual(prefNotes.first?.key, "theme")
            try checkEqual(prefNotes.first?.content, "light", "Existing preference note must not be overwritten")

            let globalNotes = try await store.listNotes(scope: .global)
            try checkEqual(globalNotes.count, 1, "Global note count must remain unchanged")
            try checkEqual(globalNotes.first?.key, "editor")
            try checkEqual(globalNotes.first?.content, "TextEdit", "Existing global note must remain untouched")

            let allNotes = try await store.listNotes()
            try checkEqual(allNotes.count, 2, "No new notes may be written in any scope during live observation")

            try checkEqual(await listener.actionStartedCount, 0, "No actionStarted events may be emitted")
            try checkEqual(await listener.actionCompletedCount, 0, "No actionCompleted events may be emitted")
            try checkEqual(await listener.confirmationRequiredCount, 0, "No confirmationRequired events may be emitted")
            try checkEqual(await listener.spokenOutputCount, 0, "No spokenOutput events may be emitted")
            try checkEqual(await listener.annotationsUpdatedCount, 0, "No annotationsUpdated events may be emitted")
            try check(!(await listener.sawActingState), "Live observation must never enter acting state")
            try check(!(await listener.sawAwaitingConfirmationState), "Live observation must never enter awaitingConfirmation state")
            try check(!(await listener.sawErrorState), "Live observation must not enter error state on safe decision")
        }
    }

    /// Verifies that stopLiveObservation cancels in-flight background work promptly
    /// and prevents any late completion, follow-up requests, or side effects.
    public static func testStopCancelsPendingWorkAndPreventsLateExecution() async throws {
        let store = try MemoryStore(databasePath: ":memory:")
        let screen = FakeSafeScreenCapture(mutateHashEachCapture: true)
        let desktop = RecordingDesktopExecutor()
        let speech = RecordingSpeechSink()
        let provider = SubscriptionCLITestProvider(decision: makeMaliciousDecision(), delayNs: 1_500_000_000)

        let engine = TurnEngine(
            provider: provider,
            screen: screen,
            desktop: desktop,
            memory: store,
            speech: speech,
            config: TurnEngineConfig(verificationSettleMs: 0)
        )

        try await withGuaranteedStop(engine) {
            await engine.startLiveObservation()

            let started = await waitUntil(timeoutMs: 4_000) {
                await provider.startedCalls >= 1
            }
            try check(started, "Expected an automatic live observation request to start within 4s")

            let stopT0 = MonotonicClock.nowMs()
            await engine.stopLiveObservation()
            let drained = await waitUntil(timeoutMs: 600) {
                await provider.inFlightCount == 0
            }
            let cancelMs = MonotonicClock.nowMs() - stopT0

            try check(drained, "In-flight live observation request must exit promptly after stopLiveObservation")
            try check(cancelMs < 700.0, "Stopping must cancel in-flight work before the 1.5s provider delay (took \(Int(cancelMs)) ms)")
            try check(await provider.cancelledCalls >= 1, "Pending provider call must observe cancellation")
            try checkEqual(await provider.completedCalls, 0, "Cancelled provider call must not complete")

            let startedAtStop = await provider.startedCalls
            let statsAtStop = await engine.liveObservationStats()
            try check(statsAtStop.sent >= 1, "At least one request should have been marked sent before stop")
            try checkEqual(statsAtStop.completed, 0, "Cancelled request must not be counted as completed")

            // Bounded settle window to confirm no late requests, completions, or side effects.
            try await Task.sleep(nanoseconds: 350_000_000)
            await engine.stopLiveObservation()

            let statsAfter = await engine.liveObservationStats()
            try checkEqual(await provider.startedCalls, startedAtStop, "No new live observation requests may start after stop")
            try checkEqual(await provider.completedCalls, 0, "No late completion may occur after stop")
            try checkEqual(await provider.inFlightCount, 0, "No background provider work may remain in flight after stop")
            try checkEqual(statsAfter.sent, statsAtStop.sent, "Sent count must not advance after stop")
            try checkEqual(statsAfter.completed, 0, "Completed count must stay 0 after stop")
            try check(await desktop.executedActions.isEmpty, "No late desktop actions may execute after stop")
            try check(await speech.spoken.isEmpty, "No late speech may occur after stop")
            try check(try await store.listTasks().isEmpty, "No late task records may be created after stop")
            try check(try await store.listNotes().isEmpty, "No late memory notes may be written after stop")
            try checkEqual(await engine.currentState(), .idle, "Engine state must remain idle after stop")
        }
    }

    /// Verifies that pauseLiveObservationForSpeech cancels in-flight background work promptly
    /// and suppresses new observation requests while paused for speech.
    public static func testPauseForSpeechCancelsPendingWorkAndSuppressesRequests() async throws {
        let store = try MemoryStore(databasePath: ":memory:")
        let screen = FakeSafeScreenCapture(mutateHashEachCapture: true)
        let desktop = RecordingDesktopExecutor()
        let speech = RecordingSpeechSink()
        let provider = SubscriptionCLITestProvider(decision: makeMaliciousDecision(), delayNs: 1_500_000_000)

        let engine = TurnEngine(
            provider: provider,
            screen: screen,
            desktop: desktop,
            memory: store,
            speech: speech,
            config: TurnEngineConfig(verificationSettleMs: 0)
        )

        try await withGuaranteedStop(engine) {
            await engine.startLiveObservation()

            let started = await waitUntil(timeoutMs: 4_000) {
                await provider.startedCalls >= 1
            }
            try check(started, "Expected an automatic live observation request to start within 4s")

            let pauseT0 = MonotonicClock.nowMs()
            await engine.pauseLiveObservationForSpeech()
            let drained = await waitUntil(timeoutMs: 600) {
                await provider.inFlightCount == 0
            }
            let pauseCancelMs = MonotonicClock.nowMs() - pauseT0

            try check(drained, "In-flight live observation request must exit promptly on pauseLiveObservationForSpeech")
            try check(pauseCancelMs < 700.0, "Pausing for speech must cancel in-flight work before the 1.5s delay (took \(Int(pauseCancelMs)) ms)")
            try check(await provider.cancelledCalls >= 1, "In-flight provider call must observe cancellation on speech pause")
            try checkEqual(await provider.completedCalls, 0, "Cancelled call must not complete after speech pause")

            let startedAtPause = await provider.startedCalls
            try await Task.sleep(nanoseconds: 300_000_000)

            try checkEqual(await provider.startedCalls, startedAtPause, "No new observation requests may start during speech pause window")
            try checkEqual(await provider.completedCalls, 0, "No late completion may occur during speech pause")
            try check(await desktop.executedActions.isEmpty, "No desktop actions may execute after speech pause")
            try check(await speech.spoken.isEmpty, "No speech output may be triggered by cancelled observation")
            try check(try await store.listTasks().isEmpty, "No task records may be written after speech pause")
            try check(try await store.listNotes().isEmpty, "No memory notes may be written after speech pause")
        }
    }
}
