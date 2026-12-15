import Foundation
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
    private nonisolated(unsafe) var db: OpaquePointer?
    public nonisolated let databasePath: String

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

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
        if sqlite3_open_v2(resolvedPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw MemoryError.databaseOpenFailed(msg)
        }
        self.db = handle
        try Self.bootstrapSchema(db: handle)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func bootstrapSchema(db: OpaquePointer?) throws {
        let sql = """
        PRAGMA busy_timeout = 2000;
        PRAGMA journal_mode = WAL;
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

    /// Data minimization guard: blocks accidental persistence of API keys, tokens, or raw passwords.
    public static func containsLikelySecret(_ text: String) -> String? {
        let patterns: [(String, String)] = [
            ("sk-[A-Za-z0-9_-]{20,}", "API key pattern (sk-...)"),
            ("ghp_[A-Za-z0-9]{20,}", "GitHub token pattern"),
            ("AIza[0-9A-Za-z_-]{30,}", "Google API key pattern"),
            ("-----BEGIN [A-Z ]*PRIVATE KEY-----", "Private key block")
        ]
        for (pattern, label) in patterns {
            if text.range(of: pattern, options: .regularExpression) != nil {
                return label
            }
        }
        return nil
    }

    // MARK: - Tasks & Continuity

    public func createTask(title: String, state: String = "active", summary: String = "") throws -> TaskRecord {
        let now = Date().timeIntervalSince1970
        let sql = "INSERT INTO tasks(title, state, last_summary, created_at, updated_at) VALUES(?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, title)
        bindText(stmt, 2, state)
        bindText(stmt, 3, summary)
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_bind_double(stmt, 5, now)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MemoryError.sqlError(lastError())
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
        guard let existing = try getTask(id: id) else { return }
        let now = Date().timeIntervalSince1970
        let sql = "UPDATE tasks SET title = ?, state = ?, last_summary = ?, updated_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, title ?? existing.title)
        bindText(stmt, 2, state ?? existing.state)
        bindText(stmt, 3, summary ?? existing.lastSummary)
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_bind_int64(stmt, 5, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MemoryError.sqlError(lastError())
        }
    }

    public func getTask(id: Int64) throws -> TaskRecord? {
        let sql = "SELECT id, title, state, last_summary, created_at, updated_at FROM tasks WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readTaskRow(stmt)
        }
        return nil
    }

    public func latestResumableTask() throws -> TaskRecord? {
        let sql = "SELECT id, title, state, last_summary, created_at, updated_at FROM tasks WHERE state IN ('active', 'paused', 'interrupted') ORDER BY updated_at DESC LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readTaskRow(stmt)
        }
        return nil
    }

    public func listTasks(limit: Int = 20) throws -> [TaskRecord] {
        let sql = "SELECT id, title, state, last_summary, created_at, updated_at FROM tasks ORDER BY updated_at DESC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var out: [TaskRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(readTaskRow(stmt))
        }
        return out
    }

    // MARK: - Notes & Preferences (Review, Edit, Forget)

    @discardableResult
    public func upsertNote(scope: MemoryScope, key: String, content: String) throws -> MemoryRecord {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let secretKind = Self.containsLikelySecret(trimmedContent) {
            throw MemoryError.secretRejected(secretKind)
        }

        let now = Date().timeIntervalSince1970
        let existingID = try findNoteID(taskID: scope.taskIDValue, scopeKind: scope.kindString, key: trimmedKey)
        let recordID = existingID ?? UUID().uuidString

        let sql = """
        INSERT INTO note_files(id, task_id, scope_kind, key_path, content, created_at, updated_at)
        VALUES(?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(task_id, scope_kind, key_path) DO UPDATE SET
            content = excluded.content,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, recordID)
        sqlite3_bind_int64(stmt, 2, scope.taskIDValue)
        bindText(stmt, 3, scope.kindString)
        bindText(stmt, 4, trimmedKey)
        bindText(stmt, 5, trimmedContent)
        sqlite3_bind_double(stmt, 6, now)
        sqlite3_bind_double(stmt, 7, now)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MemoryError.sqlError(lastError())
        }

        // Keep FTS5 index synchronized
        try execBind("DELETE FROM note_search WHERE record_id = ?;", texts: [recordID])
        try execBind("INSERT INTO note_search(record_id, key_path, content) VALUES(?, ?, ?);", texts: [recordID, trimmedKey, trimmedContent])

        return MemoryRecord(
            id: recordID,
            scope: scope,
            key: trimmedKey,
            content: trimmedContent,
            createdAt: Date(timeIntervalSince1970: now),
            updatedAt: Date(timeIntervalSince1970: now)
        )
    }

    public func listNotes(scope: MemoryScope? = nil) throws -> [MemoryRecord] {
        let sql: String
        if scope != nil {
            sql = "SELECT id, task_id, scope_kind, key_path, content, created_at, updated_at FROM note_files WHERE task_id = ? AND scope_kind = ? ORDER BY updated_at DESC;"
        } else {
            sql = "SELECT id, task_id, scope_kind, key_path, content, created_at, updated_at FROM note_files ORDER BY task_id ASC, updated_at DESC;"
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        if let scope {
            sqlite3_bind_int64(stmt, 1, scope.taskIDValue)
            bindText(stmt, 2, scope.kindString)
        }
        var records: [MemoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            records.append(readNoteRow(stmt))
        }
        return records
    }

    public func searchNotes(query: String, limit: Int = 10) throws -> [MemoryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try listNotes() }
        // Sanitize FTS5 query by quoting alphanumeric tokens
        let tokens = trimmed.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }
        let ftsQuery = tokens.map { "\"\($0)\"*" }.joined(separator: " OR ")

        let sql = """
        SELECT n.id, n.task_id, n.scope_kind, n.key_path, n.content, n.created_at, n.updated_at
        FROM note_search s
        JOIN note_files n ON n.id = s.record_id
        WHERE note_search MATCH ?
        ORDER BY bm25(note_search)
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ftsQuery)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        var records: [MemoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            records.append(readNoteRow(stmt))
        }
        return records
    }

    public func forgetNote(id: String) throws {
        try execBind("DELETE FROM note_files WHERE id = ?;", texts: [id])
        try execBind("DELETE FROM note_search WHERE record_id = ?;", texts: [id])
    }

    public func forgetNote(scope: MemoryScope, key: String) throws {
        if let id = try findNoteID(taskID: scope.taskIDValue, scopeKind: scope.kindString, key: key) {
            try forgetNote(id: id)
        }
    }

    public func clearScope(_ scope: MemoryScope) throws {
        let existing = try listNotes(scope: scope)
        for item in existing {
            try forgetNote(id: item.id)
        }
    }

    // MARK: - Conversation History

    public func appendHistory(taskID: Int64, role: String, text: String) throws {
        let sanitized = Self.containsLikelySecret(text) != nil ? "[redacted sensitive content]" : text
        let now = Date().timeIntervalSince1970
        let sql = "INSERT INTO history_entries(task_id, role, text, created_at) VALUES(?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, taskID)
        bindText(stmt, 2, role)
        bindText(stmt, 3, sanitized)
        sqlite3_bind_double(stmt, 4, now)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MemoryError.sqlError(lastError())
        }
    }

    public func recentHistory(taskID: Int64, limit: Int = 12) throws -> [ConversationMessage] {
        let sql = "SELECT role, text, created_at FROM history_entries WHERE task_id = ? ORDER BY id DESC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, taskID)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        var rows: [ConversationMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let role = columnText(stmt, 0)
            let text = columnText(stmt, 1)
            let ts = sqlite3_column_double(stmt, 2)
            rows.append(ConversationMessage(role: role, text: text, timestamp: Date(timeIntervalSince1970: ts)))
        }
        return rows.reversed()
    }

    /// Renders a compact prompt context combining user preferences, global notes, and active task notes.
    public func renderContextBlock(forTaskID taskID: Int64, queryHint: String = "") throws -> String {
        let prefs = try listNotes(scope: .preference)
        let globals = try listNotes(scope: .global)
        let taskNotes = try listNotes(scope: .task(taskID))
        var lines: [String] = []

        if !prefs.isEmpty {
            lines.append("[User Preferences]")
            for p in prefs.prefix(12) {
                lines.append("- \(p.key): \(p.content)")
            }
        }
        if !globals.isEmpty {
            lines.append("[Persistent Memory]")
            for g in globals.prefix(12) {
                lines.append("- \(g.key): \(g.content)")
            }
        }
        if !taskNotes.isEmpty {
            lines.append("[Current Task Notes & Progress]")
            for n in taskNotes.prefix(12) {
                lines.append("- \(n.key): \(n.content)")
            }
        }
        if !queryHint.isEmpty {
            let matches = try searchNotes(query: queryHint, limit: 5)
            let existingIDs = Set((prefs + globals + taskNotes).map(\.id))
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

    // MARK: - Helpers

    private func findNoteID(taskID: Int64, scopeKind: String, key: String) throws -> String? {
        let sql = "SELECT id FROM note_files WHERE task_id = ? AND scope_kind = ? AND key_path = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, taskID)
        bindText(stmt, 2, scopeKind)
        bindText(stmt, 3, key)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return columnText(stmt, 0)
        }
        return nil
    }

    private func execBind(_ sql: String, texts: [String]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        for (idx, val) in texts.enumerated() {
            bindText(stmt, Int32(idx + 1), val)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MemoryError.sqlError(lastError())
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transientDestructor)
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
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown sqlite error"
    }
}
