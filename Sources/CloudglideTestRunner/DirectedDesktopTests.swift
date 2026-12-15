import Foundation
import CloudglideCore
import CloudglideMacOS

/// Deterministic unit tests for `DirectedDesktopRequest` parsing and `DirectedDesktopExecutor`.
/// Uses in-memory test doubles and temporary fake app bundles so no GUI or live app control occurs.
public enum DirectedDesktopTests {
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

    // MARK: - Deterministic Test Double

    private actor MockDirectedState {
        var stillActive = true
        var accessibilityTrusted = true
        var resolvedApp: DirectedDesktopResolvedApp?
        var launchedApp: DirectedDesktopRunningApp?
        var frontmostQueue: [DirectedDesktopRunningApp?] = []
        private var frontmostIdx = 0
        var actionResults: [Result<DirectedDesktopActionAttempt, Error>] = []
        private var actionIdx = 0

        var onAfterLaunchHook: (@Sendable () async -> Void)?
        var onBeforeActionHook: (@Sendable (Int) async -> Void)?

        private(set) var resolveCalls = 0
        private(set) var launchCalls = 0
        private(set) var actionCalls = 0
        private(set) var statusLabels: [String] = []
        private(set) var recordedRequests: [DirectedDesktopRequest] = []

        func configure(
            resolved: DirectedDesktopResolvedApp? = DirectedDesktopResolvedApp(
                displayName: "Orbit",
                bundleID: "com.example.orbit",
                bundlePath: "/Applications/Orbit.app"
            ),
            launched: DirectedDesktopRunningApp? = DirectedDesktopRunningApp(
                pid: 4242,
                displayName: "Orbit",
                bundleID: "com.example.orbit",
                isActive: true,
                isTerminated: false
            ),
            frontmost: [DirectedDesktopRunningApp?]? = nil,
            accessibilityTrusted: Bool = true,
            actionResults: [Result<DirectedDesktopActionAttempt, Error>] = [.success(.completed("Clicked \"7\"."))]
        ) {
            self.resolvedApp = resolved
            self.launchedApp = launched
            self.frontmostQueue = frontmost ?? [launched]
            self.frontmostIdx = 0
            self.accessibilityTrusted = accessibilityTrusted
            self.actionResults = actionResults
            self.actionIdx = 0
        }

        func setStillActive(_ value: Bool) {
            stillActive = value
        }

        func setOnAfterLaunch(_ hook: (@Sendable () async -> Void)?) {
            onAfterLaunchHook = hook
        }

        func setOnBeforeAction(_ hook: (@Sendable (Int) async -> Void)?) {
            onBeforeActionHook = hook
        }

        func isStillActive() -> Bool {
            stillActive
        }

        func isAccessibilityTrusted() -> Bool {
            accessibilityTrusted
        }

        func resolve(_ name: String) -> DirectedDesktopResolvedApp? {
            resolveCalls += 1
            return resolvedApp
        }

        func launch(_ app: DirectedDesktopResolvedApp) async throws -> DirectedDesktopRunningApp {
            launchCalls += 1
            guard let launched = launchedApp else {
                throw AssertionFailure(message: "Mock launch failed for \(app.displayName)")
            }
            if let hook = onAfterLaunchHook {
                await hook()
            }
            return launched
        }

        func frontmost() -> DirectedDesktopRunningApp? {
            guard !frontmostQueue.isEmpty else { return nil }
            let idx = min(frontmostIdx, frontmostQueue.count - 1)
            frontmostIdx += 1
            return frontmostQueue[idx]
        }

        func recordStatus(_ label: String) {
            statusLabels.append(label)
        }

        func performAction(_ request: DirectedDesktopRequest, expected: DirectedDesktopRunningApp) async throws -> DirectedDesktopActionAttempt {
            actionCalls += 1
            recordedRequests.append(request)
            if let hook = onBeforeActionHook {
                await hook(actionCalls)
            }
            let idx = min(actionIdx, actionResults.count - 1)
            actionIdx += 1
            return try actionResults[idx].get()
        }

        func makeEnvironment() -> DirectedDesktopEnvironment {
            DirectedDesktopEnvironment(
                isStillActive: { await self.isStillActive() },
                resolveApp: { name in await self.resolve(name) },
                launchApp: { app in try await self.launch(app) },
                frontmostApp: { await self.frontmost() },
                isAccessibilityTrusted: { await self.isAccessibilityTrusted() },
                onStatusChange: { label in await self.recordStatus(label) },
                performAction: { req, app in try await self.performAction(req, expected: app) }
            )
        }
    }

    // MARK: - Suite Runner

    public static func runAll() async throws {
        try testParsePositiveEnglishLaunchThenAction()
        try testParsePositiveSpanishLaunchThenAction()
        try testParsePositiveActionInApplication()
        try testParseRejectsAmbiguousNegatedMultiOpRiskyAndSingleAction()
        try await testIntegrationWithInstalledApplicationIndex()
        try await testExecutorHappyPathAndColdLaunchSettleRetry()
        try await testExecutorForegroundPIDGuardNeverSendsInputToAnotherApp()
        try await testExecutorCancellationGuards()
        try await testExecutorPreLaunchPolicyBlocksSensitiveAppsBeforeLaunch()
        try await testExecutorVisualFallbackPreservesVerifiedProgressAndNeverDuplicatesClick()
    }

    // MARK: - Parser Tests

    public static func testParsePositiveEnglishLaunchThenAction() throws {
        struct Case {
            let input: String
            let app: String
            let action: DesktopRequest
        }

        let cases: [Case] = [
            Case(input: "open Calculator and click 7", app: "Calculator", action: .click(target: "7", hint: .any)),
            Case(input: "open Calculator and click the 7 button", app: "Calculator", action: .click(target: "7", hint: .button)),
            Case(input: "launch Nova and click Reload", app: "Nova", action: .click(target: "Reload", hint: .any)),
            Case(input: "start Notes and click New Note", app: "Notes", action: .click(target: "New Note", hint: .any)),
            Case(input: "focus Preview and click Zoom In", app: "Preview", action: .click(target: "Zoom In", hint: .any)),
            Case(input: "focus on Preview and click Markup", app: "Preview", action: .click(target: "Markup", hint: .any)),
            Case(input: "switch to Finder and click Documents", app: "Finder", action: .click(target: "Documents", hint: .any)),
            Case(input: "go to Calendar and press Today", app: "Calendar", action: .click(target: "Today", hint: .any)),
            Case(input: "bring up Calculator and press 9", app: "Calculator", action: .click(target: "9", hint: .any)),
            Case(input: "Open Calculator, click 7", app: "Calculator", action: .click(target: "7", hint: .any)),
            Case(input: "Hey Cloudglide, can you open Calculator and click 7 please?", app: "Calculator", action: .click(target: "7", hint: .any)),
            Case(input: "I would like to open Preview and click Markup.", app: "Preview", action: .click(target: "Markup", hint: .any)),
            Case(input: "Open Visual Studio Code and click Explorer", app: "Visual Studio Code", action: .click(target: "Explorer", hint: .any)),
            Case(input: "Open Notes and select the tab Recents", app: "Notes", action: .click(target: "Recents", hint: .tab)),
            Case(input: "Open Notes and check the checkbox Done", app: "Notes", action: .click(target: "Done", hint: .checkbox)),
            Case(input: "Open Editor and click \"Find and Replace\"", app: "Editor", action: .click(target: "Find and Replace", hint: .any)),
            Case(input: "open Nova and point to Reload", app: "Nova", action: .point(target: "Reload", hint: .any, moveCursor: false)),
            Case(input: "open Calculator and point at the 7 button", app: "Calculator", action: .point(target: "7", hint: .button, moveCursor: false)),
            Case(input: "open Preview and highlight Markup", app: "Preview", action: .point(target: "Markup", hint: .any, moveCursor: false)),
            Case(input: "open Nova and hover over Reload", app: "Nova", action: .point(target: "Reload", hint: .any, moveCursor: false)),
            Case(input: "open Nova and move the cursor to Reload", app: "Nova", action: .point(target: "Reload", hint: .any, moveCursor: true)),
            Case(input: "open Notes and where is Folders", app: "Notes", action: .point(target: "Folders", hint: .any, moveCursor: false)),
            Case(input: "open Nova and scroll down", app: "Nova", action: .scroll(direction: .down, amount: 420)),
            Case(input: "focus Notes and scroll up a bit", app: "Notes", action: .scroll(direction: .up, amount: 220)),
            Case(input: "switch to Preview and scroll down a lot", app: "Preview", action: .scroll(direction: .down, amount: 640)),
            Case(input: "open Finder and scroll right", app: "Finder", action: .scroll(direction: .right, amount: 420)),
            Case(input: "launch Nova and page down", app: "Nova", action: .scroll(direction: .down, amount: 640))
        ]

        for item in cases {
            guard let parsed = DirectedDesktopRequest.parse(item.input) else {
                throw AssertionFailure(message: "Failed to parse English launch+action: \(item.input)")
            }
            try checkEqual(parsed.originalInstruction, item.input, "Must preserve original instruction verbatim")
            try checkEqual(parsed.applicationName, item.app, "App name mismatch for: \(item.input)")
            try checkEqual(parsed.action, item.action, "Action mismatch for: \(item.input)")
            try checkEqual(parsed.form, .launchThenAction, "Form mismatch for: \(item.input)")
            try checkEqual(DesktopRequest.parse(parsed.actionCommand), item.action, "actionCommand must round-trip via DesktopRequest.parse for: \(item.input)")
        }
    }

    public static func testParsePositiveSpanishLaunchThenAction() throws {
        struct Case {
            let input: String
            let app: String
            let action: DesktopRequest
        }

        let cases: [Case] = [
            Case(input: "abre Calculadora y pulsa 7", app: "Calculadora", action: .click(target: "7", hint: .any)),
            Case(input: "ábreme Calculadora y pulsa el botón 7", app: "Calculadora", action: .click(target: "7", hint: .button)),
            Case(input: "abre Nova y señala Recargar", app: "Nova", action: .point(target: "Recargar", hint: .any, moveCursor: false)),
            Case(input: "abre Nova e indica Recargar", app: "Nova", action: .point(target: "Recargar", hint: .any, moveCursor: false)),
            Case(input: "abre Nova y haz clic en Recargar", app: "Nova", action: .click(target: "Recargar", hint: .any)),
            Case(input: "abre Calculadora y dale al 7", app: "Calculadora", action: .click(target: "7", hint: .any)),
            Case(input: "abre Vista Previa y mueve el cursor a Zoom", app: "Vista Previa", action: .point(target: "Zoom", hint: .any, moveCursor: true)),
            Case(input: "inicia Notas y baja", app: "Notas", action: .scroll(direction: .down, amount: 420)),
            Case(input: "enfoca Nova y baja un poco", app: "Nova", action: .scroll(direction: .down, amount: 220)),
            Case(input: "ve a Notas y sube mucho", app: "Notas", action: .scroll(direction: .up, amount: 640)),
            Case(input: "cambia a Vista Previa y desplázate hacia abajo", app: "Vista Previa", action: .scroll(direction: .down, amount: 420)),
            Case(input: "pasa a Nova y haz scroll a la derecha", app: "Nova", action: .scroll(direction: .right, amount: 420)),
            Case(input: "¿Puedes abrir la app de Calculadora y pulsar el botón 7 por favor?", app: "la app de Calculadora", action: .click(target: "7", hint: .button)),
            Case(input: "Quisiera abrir Calculadora y pulsar 7", app: "Calculadora", action: .click(target: "7", hint: .any)),
            Case(input: "Oye, abre Nova, señala el botón Recargar", app: "Nova", action: .point(target: "Recargar", hint: .button, moveCursor: false))
        ]

        for item in cases {
            guard let parsed = DirectedDesktopRequest.parse(item.input) else {
                throw AssertionFailure(message: "Failed to parse Spanish launch+action: \(item.input)")
            }
            try checkEqual(parsed.originalInstruction, item.input, "Must preserve original instruction verbatim")
            try checkEqual(parsed.applicationName, item.app, "App name mismatch for: \(item.input)")
            try checkEqual(parsed.action, item.action, "Action mismatch for: \(item.input)")
            try checkEqual(parsed.form, .launchThenAction, "Form mismatch for: \(item.input)")
            try checkEqual(DesktopRequest.parse(parsed.actionCommand), item.action, "actionCommand must round-trip via DesktopRequest.parse for: \(item.input)")
        }
    }

    public static func testParsePositiveActionInApplication() throws {
        struct Case {
            let input: String
            let app: String
            let action: DesktopRequest
        }

        let cases: [Case] = [
            Case(input: "scroll down in Nova", app: "Nova", action: .scroll(direction: .down, amount: 420)),
            Case(input: "scroll up a bit in Notes", app: "Notes", action: .scroll(direction: .up, amount: 220)),
            Case(input: "baja en Nova", app: "Nova", action: .scroll(direction: .down, amount: 420)),
            Case(input: "baja un poco en Vista Previa", app: "Vista Previa", action: .scroll(direction: .down, amount: 220)),
            Case(input: "sube en Notas", app: "Notas", action: .scroll(direction: .up, amount: 420)),
            Case(input: "desplázate hacia abajo en Nova", app: "Nova", action: .scroll(direction: .down, amount: 420)),
            Case(input: "click 7 in Calculator", app: "Calculator", action: .click(target: "7", hint: .any)),
            Case(input: "click the 7 button in Calculator", app: "Calculator", action: .click(target: "7", hint: .button)),
            Case(input: "click Reload in Nova", app: "Nova", action: .click(target: "Reload", hint: .any)),
            Case(input: "click \"Reload\" in Nova", app: "Nova", action: .click(target: "Reload", hint: .any)),
            Case(input: "point to Reload in Nova", app: "Nova", action: .point(target: "Reload", hint: .any, moveCursor: false)),
            Case(input: "move the cursor to Reload in Nova", app: "Nova", action: .point(target: "Reload", hint: .any, moveCursor: true)),
            Case(input: "where is Reload in Nova", app: "Nova", action: .point(target: "Reload", hint: .any, moveCursor: false)),
            Case(input: "pulsa 7 en Calculadora", app: "Calculadora", action: .click(target: "7", hint: .any)),
            Case(input: "pulsa el botón 7 en Calculadora", app: "Calculadora", action: .click(target: "7", hint: .button)),
            Case(input: "haz clic en Recargar en Nova", app: "Nova", action: .click(target: "Recargar", hint: .any)),
            Case(input: "señala Recargar en Nova", app: "Nova", action: .point(target: "Recargar", hint: .any, moveCursor: false)),
            Case(input: "dónde está Recargar en Nova", app: "Nova", action: .point(target: "Recargar", hint: .any, moveCursor: false)),
            Case(input: "click Reload in the Nova app", app: "the Nova", action: .click(target: "Reload", hint: .any)),
            Case(input: "pulsa 7 en la app de Calculadora", app: "la app de Calculadora", action: .click(target: "7", hint: .any)),
            Case(input: "in Nova, scroll down", app: "Nova", action: .scroll(direction: .down, amount: 420)),
            Case(input: "in Calculator, click 7", app: "Calculator", action: .click(target: "7", hint: .any)),
            Case(input: "en Nova, baja un poco", app: "Nova", action: .scroll(direction: .down, amount: 220)),
            Case(input: "en Calculadora, pulsa el botón 7", app: "Calculadora", action: .click(target: "7", hint: .button)),
            Case(input: "en Notas, señala Nuevo", app: "Notas", action: .point(target: "Nuevo", hint: .any, moveCursor: false)),
            Case(input: "in Nova scroll down", app: "Nova", action: .scroll(direction: .down, amount: 420)),
            Case(input: "en Vista Previa pulsa Zoom", app: "Vista Previa", action: .click(target: "Zoom", hint: .any))
        ]

        for item in cases {
            guard let parsed = DirectedDesktopRequest.parse(item.input) else {
                throw AssertionFailure(message: "Failed to parse action-in-app: \(item.input)")
            }
            try checkEqual(parsed.originalInstruction, item.input, "Must preserve original instruction verbatim")
            try checkEqual(parsed.applicationName, item.app, "App name mismatch for: \(item.input)")
            try checkEqual(parsed.action, item.action, "Action mismatch for: \(item.input)")
            try checkEqual(parsed.form, .actionInApplication, "Form mismatch for: \(item.input)")
            try checkEqual(DesktopRequest.parse(parsed.actionCommand), item.action, "actionCommand must round-trip via DesktopRequest.parse for: \(item.input)")
        }
    }

    public static func testParseRejectsAmbiguousNegatedMultiOpRiskyAndSingleAction() throws {
        let rejectedCases = [
            "",
            "   ",
            // Negated, conditional, deferred, meta questions
            "don't open Nova and click Reload",
            "do not open Notes and scroll down",
            "no abras Nova y pulses Recargar",
            "open Nova and don't click Reload",
            "abre Nova y no señales Recargar",
            "can you not open Nova and click Reload",
            "puedes no abrir Nova y pulsar Recargar",
            "if Nova is open click Reload",
            "when Calculator opens click 7",
            "si abres Nova pulsa Recargar",
            "later open Nova and scroll down",
            "luego abre Nova y baja",
            "open Nova and then click Reload",
            "abre Nova y luego pulsa Recargar",
            "after opening Nova click Reload",
            "antes de abrir Nova baja",
            "how do I open Nova and click Reload",
            "cómo abro Nova y pulso Recargar",
            // Multi-operation and unsupported follow-up actions
            "open Nova and click Reload and scroll down",
            "open Nova, click Reload, and click Back",
            "abre Calculadora, pulsa 7 y pulsa 8",
            "open Calculator and click 7 and 8",
            "open Nova and Notes and click Reload",
            "abre Nova y Notas y baja",
            "open Nova or Notes and click Reload",
            "abre Nova o Notas y baja",
            "open Preview and click Reload in Calculator",
            "open Nova and type hello",
            "abre Notas y escribe hola",
            "open Nova and copy",
            "abre Notas y deshaz",
            "open Nova and close this window",
            "abre Nova y cierra esta ventana",
            "open Nova and quit",
            "open Nova and click Reload; echo hi",
            "open Nova and click Reload && ls",
            "open Nova\nand click Reload",
            "open https://example.com and scroll down",
            // Ambiguous targets, apps, and literal "<verb> in <app>" UI labels
            "open it and click Reload",
            "open that app and click Save",
            "abre esa app y baja",
            "open Nova and click that",
            "open Nova and click the button",
            "open Nova and click the first link",
            "abre Nova y pulsa el primer botón",
            "abre Nova y señala eso",
            "click Reload in that window",
            "click Reload in the other screen",
            "pulsa 7 en esa ventana",
            "scroll down in it",
            "baja en ella",
            "in the sidebar, click Home",
            "en la ventana, pulsa 7",
            "click Open in Nova",
            "pulsa Mostrar en Finder",
            "click \"Open in Nova\"",
            "baja el volumen en Nova",
            "click Save in folder in Finder",
            // Risky and sensitive actions / targets / apps
            "open Mail and click Send",
            "abre Correo y pulsa Enviar",
            "open Finder and click Delete",
            "abre Finder y pulsa Borrar",
            "open Nova and click Pay",
            "open Nova and click Checkout",
            "abre Nova y pulsa Comprar",
            "open Notes and click Allow",
            "abre Notas y pulsa Permitir",
            "click Delete in Notes",
            "pulsa Eliminar en Notas",
            "click Submit in Nova",
            "click Empty Trash in Finder",
            "click Confirm Payment in Nova",
            "open Nova and click Password",
            "abre Nova y pulsa Contraseña",
            "click API key in Notes",
            "open Passwords and click Add",
            "open Keychain Access and scroll down",
            "open 1Password and point to Search",
            "open Bitwarden and scroll down",
            "abre Contraseñas y baja",
            "open Terminal and click New",
            // Single-action instructions (must stay on single-action paths)
            "open Calculator",
            "abre Spotify",
            "click Reload",
            "pulsa el botón 7",
            "haz clic en Guardar",
            "scroll down",
            "baja un poco",
            "close this window",
            "cierra esta ventana",
            "pon Provenza en Spotify",
            "abre YouTube y busca gatos",
            "señala el cursor"
        ]

        for phrase in rejectedCases {
            try checkEqual(DirectedDesktopRequest.parse(phrase), nil, "Must reject: \(phrase)")
        }
    }

    // MARK: - Integration with InstalledApplicationIndex (App-Agnostic)

    public static func testIntegrationWithInstalledApplicationIndex() async throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("cg-directed-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("Applications", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        func writePlist(_ values: [String: Any], to url: URL) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: url)
        }

        func install(_ name: String, id: String, loctable: [String: [String: String]]? = nil) throws -> URL {
            let app = root.appendingPathComponent(name + ".app", isDirectory: true)
            try writePlist(
                ["CFBundlePackageType": "APPL", "CFBundleIdentifier": id],
                to: app.appendingPathComponent("Contents/Info.plist")
            )
            if let loctable {
                try writePlist(loctable, to: app.appendingPathComponent("Contents/Resources/InfoPlist.loctable"))
            }
            return app
        }

        let uniqueName = "Helios" + UUID().uuidString.prefix(6)
        _ = try install(
            uniqueName,
            id: "com.example.helios",
            loctable: [
                "es": ["CFBundleDisplayName": "Órbita Clara"],
                "fr": ["CFBundleDisplayName": "Lumière"]
            ]
        )

        let index = InstalledApplicationIndex(roots: [root])

        guard let spanishReq = DirectedDesktopRequest.parse("Abre Órbita Clara y pulsa el botón 7") else {
            throw AssertionFailure(message: "Expected Spanish localized directed request to parse")
        }
        let resolvedSpanish = try await index.resolve(spanishReq.applicationName)
        try checkEqual(resolvedSpanish?.bundleID, "com.example.helios", "Localized Spanish name must resolve app-agnostically")

        guard let englishReq = DirectedDesktopRequest.parse("scroll down in Lumière") else {
            throw AssertionFailure(message: "Expected action-in-app directed request to parse")
        }
        let resolvedFrench = try await index.resolve(englishReq.applicationName)
        try checkEqual(resolvedFrench?.bundleID, "com.example.helios", "Localized French name must resolve app-agnostically")

        guard let unknownReq = DirectedDesktopRequest.parse("open MissingAppXYZ and click 7") else {
            throw AssertionFailure(message: "Expected syntactically valid directed request to parse")
        }
        let resolvedUnknown = try await index.resolve(unknownReq.applicationName)
        try checkEqual(resolvedUnknown, nil, "Missing app must resolve to nil")
    }

    // MARK: - Executor Tests

    public static func testExecutorHappyPathAndColdLaunchSettleRetry() async throws {
        let fastConfig = DirectedDesktopExecutorConfig(
            initialSettleMs: 5,
            retryDelaysMs: [5, 5],
            selfPID: 9999,
            selfBundleID: "dev.cloudglide.desktop"
        )

        // 1. Immediate success on first attempt
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure(actionResults: [.success(.completed("Clicked \"7\"."))])

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )

            try checkEqual(outcome, .completed(reply: "Orbit is active. Clicked \"7\"."))
            try checkEqual(await state.resolveCalls, 1)
            try checkEqual(await state.launchCalls, 1)
            try checkEqual(await state.actionCalls, 1)
            try checkEqual(await state.statusLabels, ["Opening Orbit", "Clicking 7"])
            try checkEqual(await state.recordedRequests.first?.originalInstruction, "open Orbit and click 7")
        }

        // 2. Cold launch: attempt 1 returns notDispatched (AX tree not ready), attempt 2 succeeds
        do {
            guard let request = DirectedDesktopRequest.parse("abre Orbit y señala Recargar") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure(actionResults: [
                .success(.notDispatched(emittedVisualPreview: false)),
                .success(.completed("Pointed at \"Recargar\"."))
            ])

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )

            try checkEqual(outcome, .completed(reply: "Orbit is active. Pointed at \"Recargar\"."))
            try checkEqual(await state.launchCalls, 1, "Must not relaunch on retry")
            try checkEqual(await state.actionCalls, 2)
        }
    }

    public static func testExecutorForegroundPIDGuardNeverSendsInputToAnotherApp() async throws {
        let fastConfig = DirectedDesktopExecutorConfig(
            initialSettleMs: 5,
            retryDelaysMs: [5, 5],
            selfPID: 9999,
            selfBundleID: "dev.cloudglide.desktop"
        )
        let orbit = DirectedDesktopRunningApp(pid: 4242, displayName: "Orbit", bundleID: "com.example.orbit")
        let intruder = DirectedDesktopRunningApp(pid: 7777, displayName: "OtherApp", bundleID: "com.example.other")

        // 1. Focus stolen during post-launch settle: must NEVER invoke performAction
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure(launched: orbit, frontmost: [intruder])

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )

            try checkEqual(outcome, .fallbackToVisual(verifiedProgress: nil, shouldClearOverlay: false))
            try checkEqual(await state.actionCalls, 0, "Must NEVER send input to another app")
        }

        // 2. Focus drifts after attempt 1 returns notDispatched: must abort retries immediately
        do {
            guard let request = DirectedDesktopRequest.parse("scroll down in Orbit") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure(
                launched: orbit,
                frontmost: [orbit, orbit, intruder],
                actionResults: [
                    .success(.notDispatched(emittedVisualPreview: false)),
                    .success(.completed("Scrolled down."))
                ]
            )

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )

            try checkEqual(outcome, .fallbackToVisual(verifiedProgress: nil, shouldClearOverlay: false))
            try checkEqual(await state.actionCalls, 1, "Must stop retrying once foreground PID changes")
        }

        // 3. Mismatched bundleID or self PID from launcher: must NEVER invoke performAction
        for badLaunch in [
            DirectedDesktopRunningApp(pid: 4242, displayName: "Wrong", bundleID: "com.example.wrong"),
            DirectedDesktopRunningApp(pid: 9999, displayName: "Cloudglide", bundleID: "com.example.orbit"),
            DirectedDesktopRunningApp(pid: 4242, displayName: "Orbit", bundleID: "com.example.orbit", isActive: true, isTerminated: true)
        ] {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure(launched: badLaunch, frontmost: [badLaunch])

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )

            try checkEqual(outcome, .fallbackToVisual(verifiedProgress: nil, shouldClearOverlay: false))
            try checkEqual(await state.actionCalls, 0, "Invalid launched app must never receive input")
        }
    }

    public static func testExecutorCancellationGuards() async throws {
        let fastConfig = DirectedDesktopExecutorConfig(
            initialSettleMs: 120,
            retryDelaysMs: [50],
            selfPID: 9999,
            selfBundleID: "dev.cloudglide.desktop"
        )

        // 1. Pre-cancelled Task throws CancellationError before resolving or launching
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure()
            let env = await state.makeEnvironment()

            let task = Task { () throws -> DirectedDesktopExecutionOutcome in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await DirectedDesktopExecutor.execute(request, environment: env, config: fastConfig)
            }
            do {
                _ = try await task.value
                throw AssertionFailure(message: "Expected CancellationError for pre-cancelled task")
            } catch is CancellationError {}
            try checkEqual(await state.resolveCalls, 0)
            try checkEqual(await state.launchCalls, 0)
            try checkEqual(await state.actionCalls, 0)
        }

        // 2. Cancelled during post-launch settle sleep: never dispatches action
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure()
            let env = await state.makeEnvironment()

            let task = Task { () throws -> DirectedDesktopExecutionOutcome in
                try await DirectedDesktopExecutor.execute(request, environment: env, config: fastConfig)
            }
            try await Task.sleep(for: .milliseconds(25))
            task.cancel()
            do {
                _ = try await task.value
                throw AssertionFailure(message: "Expected CancellationError during settle wait")
            } catch is CancellationError {}
            try checkEqual(await state.launchCalls, 1)
            try checkEqual(await state.actionCalls, 0, "Must never dispatch action after task cancellation")
        }

        // 3. Generation invalidated (isStillActive becomes false right after launch): never dispatches action
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid directed request")
            }
            let state = MockDirectedState()
            await state.configure()
            await state.setOnAfterLaunch {
                await state.setStillActive(false)
            }
            let env = await state.makeEnvironment()

            do {
                _ = try await DirectedDesktopExecutor.execute(
                    request,
                    environment: env,
                    config: DirectedDesktopExecutorConfig(initialSettleMs: 0, retryDelaysMs: [], selfPID: 9999, selfBundleID: "dev.cloudglide.desktop")
                )
                throw AssertionFailure(message: "Expected CancellationError when isStillActive flips false")
            } catch is CancellationError {}
            try checkEqual(await state.actionCalls, 0, "Must never dispatch action after turn invalidation")
        }
    }

    public static func testExecutorPreLaunchPolicyBlocksSensitiveAppsBeforeLaunch() async throws {
        let fastConfig = DirectedDesktopExecutorConfig(
            initialSettleMs: 0,
            retryDelaysMs: [],
            selfPID: 9999,
            selfBundleID: "dev.cloudglide.desktop"
        )

        // Uninstalled app -> .appNotInstalled, zero launches
        do {
            guard let request = DirectedDesktopRequest.parse("click Reload in UnknownApp") else {
                throw AssertionFailure(message: "Expected valid request")
            }
            let state = MockDirectedState()
            await state.configure(resolved: nil)

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )
            try checkEqual(outcome, .appNotInstalled)
            try checkEqual(await state.launchCalls, 0)
            try checkEqual(await state.actionCalls, 0)
        }

        // Sensitive / restricted / consequential / self / terminal bundles must fail closed BEFORE launch
        let blockedSpecs: [(phrase: String, app: DirectedDesktopResolvedApp)] = [
            (
                "open SettingsApp and click General",
                DirectedDesktopResolvedApp(displayName: "System Settings", bundleID: "com.apple.systempreferences", bundlePath: "/System/Applications/System Settings.app")
            ),
            (
                "scroll down in VaultApp",
                DirectedDesktopResolvedApp(displayName: "VaultApp", bundleID: "com.bitwarden.desktop", bundlePath: "/Applications/Bitwarden.app")
            ),
            (
                "open SelfApp and click Reload",
                DirectedDesktopResolvedApp(displayName: "Cloudglide", bundleID: "dev.cloudglide.desktop", bundlePath: "/Applications/Cloudglide.app")
            ),
            (
                "open MailClient and click Inbox",
                DirectedDesktopResolvedApp(displayName: "Mail", bundleID: "com.apple.mail", bundlePath: "/System/Applications/Mail.app")
            ),
            (
                "open ChatApp and click General",
                DirectedDesktopResolvedApp(displayName: "Slack", bundleID: "com.tinyspeck.slackmacgap", bundlePath: "/Applications/Slack.app")
            ),
            (
                "open ShellApp and click New",
                DirectedDesktopResolvedApp(displayName: "Terminal", bundleID: "com.apple.Terminal", bundlePath: "/System/Applications/Utilities/Terminal.app")
            )
        ]

        for spec in blockedSpecs {
            guard let request = DirectedDesktopRequest.parse(spec.phrase) else {
                throw AssertionFailure(message: "Expected parseable phrase for policy test: \(spec.phrase)")
            }
            let state = MockDirectedState()
            await state.configure(resolved: spec.app)

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )
            try checkEqual(outcome, .blockedByPolicy, "Must block before launch for bundle \(spec.app.bundleID)")
            try checkEqual(await state.launchCalls, 0, "Policy-blocked app must never be launched")
            try checkEqual(await state.actionCalls, 0, "Policy-blocked app must never receive input")
        }
    }

    public static func testExecutorVisualFallbackPreservesVerifiedProgressAndNeverDuplicatesClick() async throws {
        let fastConfig = DirectedDesktopExecutorConfig(
            initialSettleMs: 5,
            retryDelaysMs: [5, 5],
            selfPID: 9999,
            selfBundleID: "dev.cloudglide.desktop"
        )
        let expectedProgress = DirectedDesktopExecutor.verifiedLaunchProgress(appName: "Orbit")

        // 1. Accessibility denied: preserves verified launch progress without retrying AX
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid request")
            }
            let state = MockDirectedState()
            await state.configure(accessibilityTrusted: false)

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )
            try checkEqual(outcome, .fallbackToVisual(verifiedProgress: expectedProgress, shouldClearOverlay: false))
            try checkEqual(await state.launchCalls, 1)
            try checkEqual(await state.actionCalls, 0)
        }

        // 2. Target not accessible across bounded retries (nothing dispatched): preserves verified progress
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click MissingControl") else {
                throw AssertionFailure(message: "Expected valid request")
            }
            let state = MockDirectedState()
            await state.configure(actionResults: [.success(.notDispatched(emittedVisualPreview: false))])

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )
            try checkEqual(outcome, .fallbackToVisual(verifiedProgress: expectedProgress, shouldClearOverlay: false))
            try checkEqual(await state.launchCalls, 1)
            try checkEqual(await state.actionCalls, 3)
        }

        // 3. Visual preview emitted before aborting pre-dispatch: stops immediately and asks caller to clear overlay
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click OccludedButton") else {
                throw AssertionFailure(message: "Expected valid request")
            }
            let state = MockDirectedState()
            await state.configure(actionResults: [.success(.notDispatched(emittedVisualPreview: true))])

            let outcome = try await DirectedDesktopExecutor.execute(
                request,
                environment: await state.makeEnvironment(),
                config: fastConfig
            )
            try checkEqual(outcome, .fallbackToVisual(verifiedProgress: expectedProgress, shouldClearOverlay: true))
            try checkEqual(await state.actionCalls, 1, "Must not retry or re-animate after visual preview abort")
        }

        // 4. Uncertain outcome after click dispatch: MUST throw and NEVER retry or fall back visually
        do {
            guard let request = DirectedDesktopRequest.parse("open Orbit and click 7") else {
                throw AssertionFailure(message: "Expected valid request")
            }
            let state = MockDirectedState()
            await state.configure(actionResults: [
                .failure(AccessibleDesktopError.uncertainOutcome("Clicked \"7\", but could not confirm the outcome."))
            ])

            var caughtUncertain = false
            do {
                _ = try await DirectedDesktopExecutor.execute(
                    request,
                    environment: await state.makeEnvironment(),
                    config: fastConfig
                )
            } catch is AccessibleDesktopError {
                caughtUncertain = true
            }
            try check(caughtUncertain, "Must propagate AccessibleDesktopError after input dispatch")
            try checkEqual(await state.actionCalls, 1, "Must NEVER duplicate a click after uncertain outcome")
        }
    }
}
