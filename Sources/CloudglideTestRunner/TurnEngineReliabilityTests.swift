import Foundation
import CloudglideCore
import CloudglideProviders

/// Deterministic cross-app reliability regression tests for TurnEngine and DecisionPrompt.
/// Uses in-memory test doubles only (no real screen capture, GUI input, or network).
public enum TurnEngineReliabilityTests {
    private struct AssertionFailure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(
        _ condition: Bool,
        _ message: String = "Assertion failed",
        file: String = #fileID,
        line: Int = #line
    ) throws {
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

    private actor RecordingContextProvider: ModelProvider {
        private let decisions: [ModelDecision]
        private(set) var callCount: Int = 0
        private(set) var contexts: [TurnContext] = []

        nonisolated var capabilities: ProviderCapabilities {
            ProviderCapabilities(
                providerID: "reliability-test-double",
                displayName: "Reliability Test Double",
                authMode: .testDouble,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .cascadedBatch,
                defaultModel: "scripted-1",
                availableModels: ["scripted-1"],
                notes: "Deterministic test double"
            )
        }

        init(decisions: [ModelDecision]) {
            self.decisions = decisions
        }

        func healthCheck() async -> ProviderHealth {
            ProviderHealth(providerID: capabilities.providerID, available: true, reason: "ok", capabilities: capabilities)
        }

        func decide(context: TurnContext) async throws -> ModelDecision {
            callCount += 1
            contexts.append(context)
            let idx = min(callCount - 1, decisions.count - 1)
            return decisions[idx]
        }
    }

    private actor ReactiveScreenAndDesktop {
        private var currentFrame: ScreenFrame
        private var nextSeq: UInt64
        private var onExecute: (@Sendable (DesktopAction, ScreenFrame) -> ScreenFrame)?
        private(set) var executedActions: [(action: DesktopAction, frameSeq: UInt64, frontmostApp: String)] = []
        private(set) var releaseCount: Int = 0

        init(initialFrame: ScreenFrame, onExecute: (@Sendable (DesktopAction, ScreenFrame) -> ScreenFrame)? = nil) {
            self.currentFrame = initialFrame
            self.nextSeq = initialFrame.sequence
            self.onExecute = onExecute
        }

        func latestFrame() -> ScreenFrame {
            currentFrame
        }

        func captureFreshFrame() -> ScreenFrame {
            nextSeq += 1
            let fresh = ScreenFrame(
                sequence: nextSeq,
                monotonicMs: MonotonicClock.nowMs(),
                display: currentFrame.display,
                imageWidth: currentFrame.imageWidth,
                imageHeight: currentFrame.imageHeight,
                jpegData: currentFrame.jpegData,
                perceptualHash: currentFrame.perceptualHash,
                frontmostApp: currentFrame.frontmostApp,
                frontmostBundleID: currentFrame.frontmostBundleID,
                windowTitle: currentFrame.windowTitle,
                axSummary: currentFrame.axSummary
            )
            currentFrame = fresh
            return fresh
        }

        func setFrame(_ frame: ScreenFrame) {
            currentFrame = frame
            nextSeq = max(nextSeq, frame.sequence)
        }

        func execute(action: DesktopAction, frame: ScreenFrame) -> ActionOutcome {
            executedActions.append((action: action, frameSeq: frame.sequence, frontmostApp: frame.frontmostApp))
            if let onExecute {
                currentFrame = onExecute(action, currentFrame)
                nextSeq = max(nextSeq, currentFrame.sequence)
            }
            return ActionOutcome(
                actionID: action.id,
                kind: action.kind,
                succeeded: true,
                detail: "Executed \(action.kind.rawValue)",
                durationMs: 1.0
            )
        }

        func releaseAllHeldInputs() {
            releaseCount += 1
        }
    }

    private struct ScreenAdapter: ScreenCaptureProvider {
        let state: ReactiveScreenAndDesktop
        let topology: [DisplayDescriptor]

        func latestFrame() async throws -> ScreenFrame {
            await state.latestFrame()
        }

        func captureFreshFrame() async throws -> ScreenFrame {
            await state.captureFreshFrame()
        }

        func currentDisplayTopology() async -> [DisplayDescriptor] {
            topology
        }
    }

    private struct DesktopAdapter: DesktopToolExecutor {
        let state: ReactiveScreenAndDesktop

        func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
            await state.execute(action: action, frame: frame)
        }

        func releaseAllHeldInputs() async {
            await state.releaseAllHeldInputs()
        }
    }

    public static func runAll() async throws {
        try await testEmptyActionsWithDoneFalseNeverReportsSuccess()
        try await testVerificationRequestedNeverReportsSuccessPrematurelyAndBoundsEmptyLoops()
        try await testFocusAndUIChangingActionsInvalidateDependentInputAndForceReplan()
        try await testReplanAfterCrossAppFocusChangeReassessesSafetyPolicyOnNewApp()
        try await testDoesNotReplayAlreadyCompletedMutationsAndBoundsDuplicateLoops()
        try await testDoneFalseWithExecutedActionContinuesInsteadOfSucceedingEarly()
        try await testOneStepVerifiedSemanticsAndAnnotationPrefixPreserved()
        try testDecisionPromptInstructionsOutcomeRenderingAndInvalidActionGuard()
        try await testLongRunningOperationKeepsWaitingUntilVerified()
    }

    // MARK: - 1. Empty Actions with done: false

    private static func testEmptyActionsWithDoneFalseNeverReportsSuccess() async throws {
        // Subcase A: Explicit blocker reply with empty actions and done: false
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "Cannot locate the Save button.",
                    actions: [],
                    needsVerification: false,
                    done: false
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Click Save")
            try check(!result.succeeded, "Empty actions with done=false must never report success")
            try check(!result.cancelled)
            try checkEqual(result.finalReply, "Cannot locate the Save button.")
            try checkEqual(result.stepsExecuted, 1)
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
            let task = try await store.getTask(id: result.taskID)
            try checkEqual(task?.state, "active", "Incomplete turn must keep task active")
        }

        // Subcase B: Empty reply, empty actions, done: false, needsVerification: false
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [], needsVerification: false, done: false)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Do something")
            try check(!result.succeeded, "Empty actions with done=false must fail")
            try checkEqual(result.finalReply, "Could not verify the task in this turn.")
            try checkEqual(result.stepsExecuted, 1)
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
        }

        // Subcase C: Only finish action with done: false must not report success
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .finish, reason: "Finish")],
                    needsVerification: false,
                    done: false
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Finish check")
            try check(!result.succeeded, "Finish action with done=false must not report success")
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
        }

        // Subcase D: Step 0 executes action, Step 1 returns empty actions with done: false -> fails while preserving Step 0 outcome
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .click, x: 180, y: 200, reason: "Click Open")],
                    needsVerification: true,
                    done: false
                ),
                ModelDecision(
                    spokenReply: "The dialog did not open.",
                    actions: [],
                    needsVerification: false,
                    done: false
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Open dialog")
            try check(!result.succeeded, "Inconclusive follow-up with done=false must fail")
            try checkEqual(result.finalReply, "The dialog did not open.")
            try checkEqual(result.stepsExecuted, 2)
            try checkEqual(result.outcomes.count, 1, "Must preserve prior completed click outcome")
            try checkEqual(result.outcomes.first?.kind, .click)
            try checkEqual(result.outcomes.first?.succeeded, true)
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
        }
    }

    // MARK: - 2. Verification Requested & Empty Loop Bounds

    private static func testVerificationRequestedNeverReportsSuccessPrematurelyAndBoundsEmptyLoops() async throws {
        // Subcase A: [click, finish] with done: true and needsVerification: true must NOT succeed without verifying
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [
                        DesktopAction(kind: .click, x: 200, y: 220, reason: "Click Export"),
                        DesktopAction(kind: .finish, reason: "Finish")
                    ],
                    needsVerification: true,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 1, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Export document")
            try check(!result.succeeded, "Must not report success when model requested another verification")
            try checkEqual(result.stepsExecuted, 1)
            try checkEqual(await state.executedActions.count, 1)
            try checkEqual(result.outcomes.count, 1)
            try checkEqual(result.outcomes.first?.succeeded, true)
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
        }

        // Subcase B: Repeated empty verification requests are bounded before maxStepsPerTurn
        for doneFlag in [false, true] {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [], needsVerification: true, done: doneFlag)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 6, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Check status (done=\(doneFlag))")
            try check(!result.succeeded, "Repeated empty verification loop (done=\(doneFlag)) must fail")
            try checkEqual(result.stepsExecuted, 2, "Empty verification loop must stop at 2 consecutive empty steps, not burn all 6")
            try checkEqual(await provider.callCount, 2)
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
        }

        // Subcase C: Single empty verification request followed by verified done=true succeeds
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let frame = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: frame)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [], needsVerification: true, done: false),
                ModelDecision(spokenReply: "Ready", actions: [], needsVerification: false, done: true)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [frame.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Wait until ready")
            try check(result.succeeded, "Single re-observation resolving to done=true should succeed")
            try checkEqual(result.stepsExecuted, 2)
            try checkEqual(result.finalReply, "Ready")
        }
    }

    // MARK: - 3. Multi-Action Focus/UI Invalidation & Fresh Replan

    private static func testFocusAndUIChangingActionsInvalidateDependentInputAndForceReplan() async throws {
        struct BatchSpec {
            let label: String
            let first: DesktopAction
            let second: DesktopAction
            let trailing: [DesktopAction]
        }

        let specs: [BatchSpec] = [
            BatchSpec(
                label: "click then typeText",
                first: DesktopAction(kind: .click, x: 240, y: 180, reason: "Focus search box"),
                second: DesktopAction(kind: .typeText, text: "quarterly report", reason: "Type query"),
                trailing: []
            ),
            BatchSpec(
                label: "openApp then typeText",
                first: DesktopAction(kind: .openApp, appName: "Notes", reason: "Open Notes"),
                second: DesktopAction(kind: .typeText, text: "Buy groceries", reason: "Type note"),
                trailing: []
            ),
            BatchSpec(
                label: "pressKey cmd+l then typeText and return",
                first: DesktopAction(kind: .pressKey, key: "l", modifiers: ["cmd"], reason: "Focus address bar"),
                second: DesktopAction(kind: .typeText, text: "https://example.com", reason: "Type URL"),
                trailing: [DesktopAction(kind: .pressKey, key: "return", reason: "Navigate")]
            ),
            BatchSpec(
                label: "scroll then click",
                first: DesktopAction(kind: .scroll, x: 500, y: 400, deltaY: -320, reason: "Scroll list"),
                second: DesktopAction(kind: .click, x: 500, y: 520, reason: "Click revealed item"),
                trailing: []
            ),
            BatchSpec(
                label: "drag then click",
                first: DesktopAction(kind: .drag, x: 120, y: 120, toX: 320, toY: 120, reason: "Drag slider"),
                second: DesktopAction(kind: .click, x: 400, y: 400, reason: "Click Apply"),
                trailing: []
            ),
            BatchSpec(
                label: "wait then click",
                first: DesktopAction(kind: .wait, durationMs: 10, reason: "Wait for dialog"),
                second: DesktopAction(kind: .click, x: 300, y: 300, reason: "Click OK"),
                trailing: []
            )
        ]

        for spec in specs {
            // Part 1: With maxStepsPerTurn=1, must execute ONLY first action and NOT report success as if remaining steps ran
            do {
                let store = try MemoryStore(databasePath: ":memory:")
                let initial = makeFrame(seq: 1, app: "Safari", bundleID: "com.apple.Safari", windowTitle: "Start")
                let state = ReactiveScreenAndDesktop(initialFrame: initial)
                let batch = [spec.first, spec.second] + spec.trailing + [DesktopAction(kind: .finish, reason: "Done")]
                let provider = RecordingContextProvider(decisions: [
                    ModelDecision(spokenReply: "", actions: batch, needsVerification: false, done: true)
                ])
                let engine = TurnEngine(
                    provider: provider,
                    screen: ScreenAdapter(state: state, topology: [initial.display]),
                    desktop: DesktopAdapter(state: state),
                    memory: store,
                    config: TurnEngineConfig(maxStepsPerTurn: 1, verificationSettleMs: 0)
                )

                let result = await engine.submitInstruction("Batch \(spec.label)")
                try check(!result.succeeded, "Case '\(spec.label)': must not succeed when remaining dependent actions were invalidated")
                let executed = await state.executedActions
                try checkEqual(executed.count, 1, "Case '\(spec.label)': must dispatch only the first action on stale screen")
                try checkEqual(executed.first?.action.kind, spec.first.kind)
                try checkEqual(result.outcomes.first?.kind, spec.first.kind)
                try checkEqual(result.outcomes.first?.succeeded, true, "Case '\(spec.label)': must preserve completed first outcome")
                let deferredOutcomes = result.outcomes.dropFirst()
                try checkEqual(deferredOutcomes.count, 1 + spec.trailing.count, "Case '\(spec.label)': must record deferred dependent actions")
                for deferred in deferredOutcomes {
                    try check(!deferred.succeeded)
                    try check(deferred.skippedDueToStaleFrame, "Case '\(spec.label)': deferred action must be marked skippedDueToStaleFrame")
                }
            }

            // Part 2: With maxStepsPerTurn=3, Step 1 receives fresh observation + outcomes and completes replanned second action
            do {
                let store = try MemoryStore(databasePath: ":memory:")
                let initial = makeFrame(seq: 1, hash: 0x0011_0011_0011_0011, app: "Safari", bundleID: "com.apple.Safari", windowTitle: "Start")
                let state = ReactiveScreenAndDesktop(initialFrame: initial) { action, current in
                    let nextApp = action.kind == .openApp ? (action.appName ?? current.frontmostApp) : current.frontmostApp
                    let nextBundle = action.kind == .openApp ? "com.apple.Notes" : current.frontmostBundleID
                    return ScreenFrame(
                        sequence: current.sequence + 1,
                        monotonicMs: MonotonicClock.nowMs(),
                        display: current.display,
                        imageWidth: current.imageWidth,
                        imageHeight: current.imageHeight,
                        jpegData: current.jpegData,
                        perceptualHash: current.perceptualHash ^ 0x0000_FFFF_0000_FFFF,
                        frontmostApp: nextApp,
                        frontmostBundleID: nextBundle,
                        windowTitle: "Updated",
                        axSummary: current.axSummary
                    )
                }
                let provider = RecordingContextProvider(decisions: [
                    ModelDecision(
                        spokenReply: "",
                        actions: [spec.first, spec.second],
                        needsVerification: false,
                        done: true
                    ),
                    ModelDecision(
                        spokenReply: "",
                        actions: [spec.second],
                        needsVerification: false,
                        done: true
                    )
                ])
                let engine = TurnEngine(
                    provider: provider,
                    screen: ScreenAdapter(state: state, topology: [initial.display]),
                    desktop: DesktopAdapter(state: state),
                    memory: store,
                    config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0)
                )

                let result = await engine.submitInstruction("Replan \(spec.label)")
                try check(result.succeeded, "Case '\(spec.label)': replanned second step should succeed")
                try checkEqual(result.stepsExecuted, 2)
                let executed = await state.executedActions
                try checkEqual(executed.count, 2, "Case '\(spec.label)': both actions should run once across two observations")
                try checkEqual(executed[0].action.kind, spec.first.kind)
                try checkEqual(executed[1].action.kind, spec.second.kind)
                try check(executed[1].frameSeq > executed[0].frameSeq, "Case '\(spec.label)': second action must run on a newer fresh frame")

                let contexts = await provider.contexts
                try checkEqual(contexts.count, 2)
                try checkEqual(contexts[1].frame.windowTitle, "Updated", "Case '\(spec.label)': replan context must see updated screen")
                try check(contexts[1].previousOutcomes.contains(where: { $0.kind == spec.first.kind && $0.succeeded }))
                try check(contexts[1].previousOutcomes.contains(where: { $0.kind == spec.second.kind && $0.skippedDueToStaleFrame }))
            }
        }
    }

    // MARK: - 4. Cross-App Safety Reassessment After Focus Change

    private static func testReplanAfterCrossAppFocusChangeReassessesSafetyPolicyOnNewApp() async throws {
        let store = try MemoryStore(databasePath: ":memory:")
        let initial = makeFrame(seq: 1, app: "Safari", bundleID: "com.apple.Safari", windowTitle: "Settings Link")
        let state = ReactiveScreenAndDesktop(initialFrame: initial) { _, current in
            ScreenFrame(
                sequence: current.sequence + 1,
                monotonicMs: MonotonicClock.nowMs(),
                display: current.display,
                imageWidth: current.imageWidth,
                imageHeight: current.imageHeight,
                jpegData: current.jpegData,
                perceptualHash: 0xAAAA_BBBB_CCCC_DDDD,
                frontmostApp: "Passwords",
                frontmostBundleID: "com.apple.Passwords",
                windowTitle: "Saved Passwords",
                axSummary: ""
            )
        }

        let provider = RecordingContextProvider(decisions: [
            ModelDecision(
                spokenReply: "",
                actions: [
                    DesktopAction(kind: .click, x: 200, y: 200, reason: "Open credential settings"),
                    DesktopAction(kind: .typeText, text: "secret", reason: "Type into opened window")
                ],
                needsVerification: false,
                done: true
            ),
            ModelDecision(
                spokenReply: "",
                actions: [
                    DesktopAction(kind: .typeText, text: "secret", reason: "Type into opened window")
                ],
                needsVerification: false,
                done: true
            )
        ])

        let engine = TurnEngine(
            provider: provider,
            screen: ScreenAdapter(state: state, topology: [initial.display]),
            desktop: DesktopAdapter(state: state),
            memory: store,
            safety: SafetyPolicy(),
            config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0)
        )

        let result = await engine.submitInstruction("Click and type")
        try check(!result.succeeded, "Typing into forbidden Passwords app after focus change must be blocked")
        try checkEqual(result.finalReply, "Controlling this app is not allowed.")
        let executed = await state.executedActions
        try checkEqual(executed.count, 1, "Only initial Safari click may run; deferred typing must be blocked on fresh Passwords frame")
        try checkEqual(executed.first?.action.kind, .click)
    }

    // MARK: - 5. Prevent Replay of Already-Completed Mutations & Bound Duplicate Loops

    private static func testDoesNotReplayAlreadyCompletedMutationsAndBoundsDuplicateLoops() async throws {
        // Subcase A: Repeated identical click is never replayed and duplicate loop is bounded
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1, app: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Doc")
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let repeatedClick = DesktopAction(kind: .click, x: 300, y: 300, reason: "Click Submit")
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [repeatedClick], needsVerification: true, done: false),
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .click, x: 300, y: 300, reason: "Click Submit again")], needsVerification: false, done: true)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 6, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Submit form")
            try check(!result.succeeded, "Duplicate replay loop must fail instead of succeeding")
            try checkEqual(await state.executedActions.count, 1, "Already-completed click must never be replayed")
            try checkEqual(result.stepsExecuted, 3, "Duplicate loop must stop at bound (1 execution + 2 blocked replays), not burn all 6 steps")
            try checkEqual(result.outcomes.first?.succeeded, true, "Original completed click outcome must be preserved")
            try checkEqual(result.outcomes.count, 3)
        }

        // Subcase B: Replayed [openApp, typeText] batch blocks openApp replay and lets next replan execute typeText cleanly
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1, app: "Finder", bundleID: "com.apple.finder", windowTitle: "Desktop")
            let state = ReactiveScreenAndDesktop(initialFrame: initial) { action, current in
                if action.kind == .openApp {
                    return ScreenFrame(
                        sequence: current.sequence + 1,
                        monotonicMs: MonotonicClock.nowMs(),
                        display: current.display,
                        imageWidth: current.imageWidth,
                        imageHeight: current.imageHeight,
                        jpegData: current.jpegData,
                        perceptualHash: 0x1111_2222_3333_4444,
                        frontmostApp: "Notes",
                        frontmostBundleID: "com.apple.Notes",
                        windowTitle: "New Note",
                        axSummary: ""
                    )
                }
                return current
            }
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [
                        DesktopAction(kind: .openApp, appName: "Notes", reason: "Open Notes"),
                        DesktopAction(kind: .typeText, text: "Meeting agenda", reason: "Write agenda")
                    ],
                    needsVerification: false,
                    done: true
                ),
                ModelDecision(
                    spokenReply: "",
                    actions: [
                        DesktopAction(kind: .openApp, appName: "Notes", reason: "Open Notes again"),
                        DesktopAction(kind: .typeText, text: "Meeting agenda", reason: "Write agenda")
                    ],
                    needsVerification: false,
                    done: true
                ),
                ModelDecision(
                    spokenReply: "",
                    actions: [
                        DesktopAction(kind: .typeText, text: "Meeting agenda", reason: "Write agenda")
                    ],
                    needsVerification: false,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 5, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Open Notes and write Meeting agenda")
            try check(result.succeeded, "Turn should recover on step 3 without replaying openApp")
            try checkEqual(result.stepsExecuted, 3)
            let executed = await state.executedActions
            try checkEqual(executed.count, 2, "openApp must run once and typeText must run once")
            try checkEqual(executed[0].action.kind, .openApp)
            try checkEqual(executed[1].action.kind, .typeText)
            try checkEqual(executed[1].frontmostApp, "Notes")
        }

        // Subcase C: Already-completed typeText is not replayed even when screen visually changes
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1, hash: 0x0000_0000_0000_0001, app: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Draft")
            let state = ReactiveScreenAndDesktop(initialFrame: initial) { _, current in
                ScreenFrame(
                    sequence: current.sequence + 1,
                    monotonicMs: MonotonicClock.nowMs(),
                    display: current.display,
                    imageWidth: current.imageWidth,
                    imageHeight: current.imageHeight,
                    jpegData: current.jpegData,
                    perceptualHash: 0xFFFF_0000_FFFF_0000,
                    frontmostApp: current.frontmostApp,
                    frontmostBundleID: current.frontmostBundleID,
                    windowTitle: "Draft - Edited",
                    axSummary: ""
                )
            }
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .typeText, text: "Hello", reason: "Type greeting")],
                    needsVerification: true,
                    done: false
                ),
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .typeText, text: "Hello", reason: "Type greeting")],
                    needsVerification: false,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 5, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Type Hello")
            try check(!result.succeeded, "Replayed typeText loop must not succeed")
            try checkEqual(await state.executedActions.count, 1, "typeText must not be replayed after already succeeding")
        }

        // Subcase D: Cross-app round-trip (Notes -> Safari -> Notes) is allowed
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1, app: "Finder", bundleID: "com.apple.finder", windowTitle: "Desktop")
            let state = ReactiveScreenAndDesktop(initialFrame: initial) { action, current in
                let nextApp = action.appName ?? current.frontmostApp
                let nextBundle = nextApp == "Notes" ? "com.apple.Notes" : "com.apple.Safari"
                return ScreenFrame(
                    sequence: current.sequence + 1,
                    monotonicMs: MonotonicClock.nowMs(),
                    display: current.display,
                    imageWidth: current.imageWidth,
                    imageHeight: current.imageHeight,
                    jpegData: current.jpegData,
                    perceptualHash: current.perceptualHash ^ 0x5555_5555_5555_5555,
                    frontmostApp: nextApp,
                    frontmostBundleID: nextBundle,
                    windowTitle: nextApp,
                    axSummary: ""
                )
            }
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .openApp, appName: "Notes")], needsVerification: true, done: false),
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .openApp, appName: "Safari")], needsVerification: true, done: false),
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .openApp, appName: "Notes")], needsVerification: false, done: true)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Switch Notes, Safari, then back to Notes")
            try check(result.succeeded, "Legitimate cross-app round-trip should succeed")
            try checkEqual(await state.executedActions.count, 3)
        }

        // Subcase E: Scroll repeats while screen changes, then stops bounded when screen stops changing
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1, hash: 0x0000_0000_0000_0000, app: "Safari", bundleID: "com.apple.Safari", windowTitle: "Feed", axSummary: "Row 1")
            let state = ReactiveScreenAndDesktop(initialFrame: initial) { _, current in
                if current.axSummary == "Row 1" {
                    return ScreenFrame(
                        sequence: current.sequence + 1,
                        monotonicMs: MonotonicClock.nowMs(),
                        display: current.display,
                        imageWidth: current.imageWidth,
                        imageHeight: current.imageHeight,
                        jpegData: current.jpegData,
                        perceptualHash: 0xFFFF_FFFF_FFFF_FFFF,
                        frontmostApp: current.frontmostApp,
                        frontmostBundleID: current.frontmostBundleID,
                        windowTitle: current.windowTitle,
                        axSummary: "Row 2"
                    )
                }
                return current
            }
            let scrollDown = DesktopAction(kind: .scroll, x: 400, y: 400, deltaY: -300, reason: "Scroll down")
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [scrollDown], needsVerification: true, done: false)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 6, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Scroll to bottom")
            try check(!result.succeeded, "Stuck scroll loop on unchanged screen must fail")
            try checkEqual(await state.executedActions.count, 2, "Scroll should execute twice while screen changed, then block on unchanged screen")
            try checkEqual(result.stepsExecuted, 4, "Must stop bounded at 2 executions + 2 blocked duplicates, not burn all 6 steps")
        }
    }

    // MARK: - 6. done: false with Executed Action Continues Instead of Succeeding Early

    private static func testDoneFalseWithExecutedActionContinuesInsteadOfSucceedingEarly() async throws {
        // Continues to next step and succeeds when model later sets done: true
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .click, x: 160, y: 160, reason: "Focus input")],
                    needsVerification: false,
                    done: false
                ),
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .typeText, text: "done", reason: "Type text")],
                    needsVerification: false,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Focus and type done")
            try check(result.succeeded)
            try checkEqual(result.stepsExecuted, 2)
            try checkEqual(await state.executedActions.count, 2)
        }

        // With maxStepsPerTurn=1, done=false must NOT report success even when needsVerification=false
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .click, x: 160, y: 160, reason: "Focus input")],
                    needsVerification: false,
                    done: false
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 1, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Focus input")
            try check(!result.succeeded, "done=false must never report success")
            try checkEqual(result.stepsExecuted, 1)
            try checkEqual(result.outcomes.count, 1)
            try checkEqual(result.outcomes.first?.succeeded, true)
            try checkEqual(await engine.metricsSnapshot().succeededTurns, 0)
        }
    }

    // MARK: - 7. Verified One-Step Semantics Preserved

    private static func testOneStepVerifiedSemanticsAndAnnotationPrefixPreserved() async throws {
        // [annotate, click] with done: true succeeds in 1 step
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let ring = ScreenAnnotation(kind: .targetRing, point: Point2D(x: 200, y: 200), label: "Target")
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [
                        DesktopAction(kind: .annotate, annotation: ring, reason: "Highlight target"),
                        DesktopAction(kind: .click, x: 200, y: 200, reason: "Click target")
                    ],
                    needsVerification: false,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Highlight and click")
            try check(result.succeeded, "Non-mutating annotate before click should keep verified 1-step semantics")
            try checkEqual(result.stepsExecuted, 1)
            try checkEqual(await state.executedActions.count, 1)
            try checkEqual(result.outcomes.count, 2)
        }

        // [click, finish] with done: true and needsVerification: false succeeds in 1 step
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [
                        DesktopAction(kind: .click, x: 200, y: 200, reason: "Click Save"),
                        DesktopAction(kind: .finish, reason: "Finish")
                    ],
                    needsVerification: false,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Click Save")
            try check(result.succeeded, "Verified 1-step click with finish should succeed in 1 step")
            try checkEqual(result.stepsExecuted, 1)
            try checkEqual(await state.executedActions.count, 1)
        }
    }

    // MARK: - 8. DecisionPrompt Instructions, Outcomes Rendering & Invalid Action Guard

    private static func testDecisionPromptInstructionsOutcomeRenderingAndInvalidActionGuard() throws {
        let systemPrompt = DecisionPrompt.buildSystemInstructions()
        try check(
            systemPrompt.contains("one reversible action per fresh observation"),
            "System instructions must prefer one reversible action per fresh observation"
        )
        try check(
            systemPrompt.contains("Do not chain dependent follow-up input"),
            "System instructions must discourage chaining dependent follow-up input"
        )
        try check(
            !systemPrompt.contains("\u{2014}"),
            "System instructions must not contain em dashes"
        )

        let ctx = TurnContext(
            turnID: "t-prompt",
            taskID: 1,
            taskTitle: "Cross-app test",
            userInstruction: "Open Notes and write hello",
            frame: makeFrame(seq: 5, app: "Notes", bundleID: "com.apple.Notes", windowTitle: "Note"),
            recentHistory: [],
            memoryContext: "",
            previousOutcomes: [
                ActionOutcome(actionID: "a1", kind: .openApp, succeeded: true, detail: "Opened Notes", durationMs: 5),
                ActionOutcome(actionID: "a2", kind: .typeText, succeeded: false, detail: "Deferred pending fresh observation after openApp", durationMs: 0, skippedDueToStaleFrame: true),
                ActionOutcome(actionID: "a3", kind: .click, succeeded: false, detail: "Target not clickable", durationMs: 2)
            ],
            stepIndex: 1,
            maxSteps: 6,
            displayChangedSinceLastStep: false
        )
        let userPrompt = DecisionPrompt.buildUserPrompt(context: ctx)
        try check(userPrompt.contains("- openApp: ok (Opened Notes)"), "Prompt must render ok outcomes clearly")
        try check(userPrompt.contains("- typeText: deferred (Deferred pending fresh observation after openApp)"), "Prompt must distinguish deferred outcomes from failures")
        try check(userPrompt.contains("- click: failed (Target not clickable)"), "Prompt must render failed outcomes clearly")
        try check(!userPrompt.contains("\u{2014}"), "User prompt must not contain em dashes")

        // Unrecognized-only actions array must throw instead of silently collapsing to actions: [] with done: true
        let unknownActionsJSON = """
        {"spokenReply":"","statusLabel":"Working","actions":[{"kind":"clickButton","reason":"Bad kind"}],"needsVerification":false,"done":true}
        """
        var threwInvalid = false
        do {
            _ = try DecisionPrompt.parseDecision(from: unknownActionsJSON)
        } catch ProviderError.invalidResponse {
            threwInvalid = true
        }
        try check(threwInvalid, "Decision with only unrecognized action kinds must throw invalidResponse")
    }

    // MARK: - 9. Long-Running Operations Keep Waiting Until Verified

    /// Simulates an app export started by the Export click. Progress is driven by what the engine does, not by wall time:
    /// the export completes after `requiredTicks` executed waits (or observed frames when `reportsProgress` is set).
    /// Without progress reporting the running export screen is static (same hash, title and accessibility summary).
    private actor LongExportDesktop: ScreenCaptureProvider, DesktopToolExecutor {
        private let requiredTicks: Int
        private let reportsProgress: Bool
        private var started = false
        private var ticks = 0
        private var seq: UInt64 = 1
        private(set) var executedActions: [DesktopAction] = []
        private var waitScale: Double = 1
        var executedKinds: [DesktopActionKind] { executedActions.map(\.kind) }

        init(requiredTicks: Int, reportsProgress: Bool = false) {
            self.requiredTicks = requiredTicks
            self.reportsProgress = reportsProgress
        }

        func finishExportNow() {
            ticks = requiredTicks
        }

        func setWaitScale(_ scale: Double) {
            waitScale = scale
        }

        private func frame() -> ScreenFrame {
            seq += 1
            let axSummary: String
            let hash: UInt64
            if !started {
                axSummary = "Export button"
                hash = 0x00FF_00FF_00FF_00FF
            } else if ticks >= requiredTicks {
                axSummary = "Export complete"
                hash = 0xFFFF_FFFF_0000_0000
            } else {
                axSummary = reportsProgress ? "Exporting step \(ticks)" : "Exporting"
                hash = 0x0F0F_0F0F_0F0F_0F0F
                if reportsProgress { ticks += 1 }
            }
            return makeFrame(seq: seq, hash: hash, app: "Final Cut Pro", bundleID: "com.apple.FinalCut", windowTitle: "Project", axSummary: axSummary)
        }

        func latestFrame() async throws -> ScreenFrame { frame() }
        func captureFreshFrame() async throws -> ScreenFrame { frame() }
        nonisolated func currentDisplayTopology() async -> [DisplayDescriptor] { [makeDisplay()] }

        func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
            executedActions.append(action)
            if action.kind == .click {
                started = true
            }
            if action.kind == .wait {
                try await Task.sleep(nanoseconds: UInt64(Double(action.durationMs ?? 0) * waitScale) * 1_000_000)
                if started && !reportsProgress { ticks += 1 }
            }
            return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "Executed \(action.kind.rawValue)", durationMs: 1)
        }

        func releaseAllHeldInputs() async {}
    }

    /// Returns scripted decisions after a per-call delay, like a slow model response.
    private actor DelayedScriptedProvider: ModelProvider {
        private let script: [(delayMs: UInt64, decision: ModelDecision)]
        private(set) var callCount = 0

        init(script: [(delayMs: UInt64, decision: ModelDecision)]) {
            self.script = script
        }

        nonisolated var capabilities: ProviderCapabilities {
            ProviderCapabilities(
                providerID: "delayed-test-double",
                displayName: "Delayed Test Double",
                authMode: .testDouble,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .cascadedBatch,
                defaultModel: "scripted-1",
                availableModels: ["scripted-1"],
                notes: "Deterministic test double"
            )
        }

        func healthCheck() async -> ProviderHealth {
            ProviderHealth(providerID: capabilities.providerID, available: true, reason: "ok", capabilities: capabilities)
        }

        func decide(context: TurnContext) async throws -> ModelDecision {
            callCount += 1
            let entry = script[min(callCount - 1, script.count - 1)]
            try await Task.sleep(nanoseconds: entry.delayMs * 1_000_000)
            return entry.decision
        }
    }

    /// Streams each scripted decision's actions as chunks before returning it, like a live provider.
    private actor StreamingScriptedProvider: ModelProvider {
        private let decisions: [ModelDecision]
        private var callCount = 0

        init(decisions: [ModelDecision]) {
            self.decisions = decisions
        }

        nonisolated var capabilities: ProviderCapabilities {
            ProviderCapabilities(
                providerID: "streaming-test-double",
                displayName: "Streaming Test Double",
                authMode: .testDouble,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .cascadedBatch,
                defaultModel: "scripted-1",
                availableModels: ["scripted-1"],
                notes: "Deterministic test double"
            )
        }

        func healthCheck() async -> ProviderHealth {
            ProviderHealth(providerID: capabilities.providerID, available: true, reason: "ok", capabilities: capabilities)
        }

        func decide(context: TurnContext) async throws -> ModelDecision {
            callCount += 1
            return decisions[min(callCount - 1, decisions.count - 1)]
        }

        func decideStreaming(
            context: TurnContext,
            onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void
        ) async throws -> ModelDecision {
            let decision = try await decide(context: context)
            for (index, action) in decision.actions.enumerated() {
                await onChunk(.action(action, index: index))
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            return decision
        }
    }

    /// Model double that behaves like a well-prompted model during a long export:
    /// clicks Export, then keeps waiting (explicit `wait` or empty re-observation) until the screen confirms completion.
    private actor ExportWatchingProvider: ModelProvider {
        enum Style { case explicitWait, emptyReobserve }
        private let style: Style
        private let waitMs: Int
        private(set) var callCount = 0

        init(style: Style, waitMs: Int = 40) {
            self.style = style
            self.waitMs = waitMs
        }

        nonisolated var capabilities: ProviderCapabilities {
            ProviderCapabilities(
                providerID: "export-watching-double",
                displayName: "Export Watching Double",
                authMode: .testDouble,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .cascadedBatch,
                defaultModel: "scripted-1",
                availableModels: ["scripted-1"],
                notes: "Deterministic test double"
            )
        }

        func healthCheck() async -> ProviderHealth {
            ProviderHealth(providerID: capabilities.providerID, available: true, reason: "ok", capabilities: capabilities)
        }

        func decide(context: TurnContext) async throws -> ModelDecision {
            callCount += 1
            let ax = context.frame.axSummary
            if ax == "Export complete" {
                return ModelDecision(spokenReply: "Export finished.", actions: [], needsVerification: false, done: true)
            }
            if ax.hasPrefix("Exporting") {
                switch style {
                case .explicitWait:
                    return ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .wait, durationMs: waitMs, reason: "Wait for export")], needsVerification: true, done: false)
                case .emptyReobserve:
                    return ModelDecision(spokenReply: "", actions: [], needsVerification: true, done: false)
                }
            }
            return ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .click, x: 600, y: 400, reason: "Click Export")], needsVerification: true, done: false)
        }
    }

    private static func testLongRunningOperationKeepsWaitingUntilVerified() async throws {
        // Subcase A: Repeated `wait` on a static "Exporting" screen is progress, not a duplicate loop,
        // and does not consume the action step budget.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: 6)
            let provider = ExportWatchingProvider(style: .explicitWait)
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0, maxWaitPerTurnMs: 10_000, progressPollMs: 10)
            )

            let result = await engine.submitInstruction("Export the video")
            try check(result.succeeded, "Long export must verify once it completes, got: \(result.finalReply)")
            try checkEqual(result.finalReply, "Export finished.")
            let kinds = await desktop.executedKinds
            try checkEqual(kinds.filter { $0 == .click }.count, 1, "Export must be clicked exactly once")
            try checkEqual(kinds.filter { $0 == .wait }.count, 6, "Engine must keep waiting past the duplicate and step bounds")
            try checkEqual(result.stepsExecuted, 8, "1 click + 6 waits + 1 verifying decision")
            try checkEqual(try await store.getTask(id: result.taskID)?.state, "completed")
        }

        // Subcase B: Model re-observes with empty actions while the export progress advances.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: 8, reportsProgress: true)
            let provider = ExportWatchingProvider(style: .emptyReobserve)
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0, maxWaitPerTurnMs: 10_000, progressPollMs: 10)
            )

            let result = await engine.submitInstruction("Export the video")
            try check(result.succeeded, "Visible progress must keep the turn re-observing until completion, got: \(result.finalReply)")
            try checkEqual(result.finalReply, "Export finished.")
            try checkEqual(await desktop.executedKinds, [.click])
            try check(result.stepsExecuted > 4, "Progress re-observation must not consume maxStepsPerTurn")
        }

        // Subcase C: Empty re-observation on a static screen stays bounded at 2 consecutive empty steps.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let provider = ExportWatchingProvider(style: .emptyReobserve)
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 6, verificationSettleMs: 0, maxWaitPerTurnMs: 10_000, progressPollMs: 10)
            )

            let result = await engine.submitInstruction("Export the video")
            try check(!result.succeeded)
            try checkEqual(result.finalReply, "Could not verify the task in this turn.")
            try checkEqual(result.stepsExecuted, 3, "1 click + 2 empty re-observations on an unchanged screen")
        }

        // Subcase D: An operation that outlasts the wait budget ends with a resumable still-waiting reply
        // instead of "Could not verify", and "continue" resumes the same task to verified completion.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let provider = ExportWatchingProvider(style: .explicitWait)
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0, maxWaitPerTurnMs: 300, progressPollMs: 10)
            )

            let t0 = MonotonicClock.nowMs()
            let first = await engine.submitInstruction("Export the video")
            let elapsed = MonotonicClock.nowMs() - t0
            try check(!first.succeeded)
            try check(!first.cancelled)
            try checkEqual(first.finalReply, TurnEngine.stillWaitingReply)
            try check(elapsed < 3_000, "Wait budget must bound the turn, took \(elapsed) ms")
            try checkEqual(try await store.getTask(id: first.taskID)?.state, "active", "Timed-out wait must keep the task resumable")

            await desktop.finishExportNow()
            let resumed = await engine.submitInstruction("continue")
            try check(resumed.succeeded, "Continue must resume and verify the export, got: \(resumed.finalReply)")
            try checkEqual(resumed.taskID, first.taskID)
            try checkEqual(await desktop.executedKinds.filter { $0 == .click }.count, 1, "Resuming must not click Export again")
        }

        // Subcase E: Interleaved waits must not reset the repeat bound of scrolls on an unchanged screen.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1, app: "Safari", bundleID: "com.apple.Safari", windowTitle: "Feed", axSummary: "Row 1")
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let scroll = DesktopAction(kind: .scroll, x: 400, y: 400, deltaY: -300, reason: "Scroll down")
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [scroll], needsVerification: true, done: false),
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .wait, durationMs: 1, reason: "Wait")], needsVerification: true, done: false),
                ModelDecision(spokenReply: "", actions: [scroll], needsVerification: true, done: false),
                ModelDecision(spokenReply: "", actions: [scroll], needsVerification: true, done: false)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 8, verificationSettleMs: 0, maxWaitPerTurnMs: 10_000, progressPollMs: 1)
            )

            let result = await engine.submitInstruction("Scroll to bottom")
            try check(!result.succeeded)
            let scrolls = await state.executedActions.filter { $0.action.kind == .scroll }.count
            try checkEqual(scrolls, 1, "A wait between scrolls must not let a scroll repeat on an unchanged screen")
        }

        // Subcase F: Exhausting the action step budget reports a resumable step-limit reply, not "Could not verify".
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: initial) { action, current in
                makeFrame(seq: current.sequence + 1, hash: current.perceptualHash &+ 0x0101_0101_0101_0101, windowTitle: action.text ?? "")
            }
            let provider = RecordingContextProvider(decisions: (0..<6).map { index in
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .typeText, text: "line \(index)", reason: "Type")], needsVerification: true, done: false)
            })
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0)
            )

            let result = await engine.submitInstruction("Type six lines")
            try check(!result.succeeded)
            try checkEqual(result.stepsExecuted, 3)
            try checkEqual(result.finalReply, TurnEngine.stepLimitReply)
            try checkEqual(try await store.getTask(id: result.taskID)?.state, "active")
        }

        // Subcase G: A wait placed after `finish` never runs, so it must not count as free waiting.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .finish, reason: "Finish"), DesktopAction(kind: .wait, durationMs: 1, reason: "Wait")],
                    needsVerification: true,
                    done: false
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0, maxWaitPerTurnMs: 10_000, progressPollMs: 1)
            )

            let result = await engine.submitInstruction("Export the video")
            try check(!result.succeeded)
            try checkEqual(result.stepsExecuted, 3, "Unexecutable trailing wait must consume the step budget")
            try checkEqual(await provider.callCount, 3)
        }

        // Subcase H: A batch of long waits is clamped to the remaining wait budget.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let longWait = { DesktopAction(kind: .wait, durationMs: 2_000, reason: "Wait") }
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [longWait(), longWait(), longWait(), longWait()], needsVerification: true, done: false)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0, maxWaitPerTurnMs: 300, progressPollMs: 1)
            )

            let result = await engine.submitInstruction("Wait for the export")
            try checkEqual(result.finalReply, TurnEngine.stillWaitingReply)
            let waits = await desktop.executedActions.filter { $0.kind == .wait }
            try checkEqual(waits.count, 1, "Waits past the budget must not run")
            try check((waits.first?.durationMs ?? .max) <= 300, "The wait must be clamped to the remaining budget")
            try checkEqual(await provider.callCount, 2, "Exactly one decision after the budget is spent, to observe the final screen")
        }

        // Subcase H2: A wait cut short by the budget cannot report success, even when the decision claims done.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let provider = RecordingContextProvider(decisions: [
                ModelDecision(spokenReply: "Done.", actions: [DesktopAction(kind: .wait, durationMs: 2_000, reason: "Wait")], needsVerification: false, done: true)
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0, maxWaitPerTurnMs: 300, progressPollMs: 1)
            )

            let result = await engine.submitInstruction("Wait for the export")
            try check(!result.succeeded, "A shortened wait must not be accepted as completion")
            try checkEqual(result.finalReply, TurnEngine.stillWaitingReply)
            try checkEqual(await desktop.executedActions.count, 1)
            let spoken = try await store.recentHistory(taskID: result.taskID, limit: 10).filter { $0.role == "assistant" }
            try checkEqual(spoken.count, 1, "The reply of a decision rejected by the exhausted budget must not be spoken or saved")
        }

        // Subcase H4: A decision that arrives after the budget ran out during the model call is not presented.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let provider = DelayedScriptedProvider(script: [
                (0, ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .wait, durationMs: 45, reason: "Wait")], needsVerification: true, done: false)),
                (400, ModelDecision(spokenReply: "Done.", actions: [DesktopAction(kind: .wait, durationMs: 2_000, reason: "Wait")], needsVerification: false, done: true))
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 0, maxWaitPerTurnMs: 300, progressPollMs: 1)
            )

            let result = await engine.submitInstruction("Wait for the export")
            try checkEqual(result.finalReply, TurnEngine.stillWaitingReply)
            try checkEqual(await provider.callCount, 2)
            try checkEqual(await desktop.executedActions.count, 1)
            let spoken = try await store.recentHistory(taskID: result.taskID, limit: 10).filter { $0.role == "assistant" }
            try check(spoken.isEmpty, "A decision rejected by the spent budget must not be spoken or saved")
        }

        // Subcase H3: A wait request longer than the executor honours does not spend the whole budget at once.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: 3)
            let provider = ExportWatchingProvider(style: .explicitWait, waitMs: 600_000)
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0, maxWaitPerTurnMs: 600_000, progressPollMs: 1)
            )

            await desktop.setWaitScale(0)
            let result = await engine.submitInstruction("Export the video")
            try check(result.succeeded, "Oversized wait requests must keep waiting in executor-sized steps, got: \(result.finalReply)")
            let waits = await desktop.executedActions.filter { $0.kind == .wait }
            try checkEqual(waits.count, 3)
            try check(waits.allSatisfy { $0.durationMs == 600_000 }, "Requests within the remaining budget are passed through unchanged")
        }

        // Subcase I: Streamed waits run in the turn, so a wait never lets a dependent click run without a fresh observation.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let initial = makeFrame(seq: 1)
            let state = ReactiveScreenAndDesktop(initialFrame: initial)
            let provider = StreamingScriptedProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .wait, durationMs: 1, reason: "Wait")], needsVerification: true, done: false),
                ModelDecision(
                    spokenReply: "",
                    actions: [DesktopAction(kind: .wait, durationMs: 1, reason: "Wait"), DesktopAction(kind: .click, x: 300, y: 300, reason: "Click Done")],
                    needsVerification: false,
                    done: true
                )
            ])
            let engine = TurnEngine(
                provider: provider,
                screen: ScreenAdapter(state: state, topology: [initial.display]),
                desktop: DesktopAdapter(state: state),
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 1, verificationSettleMs: 0, maxWaitPerTurnMs: 10_000, progressPollMs: 1)
            )

            let result = await engine.submitInstruction("Wait, then click Done")
            try check(!result.succeeded, "A click deferred behind a wait must not report success")
            try checkEqual(await state.executedActions.map(\.action.kind), [.wait, .wait])
        }

        // Subcase J: Interrupting a turn while it waits cancels it and does not mark the task active again.
        do {
            let store = try MemoryStore(databasePath: ":memory:")
            let desktop = LongExportDesktop(requiredTicks: .max)
            let provider = ExportWatchingProvider(style: .explicitWait, waitMs: 2_000)
            let engine = TurnEngine(
                provider: provider,
                screen: desktop,
                desktop: desktop,
                memory: store,
                config: TurnEngineConfig(maxStepsPerTurn: 4, verificationSettleMs: 0, maxWaitPerTurnMs: 1_000, progressPollMs: 1)
            )

            let turn = Task { await engine.submitInstruction("Export the video") }
            var waitStarted = false
            for _ in 0..<500 where !waitStarted {
                try await Task.sleep(nanoseconds: 5_000_000)
                waitStarted = await desktop.executedKinds.contains(.wait)
            }
            try check(waitStarted, "The turn must reach the wait before the interrupt")
            try await Task.sleep(nanoseconds: 20_000_000)
            _ = await engine.interrupt(reason: "User stopped")
            let result = await turn.value
            try check(result.cancelled, "Interrupted wait must report cancellation, got: \(result.finalReply)")
            try checkEqual(try await store.getTask(id: result.taskID)?.state, "interrupted")
        }

        // Subcase K: The decision prompt tells the model to keep waiting on long-running operations.
        let systemPrompt = DecisionPrompt.buildSystemInstructions()
        try check(systemPrompt.contains("long-running operation"), "System instructions must cover long-running operations")
        try check(!systemPrompt.contains("\u{2014}"), "System instructions must not contain em dashes")
    }
}
