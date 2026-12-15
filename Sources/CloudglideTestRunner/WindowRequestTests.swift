import Foundation
import CloudglideCore
import CloudglideMacOS

/// Deterministic unit tests for `WindowRequest` parsing and `WindowControl` execution.
/// Uses in-memory test doubles so no real macOS desktop input or window mutation ever occurs.
public enum WindowRequestTests {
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

    private static func checkApprox(
        _ actual: Double,
        _ expected: Double,
        accuracy: Double,
        _ message: String = "",
        file: String = #fileID,
        line: Int = #line
    ) throws {
        if abs(actual - expected) > accuracy {
            throw AssertionFailure(message: "\(file):\(line) - Expected \(expected) +/- \(accuracy), got \(actual). \(message)")
        }
    }

    // MARK: - Test Doubles

    private struct RecordedClick: Sendable {
        let action: DesktopAction
        let mappedPoint: Point2D?
    }

    private actor MockDesktopExecutor: DesktopToolExecutor {
        enum Behavior: Sendable {
            case succeed
            case failOutcome(String)
            case throwError(String)
        }

        private var behavior: Behavior
        private(set) var executedActions: [RecordedClick] = []
        private(set) var releaseCount: Int = 0

        init(behavior: Behavior = .succeed) {
            self.behavior = behavior
        }

        func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
            let mapped: Point2D?
            if let x = action.x, let y = action.y {
                mapped = mapper.imagePixelToCGScreenPoint(
                    pixel: Point2D(x: x, y: y),
                    imageWidth: frame.imageWidth,
                    imageHeight: frame.imageHeight,
                    display: frame.display
                )
            } else {
                mapped = nil
            }
            executedActions.append(RecordedClick(action: action, mappedPoint: mapped))

            switch behavior {
            case .succeed:
                return ActionOutcome(
                    actionID: action.id,
                    kind: action.kind,
                    succeeded: true,
                    detail: "Mock executed \(action.kind.rawValue)",
                    durationMs: 1.0
                )
            case .failOutcome(let detail):
                return ActionOutcome(
                    actionID: action.id,
                    kind: action.kind,
                    succeeded: false,
                    detail: detail,
                    durationMs: 1.0
                )
            case .throwError(let message):
                throw AssertionFailure(message: message)
            }
        }

        func releaseAllHeldInputs() async {
            releaseCount += 1
        }
    }

    private final class MockWindowEnvironment: WindowControlEnvironment, @unchecked Sendable {
        var selfPID: pid_t = 9999
        var selfBundleID: String? = "com.cloudglide.app"
        var accessibilityTrusted: Bool = true
        var secureEventInputEnabled: Bool = false
        var displays: [DisplayDescriptor] = [
            DisplayDescriptor(
                displayID: 1,
                cgBounds: Rect2D(x: 0, y: 0, width: 1512, height: 982),
                scaleFactor: 2.0,
                isPrimary: true
            )
        ]

        var frontmostApps: [WindowControlAppInfo?] = [
            WindowControlAppInfo(pid: 420, appName: "TextEdit", bundleID: "com.apple.TextEdit")
        ]
        private var frontmostCallIndex: Int = 0

        var initialResult: WindowControlInspectionResult = .ready(
            WindowControlTarget(
                windowToken: "win-1",
                buttonToken: "btn-1",
                windowTitle: "Draft.txt",
                point: Point2D(x: 118.0, y: 74.0),
                frame: Rect2D(x: 112.0, y: 68.0, width: 12.0, height: 12.0)
            )
        )
        var revalidationResult: WindowControlInspectionResult?
        var postClickSequence: [WindowControlPostClickState] = [.completed]
        private var postClickIndex: Int = 0

        var onRevalidateHook: (@Sendable () -> Void)?
        var onInspectHook: (@Sendable () async throws -> Void)?

        private(set) var inspectCalls: Int = 0
        private(set) var revalidateCalls: Int = 0
        private(set) var postClickCalls: Int = 0

        func isAccessibilityTrusted() -> Bool {
            accessibilityTrusted
        }

        func isSecureEventInputEnabled() -> Bool {
            secureEventInputEnabled
        }

        @MainActor
        func frontmostApp() -> WindowControlAppInfo? {
            guard !frontmostApps.isEmpty else { return nil }
            let idx = min(frontmostCallIndex, frontmostApps.count - 1)
            frontmostCallIndex += 1
            return frontmostApps[idx]
        }

        func enumerateDisplays() -> [DisplayDescriptor] {
            displays
        }

        func inspectInitialTarget(
            for request: WindowRequest,
            app: WindowControlAppInfo,
            displays: [DisplayDescriptor]
        ) async throws -> WindowControlInspectionResult {
            inspectCalls += 1
            if let onInspectHook {
                try await onInspectHook()
            }
            return initialResult
        }

        func revalidateTarget(
            _ target: WindowControlTarget,
            for request: WindowRequest,
            app: WindowControlAppInfo,
            displays: [DisplayDescriptor]
        ) async throws -> WindowControlInspectionResult {
            revalidateCalls += 1
            onRevalidateHook?()
            return revalidationResult ?? initialResult
        }

        func checkPostClickState(
            for target: WindowControlTarget,
            request: WindowRequest,
            app: WindowControlAppInfo
        ) async throws -> WindowControlPostClickState {
            postClickCalls += 1
            guard !postClickSequence.isEmpty else { return .unchanged }
            let idx = min(postClickIndex, postClickSequence.count - 1)
            postClickIndex += 1
            return postClickSequence[idx]
        }
    }

    // MARK: - Suite Runner

    public static func runAll() async throws {
        try testWindowRequestParsePositiveEnglish()
        try testWindowRequestParsePositiveSpanish()
        try testWindowRequestParseNegativeAndAmbiguous()
        try await testWindowControlCloseAndMinimizeSuccess()
        try await testWindowControlSecondaryDisplayCoordinates()
        try await testWindowControlUnsupportedControlReturnsNilBeforeDispatch()
        try await testWindowControlPrivacyPolicyAndSheetProtections()
        try await testWindowControlRevalidationAbortAfterDwell()
        try await testWindowControlSaveDialogSurfacedWithoutAction()
        try await testWindowControlNeverNilAfterDispatchAndNeverDoubleClicks()
        try await testWindowControlCancellationProtections()
        try testWindowControlHelpers()
    }

    // MARK: - WindowRequest Parsing Tests

    public static func testWindowRequestParsePositiveEnglish() throws {
        let closeCases = [
            "close window",
            "close this window",
            "close the window",
            "close current window",
            "close the current window",
            "close this current window",
            "close active window",
            "close the active window",
            "close front window",
            "close the front window",
            "close frontmost window",
            "close the frontmost window",
            "close focused window",
            "close the focused window",
            "please close this window",
            "close this window please",
            "close this window, please.",
            "Hey Cloudglide, close this window!",
            "Can you close this window?",
            "Could you please close the current window?",
            "Would you close the active window?",
            "Will you close this window?",
            "I want to close this window",
            "I would like to close this window",
            "I'd like to close the current window",
            "I need to close this window"
        ]
        for phrase in closeCases {
            try checkEqual(WindowRequest.parse(phrase), .close, "Expected .close for: \(phrase)")
        }

        let minimizeCases = [
            "minimize window",
            "minimise window",
            "minimize this window",
            "minimise this window",
            "minimize the window",
            "minimize current window",
            "minimize the current window",
            "minimize active window",
            "minimize the active window",
            "minimize front window",
            "minimize the front window",
            "minimize frontmost window",
            "minimize the frontmost window",
            "minimize focused window",
            "minimize the focused window",
            "Please minimize this window",
            "Hey, minimize this window please!",
            "Can you minimize the current window?",
            "Could you please minimise this window?",
            "Would you minimize this window?",
            "I want to minimize this window",
            "I'd like to minimize the active window"
        ]
        for phrase in minimizeCases {
            try checkEqual(WindowRequest.parse(phrase), .minimize, "Expected .minimize for: \(phrase)")
        }
    }

    public static func testWindowRequestParsePositiveSpanish() throws {
        let closeCases = [
            "cierra ventana",
            "cerrar ventana",
            "cierra esta ventana",
            "cerrar esta ventana",
            "cierre esta ventana",
            "ciérrame esta ventana",
            "cierrame esta ventana",
            "cierra la ventana",
            "cerrar la ventana",
            "cierre la ventana",
            "ciérrame la ventana",
            "cierra la ventana actual",
            "cerrar la ventana actual",
            "cierra ventana actual",
            "cierra esta ventana actual",
            "ciérrame la ventana actual",
            "cierra la ventana activa",
            "cerrar la ventana activa",
            "cierra esta ventana activa",
            "cierra la ventana enfocada",
            "cierra la ventana en foco",
            "cierra la ventana frontal",
            "cierra la ventana del frente",
            "Oye, cierra esta ventana por favor.",
            "¡Hey Cloudglide, ciérrame esta ventana!",
            "¿Puedes cerrar esta ventana?",
            "¿Me puedes cerrar esta ventana?",
            "¿Podrías cerrar la ventana actual?",
            "¿Podés cerrar esta ventana?",
            "¿Puedes cerrarme esta ventana?",
            "¿Me cierras esta ventana?",
            "¿Me cierras la ventana?",
            "¿Me cerrarías esta ventana?",
            "Quiero cerrar esta ventana",
            "Quiero que cierres esta ventana",
            "Quiero que me cierres esta ventana",
            "Quisiera cerrar esta ventana",
            "Necesito cerrar esta ventana",
            "Me gustaría cerrar esta ventana",
            "Hazme el favor de cerrar esta ventana",
            "¿Te importa cerrar esta ventana?"
        ]
        for phrase in closeCases {
            try checkEqual(WindowRequest.parse(phrase), .close, "Expected .close for: \(phrase)")
        }

        let minimizeCases = [
            "minimiza ventana",
            "minimizar ventana",
            "minimiza esta ventana",
            "minimizar esta ventana",
            "minimice esta ventana",
            "minimízame esta ventana",
            "minimizame esta ventana",
            "minimiza la ventana",
            "minimizar la ventana",
            "minimízame la ventana",
            "minimiza la ventana actual",
            "minimizar la ventana actual",
            "minimiza esta ventana actual",
            "minimiza la ventana activa",
            "minimiza la ventana enfocada",
            "minimiza la ventana en foco",
            "minimiza la ventana frontal",
            "minimiza la ventana del frente",
            "Por favor, minimiza esta ventana.",
            "Minimiza esta ventana porfa",
            "¿Puedes minimizar esta ventana?",
            "¿Me puedes minimizar esta ventana?",
            "¿Podrías minimizarme la ventana actual?",
            "¿Me minimizas esta ventana?",
            "¿Me minimizarías la ventana?",
            "Quiero que minimices esta ventana",
            "Necesito minimizar esta ventana",
            "Me gustaría minimizar esta ventana"
        ]
        for phrase in minimizeCases {
            try checkEqual(WindowRequest.parse(phrase), .minimize, "Expected .minimize for: \(phrase)")
        }
    }

    public static func testWindowRequestParseNegativeAndAmbiguous() throws {
        let rejectedCases = [
            "",
            "   ",
            // Quit, exit, hide, force close
            "quit",
            "quit this app",
            "quit Safari",
            "quit this window",
            "exit",
            "exit this window",
            "salir",
            "sal de la app",
            "salir de esta ventana",
            "hide this window",
            "hide window",
            "oculta esta ventana",
            "esconde esta ventana",
            "force quit",
            "force close this window",
            "forzar cierre de esta ventana",
            // App-specific or app-level targets
            "close Safari",
            "cierra Safari",
            "close the Safari window",
            "cierra la ventana de Safari",
            "minimize Notes",
            "minimiza Notas",
            "minimize the Chrome window",
            "minimiza la ventana de Finder",
            "close this app",
            "cierra esta app",
            "close the application",
            "cierra la aplicación",
            // Sheets, dialogs, alerts, tabs, panels
            "dismiss sheet",
            "dismiss this sheet",
            "close sheet",
            "close this sheet",
            "dismiss dialog",
            "close dialog",
            "close this dialog",
            "close alert",
            "close popup",
            "close modal",
            "close notification",
            "cierra la hoja",
            "descarta la hoja",
            "cierra el diálogo",
            "descarta el diálogo",
            "cierra la alerta",
            "cierra el aviso",
            "cierra el panel",
            "close tab",
            "close this tab",
            "cierra esta pestaña",
            "cierra la pestaña actual",
            // Destructive or save-dialog actions
            "close this window without saving",
            "cierra esta ventana sin guardar",
            "close without saving",
            "cierra sin guardar",
            "close and don't save",
            "cierra y no guardes",
            "close and save",
            "cierra y guarda",
            "close and discard",
            "cierra y descarta",
            // Multiple or non-current windows
            "close all windows",
            "cierra todas las ventanas",
            "minimize all windows",
            "minimiza todas las ventanas",
            "close the other window",
            "cierra la otra ventana",
            "close that window",
            "cierra esa ventana",
            "minimize that window",
            "minimiza esa ventana",
            "close the second window",
            "cierra la segunda ventana",
            "close window 2",
            "close both windows",
            // Bare verbs and ambiguous pronouns
            "close",
            "cierra",
            "cerrar",
            "minimize",
            "minimiza",
            "minimizar",
            "close it",
            "close this",
            "close that",
            "ciérrala",
            "ciérralo",
            "cierra esto",
            "cierra eso",
            "minimize it",
            "minimize this",
            "minimízala",
            "minimiza esto",
            // Negated, conditional, deferred, compound, injection
            "don't close this window",
            "do not close this window",
            "no cierres esta ventana",
            "never minimize this window",
            "nunca minimices esta ventana",
            "can you not close this window",
            "could you please not close this window",
            "puedes no cerrar esta ventana",
            "quiero que no cierres esta ventana",
            "if done close this window",
            "when finished close this window",
            "si termino cierra esta ventana",
            "cuando acabe minimiza esta ventana",
            "later close this window",
            "luego minimiza esta ventana",
            "después cierra esta ventana",
            "close this window and open Safari",
            "cierra esta ventana y abre Notas",
            "minimize this window, then open Finder",
            "minimiza esta ventana y luego abre Spotify",
            "close this window, save",
            "close this window; echo hi",
            "close this window && ls",
            "close this window\nplease",
            // Other window commands and meta questions
            "maximize this window",
            "maximiza esta ventana",
            "fullscreen this window",
            "restore this window",
            "how do I close this window",
            "cómo cierro esta ventana",
            "did you close this window",
            "click the close button",
            "pulsa el botón cerrar"
        ]

        for phrase in rejectedCases {
            try checkEqual(WindowRequest.parse(phrase), nil, "Must reject: \(phrase)")
        }
    }

    // MARK: - WindowControl Execution Tests

    @MainActor
    public static func testWindowControlCloseAndMinimizeSuccess() async throws {
        // 1. Close happy path
        let closeEnv = MockWindowEnvironment()
        let closeExec = MockDesktopExecutor()
        var closeMoves: [(Point2D, String)] = []
        var closeClicks = 0

        let closeReply = try await WindowControl.perform(
            .close,
            executor: closeExec,
            environment: closeEnv,
            dwellMs: 15,
            verificationDelaysMs: [5, 5],
            onMove: { pt, label in closeMoves.append((pt, label)) },
            onClick: { closeClicks += 1 }
        )

        try checkEqual(closeReply, "Closed TextEdit window.")
        try checkEqual(closeMoves.count, 1)
        try checkEqual(closeMoves[0].0, Point2D(x: 118.0, y: 74.0))
        try checkEqual(closeMoves[0].1, "Closing window")
        try checkEqual(closeClicks, 1)
        try checkEqual(closeEnv.inspectCalls, 1)
        try checkEqual(closeEnv.revalidateCalls, 1)
        try checkEqual(closeEnv.postClickCalls, 1)

        let closeActions = await closeExec.executedActions
        try checkEqual(closeActions.count, 1, "Must dispatch exactly one CG click")
        try checkEqual(closeActions[0].action.kind, .click)
        try checkApprox(closeActions[0].mappedPoint?.x ?? -1, 118.0, accuracy: 0.25)
        try checkApprox(closeActions[0].mappedPoint?.y ?? -1, 74.0, accuracy: 0.25)

        // 2. Minimize happy path where verification completes on second poll
        let minEnv = MockWindowEnvironment()
        minEnv.initialResult = .ready(
            WindowControlTarget(
                windowToken: "win-2",
                buttonToken: "btn-min",
                windowTitle: "Notes",
                point: Point2D(x: 138.0, y: 74.0),
                frame: Rect2D(x: 132.0, y: 68.0, width: 12.0, height: 12.0)
            )
        )
        minEnv.postClickSequence = [.unchanged, .completed]
        let minExec = MockDesktopExecutor()
        var minMoves: [(Point2D, String)] = []
        var minClicks = 0

        let minReply = try await WindowControl.perform(
            .minimize,
            executor: minExec,
            environment: minEnv,
            dwellMs: 15,
            verificationDelaysMs: [5, 5, 5],
            onMove: { pt, label in minMoves.append((pt, label)) },
            onClick: { minClicks += 1 }
        )

        try checkEqual(minReply, "Minimized TextEdit window.")
        try checkEqual(minMoves.count, 1)
        try checkEqual(minMoves[0].1, "Minimizing window")
        try checkEqual(minClicks, 1)
        try checkEqual(minEnv.postClickCalls, 2)
        let minActions = await minExec.executedActions
        try checkEqual(minActions.count, 1, "Must dispatch exactly one CG click")
        try checkEqual(minActions[0].action.kind, .click)
    }

    @MainActor
    public static func testWindowControlSecondaryDisplayCoordinates() async throws {
        let env = MockWindowEnvironment()
        env.displays = [
            DisplayDescriptor(
                displayID: 1,
                cgBounds: Rect2D(x: 0, y: 0, width: 1512, height: 982),
                scaleFactor: 2.0,
                isPrimary: true
            ),
            DisplayDescriptor(
                displayID: 2,
                cgBounds: Rect2D(x: -1920, y: 0, width: 1920, height: 1080),
                scaleFactor: 1.0,
                isPrimary: false
            )
        ]
        // Button shifted 2px during dwell; click must use freshly revalidated coordinates.
        env.initialResult = .ready(
            WindowControlTarget(
                windowToken: "win-ext",
                buttonToken: "btn-ext",
                windowTitle: "External",
                point: Point2D(x: -1700.0, y: 92.0),
                frame: Rect2D(x: -1706.0, y: 86.0, width: 12.0, height: 12.0)
            )
        )
        env.revalidationResult = .ready(
            WindowControlTarget(
                windowToken: "win-ext",
                buttonToken: "btn-ext",
                windowTitle: "External",
                point: Point2D(x: -1698.0, y: 93.5),
                frame: Rect2D(x: -1704.0, y: 87.5, width: 12.0, height: 12.0)
            )
        )

        let exec = MockDesktopExecutor()
        let reply = try await WindowControl.perform(
            .close,
            executor: exec,
            environment: env,
            dwellMs: 10,
            verificationDelaysMs: [5],
            onMove: { _, _ in },
            onClick: {}
        )

        try check(reply != nil, "Secondary display close should succeed")
        let actions = await exec.executedActions
        try checkEqual(actions.count, 1)
        try checkApprox(actions[0].mappedPoint?.x ?? 0, -1698.0, accuracy: 0.25)
        try checkApprox(actions[0].mappedPoint?.y ?? 0, 93.5, accuracy: 0.25)
    }

    @MainActor
    public static func testWindowControlUnsupportedControlReturnsNilBeforeDispatch() async throws {
        for request in [WindowRequest.close, WindowRequest.minimize] {
            let env = MockWindowEnvironment()
            env.initialResult = .unsupportedControl
            let exec = MockDesktopExecutor()
            var moveCount = 0
            var clickCount = 0

            let reply = try await WindowControl.perform(
                request,
                executor: exec,
                environment: env,
                dwellMs: 10,
                verificationDelaysMs: [5],
                onMove: { _, _ in moveCount += 1 },
                onClick: { clickCount += 1 }
            )

            try checkEqual(reply, nil, "Unsupported control before dispatch must return nil")
            try checkEqual(moveCount, 0, "Must not animate pointer for unsupported control")
            try checkEqual(clickCount, 0)
            try checkEqual(env.revalidateCalls, 0)
            let actions = await exec.executedActions
            try check(actions.isEmpty, "Must not emit any input for unsupported control")
        }
    }

    @MainActor
    public static func testWindowControlPrivacyPolicyAndSheetProtections() async throws {
        // 1. Accessibility denied
        do {
            let env = MockWindowEnvironment()
            env.accessibilityTrusted = false
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.close, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected accessibilityDenied")
            } catch let error as WindowControlError {
                try checkEqual(error, .accessibilityDenied)
            }
            try check(await exec.executedActions.isEmpty)
        }

        // 2. Self PID blocked
        do {
            let env = MockWindowEnvironment()
            env.frontmostApps = [WindowControlAppInfo(pid: env.selfPID, appName: "Cloudglide", bundleID: "com.cloudglide.app")]
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.close, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected blockedByPolicy for self PID")
            } catch WindowControlError.blockedByPolicy {
                // expected
            }
            try check(await exec.executedActions.isEmpty)
        }

        // 3. Forbidden, restricted security, and consequential apps blocked
        let blockedApps: [WindowControlAppInfo] = [
            WindowControlAppInfo(pid: 501, appName: "Passwords", bundleID: "com.apple.Passwords"),
            WindowControlAppInfo(pid: 502, appName: "1Password", bundleID: "com.1password.1password"),
            WindowControlAppInfo(pid: 503, appName: "Bitwarden", bundleID: "com.bitwarden.desktop"),
            WindowControlAppInfo(pid: 504, appName: "System Settings", bundleID: "com.apple.systempreferences"),
            WindowControlAppInfo(pid: 505, appName: "Mail", bundleID: "com.apple.mail"),
            WindowControlAppInfo(pid: 506, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        ]
        for app in blockedApps {
            let env = MockWindowEnvironment()
            env.frontmostApps = [app]
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.close, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected blockedByPolicy for \(app.appName)")
            } catch WindowControlError.blockedByPolicy {
                // expected
            }
            try checkEqual(env.inspectCalls, 0, "Policy-blocked app must stop before AX inspection")
            try check(await exec.executedActions.isEmpty)
        }

        // 4. Secure event input active
        do {
            let env = MockWindowEnvironment()
            env.secureEventInputEnabled = true
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.minimize, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected blockedByPrivacy when secure input is active")
            } catch WindowControlError.blockedByPrivacy {
                // expected
            }
            try check(await exec.executedActions.isEmpty)
        }

        // 5. Inspection privacy block (secure field / permission dialog)
        do {
            let env = MockWindowEnvironment()
            env.initialResult = .blockedByPrivacy("Permission dialog active")
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.close, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected blockedByPrivacy")
            } catch WindowControlError.blockedByPrivacy {
                // expected
            }
            try check(await exec.executedActions.isEmpty)
        }

        // 6. Active sheet / modal dialog blocked (never returns nil)
        do {
            let env = MockWindowEnvironment()
            env.initialResult = .blockedBySheet("Sheet open")
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.close, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected blockedBySheet")
            } catch WindowControlError.blockedBySheet {
                // expected
            }
            try check(await exec.executedActions.isEmpty)
        }

        // 7. No focused window throws (never returns nil)
        do {
            let env = MockWindowEnvironment()
            env.initialResult = .noFocusedWindow
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.close, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected noFocusedWindow")
            } catch let error as WindowControlError {
                try checkEqual(error, .noFocusedWindow(.close))
            }
            try check(await exec.executedActions.isEmpty)
        }

        // 8. Control occluded before dispatch throws (never returns nil)
        do {
            let env = MockWindowEnvironment()
            env.initialResult = .occluded("Occluded by another window")
            let exec = MockDesktopExecutor()
            do {
                _ = try await WindowControl.perform(.minimize, executor: exec, environment: env, dwellMs: 5, verificationDelaysMs: [5], onMove: { _, _ in }, onClick: {})
                try check(false, "Expected controlOccluded")
            } catch WindowControlError.controlOccluded {
                // expected
            }
            try check(await exec.executedActions.isEmpty)
        }
    }

    @MainActor
    public static func testWindowControlRevalidationAbortAfterDwell() async throws {
        // 1. Frontmost app changed during dwell
        do {
            let env = MockWindowEnvironment()
            let textEdit = WindowControlAppInfo(pid: 420, appName: "TextEdit", bundleID: "com.apple.TextEdit")
            let safari = WindowControlAppInfo(pid: 421, appName: "Safari", bundleID: "com.apple.Safari")
            env.frontmostApps = [textEdit, textEdit, safari]
            let exec = MockDesktopExecutor()
            var moves = 0
            var clicks = 0

            do {
                _ = try await WindowControl.perform(
                    .close,
                    executor: exec,
                    environment: env,
                    dwellMs: 10,
                    verificationDelaysMs: [5],
                    onMove: { _, _ in moves += 1 },
                    onClick: { clicks += 1 }
                )
                try check(false, "Expected targetChanged when app switches during dwell")
            } catch WindowControlError.targetChanged {
                // expected
            }
            try checkEqual(moves, 1)
            try checkEqual(clicks, 0)
            try check(await exec.executedActions.isEmpty)
        }

        // 2. Window or button changed, sheet opened, privacy activated, or occluded during dwell
        let failureCases: [(WindowControlInspectionResult, String)] = [
            (.targetChanged("Window changed"), "targetChanged"),
            (.unsupportedControl, "targetChanged"),
            (.blockedBySheet("Sheet appeared"), "blockedBySheet"),
            (.blockedByPrivacy("Secure field focused"), "blockedByPrivacy"),
            (.occluded("Occluded after dwell"), "controlOccluded")
        ]

        for (revalResult, expectedKind) in failureCases {
            let env = MockWindowEnvironment()
            env.revalidationResult = revalResult
            let exec = MockDesktopExecutor()
            var clicks = 0

            do {
                _ = try await WindowControl.perform(
                    .close,
                    executor: exec,
                    environment: env,
                    dwellMs: 10,
                    verificationDelaysMs: [5],
                    onMove: { _, _ in },
                    onClick: { clicks += 1 }
                )
                try check(false, "Expected \(expectedKind) on revalidation")
            } catch WindowControlError.targetChanged where expectedKind == "targetChanged" {
                // expected
            } catch WindowControlError.blockedBySheet where expectedKind == "blockedBySheet" {
                // expected
            } catch WindowControlError.blockedByPrivacy where expectedKind == "blockedByPrivacy" {
                // expected
            } catch WindowControlError.controlOccluded where expectedKind == "controlOccluded" {
                // expected
            }
            try checkEqual(clicks, 0)
            try check(await exec.executedActions.isEmpty, "Must never click after failed revalidation")
        }
    }

    @MainActor
    public static func testWindowControlSaveDialogSurfacedWithoutAction() async throws {
        let env = MockWindowEnvironment()
        let saveMessage = WindowControl.surfaceMessage(for: .saveDialog)
        env.postClickSequence = [.unchanged, .saveDialog(saveMessage)]
        let exec = MockDesktopExecutor()
        var clicks = 0

        let reply = try await WindowControl.perform(
            .close,
            executor: exec,
            environment: env,
            dwellMs: 10,
            verificationDelaysMs: [5, 5, 5],
            onMove: { _, _ in },
            onClick: { clicks += 1 }
        )

        try checkEqual(reply, saveMessage)
        try check(reply?.lowercased().contains("save dialog") == true, "Reply must surface the save dialog")
        try checkEqual(clicks, 1)
        let actions = await exec.executedActions
        try checkEqual(actions.count, 1, "Must never click or press keys on the save dialog")
        try checkEqual(actions[0].action.kind, .click)

        // Direct dialog classification checks (English + Spanish)
        try checkEqual(
            WindowControl.classifyDialog(
                title: "",
                texts: ["Do you want to save the changes made to the document \"Untitled\"?"],
                buttonLabels: ["Delete", "Cancel", "Save"]
            ),
            .saveDialog
        )
        try checkEqual(
            WindowControl.classifyDialog(
                title: "",
                texts: ["¿Deseas guardar los cambios realizados en este documento?"],
                buttonLabels: ["No guardar", "Cancelar", "Guardar"]
            ),
            .saveDialog
        )
        try checkEqual(
            WindowControl.classifyDialog(
                title: "Unsaved changes",
                texts: [],
                buttonLabels: ["Don't Save", "Cancel"]
            ),
            .saveDialog
        )
        try checkEqual(
            WindowControl.classifyDialog(
                title: "Close Tabs",
                texts: ["Are you sure you want to close 5 tabs?"],
                buttonLabels: ["Cancel", "Close"]
            ),
            .confirmationDialog
        )
    }

    @MainActor
    public static func testWindowControlNeverNilAfterDispatchAndNeverDoubleClicks() async throws {
        // 1. Executor returns failure outcome -> throws clickFailed (never nil, 1 click)
        do {
            let env = MockWindowEnvironment()
            let exec = MockDesktopExecutor(behavior: .failOutcome("Synthetic click failed"))
            var clicks = 0
            do {
                let result = try await WindowControl.perform(
                    .close,
                    executor: exec,
                    environment: env,
                    dwellMs: 5,
                    verificationDelaysMs: [5],
                    onMove: { _, _ in },
                    onClick: { clicks += 1 }
                )
                try check(false, "Expected clickFailed, got \(String(describing: result))")
            } catch WindowControlError.clickFailed {
                // expected
            }
            try checkEqual(clicks, 0)
            try checkEqual(await exec.executedActions.count, 1)
        }

        // 2. Executor throws -> throws clickFailed (never nil, 1 click)
        do {
            let env = MockWindowEnvironment()
            let exec = MockDesktopExecutor(behavior: .throwError("Event tap failure"))
            do {
                let result = try await WindowControl.perform(
                    .minimize,
                    executor: exec,
                    environment: env,
                    dwellMs: 5,
                    verificationDelaysMs: [5],
                    onMove: { _, _ in },
                    onClick: {}
                )
                try check(false, "Expected clickFailed, got \(String(describing: result))")
            } catch WindowControlError.clickFailed {
                // expected
            }
            try checkEqual(await exec.executedActions.count, 1)
        }

        // 3. Post-click state remains unchanged -> throws verificationFailed (never nil, never double-clicks)
        do {
            let env = MockWindowEnvironment()
            env.postClickSequence = [.unchanged, .unchanged, .unchanged]
            let exec = MockDesktopExecutor()
            var clicks = 0
            do {
                let result = try await WindowControl.perform(
                    .close,
                    executor: exec,
                    environment: env,
                    dwellMs: 5,
                    verificationDelaysMs: [5, 5, 5],
                    onMove: { _, _ in },
                    onClick: { clicks += 1 }
                )
                try check(false, "Expected verificationFailed, got \(String(describing: result))")
            } catch WindowControlError.verificationFailed {
                // expected
            }
            try checkEqual(clicks, 1)
            try checkEqual(env.postClickCalls, 3)
            try checkEqual(await exec.executedActions.count, 1, "Must never double click when verification fails")
        }
    }

    @MainActor
    public static func testWindowControlCancellationProtections() async throws {
        // 1. Pre-cancelled task never moves or clicks
        do {
            let env = MockWindowEnvironment()
            let exec = MockDesktopExecutor()
            let task = Task { @MainActor () async throws -> String? in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await WindowControl.perform(
                    .close,
                    executor: exec,
                    environment: env,
                    dwellMs: 50,
                    verificationDelaysMs: [50],
                    onMove: { _, _ in },
                    onClick: {}
                )
            }
            do {
                _ = try await task.value
                try check(false, "Expected CancellationError for pre-cancelled task")
            } catch is CancellationError {
                try check(await exec.executedActions.isEmpty)
                try checkEqual(env.inspectCalls, 0)
            }
        }

        // 2. Cancelled during dwell never clicks and releases held inputs
        do {
            let env = MockWindowEnvironment()
            let exec = MockDesktopExecutor()
            let task = Task { @MainActor () async throws -> String? in
                try await WindowControl.perform(
                    .close,
                    executor: exec,
                    environment: env,
                    dwellMs: 215,
                    verificationDelaysMs: [50],
                    onMove: { _, _ in },
                    onClick: {}
                )
            }
            try await Task.sleep(for: .milliseconds(45))
            task.cancel()
            do {
                _ = try await task.value
                try check(false, "Expected CancellationError during dwell")
            } catch is CancellationError {
                try check(await exec.executedActions.isEmpty, "Must not click when cancelled during dwell")
                try check(await exec.releaseCount >= 1, "Must release held inputs on cancellation")
            }
        }

        // 3. Cancelled during post-click verification never retries click and releases held inputs
        do {
            let env = MockWindowEnvironment()
            env.postClickSequence = [.unchanged, .unchanged, .unchanged]
            let exec = MockDesktopExecutor()
            let task = Task { @MainActor () async throws -> String? in
                try await WindowControl.perform(
                    .minimize,
                    executor: exec,
                    environment: env,
                    dwellMs: 10,
                    verificationDelaysMs: [180, 180],
                    onMove: { _, _ in },
                    onClick: {}
                )
            }
            try await Task.sleep(for: .milliseconds(55))
            task.cancel()
            do {
                _ = try await task.value
                try check(false, "Expected CancellationError during verification")
            } catch is CancellationError {
                try checkEqual(await exec.executedActions.count, 1)
                try check(await exec.releaseCount >= 1)
            }
        }
    }

    public static func testWindowControlHelpers() throws {
        try check(WindowControl.isBlockingWindowKind(role: "AXSheet", subrole: "", isModal: false))
        try check(WindowControl.isBlockingWindowKind(role: "AXDialog", subrole: "", isModal: false))
        try check(WindowControl.isBlockingWindowKind(role: "AXWindow", subrole: "AXSystemDialog", isModal: false))
        try check(WindowControl.isBlockingWindowKind(role: "AXWindow", subrole: "AXStandardAlert", isModal: false))
        try check(WindowControl.isBlockingWindowKind(role: "AXWindow", subrole: "AXStandardWindow", isModal: true))
        try check(!WindowControl.isBlockingWindowKind(role: "AXWindow", subrole: "AXStandardWindow", isModal: false))

        let display = DisplayDescriptor(
            displayID: 1,
            cgBounds: Rect2D(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 2.0,
            isPrimary: true
        )
        let windowFrame = Rect2D(x: 100, y: 60, width: 800, height: 600)
        let buttonFrame = Rect2D(x: 112, y: 70, width: 12, height: 12)
        let visible = WindowControl.visiblePointOnScreen(for: buttonFrame, windowFrame: windowFrame, displays: [display])
        try checkEqual(visible, Point2D(x: 118.0, y: 76.0))

        // Off-screen or degenerate button must be rejected.
        let offScreen = Rect2D(x: -50, y: -50, width: 12, height: 12)
        try checkEqual(WindowControl.visiblePointOnScreen(for: offScreen, windowFrame: windowFrame, displays: [display]), nil)
        let zeroFrame = Rect2D(x: 112, y: 70, width: 0, height: 12)
        try checkEqual(WindowControl.visiblePointOnScreen(for: zeroFrame, windowFrame: windowFrame, displays: [display]), nil)

        // Drift tolerance bounds
        try check(WindowControl.isWithinDrift(original: Point2D(x: 118, y: 76), fresh: Point2D(x: 124, y: 80), frame: buttonFrame))
        try check(!WindowControl.isWithinDrift(original: Point2D(x: 118, y: 76), fresh: Point2D(x: 145, y: 76), frame: buttonFrame))
    }
}
