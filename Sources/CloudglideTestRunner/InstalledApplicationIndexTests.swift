import Foundation
import CloudglideCore
import CloudglideMacOS

enum InstalledApplicationIndexTests {
    private static func canonicalPath(_ url: URL?) -> String? {
        url?.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func runAll() async throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = base.appendingPathComponent("Applications", isDirectory: true)
        let cryptexRoot = base.appendingPathComponent("CryptexApps", isDirectory: true)
        let coreServicesRoot = base.appendingPathComponent("CoreServices", isDirectory: true)
        let coreServicesAppsRoot = coreServicesRoot.appendingPathComponent("Applications", isDirectory: true)
        let outsideRoot = base.appendingPathComponent("Outside", isDirectory: true)

        for dir in [root, cryptexRoot, coreServicesRoot, coreServicesAppsRoot, outsideRoot] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? files.removeItem(at: base) }

        func write(_ values: [String: Any], to url: URL) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: url)
        }

        @discardableResult
        func install(
            _ name: String,
            in directory: URL = root,
            id: String = UUID().uuidString,
            packageType: String = "APPL",
            extraInfo: [String: Any] = [:]
        ) throws -> URL {
            let app = directory.appendingPathComponent(name + ".app", isDirectory: true)
            var info: [String: Any] = [
                "CFBundlePackageType": packageType,
                "CFBundleIdentifier": id
            ]
            for (k, v) in extraInfo { info[k] = v }
            try write(info, to: app.appendingPathComponent("Contents/Info.plist"))
            return app
        }

        let unique = "Nova" + UUID().uuidString.prefix(8)
        let first = try install(unique)
        try write(
            [
                "es": ["CFBundleDisplayName": "Órbita Clara"],
                "ja": ["CFBundleName": "星空"],
                "de": ["CFBundleDisplayName": "System\u{00AD}einstellungen"],
                "fr": ["CFBundleDisplayName": "Capture d\u{2019}écran"],
                "he": ["CFBundleDisplayName": "\u{200F}FreeformTest"],
                "hi": ["CFBundleDisplayName": "घड़ी"]
            ],
            to: first.appendingPathComponent("Contents/Resources/InfoPlist.loctable")
        )

        let second = try install("North")
        try write(
            ["CFBundleDisplayName": "Lumière"],
            to: second.appendingPathComponent("Contents/Resources/fr.lproj/InfoPlist.strings")
        )
        let third = try install("The North")

        // Real Clock app in normal root vs CoreServices ClockAngel helper colliding on "Reloj".
        let clockApp = try install("Clock", id: "com.example.clock")
        try write(
            ["es": ["CFBundleDisplayName": "Reloj"], "fr": ["CFBundleDisplayName": "Horloge"]],
            to: clockApp.appendingPathComponent("Contents/Resources/InfoPlist.loctable")
        )
        let clockAngel = try install(
            "ClockAngel",
            in: coreServicesRoot,
            id: "com.example.ClockAngel",
            packageType: "APPL",
            extraInfo: ["LSUIElement": true]
        )
        try write(
            ["es": ["CFBundleDisplayName": "Reloj"], "en": ["CFBundleDisplayName": "Clock"]],
            to: clockAngel.appendingPathComponent("Contents/Resources/InfoPlist.loctable")
        )

        // CoreServices native file manager (FNDR) must stay launchable; non-FNDR CoreServices helpers must not.
        let fileManager = try install(
            "Finder",
            in: coreServicesRoot,
            id: "com.example.finder",
            packageType: "FNDR"
        )
        try write(
            ["es": ["CFBundleDisplayName": "Buscador"]],
            to: fileManager.appendingPathComponent("Contents/Resources/InfoPlist.loctable")
        )
        try install("EraseAssistant", in: coreServicesRoot, id: "com.example.erase", packageType: "APPL")

        // CoreServices/Applications: normal utility stays launchable, LSUIElement helper is skipped.
        let archiveTool = try install("Archive Tool", in: coreServicesAppsRoot, id: "com.example.archive")
        try install(
            "AboutHelper",
            in: coreServicesAppsRoot,
            id: "com.example.about",
            extraInfo: ["LSUIElement": "1"]
        )

        // Cryptex-style real directory + symlink in /Applications (symlinks must never be trusted).
        let browser = try install("Safari", in: cryptexRoot, id: "com.example.safari")
        try files.createSymbolicLink(
            at: root.appendingPathComponent("Safari.app"),
            withDestinationURL: browser
        )
        let outsideTarget = try install("LinkedOnly", in: outsideRoot, id: "com.example.outside")
        try files.createSymbolicLink(
            at: root.appendingPathComponent("LinkedOnly.app"),
            withDestinationURL: outsideTarget
        )

        // Background-only apps (bool, string, numeric) and forbidden/self bundle IDs must never resolve.
        try install("BgBool", extraInfo: ["LSBackgroundOnly": true])
        try install("BgString", extraInfo: ["LSBackgroundOnly": "1"])
        try install("BgNumber", extraInfo: ["LSBackgroundOnly": 1])
        try install("Blocked", id: "com.apple.Passwords")
        try install("Myself", id: "dev.cloudglide.desktop")

        let index = InstalledApplicationIndex(roots: [root, cryptexRoot, coreServicesRoot, coreServicesAppsRoot])

        // Concurrent warmUp + lookup should coalesce safely off-main.
        async let warm: Void = index.warmUp()
        async let concurrentHit = index.resolve("Finder")
        await warm
        try expectEqual(canonicalPath((try await concurrentHit)?.url), canonicalPath(fileManager), "Concurrent Finder")

        for (command, expected) in [
            ("Ábreme " + unique, first),
            ("Abre la órbita clara", first),
            ("Abre una orbita clara", first),
            ("Open 星空", first),
            ("Open Systemeinstellungen", first),
            ("Open Capture d'écran", first),
            ("Open Capture d'ecran", first),
            ("Open FreeformTest", first),
            ("Open घड़ी", first),
            ("Open the app North", second),
            ("Abre la app de North", second),
            ("¿Podrías abrirme la aplicación North por favor?", second),
            ("Open The North", third),
            ("Open the app The North", third),
            ("Can you open The North please?", third),
            ("Launch Lumiere", second),
            ("Open " + unique.lowercased(), first),
            ("Abre Reloj", clockApp),
            ("Open l'Horloge", clockApp),
            ("Open Finder", fileManager),
            ("Abre Buscador", fileManager),
            ("Open Safari", browser),
            ("Open Archive Tool", archiveTool)
        ] {
            guard case .launch(let name) = LocalIntent.parse(command) else {
                throw TestFailure(message: "Did not recognize the requested launch: \(command)")
            }
            try expectEqual(canonicalPath(try await index.resolve(name)?.url), canonicalPath(expected), command)
        }

        // Negated and unsafe launch commands must be rejected by LocalIntent.parse.
        for rejectedCommand in [
            "Don't open North",
            "No abras North",
            "Open ../North",
            "Open North && echo hi",
            "Open North; ls"
        ] {
            try expect(LocalIntent.parse(rejectedCommand) == nil, "Unexpected LocalIntent for \(rejectedCommand)")
        }

        // Non-matches, CoreServices helpers, symlinks, background-only, blocked, and traversal must return nil.
        for name in [
            "Nor", "Nroth", "North and open", "Blocked", "Myself", "../North", "/tmp/North",
            "ClockAngel", "EraseAssistant", "AboutHelper", "LinkedOnly",
            "BgBool", "BgString", "BgNumber"
        ] {
            try expect(try await index.resolve(name) == nil, "Unexpected app match for \(name)")
        }

        // Incremental refresh after warmUp and ambiguity rejection.
        let fourth = try install("AfterWarmup")
        try write(
            ["es": ["CFBundleName": "Órbita Clara"]],
            to: fourth.appendingPathComponent("Contents/Resources/InfoPlist.loctable")
        )
        try expectEqual(canonicalPath(try await index.resolve("After Warmup")?.url), canonicalPath(fourth))
        try expect(try await index.resolve("órbita clara") == nil, "Ambiguous translated name")

        // Live disk identity re-verification catches changed bundle IDs and deleted bundles.
        try install("AfterWarmup", id: "com.apple.Passwords")
        try expect(try await index.resolve("AfterWarmup") == nil, "Changed identity")
        try files.removeItem(at: first)
        try expect(try await index.resolve(unique) == nil, "Removed bundle")

        // Flexible resolution: edition suffixes like "(Nightly)", phonetic Spanish STT, and common short names.
        let t3Nightly = try install("T3 Code (Nightly)", id: "com.t3.code.nightly")
        let googleChrome = try install("Google Chrome", id: "com.google.Chrome")
        try expectEqual(canonicalPath(try await index.resolveFlexible("T3 Code")?.url), canonicalPath(t3Nightly), "T3 Code -> T3 Code (Nightly)")
        try expectEqual(canonicalPath(try await index.resolveFlexible("te tres code")?.url), canonicalPath(t3Nightly), "Spanish phonetic te tres code -> T3 Code (Nightly)")
        try expectEqual(canonicalPath(try await index.resolveFlexible("Chrome")?.url), canonicalPath(googleChrome), "Chrome -> Google Chrome")
        try expect(try await index.resolveFlexible("Blocked") == nil, "Flexible lookup must never bypass forbidden bundle IDs")

        // Cancelled task must throw CancellationError.
        let task = Task { () throws -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await index.resolve("North")
        }
        do {
            try await task.value
            throw TestFailure(message: "Cancelled lookup completed")
        } catch is CancellationError {}
    }
}
