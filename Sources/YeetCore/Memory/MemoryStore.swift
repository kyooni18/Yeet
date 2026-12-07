import Foundation

/// A record selected for a bulk action, with the revision the caller last saw.
public struct MemoryTarget: Equatable, Sendable {
    public let id: String
    public let revision: UInt64

    public init(id: String, revision: UInt64) {
        self.id = id
        self.revision = revision
    }
}

/// Canonical memory records, per-workspace settings, and the lifecycle operations that keep them consistent (Rust
/// `MemoryStore`).
///
/// Records live in two attached rollback-journal databases: `shared.sqlite3` (schema `main`) and `local-only.sqlite3`
/// (schema `protected`). Rollback journals rather than WAL are what let a privacy move commit atomically across both.
public actor MemoryStore {
    let database: MemoryDatabase

    /// Opens the stores in an application-owned directory. Opening never starts a model, provider process, download, or
    /// network request.
    public init(directory: URL) throws {
        try PrivateFiles.prepareDirectory(directory)
        let shared = directory.appendingPathComponent("shared.sqlite3")
        let protected = directory.appendingPathComponent("local-only.sqlite3")
        // Create both files with private modes before SQLite can write any content into them.
        for file in [shared, protected] {
            if !FileManager.default.fileExists(atPath: file.path),
               !FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
                throw MemoryError.database("could not create \(file.lastPathComponent)")
            }
            try PrivateFiles.setMode(file, 0o600)
        }
        let database = try MemoryDatabase(path: shared.path)
        try database.run("ATTACH DATABASE ? AS protected", [.text(protected.path)])
        for schema in ["main", "protected"] {
            // Rollback journals, not WAL: an attached-database commit is atomic only under rollback journaling.
            try database.exec("""
                PRAGMA \(schema).journal_mode=DELETE;
                PRAGMA \(schema).synchronous=FULL;
                PRAGMA \(schema).secure_delete=ON;
                """)
            let version = try database.integer("PRAGMA \(schema).user_version")
            guard version <= 3 else { throw MemoryError.newerDatabase }
        }
        try database.transaction {
            for schema in ["main", "protected"] {
                let version = try database.integer("PRAGMA \(schema).user_version")
                if version == 1 {
                    // Vectors are rebuildable. Keep canonical records and every source suppression while upgrading.
                    try database.exec("""
                        DROP TABLE \(schema).vectors;
                        UPDATE \(schema).records SET body=json_set(body,'$.indexingStatus','pending') WHERE body IS NOT NULL;
                        UPDATE \(schema).jobs SET status='pending';
                        """)
                }
                try database.exec(MemoryStore.schemaSQL(schema))
            }
            try database.exec(MemoryStore.sharedTablesSQL)
        }
        self.database = database
    }

    public func settings(workspaceId: String) throws -> MemorySettings {
        try MemoryStore.readSettings(database, workspaceId: workspaceId)
    }

    /// Replaces the workspace settings when `settings.revision` matches the stored one. Returns the saved settings with a
    /// bumped revision.
    public func updateSettings(_ access: MemoryAccess, _ settings: MemorySettings) throws -> MemorySettings {
        guard access.management else { throw MemoryError.managementRequired }
        return try database.transaction {
            let current = try MemoryStore.readSettings(database, workspaceId: access.workspaceId)
            guard current.revision == settings.revision else { throw MemoryError.revisionConflict }
            // A named profile must be registered; a protected (local-only) choice must run locally.
            for kind in [settings.explicit, settings.wholeSession] {
                for (id, protected) in [(kind.sharedProfileId, false), (kind.localProfileId, true)] {
                    guard let id else { continue }
                    guard let profile = try MemoryStore.storedProfile(database, id: id) else {
                        throw MemoryError.invalid("embedding_profile_not_ready")
                    }
                    guard !protected || profile.execution == .managedLocal else {
                        throw MemoryError.invalid("protected_profile_must_be_local")
                    }
                }
            }
            var next = settings
            if next.wholeSession.enabled && !current.wholeSession.enabled {
                // Capture starts from this instant. Earlier transcript content is never backfilled.
                try database.run(
                    "INSERT INTO capture_epochs VALUES (?,?) ON CONFLICT(workspace) DO UPDATE SET since=excluded.since",
                    [.text(access.workspaceId), .text(SessionTimestamp.now().rfc3339Text)])
            }
            next.revision += 1
            try database.run(
                "INSERT INTO settings VALUES (?,?) ON CONFLICT(workspace) DO UPDATE SET body=excluded.body",
                [.text(access.workspaceId), .text(compactText(next.json))])
            return next
        }
    }

    public func save(_ access: MemoryAccess, _ input: SaveMemory) throws -> MemoryRecord {
        try input.validate()
        guard access.allows(input.scope, input.privacy) else { throw MemoryError.scopeDenied }
        let sourceKey = input.source.map { MemoryStore.sourceKey(scope: input.scope, kind: input.kind, source: $0) }
        return try database.transaction {
            try MemoryStore.authorizeKind(database, access, input.kind)
            if !access.management {
                guard input.scope == .workspace(access.workspaceId) else { throw MemoryError.scopeDenied }
                let settings = try MemoryStore.readSettings(database, workspaceId: access.workspaceId)
                guard !settings.kind(input.kind).localOnly else { throw MemoryError.protectedCaptureUnavailable }
            }
            // A repeated source returns the record it already produced, so re-capture never duplicates it.
            if let key = sourceKey {
                for privacy in [Privacy.shared, .localOnly] {
                    let body = try MemoryStore.sqlText(database.rows(
                        "SELECT body FROM \(privacy.schema).records WHERE source_key=?", [.text(key)]).first?.first)
                    if let body {
                        let existing = try MemoryRecord(json: memoryJSON(parsing: body))
                        guard access.allows(existing.scope, existing.privacy) else { throw MemoryError.scopeDenied }
                        return existing
                    }
                }
            }
            if let source = input.source {
                guard !(try MemoryStore.suppressed(database, scope: input.scope, source: source)) else {
                    throw MemoryError.sourceSuppressed
                }
            }
            let now = SessionTimestamp.now().rfc3339Text
            let record = MemoryRecord(
                id: UUID().uuidString.lowercased(), revision: 1, kind: input.kind, scope: input.scope,
                privacy: input.privacy, text: input.text, tags: input.tags, source: input.source, edited: false,
                createdAt: now, updatedAt: now, indexingStatus: "pending")
            try MemoryStore.insertRecord(database, record, sourceKey: sourceKey)
            return record
        }
    }

    public func get(_ access: MemoryAccess, id: String) throws -> MemoryRecord {
        guard let record = try MemoryStore.findRecord(database, id: id) else { throw MemoryError.notFound }
        // A missing record and an unauthorized one look the same to the caller.
        guard access.allows(record.scope, record.privacy) else { throw MemoryError.notFound }
        try MemoryStore.authorizeKind(database, access, record.kind)
        return record
    }

    public func list(_ access: MemoryAccess, _ filter: MemoryFilter) throws -> MemoryPage {
        guard (filter.query?.utf8.count ?? 0) <= 1024 else { throw MemoryError.queryTooLarge }
        let limit = filter.limit == 0 ? 50 : min(max(filter.limit, 1), 100)
        let settings = try MemoryStore.readSettings(database, workspaceId: access.workspaceId)
        let query = try filter.query.map(MemoryStore.ftsQuery)
        var records: [MemoryRecord] = []
        for privacy in [Privacy.shared, .localOnly] {
            if let only = filter.privacy, only != privacy { continue }
            if privacy == .localOnly && !access.management { continue }
            let rows = try database.rows("""
                SELECT r.body FROM \(privacy.schema).records r WHERE r.body IS NOT NULL
                AND (r.workspace=?1 OR r.workspace='') AND r.id>?2
                AND (?3 IS NULL OR r.kind=?3)
                AND (?4=1 OR (r.kind='explicit' AND ?5=1) OR (r.kind='whole-session' AND ?6=1))
                AND (?7 IS NULL OR r.id IN (SELECT id FROM \(privacy.schema).search WHERE search MATCH ?7))
                ORDER BY r.id LIMIT ?8
                """, [
                    .text(access.workspaceId),
                    .text(filter.after ?? ""),
                    filter.kind.map { SQLValue.text($0.rawValue) } ?? .null,
                    .integer(access.management ? 1 : 0),
                    .integer(settings.explicit.enabled ? 1 : 0),
                    .integer(settings.wholeSession.enabled ? 1 : 0),
                    query.map { SQLValue.text($0) } ?? .null,
                    .integer(Int64(limit + 1)),
                ])
            for row in rows {
                guard let body = MemoryStore.sqlText(row.first) else { throw MemoryError.corrupt("record body is missing") }
                records.append(try MemoryRecord(json: memoryJSON(parsing: body)))
            }
        }
        records.sort { $0.id < $1.id }
        let more = records.count > limit
        records = Array(records.prefix(limit))
        return MemoryPage(records: records, nextCursor: more ? records.last?.id : nil)
    }

    /// Corrections replace the canonical text, not the transcript. The source key stays stable, so reingesting the same
    /// transcript returns this override instead of the old text.
    public func edit(_ access: MemoryAccess, id: String, revision: UInt64, text: String, tags: [String]) throws -> MemoryRecord {
        guard access.management else { throw MemoryError.managementRequired }
        return try database.transaction {
            var record = try MemoryStore.managedRecord(database, access, id: id, revision: revision)
            try SaveMemory(kind: record.kind, scope: record.scope, privacy: record.privacy, text: text, tags: tags,
                           source: record.source).validate()
            record.text = text
            record.tags = tags
            record.edited = true
            record.revision += 1
            record.updatedAt = SessionTimestamp.now().rfc3339Text
            record.indexingStatus = "pending"
            try MemoryStore.suppressSource(database, record, keep: record.id)
            try MemoryStore.replaceRecord(database, record)
            return record
        }
    }

    public func delete(_ access: MemoryAccess, id: String, revision: UInt64) throws {
        try deleteMany(access, [MemoryTarget(id: id, revision: revision)])
    }

    /// Checks every target's revision before deleting anything, so a stale selection cannot erase part of a bulk action
    /// and then report failure.
    public func deleteMany(_ access: MemoryAccess, _ targets: [MemoryTarget]) throws {
        guard access.management else { throw MemoryError.managementRequired }
        guard !targets.isEmpty, targets.count <= 1000 else { throw MemoryError.invalidBulkSelection }
        try database.transaction {
            let records = try targets.map {
                try MemoryStore.managedRecord(database, access, id: $0.id, revision: $0.revision)
            }
            for record in records {
                try MemoryStore.suppressSource(database, record, keep: nil)
                try MemoryStore.clearDerived(database, record.privacy, record.id)
                try database.run(
                    "UPDATE \(record.privacy.schema).records SET body=NULL,revision=revision+1 WHERE id=? AND body IS NOT NULL",
                    [.text(record.id)])
            }
        }
    }

    /// Narrow agent deletion. It grants no management authority, no scope widening, and no access to protected records,
    /// even for a guessed ID.
    public func forgetExplicit(_ access: MemoryAccess, id: String, revision: UInt64) throws {
        try database.transaction {
            guard let record = try MemoryStore.findRecord(database, id: id),
                  record.kind == .explicit, record.privacy == .shared,
                  record.scope == .workspace(access.workspaceId)
            else { throw MemoryError.notFound }
            try MemoryStore.authorizeKind(database, access, record.kind)
            guard record.revision == revision else { throw MemoryError.revisionConflict }
            try MemoryStore.suppressSource(database, record, keep: nil)
            try MemoryStore.clearDerived(database, .shared, id)
            try database.run("UPDATE main.records SET body=NULL,revision=revision+1 WHERE id=?", [.text(id)])
        }
    }

    /// Privacy downgrade to `.localOnly`, or declassification to `.shared` with confirmation, for one exact revision.
    /// Management-only: agents and remote clients never reach this.
    public func setPrivacy(
        _ access: MemoryAccess, id: String, revision: UInt64, privacy: Privacy, confirmDeclassification: Bool
    ) throws -> MemoryRecord {
        guard access.management else { throw MemoryError.managementRequired }
        return try database.transaction {
            var record = try MemoryStore.managedRecord(database, access, id: id, revision: revision)
            if record.privacy == privacy { return record }
            guard privacy != .shared || confirmDeclassification else { throw MemoryError.consentRequired }
            if privacy == .localOnly, record.source != nil {
                // Protect the whole source episode, not just this leaf. Otherwise a later transcript edit could
                // republish overlapping protected text as shared memory.
                var envelope = record
                envelope.source?.start = 0
                envelope.source?.end = UInt64(Int64.max)
                try MemoryStore.suppressSource(database, envelope, keep: record.id)
            }
            // The move is one attached commit: no crash can leave both a stale shared copy and the protected revision.
            let key = MemoryStore.sqlText(try database.rows(
                "SELECT source_key FROM \(record.privacy.schema).records WHERE id=?", [.text(id)]).first?.first)
            try MemoryStore.clearDerived(database, record.privacy, id)
            try database.run("DELETE FROM \(record.privacy.schema).records WHERE id=?", [.text(id)])
            record.privacy = privacy
            record.revision += 1
            record.updatedAt = SessionTimestamp.now().rfc3339Text
            record.indexingStatus = "pending"
            try MemoryStore.insertRecord(database, record, sourceKey: key)
            return record
        }
    }
}

// MARK: - Schema

extension MemoryStore {
    static func schemaSQL(_ schema: String) -> String {
        """
        CREATE TABLE IF NOT EXISTS \(schema).records (
            id TEXT PRIMARY KEY, revision INTEGER NOT NULL, workspace TEXT NOT NULL,
            kind TEXT NOT NULL, body TEXT, source_key TEXT UNIQUE);
        CREATE INDEX IF NOT EXISTS \(schema).records_scope ON records(workspace,kind,id);
        CREATE VIRTUAL TABLE IF NOT EXISTS \(schema).search USING fts5(id UNINDEXED,text);
        CREATE TABLE IF NOT EXISTS \(schema).suppressions (
            workspace TEXT NOT NULL, session TEXT NOT NULL, window TEXT NOT NULL,
            start INTEGER NOT NULL, end INTEGER NOT NULL,
            PRIMARY KEY(workspace,session,window,start,end));
        CREATE TABLE IF NOT EXISTS \(schema).vectors (
            id TEXT NOT NULL, revision INTEGER NOT NULL, fingerprint TEXT NOT NULL,
            start INTEGER NOT NULL, end INTEGER NOT NULL,
            vector TEXT NOT NULL, PRIMARY KEY(id,fingerprint,start,end));
        CREATE TABLE IF NOT EXISTS \(schema).jobs (
            id TEXT PRIMARY KEY, revision INTEGER NOT NULL, status TEXT NOT NULL);
        PRAGMA \(schema).user_version=3;
        """
    }

    static let sharedTablesSQL = """
        CREATE TABLE IF NOT EXISTS settings(workspace TEXT PRIMARY KEY, body TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS profiles(id TEXT PRIMARY KEY, body TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS capture_epochs(workspace TEXT PRIMARY KEY, since TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS captured_sessions(workspace TEXT NOT NULL, session TEXT NOT NULL,
            updated_at TEXT NOT NULL, PRIMARY KEY(workspace,session));
        """
}

// MARK: - Helpers

extension MemoryStore {
    static func readSettings(_ database: MemoryDatabase, workspaceId: String) throws -> MemorySettings {
        let rows = try database.rows("SELECT body FROM settings WHERE workspace=?", [.text(workspaceId)])
        guard let body = sqlText(rows.first?.first) else { return MemorySettings() }
        return try MemorySettings(json: memoryJSON(parsing: body))
    }

    static func authorizeKind(_ database: MemoryDatabase, _ access: MemoryAccess, _ kind: MemoryKind) throws {
        guard !access.management else { return }
        let settings = try readSettings(database, workspaceId: access.workspaceId)
        guard settings.kind(kind).enabled else { throw MemoryError.disabled }
    }

    static func findRecord(_ database: MemoryDatabase, id: String) throws -> MemoryRecord? {
        for privacy in [Privacy.shared, .localOnly] {
            let rows = try database.rows("SELECT body FROM \(privacy.schema).records WHERE id=?", [.text(id)])
            if let body = sqlText(rows.first?.first) {
                return try MemoryRecord(json: memoryJSON(parsing: body))
            }
        }
        return nil
    }

    static func managedRecord(
        _ database: MemoryDatabase, _ access: MemoryAccess, id: String, revision: UInt64
    ) throws -> MemoryRecord {
        guard let record = try findRecord(database, id: id) else { throw MemoryError.notFound }
        guard access.allows(record.scope, record.privacy) else { throw MemoryError.notFound }
        guard record.revision == revision else { throw MemoryError.revisionConflict }
        return record
    }

    /// The dedup key: SHA-256 over the compact JSON `[scope, kind, source]`, the same bytes serde writes in Rust.
    static func sourceKey(scope: MemoryScope, kind: MemoryKind, source: MemorySource) -> String {
        let bytes = JSONValue.array([.string(scope.key), .string(kind.rawValue), source.json]).compactData()
        return SessionFiles.digest(bytes)
    }

    /// Whether a source range is covered by a suppression in either database. A suppressed range never comes back.
    static func suppressed(_ database: MemoryDatabase, scope: MemoryScope, source: MemorySource) throws -> Bool {
        let values: [SQLValue] = [
            .text(scope.key), .text(source.sessionId), .text(source.windowId),
            try sqlInteger(source.start), try sqlInteger(source.end),
        ]
        for privacy in [Privacy.shared, .localOnly] {
            let found = try database.integer("""
                SELECT EXISTS(SELECT 1 FROM \(privacy.schema).suppressions
                WHERE workspace=?1 AND session=?2 AND window=?3 AND start<?5 AND end>?4)
                """, values)
            if found == 1 { return true }
        }
        return false
    }

    /// Suppresses every copy of the source range and clears the indexed chunks that overlap it. Keeps only the record named
    /// by `keepId`, which is how an edit's override survives its own suppression.
    static func suppressSource(_ database: MemoryDatabase, _ record: MemoryRecord, keep keepId: String?) throws {
        guard let source = record.source else { return }
        let startValue = try sqlInteger(source.start)
        let endValue = try sqlInteger(source.end)
        for privacy in [Privacy.shared, .localOnly] {
            let schema = privacy.schema
            try database.run("INSERT OR IGNORE INTO \(schema).suppressions VALUES (?,?,?,?,?)", [
                .text(record.scope.key), .text(source.sessionId), .text(source.windowId), startValue, endValue,
            ])
            let ids = try database.rows("""
                SELECT id FROM \(schema).records WHERE workspace=? AND body IS NOT NULL
                AND json_extract(body,'$.source.sessionId')=? AND json_extract(body,'$.source.windowId')=?
                AND json_extract(body,'$.source.start')<? AND json_extract(body,'$.source.end')>?
                """, [
                    .text(record.scope.key), .text(source.sessionId), .text(source.windowId), endValue, startValue,
                ]).compactMap { sqlText($0.first) }
            for id in ids where id != keepId {
                try clearDerived(database, privacy, id)
                try database.run("UPDATE \(schema).records SET body=NULL,revision=revision+1 WHERE id=?", [.text(id)])
            }
        }
    }

    static func insertRecord(_ database: MemoryDatabase, _ record: MemoryRecord, sourceKey: String?) throws {
        try database.run("INSERT INTO \(record.privacy.schema).records VALUES (?,?,?,?,?,?)", [
            .text(record.id),
            try sqlInteger(record.revision),
            .text(record.scope.key),
            .text(record.kind.rawValue),
            .text(compactText(record.json)),
            sourceKey.map { SQLValue.text($0) } ?? .null,
        ])
        try insertDerived(database, record)
    }

    static func replaceRecord(_ database: MemoryDatabase, _ record: MemoryRecord) throws {
        try clearDerived(database, record.privacy, record.id)
        try database.run("UPDATE \(record.privacy.schema).records SET body=?,revision=? WHERE id=?", [
            .text(compactText(record.json)),
            try sqlInteger(record.revision),
            .text(record.id),
        ])
        try insertDerived(database, record)
    }

    static func insertDerived(_ database: MemoryDatabase, _ record: MemoryRecord) throws {
        try database.run("INSERT INTO \(record.privacy.schema).search VALUES (?,?)",
                         [.text(record.id), .text(record.text)])
        try database.run("INSERT INTO \(record.privacy.schema).jobs VALUES (?,?,'pending')",
                         [.text(record.id), try sqlInteger(record.revision)])
    }

    static func clearDerived(_ database: MemoryDatabase, _ privacy: Privacy, _ id: String) throws {
        for table in ["search", "vectors", "jobs"] {
            try database.run("DELETE FROM \(privacy.schema).\(table) WHERE id=?", [.text(id)])
        }
    }

    /// Each word becomes a quoted FTS term, joined with AND. At most 32 words are used.
    static func ftsQuery(_ query: String) throws -> String {
        let terms = query.split(whereSeparator: \.isWhitespace).prefix(32).map {
            "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        guard !terms.isEmpty else { throw MemoryError.emptySearchQuery }
        return terms.joined(separator: " AND ")
    }

    static func sqlInteger(_ value: UInt64) throws -> SQLValue {
        guard let number = Int64(exactly: value) else { throw MemoryError.invalid("memory offset is out of range") }
        return .integer(number)
    }

    static func sqlText(_ value: SQLValue?) -> String? {
        guard case .text(let text)? = value else { return nil }
        return text
    }
}
