import ApplicationServices
import CloudglideCore
import CloudglideMacOS
import CoreGraphics
import CoreVideo
import Foundation
import Metal

public enum CaptureAndAXOptimizationTests {
    private static let iterations = 500

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    public static func runAll() async throws {
        try testMetalContext()
        try testPixelBufferHashes()
        try testPixelFormatsAndStride()
        try benchmarkPixelBufferHash()
        try testNormalizedKeys()
        try await testApplicationIndex()
        try testBatchedAXAttributes()
        try testSnapshotCache()
        try testWindowListCache()
    }

    // MARK: - Screen capture

    private enum Pattern: CaseIterable {
        case horizontal, vertical, diagonal, interface, black, white

        func intensity(x: Int, y: Int, width: Int, height: Int) -> UInt8 {
            switch self {
            case .horizontal: return UInt8(255 * x / (width - 1))
            case .vertical: return UInt8(255 * y / (height - 1))
            case .diagonal: return UInt8(255 * (x + y) / (width + height - 2))
            case .black: return 0
            case .white: return 255
            case .interface:
                // Keep edges between sample centres. The top and bottom rows differ
                // so an upside-down sampler cannot pass on the gradients alone.
                let column = x * 9 / width
                let row = y * 8 / height
                if row == 0 { return column == 7 ? 225 : 80 } // toolbar
                if column < 2 { return row == 3 ? 110 : 35 } // sidebar
                if (2...4).contains(row) {
                    if (3...4).contains(column) { return 245 }
                    if (6...7).contains(column) { return 135 }
                }
                if row == 6 && (3...7).contains(column) { return 215 }
                return 170
            }
        }
    }

    private static func makeBuffer(_ pattern: Pattern, width: Int, height: Int) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &result
        )
        guard status == kCVReturnSuccess, let buffer = result,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw Failure("Could not allocate or lock \(width)×\(height) BGRA buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Failure("Missing pixel data") }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width {
                let gray = pattern.intensity(x: x, y: y, width: width, height: height)
                row[x] = 0xff00_0000 | UInt32(gray) * 0x0001_0101
            }
        }
        return buffer
    }

    public static func testMetalContext() throws {
        if MTLCreateSystemDefaultDevice() != nil {
            try check(ScreenCaptureService.isUsingMetalCIContext, "Expected a Metal-backed CIContext")
        }
    }

    public static func testPixelBufferHashes() throws {
        for (width, height) in [(1440, 900), (1024, 640)] {
            var flatSignatures = Set<UInt64>()
            for pattern in Pattern.allCases {
                let label = "\(width)×\(height) \(pattern)"
                let buffer = try makeBuffer(pattern, width: width, height: height)
                guard let image = ScreenCaptureService.makeCGImage(from: buffer),
                      let direct = ScreenCaptureService.computeDHash(from: buffer),
                      let combined = ScreenCaptureService.computeDHashAndSignature(from: buffer) else {
                    throw Failure("Unable to hash \(label)")
                }
                let reference = ScreenCaptureService.computeDHash(image)
                let distance = FrameHash.hammingDistance(direct, reference)
                try check(distance == 0, "\(label) Hamming distance \(distance), got \(direct), expected \(reference)")
                try check(combined.dHash == direct, "\(label) combined hash disagrees with direct hash")
                switch pattern {
                case .interface:
                    try check(direct & 0xff == 1 << 6 && direct >> 56 == 1 << 1, "Flipped or empty UI hash")
                case .black, .white:
                    try check(direct == 0, "\(label) should have an all-zero dHash")
                    flatSignatures.insert(combined.lumaSignature)
                default: break
                }
            }
            try check(flatSignatures.count == 2, "Black and white signatures collided at \(width)×\(height)")
        }
    }

    public static func testPixelFormatsAndStride() throws {
        var other: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 9, 8, kCVPixelFormatType_32ARGB, nil, &other) == kCVReturnSuccess,
              let other else { throw Failure("Missing non-BGRA fixture") }
        try check(ScreenCaptureService.computeDHashAndSignature(from: other) == nil, "Accepted non-BGRA")

        let buffer = try makeBuffer(.black, width: 9, height: 8)
        let colors: [UInt32] = [0xff0000ff, 0xffff0000, 0xff00ff00]
        // Blue, red, green in BGRA byte order. Their BT.601 lumas are 28, 76 and 149.
        let lumas: [UInt64] = [28, 76, 149]
        var signature: UInt64 = 0xcbf29ce484222325
        do {
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure("Lock") }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Failure("Missing data") }
            for y in 0..<8 {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt32.self)
                for x in 0..<9 {
                    row[x] = colors[x % 3]
                    signature = (signature ^ lumas[x % 3]) &* 0x100000001b3
                }
            }
        }
        let hash = ScreenCaptureService.computeDHashAndSignature(from: buffer)
        try check(hash?.dHash == 0xdbdbdbdbdbdbdbdb && hash?.lumaSignature == signature,
                  "Pixel stride, channel order, luma weights or FNV-1a mismatch")
    }

    private static func microsecondsPerIteration(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000 / Double(iterations)
    }

    public static func benchmarkPixelBufferHash() throws {
        try benchmarkPixelBufferHash(width: 1440, height: 900)
        try benchmarkPixelBufferHash(width: 1024, height: 640)
    }

    private static func benchmarkPixelBufferHash(width: Int, height: Int) throws {
        let buffer = try makeBuffer(.interface, width: width, height: height)
        guard let image = ScreenCaptureService.makeCGImage(from: buffer) else {
            throw Failure("Could not prepare benchmark image")
        }
        let expected = ScreenCaptureService.computeDHash(image)
        func measure(_ operation: () -> UInt64?) throws -> Double {
            var total: UInt64 = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations {
                guard let hash = operation() else { throw Failure("dHash benchmark failed") }
                total &+= hash
            }
            let elapsed = microsecondsPerIteration(since: start)
            try check(total == expected &* UInt64(iterations), "Benchmark hash mismatch")
            return elapsed
        }
        let full = try measure {
            autoreleasepool {
                guard let frame = ScreenCaptureService.makeCGImage(from: buffer) else { return nil }
                return ScreenCaptureService.computeDHash(frame)
            }
        }
        let imageOnly = try measure { ScreenCaptureService.computeDHash(image) }
        let direct = try measure { ScreenCaptureService.computeDHash(from: buffer) }
        print(String(format: "dHash (%d frames, %d×%d), µs/frame: CGImage + hash %.2f, image hash only %.2f, direct %.2f",
                     iterations, width, height, full, imageOnly, direct))
        try check(direct < 50 && direct * 5 < full, "Expected direct dHash under 50 µs/frame and at least 5× faster")
    }

    // MARK: - Installed applications

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    private static func referenceKey(_ name: String) -> String {
        let folded = name.folding(options: folding, locale: posix)
        var key = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .format { continue }
            switch scalar.value {
            case 0x2018, 0x2019: key.append("'")
            case 0x2010...0x2013: key.append("-")
            default: key.append(scalar)
            }
        }
        return String(key)
    }

    public static func testNormalizedKeys() throws {
        let ascii = (32...126).map { String(UnicodeScalar($0)!) }
        let names = ascii + [
            ascii.joined(), " T3 Code (Nightly) ", "Te\u{301}le\u{301}gramme", "Ｇｏｏｇｌｅ Chrome",
            "Éditeur d’écran", "Straße ＡＢＣ", "東京\u{200F}Test", "Δοκιμή\u{00A0}App",
            "a‐b‑c‒d–e", "‘Start’\u{00AD}App", "Iıİi", "音楽 🎵", "घड़ी"
        ]
        for name in names {
            try check(InstalledApplicationIndex.normalizedKey(name) == referenceKey(name),
                      "Key differs from POSIX folding for \(name.debugDescription)")
        }
    }

    private static func writePlist(_ values: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: url)
    }

    public static func testApplicationIndex() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let longName = "Professional Photography Workflow Assistant"
        let names = [
            "T3 Code (Nightly)", "T3 Code Insiders", "Google Chrome", "Visual Studio Code",
            "System Settings", "Notes Alpha", "Notes Beta", "Passwords", "Clock", longName,
            "App Store", "Automator", "Books", "Calculator", "Calendar", "Chess", "Contacts", "Dictionary", "FaceTime", "Find My",
            "Font Book", "Freeform", "Home", "Image Capture", "Keynote", "Mail", "Maps", "Messages", "Music", "News",
            "Numbers", "Pages", "Photo Booth", "Photos", "Podcasts", "Preview", "QuickTime Player", "Reminders", "Safari", "Shortcuts",
            "Siri", "Stickies", "Stocks", "TextEdit", "Time Machine", "TV", "Voice Memos", "Weather", "Activity Monitor", "AirPort Utility",
            "Audio MIDI Setup", "Bluetooth File Exchange", "ColorSync Utility", "Console", "Digital Color Meter", "Disk Utility",
            "Grapher", "Keychain Access", "Migration Assistant", "Screenshot",
            "Script Editor", "System Information", "Terminal", "VoiceOver Utility", "Xcode", "Instruments", "Simulator", "TestFlight", "GarageBand", "iMovie",
            "Final Cut Pro", "Logic Pro", "Motion", "Compressor", "MainStage", "Apple Configurator", "Apple Remote Desktop", "Transporter", "Swift Playgrounds", "Apple Developer",
            "Microsoft Word", "Microsoft Excel", "Microsoft PowerPoint", "Microsoft Outlook", "Microsoft Teams", "Microsoft OneNote",
            "OneDrive", "Microsoft Edge", "Google Drive", "Dropbox",
            "Adobe Illustrator", "Adobe Photoshop", "Adobe Lightroom", "Adobe Premiere Pro", "Adobe Acrobat Reader",
            "Affinity Photo", "Affinity Designer", "Affinity Publisher", "Blender", "Figma",
            "IntelliJ IDEA", "PyCharm", "Android Studio", "GitHub Desktop", "Docker Desktop", "Postman", "Sublime Text", "iTerm", "TablePlus", "Tower",
            "Slack", "Discord", "Telegram", "Signal", "WhatsApp", "Spotify", "Firefox", "VLC", "Zoom Workplace", "Obsidian"
        ]
        func bundle(_ name: String) -> URL { root.appendingPathComponent("\(name).app", isDirectory: true) }
        var byName: [String: Set<URL>] = [:]
        var identities: [URL: String] = [:]
        for (number, name) in names.enumerated() {
            let app = bundle(name)
            let forbidden = name == "Passwords"
            let id = forbidden ? "com.apple.Passwords" : "com.example.app\(number)"
            try writePlist(["CFBundlePackageType": "APPL", "CFBundleIdentifier": id, "CFBundleName": name],
                           to: app.appendingPathComponent("Contents/Info.plist"))
            if forbidden { continue }
            identities[app] = id
            byName[referenceKey(name), default: []].insert(app)
        }
        let clock = bundle("Clock")
        try writePlist(["es": ["CFBundleDisplayName": "Reloj"], "ja": ["CFBundleName": "時計"]],
                       to: clock.appendingPathComponent("Contents/Resources/InfoPlist.loctable"))
        byName[referenceKey("Reloj")] = [clock]
        byName[referenceKey("時計")] = [clock]
        let index = InstalledApplicationIndex(roots: [root])
        await index.warmUp()
        for (query, name) in [("Reloj", "Clock"), ("時計", "Clock"), ("The app Google Chrome", "Google Chrome"),
                              ("T3 Code (Nightly)", "T3 Code (Nightly)"), (longName, longName)] {
            try check(try await index.resolve(query)?.bundleID == identities[bundle(name)], "Exact lookup \(query)")
        }
        let longPrefix = String(referenceKey(longName).prefix(36))
        let cases: [(String, String?)] = [
            ("T3 Code", "T3 Code (Nightly)"), ("te tres code", "T3 Code (Nightly)"),
            ("Chrome", "Google Chrome"), ("VS Code", "Visual Studio Code"), ("Code", "Visual Studio Code"),
            ("Configuración", "System Settings"), ("the app Studio Code", "Visual Studio Code"),
            ("Code Nightly", "T3 Code (Nightly)"), ("Clo", nil), ("Cloc", "Clock"), (longPrefix, longName),
            (longPrefix + "xyz", nil), ("Visual Code", nil), ("Notes", nil), ("Note", nil),
            ("Passwords", nil), ("Passw", nil)
        ]
        for (query, expected) in cases {
            let actual = try await index.resolveFlexible(query)
            try check(actual?.url.deletingPathExtension().lastPathComponent == expected, "Flexible lookup \(query)")
        }
        try check(try await index.resolve("Passwords") == nil, "Forbidden exact match")
        try await benchmarkResolution(index, byName: byName, identities: identities)

        // Change only the identity inside an indexed bundle so the root timestamp stays unchanged.
        try writePlist(["CFBundlePackageType": "APPL", "CFBundleIdentifier": "com.example.replacement"],
                       to: bundle("Visual Studio Code").appendingPathComponent("Contents/Info.plist"))
        try check(try await index.resolveFlexible("Studio Code") == nil, "Stale token match after ID change")
        try check(try await index.resolve("Visual Studio Code") == nil, "Stale exact match after ID change")
        try files.removeItem(at: bundle("T3 Code (Nightly)"))
        try check(try await index.resolveFlexible("Code Nightly") == nil, "Removed app still matched")
        try check(try await index.resolve("T3 Code (Nightly)") == nil, "Removed exact match")
    }

    // Reference the previous fallback for queries that miss exact and alias resolution.
    // Rebuild the app set, tokenize filenames and recheck candidate identities on every lookup.
    private static func scan(_ query: String, byName: [String: Set<URL>], identities: [URL: String]) -> URL? {
        func current(_ url: URL) -> Bool {
            guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = info["CFBundleIdentifier"] as? String else { return false }
            return id == identities[url]
        }
        func tokens(_ text: String) -> [String] {
            text.folding(options: folding, locale: posix)
                .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        }
        let key = referenceKey(query)
        var parenMatches = Set<URL>()
        for (name, apps) in byName {
            if let open = name.firstIndex(of: "("), name.hasSuffix(")"), name[..<open] == key {
                parenMatches.formUnion(apps.filter(current))
            }
        }
        if parenMatches.count == 1 { return parenMatches.first }
        let needle = tokens(query)
        let apps = byName.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
        var tokenMatches = Set<URL>()
        var prefixMatches = Set<URL>()
        for app in apps {
            let name = app.deletingPathExtension().lastPathComponent
            let words = tokens(name)
            if words.count >= needle.count && (0...(words.count - needle.count)).contains(where: {
                Array(words[$0..<($0 + needle.count)]) == needle
            }) {
                if current(app) { tokenMatches.insert(app) }
            } else if key.count >= 4 && referenceKey(name).hasPrefix(key) && current(app) {
                prefixMatches.insert(app)
            }
        }
        if tokenMatches.count == 1 { return tokenMatches.first }
        return tokenMatches.isEmpty && prefixMatches.count == 1 ? prefixMatches.first : nil
    }

    private static func benchmarkResolution(
        _ index: InstalledApplicationIndex, byName: [String: Set<URL>], identities: [URL: String]
    ) async throws {
        let queries = ["Studio Code", "Cloc", "Notes", "Code Nightly", "No Such App"]
        var reference: [String?] = []
        var indexed: [String?] = []
        let before = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations {
            let app = scan(queries[i % queries.count], byName: byName, identities: identities)
            reference.append(app.flatMap { identities[$0] })
        }
        let scanTime = microsecondsPerIteration(since: before)
        let after = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations {
            indexed.append(try await index.resolveFlexible(queries[i % queries.count])?.bundleID)
        }
        let indexedTime = microsecondsPerIteration(since: after)
        try check(indexed == reference, "Indexed results differ from the linear scan")
        print(String(format: "resolveFlexible (120 apps, %d lookups), µs/lookup: scan %.2f, indexed %.2f",
                     iterations, scanTime, indexedTime))
    }

    // MARK: - Accessibility

    public static func testBatchedAXAttributes() throws {
        try check(AccessibilityService.axMessagingTimeoutSeconds == 0.18, "AX timeout changed")
        var point = CGPoint(x: -25, y: 80)
        var size = CGSize(width: 320, height: 45)
        var origin = CGPoint.zero
        var zero = CGSize.zero
        var negative = CGSize(width: -1, height: 45)
        var invalidPoint = CGPoint(x: CGFloat.nan, y: 42)
        var invalidSize = CGSize(width: 100, height: CGFloat.infinity)
        var error = AXError.attributeUnsupported
        guard let position = AXValueCreate(.cgPoint, &point),
              let dimensions = AXValueCreate(.cgSize, &size),
              let originValue = AXValueCreate(.cgPoint, &origin),
              let zeroSize = AXValueCreate(.cgSize, &zero),
              let negativeSize = AXValueCreate(.cgSize, &negative),
              let badPosition = AXValueCreate(.cgPoint, &invalidPoint),
              let badSize = AXValueCreate(.cgSize, &invalidSize),
              let unsupported = AXValueCreate(.axError, &error) else {
            throw Failure("Could not prepare AX values")
        }
        var slots: [AnyObject?] = [
            "AXTextField" as NSString, "AXSearchField" as NSString, " Query " as NSString,
            " Search " as NSString, " One\nTwo " as NSString, position, dimensions
        ]
        let normal = AccessibilityService.decodeBatchedElementAttributes(rawValues: slots)
        try check(normal.role == "AXTextField" && normal.subrole == "AXSearchField" && !normal.isSecure,
                  "AX role or subrole lost")
        try check(normal.title == "Query" && normal.description == "Search" && normal.shortValue == "One Two",
                  "AX string fields or trimming changed")
        try check(normal.frameSummary == "@(-25,80 320x45pt)", "Incorrect AX frame")

        slots[5] = originValue
        slots[4] = NSNumber(value: 42)
        let numeric = AccessibilityService.decodeBatchedElementAttributes(rawValues: slots, roleOverride: "AXSlider")
        try check(numeric.role == "AXSlider" && numeric.shortValue == "42" && numeric.frameSummary == "@(0,0 320x45pt)",
                  "AX role override, number or zero origin lost")
        let invalidFrames: [(AnyObject?, AnyObject?)] = [
            (position, zeroSize), (position, negativeSize), (badPosition, dimensions), (position, badSize),
            (dimensions, position), (nil, dimensions), (position, kCFNull), (unsupported, dimensions),
            (position, unsupported), ("bad" as NSString, dimensions)
        ]
        for (p, s) in invalidFrames {
            slots[5] = p
            slots[6] = s
            let decoded = AccessibilityService.decodeBatchedElementAttributes(rawValues: slots)
            try check(decoded.frameSummary == nil, "Invalid AX frame accepted")
        }
        for placeholder: AnyObject? in [nil, kCFNull, unsupported] {
            let empty = AccessibilityService.decodeBatchedElementAttributes(rawValues: Array(repeating: placeholder, count: 7))
            try check(empty.role == "" && empty.subrole == "" && empty.title == "" && empty.description == ""
                      && empty.shortValue == "" && empty.frameSummary == nil, "AX placeholder decoded as content")
        }
        let partial = AccessibilityService.decodeBatchedElementAttributes(
            rawValues: ["AXButton" as NSString, unsupported, kCFNull, "Close" as NSString, unsupported, position, dimensions]
        )
        try check(partial.title == "" && partial.description == "Close" && partial.shortValue == ""
                  && partial.frameSummary == normal.frameSummary, "AX error slots shifted subsequent fields")

        for secureSlot in [0, 1] {
            var secure: [AnyObject?] = ["AXTextField" as NSString, "AXSearchField" as NSString, nil, nil,
                                        "never return" as NSString, position, dimensions]
            secure[secureSlot] = kAXSecureTextFieldSubrole as NSString
            for role: String? in [nil, "AXTextField"] {
                let decoded = AccessibilityService.decodeBatchedElementAttributes(rawValues: secure, roleOverride: role)
                try check(decoded.isSecure && decoded.shortValue == "", "Secure AX field exposed its value")
            }
        }
    }

    public static func testSnapshotCache() throws {
        let cache = FrontmostSnapshotCache()
        let snapshot = ActiveAppSnapshot(appName: "Editor", bundleID: "example.editor", pid: 42,
                                         windowTitle: "Document", axSummary: "Private text")
        func key(pid: pid_t = 42, bundle: String = "example.editor", window: CGWindowID? = 7,
                 secure: Bool = false, elements: Int = 45, depth: Int = 5, focus: UInt64 = 1) -> FrontmostSnapshotCache.Key {
            .init(pid: pid, bundleID: bundle, windowNumber: window, secureEventInput: secure,
                  maxElements: elements, maxDepth: depth, focusGeneration: focus)
        }
        let original = key()
        cache.store(snapshot, key: original, sensitiveReason: nil, nowMs: 100)
        try check(cache.lookup(key: original, sensitiveReason: nil, nowMs: 159) == snapshot, "Early snapshot expiry")
        try check(cache.lookup(key: original, sensitiveReason: nil, nowMs: 160) == nil, "Snapshot exceeded 60 ms TTL")
        for changed in [key(pid: 43), key(bundle: "example.other"), key(window: 8), key(window: nil),
                        key(secure: true), key(elements: 10), key(depth: 2), key(focus: 2)] {
            cache.store(snapshot, key: original, sensitiveReason: nil, nowMs: 200)
            try check(cache.lookup(key: changed, sensitiveReason: nil, nowMs: 201) == nil, "Snapshot reused across focus or bounds change")
        }
        let reasons: [SensitiveCaptureReason] = [
            .secureEventInputActive, .secureTextFieldFocused, .forbiddenApplication(bundleID: "com.apple.Passwords")
        ]
        for reason in reasons {
            cache.store(snapshot, key: original, sensitiveReason: nil, nowMs: 300)
            try check(cache.lookup(key: original, sensitiveReason: reason, nowMs: 301) == nil, "Sensitive cache hit")
            try check(cache.lookup(key: original, sensitiveReason: nil, nowMs: 302) == nil,
                      "A privacy block left the previous snapshot available")
            cache.store(snapshot, key: original, sensitiveReason: reason, nowMs: 302)
            try check(cache.lookup(key: original, sensitiveReason: nil, nowMs: 303) == nil, "Sensitive snapshot cached")
        }
        cache.store(snapshot, key: key(secure: true), sensitiveReason: nil, nowMs: 400)
        try check(cache.lookup(key: key(secure: true), sensitiveReason: nil, nowMs: 401) == nil,
                  "Secure event input bypassed cache guard")
        let forbidden = key(bundle: "com.apple.Passwords")
        let blocked = ActiveAppSnapshot(appName: "Passwords", bundleID: "com.apple.Passwords", pid: 42,
                                        windowTitle: "Secrets", axSummary: "Never cache")
        cache.store(blocked, key: forbidden, sensitiveReason: nil, nowMs: 410)
        try check(cache.lookup(key: forbidden, sensitiveReason: nil, nowMs: 411) == nil,
                  "Forbidden bundle ID bypassed cache guard")

        let shared = AccessibilityService.snapshotCache
        shared.store(snapshot, key: original, sensitiveReason: nil, nowMs: 500)
        try check(shared.lookup(key: original, sensitiveReason: nil, nowMs: 501) == snapshot, "Missing shared snapshot")
        AccessibilityService.invalidateCaches()
        try check(shared.lookup(key: original, sensitiveReason: nil, nowMs: 502) == nil, "Shared snapshot survived invalidation")
    }

    public static func testWindowListCache() throws {
        AccessibilityService.invalidateCaches()
        defer { AccessibilityService.invalidateCaches() }
        let before = AccessibilityService.windowListRefreshCount
        _ = AccessibilityService.cachedOnScreenWindowList()
        _ = AccessibilityService.cachedOnScreenWindowList()
        try check(AccessibilityService.windowListRefreshCount == before + 1, "Window list calls did not coalesce")
        _ = AccessibilityService.cachedOnScreenWindowList(forceRefresh: true)
        try check(AccessibilityService.windowListRefreshCount == before + 2, "Window list force refresh skipped")
        AccessibilityService.invalidateCaches()
        let invalidated = AccessibilityService.windowListRefreshCount
        _ = AccessibilityService.cachedOnScreenWindowList()
        try check(AccessibilityService.windowListRefreshCount == invalidated + 1, "Window list survived invalidation")

        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations {
            _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        }
        let uncached = microsecondsPerIteration(since: start)
        let entries = AccessibilityService.cachedOnScreenWindowList(forceRefresh: true)
        let warmed = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations {
            _ = AccessibilityService.cachedOnScreenWindowList()
        }
        let cached = microsecondsPerIteration(since: warmed)
        print(String(format: "Window list (%d lookups, %d visible entries), µs/lookup: CGWindowListCopyWindowInfo %.2f, cached %.2f",
                     iterations, entries.count, uncached, cached))
    }
}
