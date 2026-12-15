import Foundation
import CloudglideCore
import CloudglideMacOS

/// Automated unit tests for spoken Spanish YouTube intents and BrowserLauncher.
/// Uses an in-memory BrowserLaunchEnvironment test double so no real browser is ever launched or automated.
public enum BrowserLauncherTests {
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

    @MainActor
    private final class MockBrowserEnvironment: BrowserLaunchEnvironment {
        var selfBundleIdentifier: String? = "com.cloudglide.app"
        var forbiddenBundleIdentifiers: Set<String> = SafetyPolicy().forbiddenBundleIDs
        var handlers: [BrowserCandidate] = []
        var running: [RunningBrowserSnapshot] = []
        var frontmostPID: pid_t?
        var onScreenPIDs: [pid_t] = []
        var allSpacesPIDs: [pid_t] = []
        var activationOrder: [pid_t: UInt64] = [:]

        var openedRequests: [(url: URL, appURL: URL)] = []
        var activatedPIDs: [pid_t] = []
        var recordedActivations: [pid_t] = []
        var openHandler: ((URL, URL) async throws -> RunningBrowserSnapshot)?
        var runningLookupHandler: ((pid_t) -> RunningBrowserSnapshot?)?

        func discoverValidBrowsers(for targetURL: URL) -> [BrowserCandidate] {
            handlers
        }

        func runningApplications() -> [RunningBrowserSnapshot] {
            running
        }

        func frontmostProcessIdentifier() -> pid_t? {
            frontmostPID
        }

        func onScreenLayerZeroWindowOwnerPIDs() -> [pid_t] {
            onScreenPIDs
        }

        func allSpacesLayerZeroWindowOwnerPIDs() -> [pid_t] {
            allSpacesPIDs
        }

        func activationOrderByPID() -> [pid_t: UInt64] {
            activationOrder
        }

        func open(url: URL, withApplicationAt applicationURL: URL) async throws -> RunningBrowserSnapshot {
            openedRequests.append((url: url, appURL: applicationURL))
            if let openHandler {
                return try await openHandler(url, applicationURL)
            }
            fatalError("MockBrowserEnvironment.openHandler must be configured when open is expected")
        }

        func runningApplication(processIdentifier: pid_t) -> RunningBrowserSnapshot? {
            if let runningLookupHandler {
                return runningLookupHandler(processIdentifier)
            }
            return running.first { $0.processIdentifier == processIdentifier }
        }

        func activate(processIdentifier: pid_t) {
            activatedPIDs.append(processIdentifier)
        }

        func recordActivation(processIdentifier: pid_t) {
            recordedActivations.append(processIdentifier)
        }
    }

    public static func runAll() async throws {
        try testLocalIntentYouTubePositive()
        try testLocalIntentYouTubeNegativeAndAmbiguous()
        try testLocalIntentYouTubeVisualContinuation()
        try testLocalIntentURLGeneration()
        try await testHandlerValidation()
        try await testBrowserPrioritySelection()
        try await testOpenYouTubeEndToEndAndVerification()
        try await testOpenYouTubeErrors()
        try await testOpenYouTubeCancellation()
    }

    public static func testLocalIntentYouTubePositive() throws {
        let openOnlyCases = [
            "abre YouTube",
            "Abre YouTube.",
            "Abra YouTube.",
            "ábreme YouTube",
            "abreme youtube",
            "Oye, ábreme YouTube por favor.",
            "¡Hey, cloudglide, ábreme YouTube!",
            "¿Me puedes abrir YouTube?",
            "¿Podrías abrirme YouTube?",
            "quiero que abras YouTube",
            "quiero que me abras YouTube",
            "quiero abrir YouTube",
            "entra a YouTube",
            "entra en YouTube",
            "ve a YouTube",
            "vete a YouTube",
            "pon YouTube",
            "ponme YouTube",
            "llévame a YouTube",
            "métete a YouTube",
            "ábreme el YouTube en el navegador",
            "abre YouTube en mi navegador",
            "abre la página de YouTube",
            "abre yutub",
            "abre you tube"
        ]
        for phrase in openOnlyCases {
            try checkEqual(LocalIntent.parse(phrase), .youtube(""), "Phrase: \(phrase)")
        }

        let searchCases: [(String, String)] = [
            ("ábreme YouTube y busca Karol G", "Karol G"),
            ("Abre mi youtube y abre karol g", "karol g"),
            ("Hey, ábreme YouTube y búscame Karol G por favor", "Karol G"),
            ("abre YouTube, busca Karol G", "Karol G"),
            ("abre YouTube, y pon Karol G", "Karol G"),
            ("ábreme YouTube para buscar recetas de pasta", "recetas de pasta"),
            ("¿Me puedes abrir YouTube y buscar Karol G?", "Karol G"),
            ("quiero que me abras YouTube y busques Karol G", "Karol G"),
            ("entra a YouTube y busca lofi hip hop", "lofi hip hop"),
            ("ponme YouTube y busca Karol G", "Karol G"),
            ("abre YouTube y busca Karol G y Shakira", "Karol G y Shakira"),
            ("abre YouTube y busca pausa activa", "pausa activa"),
            ("abre YouTube en el navegador y busca Karol G", "Karol G"),
            ("Busca R&B en YouTube", "R&B"),
            ("búscame Karol G en YouTube", "Karol G"),
            ("busca en YouTube Karol G", "Karol G"),
            ("búscame en YouTube: Karol G y Shakira", "Karol G y Shakira"),
            ("ponme Karol G en YouTube", "Karol G"),
            ("¿puedes buscar tutorial de Swift en YouTube?", "tutorial de Swift"),
            ("open YouTube and search for Karol G", "Karol G"),
            ("search for Karol G on YouTube", "Karol G")
        ]
        for (phrase, expectedQuery) in searchCases {
            try checkEqual(LocalIntent.parse(phrase), .youtube(expectedQuery), "Phrase: \(phrase)")
        }

        // Preserve non-YouTube local intents.
        try checkEqual(LocalIntent.parse("¡Hey, ábreme Spotify!"), .launch("Spotify"))
        try checkEqual(LocalIntent.parse("señala el cursor"), .locatePointer)
        try checkEqual(LocalIntent.parse("comprueba los permisos"), .inspectDesktop)
        try checkEqual(LocalIntent.parse("abre ChatGPT"), .launch("ChatGPT"))
    }

    public static func testLocalIntentYouTubeNegativeAndAmbiguous() throws {
        let rejectedCases = [
            "abre /tmp/demo",
            "abre Spotify; echo hola",
            "abre YouTube y busca Karol G; echo hola",
            "abre YouTube\ny busca Karol G",
            "abre YouTube Studio",
            "abre YouTube en Safari",
            "abre YouTube en Chrome",
            "abre YouTube en modo incógnito",
            "abre YouTube en ventana privada",
            "busca Karol G en YouTube en Safari",
            "busca en YouTube en Safari Karol G",
            "abre YouTube y busca",
            "busca en YouTube",
            "abre YouTube y busca eso",
            "abre YouTube y busca algo",
            "busca lo de antes en YouTube",
            "pon un video en YouTube",
            "abre YouTube y reproduce el primer video",
            "abre YouTube y dale like",
            "abre YouTube y suscríbete",
            "abre YouTube y abre Spotify",
            "abre YouTube y abre el primer video",
            "abre YouTube y busca Karol G y reproduce el primero",
            "abre YouTube y busca Karol G y luego abre Notas",
            "abre YouTube y busca Karol G, después pausa",
            "no abras YouTube",
            "cuando termines abre YouTube",
            "luego abre YouTube",
            "cierra YouTube",
            "pausa YouTube",
            "reproduce Karol G en YouTube",
            "qué está sonando en YouTube",
            "busca Karol G",
            "pon Karol G",
            "busca Karol G en Google",
            "abre mi canal de YouTube",
            "abre mis suscripciones de YouTube",
            "busca mis notificaciones en YouTube",
            "abre YouTube y pon",
            "ponme en YouTube",
            "abre YouTube y pon el primer video",
            "ponme el primer video en YouTube",
            "abre YouTube y pon Provenza y dale like",
            "play a video on YouTube",
            "open YouTube and play the first video",
            "no pongas Karol G en YouTube"
        ]
        for phrase in rejectedCases {
            try checkEqual(LocalIntent.parse(phrase), nil, "Must reject ambiguous/other phrase: \(phrase)")
        }
    }

    public static func testLocalIntentYouTubeVisualContinuation() throws {
        let playbackCases: [(String, String)] = [
            ("ponme Karol G en YouTube", "Karol G"),
            ("abre YouTube y pon Provenza", "Provenza"),
            ("abre YouTube, y pon Karol G", "Karol G"),
            ("abre YouTube y ponme Provenza", "Provenza"),
            ("abre YouTube,pon Provenza", "Provenza"),
            ("pon Provenza en YouTube", "Provenza"),
            ("pon en YouTube Provenza", "Provenza"),
            ("ponme en YouTube: Karol G y Shakira", "Karol G y Shakira"),
            ("ponme YouTube y pon Provenza", "Provenza"),
            ("abre YouTube en el navegador y pon Karol G", "Karol G"),
            ("ponme Karol G en YouTube en mi navegador", "Karol G"),
            ("¿Me puedes poner Karol G en YouTube?", "Karol G"),
            ("¿Me puedes abrir YouTube y poner Provenza?", "Provenza"),
            ("quiero que me abras YouTube y pongas Provenza", "Provenza"),
            ("¿Me pones Karol G en YouTube?", "Karol G"),
            ("póngame Provenza en YouTube", "Provenza"),
            ("¡Hey, Cloudglide, ponme Karol G en YouTube por favor!", "Karol G"),
            ("open YouTube and play Provenza", "Provenza"),
            ("play Karol G on YouTube", "Karol G")
        ]
        for (phrase, expectedQuery) in playbackCases {
            let parsed = LocalIntent.parse(phrase)
            try checkEqual(parsed, .youtube(expectedQuery), "Playback phrase must parse: \(phrase)")
            try check(
                parsed?.requiresVisualContinuation(for: phrase) == true,
                "Playback phrase must require visual continuation: \(phrase)"
            )
        }

        let noContinuationCases: [(String, String)] = [
            ("ponme YouTube y busca Karol G", "Karol G"),
            ("pon YouTube y búscame Provenza", "Provenza"),
            ("ponme YouTube en el navegador y busca Karol G", "Karol G"),
            ("abre YouTube", ""),
            ("pon YouTube", ""),
            ("ponme YouTube", ""),
            ("ponme YouTube en el navegador", ""),
            ("busca Karol G en YouTube", "Karol G"),
            ("búscame Karol G en YouTube", "Karol G"),
            ("busca en YouTube Karol G", "Karol G"),
            ("abre YouTube y busca Karol G", "Karol G"),
            ("ábreme YouTube para buscar recetas de pasta", "recetas de pasta"),
            ("open YouTube and search for Karol G", "Karol G"),
            ("search for Karol G on YouTube", "Karol G"),
            ("Abre mi youtube y abre karol g", "karol g"),
            ("busca Pon de Replay en YouTube", "Pon de Replay"),
            ("abre YouTube y busca play with fire", "play with fire"),
            ("ponme YouTube y busca Pon de Replay", "Pon de Replay")
        ]
        for (phrase, expectedQuery) in noContinuationCases {
            let parsed = LocalIntent.parse(phrase)
            try checkEqual(parsed, .youtube(expectedQuery), "Non-playback phrase must parse: \(phrase)")
            try check(
                parsed?.requiresVisualContinuation(for: phrase) == false,
                "Non-playback phrase must not require visual continuation: \(phrase)"
            )
        }

        // Contract guards for empty queries, non-YouTube intents, and rejected instructions.
        try check(!LocalIntent.youtube("").requiresVisualContinuation(for: "ponme Karol G en YouTube"), "Empty query must be false")
        try check(!LocalIntent.youtube("   ").requiresVisualContinuation(for: "ponme Karol G en YouTube"), "Whitespace query must be false")
        try check(!LocalIntent.launch("Spotify").requiresVisualContinuation(for: "ponme Karol G en YouTube"), "Launch intent must be false")
        try check(!LocalIntent.locatePointer.requiresVisualContinuation(for: "ponme Karol G en YouTube"), "Locate pointer intent must be false")
        try check(!LocalIntent.inspectDesktop.requiresVisualContinuation(for: "ponme Karol G en YouTube"), "Inspect desktop intent must be false")
        try check(!LocalIntent.youtube("Karol G").requiresVisualContinuation(for: "abre YouTube"), "Open-only instruction must be false")
        try check(!LocalIntent.youtube("Karol G").requiresVisualContinuation(for: "no pongas Karol G en YouTube"), "Negated instruction must be false")
        try check(!LocalIntent.youtube("Karol G").requiresVisualContinuation(for: "ponme Karol G en YouTube\n"), "Multiline instruction must be false")
    }

    public static func testLocalIntentURLGeneration() throws {
        try checkEqual(LocalIntent.youtubeURL(query: "").absoluteString, "https://www.youtube.com")
        try checkEqual(LocalIntent.youtubeURL(query: "   ").absoluteString, "https://www.youtube.com")
        try checkEqual(
            LocalIntent.youtubeURL(query: "a+b & c").absoluteString,
            "https://www.youtube.com/results?search_query=a%2Bb%20%26%20c"
        )
        try checkEqual(
            LocalIntent.youtubeURL(query: "Karol G").absoluteString,
            "https://www.youtube.com/results?search_query=Karol%20G"
        )
    }

    @MainActor
    public static func testHandlerValidation() throws {
        let forbidden = SafetyPolicy().forbiddenBundleIDs

        // Standard generic browser passes with no hardcoded allowlist.
        try check(
            BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Applications/FutureBrowser.app"),
                bundleIdentifier: "com.example.FutureBrowser",
                displayName: "FutureBrowser",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: true,
                category: "public.app-category.productivity",
                isDefault: false,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Generic HTTP/HTTPS/HTML browser must be valid"
        )

        // Missing HTML support -> not a full web browser.
        try check(
            !BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Applications/LinkRouter.app"),
                bundleIdentifier: "com.example.LinkRouter",
                displayName: "LinkRouter",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: false,
                category: nil,
                isDefault: false,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Handler without HTML support must be excluded unless default"
        )

        // Developer IDE with embedded preview must be excluded unless default.
        try check(
            !BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Applications/T3 Code (Nightly).app"),
                bundleIdentifier: "com.t3tools.t3code",
                displayName: "T3 Code (Nightly)",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: true,
                category: "public.app-category.developer-tools",
                isDefault: false,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Non-browser developer tool must be excluded"
        )

        // Developer-edition web browser must still be allowed.
        try check(
            BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Applications/Firefox Developer Edition.app"),
                bundleIdentifier: "org.mozilla.firefoxdeveloperedition",
                displayName: "Firefox Developer Edition",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: true,
                category: "public.app-category.developer-tools",
                isDefault: false,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Developer-edition browser must be accepted"
        )

        // Playwright/Puppeteer cached browser binary must be excluded.
        try check(
            !BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Users/test/Library/Caches/ms-playwright/Google Chrome for Testing.app"),
                bundleIdentifier: "com.google.chrome.for.testing",
                displayName: "Google Chrome for Testing",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: true,
                category: nil,
                isDefault: false,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Automated testing cache binary must be excluded"
        )

        // Trashed or self or forbidden bundle must be excluded even if marked default.
        try check(
            !BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Users/test/.Trash/Safari.app"),
                bundleIdentifier: "com.apple.Safari",
                displayName: "Safari",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: true,
                category: nil,
                isDefault: true,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Trashed app must be rejected"
        )
        try check(
            !BrowserLauncher.isValidWebBrowserHandler(
                bundleURL: URL(fileURLWithPath: "/Applications/Cloudglide.app"),
                bundleIdentifier: "com.cloudglide.app",
                displayName: "Cloudglide",
                handlesHTTP: true,
                handlesHTTPS: true,
                handlesHTML: true,
                category: nil,
                isDefault: true,
                selfBundleID: "com.cloudglide.app",
                forbiddenBundleIDs: forbidden
            ),
            "Self bundle must never be selected"
        )
    }

    @MainActor
    public static func testBrowserPrioritySelection() throws {
        let safari = BrowserCandidate(
            bundleIdentifier: "com.apple.Safari",
            bundleURL: URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"),
            displayName: "Safari",
            isDefault: false
        )
        let aside = BrowserCandidate(
            bundleIdentifier: "at.studio.AsideBrowser",
            bundleURL: URL(fileURLWithPath: "/Applications/Aside.app"),
            displayName: "Aside",
            isDefault: true
        )
        let zen = BrowserCandidate(
            bundleIdentifier: "app.zen-browser.zen",
            bundleURL: URL(fileURLWithPath: "/Applications/Zen.app"),
            displayName: "Zen",
            isDefault: false
        )
        let handlers = [aside, safari, zen]

        let safariRunning = RunningBrowserSnapshot(
            processIdentifier: 101,
            bundleIdentifier: "com.apple.Safari",
            bundleURL: URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"),
            localizedName: "Safari",
            isActive: true,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false,
            launchDate: Date(timeIntervalSince1970: 100)
        )
        let asideRunningInactive = RunningBrowserSnapshot(
            processIdentifier: 202,
            bundleIdentifier: "at.studio.AsideBrowser",
            bundleURL: URL(fileURLWithPath: "/Applications/Aside.app"),
            localizedName: "Aside",
            isActive: false,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false,
            launchDate: Date(timeIntervalSince1970: 200)
        )
        let zenRunningInactive = RunningBrowserSnapshot(
            processIdentifier: 303,
            bundleIdentifier: "app.zen-browser.zen",
            bundleURL: URL(fileURLWithPath: "/Applications/Zen.app"),
            localizedName: "Zen",
            isActive: false,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false,
            launchDate: Date(timeIntervalSince1970: 300)
        )

        // 1. Active browser wins over default and recently launched browsers.
        let sel1 = BrowserLauncher.selectBrowser(
            handlers: handlers,
            runningApps: [asideRunningInactive, safariRunning, zenRunningInactive],
            frontmostPID: 101,
            onScreenWindowPIDs: [101, 202, 303],
            allWindowPIDs: [101, 202, 303],
            activationOrder: [202: 99],
            selfBundleID: "com.cloudglide.app",
            forbiddenBundleIDs: []
        )
        try checkEqual(sel1?.candidate.bundleIdentifier, "com.apple.Safari")
        try checkEqual(sel1?.reason, .activeBrowser)

        // 2a. Non-browser is active; most recently activated open browser wins.
        let safariInactive = RunningBrowserSnapshot(
            processIdentifier: 101,
            bundleIdentifier: "com.apple.Safari",
            bundleURL: safari.bundleURL,
            localizedName: "Safari",
            isActive: false,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false,
            launchDate: Date(timeIntervalSince1970: 100)
        )
        let sel2a = BrowserLauncher.selectBrowser(
            handlers: handlers,
            runningApps: [asideRunningInactive, safariInactive, zenRunningInactive],
            frontmostPID: 999,
            onScreenWindowPIDs: [999, 202, 303, 101],
            allWindowPIDs: [999, 202, 303, 101],
            activationOrder: [202: 5, 303: 12],
            selfBundleID: "com.cloudglide.app",
            forbiddenBundleIDs: []
        )
        try checkEqual(sel2a?.candidate.bundleIdentifier, "app.zen-browser.zen")
        try checkEqual(sel2a?.reason, .recentOpenBrowser)

        // 2b. No activation history yet; frontmost on-screen layer-0 window z-order wins.
        let sel2b = BrowserLauncher.selectBrowser(
            handlers: handlers,
            runningApps: [asideRunningInactive, safariInactive, zenRunningInactive],
            frontmostPID: 999,
            onScreenWindowPIDs: [999, 101, 202],
            allWindowPIDs: [999, 101, 202, 303],
            activationOrder: [:],
            selfBundleID: "com.cloudglide.app",
            forbiddenBundleIDs: []
        )
        try checkEqual(sel2b?.candidate.bundleIdentifier, "com.apple.Safari")
        try checkEqual(sel2b?.reason, .recentOpenBrowser)

        // 2c. No on-screen windows (other Spaces); all-spaces z-order wins.
        let sel2c = BrowserLauncher.selectBrowser(
            handlers: handlers,
            runningApps: [asideRunningInactive, zenRunningInactive],
            frontmostPID: 999,
            onScreenWindowPIDs: [999],
            allWindowPIDs: [999, 303, 202],
            activationOrder: [:],
            selfBundleID: "com.cloudglide.app",
            forbiddenBundleIDs: []
        )
        try checkEqual(sel2c?.candidate.bundleIdentifier, "app.zen-browser.zen")
        try checkEqual(sel2c?.reason, .recentOpenBrowser)

        // 3. No open browsers -> macOS default browser wins.
        let sel3 = BrowserLauncher.selectBrowser(
            handlers: handlers,
            runningApps: [],
            frontmostPID: 999,
            onScreenWindowPIDs: [999],
            allWindowPIDs: [999],
            activationOrder: [:],
            selfBundleID: "com.cloudglide.app",
            forbiddenBundleIDs: []
        )
        try checkEqual(sel3?.candidate.bundleIdentifier, "at.studio.AsideBrowser")
        try checkEqual(sel3?.runningProcessIdentifier, nil)
        try checkEqual(sel3?.reason, .systemDefaultBrowser)
    }

    @MainActor
    public static func testOpenYouTubeEndToEndAndVerification() async throws {
        let env = MockBrowserEnvironment()
        let asideURL = URL(fileURLWithPath: "/Applications/Aside.app")
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app")
        env.handlers = [
            BrowserCandidate(bundleIdentifier: "at.studio.AsideBrowser", bundleURL: asideURL, displayName: "Aside", isDefault: true),
            BrowserCandidate(bundleIdentifier: "com.apple.Safari", bundleURL: safariURL, displayName: "Safari", isDefault: false)
        ]

        // Active Safari with search query -> opens exact LocalIntent.youtubeURL in Safari without polling delay.
        let activeSafari = RunningBrowserSnapshot(
            processIdentifier: 410,
            bundleIdentifier: "com.apple.Safari",
            bundleURL: safariURL,
            localizedName: "Safari",
            isActive: true,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false
        )
        env.running = [activeSafari]
        env.frontmostPID = 410
        env.openHandler = { _, _ in activeSafari }

        let reply = try await BrowserLauncher.openYouTube(query: "Karol G", environment: env)
        try checkEqual(env.openedRequests.count, 1)
        try checkEqual(env.openedRequests[0].url, LocalIntent.youtubeURL(query: "Karol G"))
        try checkEqual(env.openedRequests[0].appURL, safariURL)
        try checkEqual(env.recordedActivations, [410])
        try checkEqual(reply, "Opened YouTube search for \"Karol G\" in Safari.")

        // Cold launch of default browser when none is running, activating on poll tick.
        let coldEnv = MockBrowserEnvironment()
        coldEnv.handlers = env.handlers
        coldEnv.running = []
        coldEnv.frontmostPID = 999
        let launchingAside = RunningBrowserSnapshot(
            processIdentifier: 520,
            bundleIdentifier: "at.studio.AsideBrowser",
            bundleURL: asideURL,
            localizedName: "Aside",
            isActive: false,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false
        )
        let activeAside = RunningBrowserSnapshot(
            processIdentifier: 520,
            bundleIdentifier: "at.studio.AsideBrowser",
            bundleURL: asideURL,
            localizedName: "Aside",
            isActive: true,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false
        )
        var lookupCalls = 0
        coldEnv.openHandler = { _, _ in launchingAside }
        coldEnv.runningLookupHandler = { pid in
            guard pid == 520 else { return nil }
            lookupCalls += 1
            return lookupCalls >= 2 ? activeAside : launchingAside
        }

        let coldReply = try await BrowserLauncher.openYouTube(query: "   ", environment: coldEnv)
        try checkEqual(coldEnv.openedRequests.count, 1)
        try checkEqual(coldEnv.openedRequests[0].url, LocalIntent.youtubeURL(query: ""))
        try checkEqual(coldEnv.openedRequests[0].appURL, asideURL)
        try checkEqual(coldEnv.activatedPIDs, [520])
        try checkEqual(coldReply, "Opened YouTube in Aside.")
    }

    @MainActor
    public static func testOpenYouTubeErrors() async throws {
        // 1. No browser available.
        let emptyEnv = MockBrowserEnvironment()
        do {
            _ = try await BrowserLauncher.openYouTube(query: "", environment: emptyEnv)
            try check(false, "Expected noBrowserAvailable error")
        } catch let error as BrowserLaunchError {
            try checkEqual(error, .noBrowserAvailable)
        }

        // 2. System returns a mismatched application.
        let mismatchEnv = MockBrowserEnvironment()
        let asideURL = URL(fileURLWithPath: "/Applications/Aside.app")
        mismatchEnv.handlers = [
            BrowserCandidate(bundleIdentifier: "at.studio.AsideBrowser", bundleURL: asideURL, displayName: "Aside", isDefault: true)
        ]
        mismatchEnv.openHandler = { _, _ in
            RunningBrowserSnapshot(
                processIdentifier: 700,
                bundleIdentifier: "com.apple.TextEdit",
                bundleURL: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                localizedName: "TextEdit",
                isActive: true,
                isHidden: false,
                isRegularActivationPolicy: true,
                isTerminated: false
            )
        }
        do {
            _ = try await BrowserLauncher.openYouTube(query: "Karol G", environment: mismatchEnv)
            try check(false, "Expected unexpectedApplication error")
        } catch let error as BrowserLaunchError {
            try checkEqual(error, .unexpectedApplication(expected: "Aside", actual: "TextEdit"))
        }

        // 3. System returns a terminated browser.
        let termEnv = MockBrowserEnvironment()
        termEnv.handlers = mismatchEnv.handlers
        termEnv.openHandler = { _, _ in
            RunningBrowserSnapshot(
                processIdentifier: 701,
                bundleIdentifier: "at.studio.AsideBrowser",
                bundleURL: asideURL,
                localizedName: "Aside",
                isActive: false,
                isHidden: false,
                isRegularActivationPolicy: true,
                isTerminated: true
            )
        }
        do {
            _ = try await BrowserLauncher.openYouTube(query: "", environment: termEnv)
            try check(false, "Expected browserTerminated error")
        } catch let error as BrowserLaunchError {
            try checkEqual(error, .browserTerminated(browser: "Aside"))
        }

        // 4. System open throws an underlying error.
        let failEnv = MockBrowserEnvironment()
        failEnv.handlers = mismatchEnv.handlers
        failEnv.openHandler = { _, _ in
            throw NSError(domain: "LaunchServicesTest", code: -10810, userInfo: [NSLocalizedDescriptionKey: "LaunchServices error"])
        }
        do {
            _ = try await BrowserLauncher.openYouTube(query: "", environment: failEnv)
            try check(false, "Expected launchFailed error")
        } catch let error as BrowserLaunchError {
            try checkEqual(error, .launchFailed(browser: "Aside", reason: "LaunchServices error"))
        }
    }

    @MainActor
    public static func testOpenYouTubeCancellation() async throws {
        // 1. Pre-cancelled task never invokes environment.open.
        let env = MockBrowserEnvironment()
        let asideURL = URL(fileURLWithPath: "/Applications/Aside.app")
        env.handlers = [
            BrowserCandidate(bundleIdentifier: "at.studio.AsideBrowser", bundleURL: asideURL, displayName: "Aside", isDefault: true)
        ]
        env.openHandler = { _, _ in
            throw AssertionFailure(message: "open should not be called when already cancelled")
        }

        let cancelledTask = Task { @MainActor () async throws -> String in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BrowserLauncher.openYouTube(query: "Karol G", environment: env)
        }
        do {
            _ = try await cancelledTask.value
            try check(false, "Expected CancellationError for pre-cancelled task")
        } catch is CancellationError {
            try checkEqual(env.openedRequests.count, 0)
        }

        // 2. Cancelled during activation poll throws CancellationError promptly.
        let pollEnv = MockBrowserEnvironment()
        pollEnv.handlers = env.handlers
        let inactiveAside = RunningBrowserSnapshot(
            processIdentifier: 800,
            bundleIdentifier: "at.studio.AsideBrowser",
            bundleURL: asideURL,
            localizedName: "Aside",
            isActive: false,
            isHidden: false,
            isRegularActivationPolicy: true,
            isTerminated: false
        )
        pollEnv.openHandler = { _, _ in inactiveAside }
        pollEnv.runningLookupHandler = { _ in inactiveAside }

        let task = Task { @MainActor () async throws -> String in
            try await BrowserLauncher.openYouTube(query: "", environment: pollEnv)
        }
        try await Task.sleep(for: .milliseconds(35))
        task.cancel()
        do {
            _ = try await task.value
            try check(false, "Expected CancellationError during activation poll")
        } catch is CancellationError {
            try checkEqual(pollEnv.recordedActivations.count, 0)
        }
    }
}
