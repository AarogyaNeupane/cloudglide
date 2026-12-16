import Foundation
import os
import SQLite3

public enum MemoryScope: Codable, Sendable, Equatable {
    case preference
    case global
    case task(Int64)

    public var taskIDValue: Int64 {
        switch self {
        case .preference, .global: return 0
        case .task(let id): return id
        }
    }

    public var kindString: String {
        switch self {
        case .preference: return "preference"
        case .global: return "global"
        case .task: return "task"
        }
    }
}

public struct MemoryRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let scope: MemoryScope
    public let key: String
    public let content: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(id: String, scope: MemoryScope, key: String, content: String, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.scope = scope
        self.key = key
        self.content = content
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct TaskRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: Int64
    public let title: String
    public let state: String // "active", "paused", "interrupted", "completed"
    public let lastSummary: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(id: Int64, title: String, state: String, lastSummary: String, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.title = title
        self.state = state
        self.lastSummary = lastSummary
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum MemoryError: Error, LocalizedError, Sendable {
    case databaseOpenFailed(String)
    case sqlError(String)
    case secretRejected(String)

    public var errorDescription: String? {
        switch self {
        case .databaseOpenFailed(let msg): return "Failed to open memory database: \(msg)"
        case .sqlError(let msg): return "SQLite error: \(msg)"
        case .secretRejected(let msg): return "Memory item rejected by data minimization policy: \(msg)"
        }
    }
}

/// Persistent SQLite3 (WAL + FTS5) continuity store inspired by Skydive's ContextJournal/note_files design:
/// - `task_id = 0` holds general preferences (`preferences/...`) and global notes (`memory/...`)
/// - `task_id > 0` holds per-task progress notes and interruption checkpoints
/// - `history_entries` holds minimal text conversation turns (never raw screenshots or secrets)
/// - Full user transparency: inspect, search, edit, forget individual items, or clear a scope.
public actor MemoryStore {
    // Confine both the connection and its statement cache to the actor. The owner
    // releases them together, including when schema setup fails during init.
    private final class Connection {
        let handle: OpaquePointer
        var statements: [Statement: OpaquePointer] = [:]

        init(_ handle: OpaquePointer) {
            self.handle = handle
        }

        deinit {
            for statement in statements.values {
                sqlite3_finalize(statement)
            }
            sqlite3_close(handle)
        }
    }

    private let connection: Connection
    private var db: OpaquePointer { connection.handle }
    public nonisolated let databasePath: String

    private let revisions = OSAllocatedUnfairLock(initialState: (notes: UInt64(0), history: UInt64(0)))
    public nonisolated var notesRevision: UInt64 { revisions.withLock { $0.notes } }
    public nonisolated var historyRevision: UInt64 { revisions.withLock { $0.history } }

    private var reads = (context: 0, history: 0)
    package func readCounts() -> (context: Int, history: Int) { reads }

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// SQLite interprets a negative cache size as a KiB budget, independent of page size.
    public static func recommendedSQLiteMemoryPragmas(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> (cacheSizeKiB: Int, mmapBytes: Int64) {
        if physicalMemoryBytes >= 24 * 1024 * 1024 * 1024 {
            return (-8_000, 33_554_432)
        }
        return (-4_000, 16_777_216)
    }

    public init(databasePath: String? = nil) throws {
        let resolvedPath: String
        if let databasePath {
            resolvedPath = databasePath
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("Cloudglide", isDirectory: true)
            try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
            resolvedPath = appSupport.appendingPathComponent("memory.sqlite3").path
        }
        self.databasePath = resolvedPath

        if resolvedPath != ":memory:" {
            let parent = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(resolvedPath, &handle, flags, nil) == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw MemoryError.databaseOpenFailed(msg)
        }
        self.connection = Connection(handle)
        try Self.bootstrapSchema(db: handle)
    }

    private static func bootstrapSchema(db: OpaquePointer) throws {
        let memory = recommendedSQLiteMemoryPragmas()
        let sql = """
        PRAGMA busy_timeout = 2000;
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        PRAGMA cache_size = \(memory.cacheSizeKiB);
        PRAGMA mmap_size = \(memory.mmapBytes);
        PRAGMA foreign_keys = ON;

        CREATE TABLE IF NOT EXISTS tasks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            state TEXT NOT NULL,
            last_summary TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS note_files (
            id TEXT PRIMARY KEY NOT NULL,
            task_id INTEGER NOT NULL,
            scope_kind TEXT NOT NULL,
            key_path TEXT NOT NULL,
            content TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            UNIQUE(task_id, scope_kind, key_path)
        );
        CREATE INDEX IF NOT EXISTS idx_note_files_scope ON note_files(task_id, scope_kind, updated_at DESC);

        CREATE TABLE IF NOT EXISTS history_entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            task_id INTEGER NOT NULL,
            role TEXT NOT NULL,
            text TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_history_task ON history_entries(task_id, id DESC);

        CREATE VIRTUAL TABLE IF NOT EXISTS note_search USING fts5(
            record_id UNINDEXED,
            key_path,
            content
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "schema init failed"
            sqlite3_free(errMsg)
            throw MemoryError.sqlError(msg)
        }
    }

    /// Reads a configured SQLite setting without allowing arbitrary PRAGMA commands.
    public func pragmaValue(_ name: String) throws -> String {
        let setting = name.lowercased()
        switch setting {
        case "busy_timeout", "journal_mode", "synchronous", "temp_store", "cache_size", "mmap_size", "foreign_keys":
            break
        default:
            throw MemoryError.sqlError("Unsupported PRAGMA")
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(setting);", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        return try hasRow(stmt) ? columnText(stmt, 0) : ""
    }

    private static let secretRegexes: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: "sk-[A-Za-z0-9_-]{20,}"), "API key pattern (sk-...)"),
        (try! NSRegularExpression(pattern: "(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"), "GitHub token pattern"),
        (try! NSRegularExpression(pattern: "AIza[0-9A-Za-z_-]{30,}"), "Google API key pattern"),
        (try! NSRegularExpression(pattern: "\\bAKIA[0-9A-Z]{16}\\b"), "AWS access key pattern"),
        (try! NSRegularExpression(pattern: "xox[baprs]-[0-9A-Za-z-]{14,}"), "Slack token pattern"),
        (try! NSRegularExpression(pattern: "-----BEGIN [A-Z ]*PRIVATE KEY-----"), "Private key block")
    ]

    /// Data minimization guard: blocks accidental persistence of API keys, tokens, or raw passwords.
    public static func containsLikelySecret(_ text: String) -> String? {
        // Every pattern starts with an ASCII literal. Scan UTF-8 without bridging
        // ordinary messages to NSString, falling back to regexes for noncontiguous storage.
        let possible = text.utf8.withContiguousStorageIfAvailable { bytes in
            guard bytes.count >= 20, let start = bytes.baseAddress else { return false }
            func contains(_ prefix: StaticString) -> Bool {
                memmem(start, bytes.count, prefix.utf8Start, prefix.utf8CodeUnitCount) != nil
            }
            return contains("sk-") || contains("ghp_") || contains("gho_") || contains("ghs_")
                || contains("ghu_") || contains("ghr_") || contains("github_pat_")
                || contains("AIza") || contains("AKIA") || contains("xox") || contains("-----BEGIN ")
        }
        guard possible != false else { return nil }
        let range = NSRange(location: 0, length: text.utf16.count)
        for (regex, label) in secretRegexes {
            if regex.firstMatch(in: text, range: range) != nil {
                return label
            }
        }
        return nil
    }

    // MARK: - Tasks & Continuity

    public func createTask(title: String, state: String = "active", summary: String = "") throws -> TaskRecord {
        let now = Date().timeIntervalSince1970
        try execute(.createTask) { stmt in
            try bindText(stmt, 1, title)
            try bindText(stmt, 2, state)
            try bindText(stmt, 3, summary)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_bind_double(stmt, 5, now)
        }
        let id = sqlite3_last_insert_rowid(db)
        return TaskRecord(
            id: id,
            title: title,
            state: state,
            lastSummary: summary,
            createdAt: Date(timeIntervalSince1970: now),
            updatedAt: Date(timeIntervalSince1970: now)
        )
    }

    public func updateTask(id: Int64, title: String? = nil, state: String? = nil, summary: String? = nil) throws {
        try execute(.updateTask) { stmt in
            try bindText(stmt, 1, title)
            try bindText(stmt, 2, state)
            try bindText(stmt, 3, summary)
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 5, id)
        }
    }

    public func getTask(id: Int64) throws -> TaskRecord? {
        try withStatement(.getTask) { stmt in
            sqlite3_bind_int64(stmt, 1, id)
            return try hasRow(stmt) ? readTaskRow(stmt) : nil
        }
    }

    public func latestResumableTask() throws -> TaskRecord? {
        try withStatement(.latestResumableTask) { stmt in
            try hasRow(stmt) ? readTaskRow(stmt) : nil
        }
    }

    public func listTasks(limit: Int = 20) throws -> [TaskRecord] {
        try withStatement(.listTasks) { stmt in
            sqlite3_bind_int64(stmt, 1, Int64(limit))
            var tasks: [TaskRecord] = []
            while try hasRow(stmt) {
                tasks.append(readTaskRow(stmt))
            }
            return tasks
        }
    }

    // MARK: - Notes & Preferences (Review, Edit, Forget)

    @discardableResult
    public func upsertNote(scope: MemoryScope, key: String, content: String) throws -> MemoryRecord {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let secretKind = Self.containsLikelySecret(trimmedContent) {
            throw MemoryError.secretRejected(secretKind)
        }

        return try writeNotes {
            let now = Date()
            let existingID = try findNoteID(scope: scope, key: trimmedKey)
            let recordID = existingID ?? UUID().uuidString
            try execute(.upsertNote) { stmt in
                try bindText(stmt, 1, recordID)
                sqlite3_bind_int64(stmt, 2, scope.taskIDValue)
                try bindText(stmt, 3, scope.kindString)
                try bindText(stmt, 4, trimmedKey)
                try bindText(stmt, 5, trimmedContent)
                sqlite3_bind_double(stmt, 6, now.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 7, now.timeIntervalSince1970)
            }
            // record_id is unindexed in FTS5. A new UUID has no previous row to scan for.
            if let existingID {
                try execute(.deleteSearch) { try bindText($0, 1, existingID) }
            }
            try execute(.insertSearch) { stmt in
                try bindText(stmt, 1, recordID)
                try bindText(stmt, 2, trimmedKey)
                try bindText(stmt, 3, trimmedContent)
            }
            return MemoryRecord(
                id: recordID, scope: scope, key: trimmedKey, content: trimmedContent,
                createdAt: now, updatedAt: now
            )
        }
    }

    public func listNotes(scope: MemoryScope? = nil) throws -> [MemoryRecord] {
        try withStatement(scope == nil ? .listNotes : .listNotesByScope) { stmt in
            if let scope {
                try bindScope(stmt, scope)
            }
            return try readNotes(stmt)
        }
    }

    public func searchNotes(query: String, limit: Int = 10) throws -> [MemoryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try listNotes() }
        return try matchingNotes(query: trimmed, limit: limit)
    }

    private func matchingNotes(query: String, limit: Int) throws -> [MemoryRecord] {
        // Sanitize FTS5 query by quoting alphanumeric tokens
        let tokens = query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }
        let ftsQuery = tokens.map { "\"\($0)\"*" }.joined(separator: " OR ")

        return try withStatement(.searchNotes) { stmt in
            try bindText(stmt, 1, ftsQuery)
            sqlite3_bind_int64(stmt, 2, Int64(limit))
            return try readNotes(stmt)
        }
    }

    public func forgetNote(id: String) throws {
        try writeNotes { try deleteNote(id: id) }
    }

    public func forgetNote(scope: MemoryScope, key: String) throws {
        try writeNotes {
            if let id = try findNoteID(scope: scope, key: key) {
                try deleteNote(id: id)
            }
        }
    }

    public func clearScope(_ scope: MemoryScope) throws {
        try writeNotes {
            // The search index needs the record IDs before note_files is cleared.
            try execute(.clearScopeSearch) { try bindScope($0, scope) }
            try execute(.clearScope) { try bindScope($0, scope) }
        }
    }

    // MARK: - Conversation History

    public func appendHistory(taskID: Int64, role: String, text: String) throws {
        let sanitized = Self.containsLikelySecret(text) != nil ? "[redacted sensitive content]" : text
        try execute(.appendHistory) { stmt in
            sqlite3_bind_int64(stmt, 1, taskID)
            try bindText(stmt, 2, role)
            try bindText(stmt, 3, sanitized)
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        }
        revisions.withLock { $0.history &+= 1 }
    }

    public func recentHistory(taskID: Int64, limit: Int = 12) throws -> [ConversationMessage] {
        reads.history &+= 1
        return try withStatement(.recentHistory) { stmt in
            sqlite3_bind_int64(stmt, 1, taskID)
            sqlite3_bind_int64(stmt, 2, Int64(limit))
            var rows: [ConversationMessage] = []
            while try hasRow(stmt) {
                let role = columnText(stmt, 0)
                let text = columnText(stmt, 1)
                let ts = sqlite3_column_double(stmt, 2)
                rows.append(ConversationMessage(role: role, text: text, timestamp: Date(timeIntervalSince1970: ts)))
            }
            return rows.reversed()
        }
    }

    /// Renders a compact prompt context combining user preferences, global notes, and active task notes.
    public func renderContextBlock(forTaskID taskID: Int64, queryHint: String = "") throws -> String {
        reads.context &+= 1
        let matches = queryHint.isEmpty ? [] : try matchingNotes(query: queryHint, limit: 5)
        var existingIDs: Set<String>? = matches.isEmpty ? nil : []
        var preferences: [String] = []
        var globals: [String] = []
        var taskNotes: [String] = []
        let limit = 12
        try withStatement(.renderContextNotes) { stmt in
            sqlite3_bind_int64(stmt, 1, taskID)
            while try hasRow(stmt) {
                // Exclude even older notes from these scopes from the related-notes section.
                existingIDs?.insert(columnText(stmt, 0))
                switch columnText(stmt, 1) {
                case "preference" where preferences.count < limit:
                    preferences.append(contextLine(stmt))
                case "global" where globals.count < limit:
                    globals.append(contextLine(stmt))
                case "task" where taskNotes.count < limit:
                    taskNotes.append(contextLine(stmt))
                default:
                    continue
                }
                if matches.isEmpty && preferences.count == limit && globals.count == limit && taskNotes.count == limit {
                    break
                }
            }
        }

        var lines: [String] = []
        if !preferences.isEmpty {
            lines.append("[User Preferences]")
            lines.append(contentsOf: preferences)
        }
        if !globals.isEmpty {
            lines.append("[Persistent Memory]")
            lines.append(contentsOf: globals)
        }
        if !taskNotes.isEmpty {
            lines.append("[Current Task Notes & Progress]")
            lines.append(contentsOf: taskNotes)
        }
        if let existingIDs {
            let extra = matches.filter { !existingIDs.contains($0.id) }
            if !extra.isEmpty {
                lines.append("[Related Prior Notes]")
                for e in extra {
                    lines.append("- (\(e.scope.kindString)) \(e.key): \(e.content)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func contextLine(_ stmt: OpaquePointer) -> String {
        "- \(columnText(stmt, 2)): \(columnText(stmt, 3))"
    }

    // MARK: - Note transactions

    private func writeNotes<T>(_ changes: () throws -> T) throws -> T {
        try execute(.begin)
        do {
            let result = try changes()
            try execute(.commit)
            revisions.withLock { $0.notes &+= 1 }
            return result
        } catch {
            try? execute(.rollback)
            throw error
        }
    }

    private func findNoteID(scope: MemoryScope, key: String) throws -> String? {
        try withStatement(.findNoteID) { stmt in
            try bindScope(stmt, scope)
            try bindText(stmt, 3, key)
            return try hasRow(stmt) ? columnText(stmt, 0) : nil
        }
    }

    private func deleteNote(id: String) throws {
        try execute(.deleteNote) { try bindText($0, 1, id) }
        try execute(.deleteSearch) { try bindText($0, 1, id) }
    }

    // MARK: - Prepared statements

    private enum Statement: String {
        case begin = "BEGIN IMMEDIATE;"
        case commit = "COMMIT;"
        case rollback = "ROLLBACK;"

        case createTask = "INSERT INTO tasks(title, state, last_summary, created_at, updated_at) VALUES(?, ?, ?, ?, ?);"
        case updateTask = """
            UPDATE tasks SET title = COALESCE(?, title), state = COALESCE(?, state),
                last_summary = COALESCE(?, last_summary), updated_at = ?
            WHERE id = ?;
            """
        case getTask = "SELECT id, title, state, last_summary, created_at, updated_at FROM tasks WHERE id = ?;"
        case latestResumableTask = """
            SELECT id, title, state, last_summary, created_at, updated_at FROM tasks
            WHERE state IN ('active', 'paused', 'interrupted') ORDER BY updated_at DESC LIMIT 1;
            """
        case listTasks = """
            SELECT id, title, state, last_summary, created_at, updated_at FROM tasks
            ORDER BY updated_at DESC LIMIT ?;
            """

        case findNoteID = "SELECT id FROM note_files WHERE task_id = ? AND scope_kind = ? AND key_path = ? LIMIT 1;"
        case upsertNote = """
            INSERT INTO note_files(id, task_id, scope_kind, key_path, content, created_at, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(task_id, scope_kind, key_path) DO UPDATE SET
                content = excluded.content,
                updated_at = excluded.updated_at;
            """
        case deleteNote = "DELETE FROM note_files WHERE id = ?;"
        case deleteSearch = "DELETE FROM note_search WHERE record_id = ?;"
        case insertSearch = "INSERT INTO note_search(record_id, key_path, content) VALUES(?, ?, ?);"
        case clearScopeSearch = """
            DELETE FROM note_search WHERE record_id IN (
                SELECT id FROM note_files WHERE task_id = ? AND scope_kind = ?
            );
            """
        case clearScope = "DELETE FROM note_files WHERE task_id = ? AND scope_kind = ?;"
        case listNotes = """
            SELECT id, task_id, scope_kind, key_path, content, created_at, updated_at FROM note_files
            ORDER BY task_id ASC, updated_at DESC;
            """
        case listNotesByScope = """
            SELECT id, task_id, scope_kind, key_path, content, created_at, updated_at FROM note_files
            WHERE task_id = ? AND scope_kind = ? ORDER BY updated_at DESC;
            """
        case renderContextNotes = """
            SELECT id, scope_kind, key_path, content FROM note_files
            WHERE (task_id = 0 AND scope_kind IN ('preference', 'global')) OR (task_id = ? AND scope_kind = 'task')
            ORDER BY updated_at DESC;
            """
        case searchNotes = """
            SELECT n.id, n.task_id, n.scope_kind, n.key_path, n.content, n.created_at, n.updated_at
            FROM note_search s
            JOIN note_files n ON n.id = s.record_id
            WHERE note_search MATCH ?
            ORDER BY bm25(note_search)
            LIMIT ?;
            """

        case appendHistory = "INSERT INTO history_entries(task_id, role, text, created_at) VALUES(?, ?, ?, ?);"
        case recentHistory = "SELECT role, text, created_at FROM history_entries WHERE task_id = ? ORDER BY id DESC LIMIT ?;"
    }

    // Synchronous actor isolation keeps each cached statement exclusive until reset.
    private func withStatement<T>(_ query: Statement, _ body: (OpaquePointer) throws -> T) throws -> T {
        let stmt: OpaquePointer
        if let cached = connection.statements[query] {
            stmt = cached
        } else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, query.rawValue, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                throw MemoryError.sqlError(lastError())
            }
            connection.statements[query] = prepared
            stmt = prepared
        }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        return try body(stmt)
    }

    private func execute(_ query: Statement, bind: (OpaquePointer) throws -> Void = { _ in }) throws {
        try withStatement(query) { stmt in
            try bind(stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw MemoryError.sqlError(lastError())
            }
        }
    }

    private func hasRow(_ stmt: OpaquePointer) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw MemoryError.sqlError(lastError())
        }
    }

    private func readNotes(_ stmt: OpaquePointer) throws -> [MemoryRecord] {
        var records: [MemoryRecord] = []
        while try hasRow(stmt) {
            records.append(readNoteRow(stmt))
        }
        return records
    }

    private func bindScope(_ stmt: OpaquePointer, _ scope: MemoryScope) throws {
        sqlite3_bind_int64(stmt, 1, scope.taskIDValue)
        try bindText(stmt, 2, scope.kindString)
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_text(stmt, index, value, -1, Self.transientDestructor)
        } else {
            result = sqlite3_bind_null(stmt, index)
        }
        guard result == SQLITE_OK else { throw MemoryError.sqlError(lastError()) }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cstr)
    }

    private func readTaskRow(_ stmt: OpaquePointer?) -> TaskRecord {
        TaskRecord(
            id: sqlite3_column_int64(stmt, 0),
            title: columnText(stmt, 1),
            state: columnText(stmt, 2),
            lastSummary: columnText(stmt, 3),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
        )
    }

    private func readNoteRow(_ stmt: OpaquePointer?) -> MemoryRecord {
        let id = columnText(stmt, 0)
        let taskID = sqlite3_column_int64(stmt, 1)
        let scopeKind = columnText(stmt, 2)
        let key = columnText(stmt, 3)
        let content = columnText(stmt, 4)
        let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
        let updated = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        let scope: MemoryScope
        if scopeKind == "preference" {
            scope = .preference
        } else if scopeKind == "global" || taskID == 0 {
            scope = .global
        } else {
            scope = .task(taskID)
        }
        return MemoryRecord(id: id, scope: scope, key: key, content: content, createdAt: created, updatedAt: updated)
    }

    private func lastError() -> String {
        String(cString: sqlite3_errmsg(db))
    }
}
