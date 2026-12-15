import Foundation
import CloudglideCore
import CloudglideProviders
import SQLite3

public enum CoreLatencyOptimizationTests {
    public static func runAll() async throws {
        try testStreaming()
        try await testMemory()
        try testIntents()
        try await testTurns()
    }
}

extension CoreLatencyOptimizationTests {
    private static func testStreaming() throws {
        try checkStreamingParity()
        try checkStreamingBoundaries()
        try checkStreamingLatency()
    }

    private static func deltas(_ text: String, width: Int) -> [String] {
        let characters = Array(text)
        return stride(from: 0, to: characters.count, by: width).map {
            String(characters[$0..<min($0 + width, characters.count)])
        }
    }

    // Both parsers assign fresh UUIDs. Compare all of the model-supplied fields.
    private static func payload(_ value: some Encodable) throws -> NSDictionary {
        let data = try JSONEncoder().encode(value)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TestFailure(message: "Expected a decision object")
        }
        object.removeValue(forKey: "id")
        return object as NSDictionary
    }

    private static func checkStreamingParity() throws {
        let fenced = #"""
        Here is the result.
        ```json
        {
          "spokenReply": "Ignore \"actions\":[{\"kind\":\"wait\"}], \"statusLabel\":\"fake\" and }] {",
          "done": false,
          "taskTitle": "Some {braces}",
          "needsVerification": true,
          "memoryUpdates": [{"key":"actions","value":"[not an action]"}],
          "extra": [{"actions":[{"kind":"click"}],"annotations":[{"kind":"arrow"}],"statusLabel":"fake"}],
          "statusLabel": "  Drawing \"雪\" \\ \u2603\n",
          "annotations": [
            {"kind":"freehand","strokes":[[[1,2],[3,4]],[[5,6],[7,8]]],"label":"a ] } \" b"},
            {"kind":"targetRing","point":{"x":11,"y":22}}
          ],
          "actions": [
            {"kind":"drawPath","strokes":[[{"x":100,"y":200},{"x":200,"y":300}],[[8,9],[6,7]]]},
            {"kind":"drag","toX":42,"toY":64,"filePaths":["~/a{1}.pdf","/tmp/b\\c.txt"]},
            {"kind":"typeText","text":"👋 \"annotations\": [{\"kind\":\"arrow\"}] \\"}
          ]
        }
        ```
        """#
        let cases = [
            (fenced, ["label", "annotation0", "annotation1", "action0", "action1", "action2"]),
            (#"{"actions":null,"annotations":null,"statusLabel":null}"#, []),
            (#"{"status\u004cabel":"Hi","act\u0069ons":[{"kind":"wait"}]}"#, ["label", "action0"]),
            (#"{"annotations":[],"statusLabel":" \t ","actions":[]}"#, []),
            (#"{"actions":[{"kind":"wait"}],"statusLabel":" Ready ","annotations":[]}"#, ["action0", "label"])
        ]
        for (raw, expectedOrder) in cases {
            let decision = try DecisionPrompt.parseDecision(from: raw)
            let actions = try decision.actions.map(payload)
            let annotations = try decision.annotations.map(payload)
            for width in [1, 3, 8, 32, raw.count] {
                var parser = StreamingDecisionParser()
                let chunks = deltas(raw, width: width).flatMap { parser.feed($0) }
                var order: [String] = []
                for chunk in chunks {
                    switch chunk {
                    case .action(let value, let index):
                        try expect(actions.indices.contains(index), "Unexpected action index \(index)")
                        try expectEqual(try payload(value), actions[index])
                        order.append("action\(index)")
                    case .annotation(let value, let index):
                        try expect(annotations.indices.contains(index), "Unexpected annotation index \(index)")
                        try expectEqual(try payload(value), annotations[index])
                        order.append("annotation\(index)")
                    case .statusLabel(let label):
                        try expectEqual(label, decision.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines))
                        order.append("label")
                    }
                }
                try expectEqual(order, expectedOrder, "Chunk width \(width)")
            }
        }
    }

    private static func checkStreamingBoundaries() throws {
        var parser = StreamingDecisionParser()
        let steps: [(String, [String])] = [
            (#"{"actions":[{"kind":"unknown"},{"kind":"drag","filePaths":["/a",7]}"#, []),
            (#",{"kind":"click","reason":"}]" "#, []),
            ("}", ["action2"]),
            (#"],"annotations":[{},{"kind":"arrow","point":{"x":1,"y":2}"#, []),
            ("}", ["annotation1"]),
            (#"],"statusLabel":"  Say \"ok\" \\"#, []),
            ("\"", [#"Say "ok" \"#]),
            ("", []),
            (#","done":true}"#, []),
            (#"{"actions":[{"kind":"click"}],"statusLabel":"again"}"#, [])
        ]
        for (delta, expected) in steps {
            let actual = parser.feed(delta).map { chunk in
                switch chunk {
                case .action(_, let index): "action\(index)"
                case .annotation(_, let index): "annotation\(index)"
                case .statusLabel(let label): label
                }
            }
            try expectEqual(actual, expected, "After feeding \(delta)")
        }
    }

    private static func checkStreamingLatency() throws {
        let strokes = (0..<25).map { row in
            let points = (0..<27).map { column in
                #"{"x":\#(100 + column * 10),"y":\#(100 + row * 24 + column % 5)}"#
            }
            return "[" + points.joined(separator: ",") + "]"
        }
        let raw = """
        {"actions":[{"kind":"drawPath","strokes":[\(strokes.joined(separator: ","))],"reason":"Draw the rows"}],
         "annotations":[{"kind":"targetRing","point":{"x":100,"y":100}}],"statusLabel":"Drawing rows",
         "spokenReply":"","memoryUpdates":[],"needsVerification":true,"done":false}
        """
        try expect(raw.utf8.count >= 12 * 1024)
        let input = deltas(raw, width: 8)
        let clock = ContinuousClock()
        var best = Duration.seconds(1)
        for _ in 0..<3 {
            var parser = StreamingDecisionParser()
            var count = 0
            let elapsed = clock.measure {
                for delta in input { count += parser.feed(delta).count }
            }
            try expectEqual(count, 3, "Large drawing must emit all three chunks")
            best = min(best, elapsed)
        }
        #if DEBUG
        let budget = Duration.milliseconds(25)
        #else
        let budget = Duration.milliseconds(5)
        #endif
        try expect(best < budget, "Streaming \(raw.utf8.count) bytes took \(best), budget \(budget)")

        // Prose containing braces before the JSON root must not prematurely terminate streaming.
        var proseParser = StreamingDecisionParser()
        let proseInput = "Opening {Settings} now:\n```json\n{\"statusLabel\":\"Clicking\",\"actions\":[{\"kind\":\"click\",\"x\":42,\"y\":84}]}\n```"
        var proseChunks: [StreamingDecisionChunk] = []
        for delta in deltas(proseInput, width: 7) {
            proseChunks.append(contentsOf: proseParser.feed(delta))
        }
        try expectEqual(proseChunks.count, 2, "Streaming parser must recover after prose braces before JSON root")
    }
}

extension CoreLatencyOptimizationTests {
    private static func testMemory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cg-memory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("store.sqlite3").path
        let secrets = [
            ("sk-" + String(repeating: "a", count: 20), "API key pattern (sk-...)"),
            ("ghp_" + String(repeating: "b", count: 20), "GitHub token pattern"),
            ("AIza" + String(repeating: "c", count: 30), "Google API key pattern"),
            ("-----BEGIN RSA PRIVATE KEY-----", "Private key block")
        ]
        for (sample, label) in secrets {
            try expectEqual(MemoryStore.containsLikelySecret("🔑 token \(sample) here"), label)
        }
        try expectEqual(MemoryStore.containsLikelySecret("Please show yesterday's meeting notes"), nil)
        try expectEqual(MemoryStore.containsLikelySecret("sk-" + String(repeating: "a", count: 19)), nil)

        let taskID: Int64
        let preferenceID: String
        do {
            let store = try MemoryStore(databasePath: path)
            for (name, expected) in [
                ("busy_timeout", "2000"), ("journal_mode", "wal"), ("synchronous", "1"),
                ("temp_store", "2"), ("cache_size", "-4000"), ("mmap_size", "16777216"), ("foreign_keys", "1")
            ] {
                try expectEqual(try await store.pragmaValue(name), expected, name)
            }
            do {
                _ = try await store.pragmaValue("foreign_keys = OFF")
                throw TestFailure(message: "A PRAGMA assignment must be rejected")
            } catch MemoryError.sqlError {}
            try expectEqual(try await store.pragmaValue("foreign_keys"), "1")

            let task = try await store.createTask(title: "Invoices", summary: "Pending")
            taskID = task.id
            try await store.updateTask(id: taskID, state: "paused")
            try await store.updateTask(id: taskID, summary: "In progress")
            let updated = try await store.getTask(id: taskID)
            try expectEqual(updated?.title, task.title)
            try expectEqual(updated?.state, "paused")
            try expectEqual(updated?.lastSummary, "In progress")
            try expectEqual(store.notesRevision, 0)
            try expectEqual(store.historyRevision, 0)
            do {
                try await store.upsertNote(scope: .global, key: "secret", content: secrets[0].0)
                throw TestFailure(message: "Secret note accepted")
            } catch MemoryError.secretRejected {}
            try expectEqual(store.notesRevision, 0)
            try await store.appendHistory(taskID: taskID, role: "user", text: secrets[1].0)
            try expectEqual(store.historyRevision, 1)
            try expectEqual(store.notesRevision, 0)

            let prior = try await store.createTask(title: "Earlier task")
            preferenceID = try await store.upsertNote(scope: .preference, key: "style", content: "Brief").id
            let original = try await store.upsertNote(scope: .global, key: "editor", content: "OldEditor")
            let replacement = try await store.upsertNote(scope: .global, key: "editor", content: "NewEditor")
            try expectEqual(original.id, replacement.id)
            try await store.upsertNote(scope: .task(taskID), key: "month", content: "April invoices")
            try await store.upsertNote(scope: .task(prior.id), key: "month", content: "March invoices")
            try expectEqual(store.notesRevision, 5)
            try expectEqual(store.historyRevision, 1)
        }

        let reopened = try MemoryStore(databasePath: path)
        try expectEqual(try await reopened.recentHistory(taskID: taskID).first?.text, "[redacted sensitive content]")
        try expect(try await reopened.searchNotes(query: "OldEditor").isEmpty)
        try expectEqual(try await reopened.renderContextBlock(forTaskID: taskID, queryHint: "invoices"), """
            [User Preferences]
            - style: Brief
            [Persistent Memory]
            - editor: NewEditor
            [Current Task Notes & Progress]
            - month: April invoices
            [Related Prior Notes]
            - (task) month: March invoices
            """)
        let revision = reopened.notesRevision
        try await reopened.forgetNote(id: preferenceID)
        try expectEqual(reopened.notesRevision, revision + 1)
        try expect(try await reopened.searchNotes(query: "Brief").isEmpty)
        try await reopened.upsertNote(scope: .global, key: "backup", content: "NewEditor")

        // Fail the second DELETE in clearScope after its FTS rows have been removed.
        func executeSQL(_ sql: String) throws {
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            try expectEqual(sqlite3_open(path, &handle), SQLITE_OK)
            try expectEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        try executeSQL("""
            CREATE TRIGGER prevent_clear BEFORE DELETE ON note_files
            BEGIN SELECT RAISE(ABORT, 'forced clear failure'); END;
            """)
        do {
            try await reopened.clearScope(.global)
            throw TestFailure(message: "Expected clearScope to fail")
        } catch MemoryError.sqlError(let message) {
            try expect(message.contains("forced clear failure"), message)
        }
        try expectEqual(reopened.notesRevision, revision + 2)
        try expectEqual(try await reopened.searchNotes(query: "NewEditor").count, 2)
        try executeSQL("DROP TRIGGER prevent_clear;")
        try await reopened.clearScope(.global)
        try expectEqual(reopened.notesRevision, revision + 3)
        try expect(try await reopened.listNotes(scope: .global).isEmpty)
        try expect(try await reopened.searchNotes(query: "NewEditor").isEmpty)
        try expectEqual(try await reopened.searchNotes(query: "invoices").count, 2)
        try await reopened.forgetNote(scope: .task(taskID), key: "month")
        try expectEqual(reopened.notesRevision, revision + 4)
        try expectEqual(try await reopened.searchNotes(query: "invoices").map(\.content), ["March invoices"])

        for scope in [MemoryScope.preference, .global, .task(taskID)] {
            for index in 0..<14 {
                try await reopened.upsertNote(scope: scope, key: "item-\(index)", content: "Repeated")
            }
        }
        let capped = try await reopened.renderContextBlock(forTaskID: taskID, queryHint: "Repeated")
        try expectEqual(capped.split(separator: "\n").filter { $0.hasPrefix("- ") }.count, 36)
        try expect(!capped.contains("[Related Prior Notes]"))
    }
}

extension CoreLatencyOptimizationTests {
    private static func testIntents() throws {
        let predictor = SpeculativeIntentPredictor()
        for app in ["Ghostty", "Terminal", "iTerm", "Cursor", "Visual Studio Code", "Xcode", "Antigravity",
                    "Arc", "Safari", "Google Chrome", "Finder", "Notes", "Mail", "Slack", "Discord",
                    "ChatGPT", "Claude", "Figma", "Spotify"] {
            let prediction = predictor.predict("Open \(app)")
            try expectEqual(prediction?.target, .application(name: app), app)
            try expectEqual(prediction?.targetMayGrow, false, app)
            try expectEqual(prediction?.confidence, 0.62, app)
        }
        for (alias, app) in [
            ("ghosty", "Ghostty"), ("consola", "Terminal"), ("iterm2", "iTerm"), ("i term", "iTerm"),
            ("iterm 2", "iTerm"), ("vs code", "Visual Studio Code"), ("vscode", "Visual Studio Code"),
            ("anti gravity", "Antigravity"), ("arc browser", "Arc"), ("chat gpt", "ChatGPT"),
            ("claude desktop", "Claude"), ("Chrome", "Google Chrome")
        ] {
            try expectEqual(predictor.predict("Abre \(alias)")?.target, .application(name: app), alias)
        }
        for (name, host) in [
            ("GitHub", "github.com"), ("Linear", "linear.app"), ("Notion", "www.notion.so"),
            ("YouTube", "www.youtube.com"), ("YouTube Studio", "studio.youtube.com"),
            ("YouTube Music", "music.youtube.com"), ("Gmail", "mail.google.com"),
            ("Google Drive", "drive.google.com"), ("Google Docs", "docs.google.com"),
            ("Google Calendar", "calendar.google.com"), ("Google", "www.google.com")
        ] {
            let prediction = predictor.predict("Abre \(name)")
            try expectEqual(prediction?.target, .website(name: name, host: host), name)
            try expectEqual(prediction?.targetMayGrow, name == "YouTube" || name == "Google", name)
        }
        for command in ["No abras Spotify", "Don't open Figma", "¿Qué es YouTube?", "What is Linear?",
                        "When ready open Finder", "Luego abre Chrome", "Open Arc, never mind", "Abre Notion, olvídalo"] {
            try expectEqual(predictor.predict(command), nil, command)
        }
        try expectEqual(predictor.predict("Abre Safari, no, mejor abre Slack")?.target.key, "app:slack")
        try expectEqual(predictor.predict("Open Claude, actually open Arc instead")?.target.key, "app:arc")
        try expectEqual(predictor.predict("Open Slack and Safari")?.target.key, "app:slack")
        try expectEqual(predictor.predict("Open Notion and GitHub")?.target.key, "web:www.notion.so")
        try expectEqual(predictor.predict("Open Arc and VS Code")?.target.key, "app:visual studio code")
        try expectEqual(predictor.predict("Search for Google Chrome")?.target, .webSearch)
        let custom = SpeculativeIntentPredictor(sites: [
            .init(name: "Alias", host: "one.org", aliases: ["one", "one more"])
        ], apps: [.init(name: "Test", aliases: []), .init(name: "Test Pro", aliases: [])])
        try expectEqual(custom.predict("Open one")?.targetMayGrow, false)
        try expectEqual(custom.predict("Open Test")?.targetMayGrow, true)

        for (source, folded) in [
            (" --Open__VS.Code!  ", "open vs code"), ("  ?! ", ""), ("¡ÁBREME Café 42!", "abreme cafe 42"),
            ("Mu\u{301}sica / 東京 🏁 ٣", "musica 東京 ٣")
        ] {
            try expectEqual(DesktopRequest.fold(source), folded)
            try expectEqual(DesktopRequest.tokens(source), folded.split(separator: " ").map(String.init))
        }
        try expectEqual(DesktopRequest.parse("type \u{301}test"), .typeText("test"))
        try expectEqual(DesktopRequest.parse("escribe \u{301}"), nil)
        try expectEqual(DesktopRequest.parse("type \u{301}abcdefghij"), .typeText("\u{301}abcdefghij"))
        try expectEqual(LocalIntent.parse("Open \u{301}Notes"), .launch("Notes"))
        try expectEqual(LocalIntent.parse("Abre el \u{301}"), nil)
        try expectEqual(LocalIntent.parse("Open Cafe\u{301}"), .launch("Café"))
        try expectEqual(LocalIntent.parse("Where is my cursor?"), .locatePointer)
        try expectEqual(LocalIntent.parse("Comprueba los permisos"), .inspectDesktop)
        try expectEqual(LocalIntent.parse("¡Ábreme Spotify!"), .launch("Spotify"))
        let play = "Pon jazz en YouTube"
        try expectEqual(LocalIntent.parse(play), .youtube("jazz"))
        try expect(LocalIntent.parse(play)?.requiresVisualContinuation(for: play) == true)
        let find = "Busca R&B en YouTube"
        try expectEqual(LocalIntent.parse(find), .youtube("R&B"))
        try expect(LocalIntent.parse(find)?.requiresVisualContinuation(for: find) == false)
        try expectEqual(LocalIntent.youtubeURL(query: "a+b & c").absoluteString, "https://www.youtube.com/results?search_query=a%2Bb%20%26%20c")
        for command in ["Abre YouTube Studio", "Open /tmp/test", "Open Notes && echo", "No abras Safari"] {
            try expectEqual(LocalIntent.parse(command), nil, command)
        }
        try expectEqual(DesktopRequest.parse("pulsa el botón 7"), .click(target: "7", hint: .button))
        try expectEqual(DesktopRequest.parse("escribe Hola mundo"), .typeText("Hola mundo"))
        try expectEqual(DesktopRequest.parse("select all"), .shortcut(.selectAll))
        for command in ["no pulses el botón 7", "escribe Hola y envíalo", "click Save and delete it", "type X; open Mail"] {
            try expectEqual(DesktopRequest.parse(command), nil, command)
        }
    }
}

extension CoreLatencyOptimizationTests {
    private static func testTurns() async throws {
        try await checkConcurrentSetup()
        try await checkTurnCache()
        try await checkVerification()
        try await checkMetricWindows()
    }

    // Hold the first frame until both memory reads finish. The test holds the
    // SQLite writer until both screen requests start, so neither serial order works.
    private actor SetupScreen: ScreenCaptureProvider {
        let store: MemoryStore
        private var capturing = false
        private var topology = false
        var started: Bool { capturing && topology }

        init(store: MemoryStore) { self.store = store }

        func latestFrame() async throws -> ScreenFrame {
            capturing = true
            let deadline = ContinuousClock.now + .seconds(1)
            while ContinuousClock.now < deadline {
                let reads = await store.readCounts()
                if reads == (1, 1) { return makeFrame() }
                try await Task.sleep(for: .milliseconds(1))
            }
            throw ScriptedTestError.captureUnavailable("Memory did not load during capture")
        }

        func captureFreshFrame() throws -> ScreenFrame {
            throw ScriptedTestError.captureUnavailable("Unexpected fresh frame")
        }

        func currentDisplayTopology() -> [DisplayDescriptor] {
            topology = true
            return [makeDisplay()]
        }
    }

    private static func checkConcurrentSetup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cg-setup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MemoryStore(databasePath: directory.appendingPathComponent("setup.sqlite3").path)
        let screen = SetupScreen(store: store)
        let engine = TurnEngine(
            provider: ScriptedModelProvider(decisions: [ModelDecision(spokenReply: "", done: true)]),
            screen: screen, desktop: FakeDesktopExecutor(), memory: store
        )
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        try expectEqual(sqlite3_open(store.databasePath, &writer), SQLITE_OK)
        try expectEqual(sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let turn = Task { await engine.submitInstruction("Resume the draft") }
        let deadline = ContinuousClock.now + .seconds(1)
        while !(await screen.started), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let startedWhileLocked = await screen.started
        try expectEqual(sqlite3_exec(writer, "COMMIT", nil, nil, nil), SQLITE_OK)
        let result = await turn.value
        try expect(startedWhileLocked, "Frame and topology requests waited for SQLite")
        try expect(result.succeeded, result.finalReply)
        try expectEqual(store.historyRevision, 1)
    }

    private actor ContextLog {
        private(set) var steps: [TurnContext] = []
        func append(_ step: TurnContext) { steps.append(step) }
    }

    private static func checkTurnCache() async throws {
        let store = try MemoryStore(databasePath: ":memory:")
        let external = try await store.upsertNote(scope: .global, key: "old", content: "Remove this")
        let log = ContextLog()
        let mark = DesktopAction(kind: .annotate, annotation: ScreenAnnotation(kind: .targetRing, point: Point2D(x: 1, y: 2)))
        let clear = DesktopAction(kind: .clearAnnotations)
        let update = MemoryUpdate(scope: "task", key: "new", value: "Keep this")
        let provider = ScriptedModelProvider(decisions: [
            ModelDecision(spokenReply: "", actions: [mark]),
            ModelDecision(spokenReply: "", actions: [clear], memoryUpdates: [update]),
            ModelDecision(spokenReply: "", actions: [mark]),
            ModelDecision(spokenReply: "Recorded", actions: [clear]),
            ModelDecision(spokenReply: "", actions: [mark]),
            ModelDecision(spokenReply: "", done: true)
        ]) { context in
            await log.append(context)
            if context.stepIndex == 2 { try? await store.forgetNote(id: external.id) }
            if context.stepIndex == 4 {
                try? await store.appendHistory(taskID: context.taskID, role: "user", text: "External")
            }
        }
        let screen = ScriptedScreenCapture(latestFrames: [.success(makeFrame())], freshFrames: [.success(makeFrame(seq: 2))])
        let engine = TurnEngine(provider: provider, screen: screen, desktop: FakeDesktopExecutor(), memory: store)
        let result = await engine.submitInstruction("Review")
        try expect(result.succeeded, result.finalReply)
        let steps = await log.steps
        try expectEqual(steps.count, 6)
        try expectEqual(steps.map { $0.memoryContext.contains("Remove this") }, [true, true, true, false, false, false])
        try expectEqual(steps.map { $0.memoryContext.contains("Keep this") }, [false, false, true, true, true, true])
        try expectEqual(steps.map { $0.recentHistory.count }, [1, 1, 1, 1, 2, 3])
        try expectEqual(steps.last?.recentHistory.map(\.text), ["Review", "Recorded", "External"])
        let reads = await store.readCounts()
        try expectEqual(reads.context, 3)
        try expectEqual(reads.history, 3)
        try expectEqual(await screen.latestFrameCalls, 1)
        try expectEqual(await screen.freshFrameCalls, 5)
    }

    private static func checkVerification() async throws {
        let annotate = DesktopAction(kind: .annotate, annotation: ScreenAnnotation(kind: .targetRing, point: Point2D(x: 2, y: 3)))
        let cases: [([DesktopAction], Int, Int)] = [
            ([annotate, DesktopAction(kind: .clearAnnotations), DesktopAction(kind: .systemNotify, text: "Ready")], 0, 0),
            ([DesktopAction(kind: .wait, durationMs: 20)], 1, 1),
            ([DesktopAction(kind: .move, x: 15, y: 10)], 3, 1)
        ]
        for (actions, captures, verifications) in cases {
            let screen = ScriptedScreenCapture(latestFrames: [.success(makeFrame())], freshFrames: [.success(makeFrame(seq: 2))])
            let desktop = FakeDesktopExecutor(actionDelayNs: actions.first?.kind == .wait ? 20_000_000 : 0)
            let engine = TurnEngine(
                provider: ScriptedModelProvider(decisions: [ModelDecision(spokenReply: "", actions: actions, done: true)]),
                screen: screen, desktop: desktop, memory: try MemoryStore(databasePath: ":memory:"),
                config: TurnEngineConfig(verificationSettleMs: 1_000)
            )
            let result = await engine.submitInstruction("Show progress")
            try expect(result.succeeded, result.finalReply)
            try expectEqual(result.outcomes.map(\.kind), actions.map(\.kind))
            try expectEqual(await screen.freshFrameCalls, captures)
            let summary = await engine.metricsSnapshot().actionToVerification
            try expectEqual(summary.count, verifications)
            try expect(summary.maxMs < 500, "Unnecessary verification delay for \(actions.map(\.kind))")
        }

        let failedCapture = ScriptedScreenCapture(
            latestFrames: [.success(makeFrame())],
            freshFrames: [.failure(ScriptedTestError.captureUnavailable("After wait"))]
        )
        let wait = DesktopAction(kind: .wait, durationMs: 10)
        let waiting = TurnEngine(
            provider: ScriptedModelProvider(decisions: [ModelDecision(spokenReply: "", actions: [wait], done: true)]),
            screen: failedCapture, desktop: FakeDesktopExecutor(), memory: try MemoryStore(databasePath: ":memory:")
        )
        let failed = await waiting.submitInstruction("Wait")
        try expect(!failed.succeeded && !failed.cancelled)
        try expectEqual(failed.finalReply, "Could not verify the result.")
        try expectEqual(await failedCapture.freshFrameCalls, 1)

        let desktop = FakeDesktopExecutor()
        let screen = ScriptedScreenCapture(latestFrames: [.success(makeFrame())], freshFrames: [.success(makeFrame(seq: 2))])
        let typing = DesktopAction(kind: .typeText, text: "Hello")
        let engine = TurnEngine(
            provider: ScriptedModelProvider(decisions: [ModelDecision(spokenReply: "", actions: [typing], needsVerification: true)]),
            screen: screen, desktop: desktop, memory: try MemoryStore(databasePath: ":memory:"),
            config: TurnEngineConfig(verificationSettleMs: 600)
        )
        let task = Task { await engine.submitInstruction("Type and verify") }
        let deadline = ContinuousClock.now + .seconds(1)
        while await engine.currentState() != .verifying, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try expectEqual(await engine.currentState(), .verifying)
        let start = ContinuousClock.now
        await engine.interrupt(reason: "Stop")
        let cancelled = await task.value
        try expect(start.duration(to: .now) < .milliseconds(100), "Verification sleep did not wake on cancellation")
        try expect(cancelled.cancelled && !cancelled.succeeded)
        try expect(await desktop.releaseCount > 0)
        try expectEqual(await engine.metricsSnapshot().cancelledTurns, 1)
        try expectEqual(await screen.freshFrameCalls, 1)
    }

    private static func checkMetricWindows() async throws {
        try expectEqual(TurnEngine.maxMetricSamples, 256)
        let engine = TurnEngine(
            provider: ScriptedModelProvider(decisions: [
                ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .typeText, text: "ok")], done: true)
            ]),
            screen: FakeScreenCapture(frames: [makeFrame()]), desktop: FakeDesktopExecutor(),
            memory: try MemoryStore(databasePath: ":memory:"), config: TurnEngineConfig(verificationSettleMs: 0)
        )
        for index in 1...320 {
            let result = await engine.submitInstruction("Type ok", voiceToIntentMs: Double(index))
            try expect(result.succeeded, result.finalReply)
            await engine.interrupt(reason: "Sample")
        }
        let snapshot = await engine.metricsSnapshot()
        try expectEqual(snapshot.totalTurns, 320)
        try expectEqual(snapshot.voiceToIntent, LatencySummary.compute(from: (65...320).map(Double.init)))
        try expectEqual(snapshot.intentToFirstAction.count, 256)
        try expectEqual(snapshot.actionToVerification.count, 256)
        try expectEqual(snapshot.cancellation.count, 256)
    }
}
