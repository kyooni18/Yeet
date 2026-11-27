import Foundation

// Deterministic capture of completed session runs into the memory store (Rust `memory/capture.rs`). It ingests canonical
// text only: it never downloads, embeds, or calls a provider. The transcript stays authoritative.

/// Ends a capture transaction without writing anything, so the rollback leaves the database as it was.
private enum CaptureSkip: Error {
    case unchanged
}

/// The text of one user turn: the turn itself and everything up to the next user turn.
private struct CaptureEpisode {
    /// `conversation-v1:` followed by the SHA-256 of `text`. Empty while the run is still going.
    let revision: String
    let text: String
    /// Whether the run began after whole-session capture was enabled. Earlier runs are never captured.
    let eligible: Bool
}

/// The fields of a stored run that capture reads.
private struct CapturedRun {
    let userEntryId: String?
    let status: String
    let startedAt: SessionTimestamp

    init(_ value: JSONValue) throws {
        guard let status = jsonString(value["status"]),
              let startedText = jsonString(value["startedAt"]),
              let startedAt = SessionTimestamp(rfc3339: startedText)
        else {
            throw MemoryError.corrupt("session run")
        }
        self.status = status
        self.startedAt = startedAt
        userEntryId = jsonString(value["userEntryId"])
    }
}

extension MemoryStore {
    /// Captures the completed runs of `session` that began after whole-session capture was enabled, and returns how many
    /// records were added. History is never backfilled. An unchanged span is not captured again, and a span the user
    /// edited, deleted, or suppressed never comes back.
    func captureSession(_ session: StoredSession) throws -> Int {
        guard let workspace = session.workspaceId else { return 0 }
        let current = try settings(workspaceId: workspace)
        guard MemoryStore.captureEnabled(current) else { return 0 }
        do {
            return try database.transaction {
                // Recheck under the write transaction, so a concurrent disable or privacy change fences this snapshot.
                let locked = try MemoryStore.readSettings(database, workspaceId: workspace)
                guard MemoryStore.captureEnabled(locked) else { throw CaptureSkip.unchanged }
                try database.run("INSERT OR IGNORE INTO capture_epochs VALUES (?,?)", [
                    .text(workspace), .text(SessionTimestamp.now().rfc3339Text),
                ])
                let epochRows = try database.rows(
                    "SELECT since FROM capture_epochs WHERE workspace=?", [.text(workspace)])
                guard let sinceText = MemoryStore.sqlText(epochRows.first?.first),
                      let since = SessionTimestamp(rfc3339: sinceText)
                else {
                    throw MemoryError.corrupt("capture epoch")
                }
                let capturedRows = try database.rows(
                    "SELECT updated_at FROM captured_sessions WHERE workspace=? AND session=?",
                    [.text(workspace), .text(session.id)])
                if let previous = MemoryStore.sqlText(capturedRows.first?.first) {
                    guard let previousTime = SessionTimestamp(rfc3339: previous) else {
                        throw MemoryError.corrupt("captured session time")
                    }
                    // A newer snapshot of this session was already captured, so this one is stale.
                    if previousTime > session.updatedAt { throw CaptureSkip.unchanged }
                }
                let episodes = try MemoryStore.captureEpisodes(session, since: since)
                try MemoryStore.retireStaleSpans(database, session: session, workspace: workspace, episodes: episodes)
                let inserted = try MemoryStore.insertSpans(
                    database, session: session, workspace: workspace, episodes: episodes)
                try database.run(
                    "INSERT INTO captured_sessions VALUES (?,?,?) ON CONFLICT(workspace,session) DO UPDATE SET updated_at=excluded.updated_at",
                    [.text(workspace), .text(session.id), .text(session.updatedAt.rfc3339Text)])
                return inserted
            }
        } catch CaptureSkip.unchanged {
            return 0
        }
    }

    /// Captures every session of `workspace` the store can still hold, and returns how many records were added. It is the
    /// restart retry of live capture (Rust `reconcile_workspace`): it reads the same enablement epoch, so it never
    /// backfills history. Cancelling the calling task stops it between sessions.
    public func reconcileWorkspace(sessions: SessionStore, workspace: URL) async throws -> Int {
        let id = try SessionWorkspace.ensureId(at: workspace)
        guard MemoryStore.captureEnabled(try settings(workspaceId: id)) else { return 0 }
        var captured = 0
        for summary in try await sessions.list(workspace: workspace) {
            try Task.checkCancellation()
            let session = try await sessions.load(summary.id)
            guard session.workspaceId == id else { continue }
            captured += try captureSession(session)
        }
        return captured
    }

    private static func captureEnabled(_ settings: MemorySettings) -> Bool {
        let kind = settings.kind(.wholeSession)
        return kind.enabled && !kind.localOnly
    }

    /// Builds one episode per user turn that has a run. A running turn gets no text and is never eligible, so a partial
    /// answer cannot be captured.
    private static func captureEpisodes(
        _ session: StoredSession, since: SessionTimestamp
    ) throws -> [String: CaptureEpisode] {
        let entries = session.conversation
        let runs = try session.runs.map { try CapturedRun($0) }
        var episodes: [String: CaptureEpisode] = [:]
        for (start, entry) in entries.enumerated() where jsonString(entry["kind"]?["type"]) == "user" {
            let entryId = try requireId(entry)
            // The latest run that answers this turn is the one that counts.
            guard let run = runs.last(where: { $0.userEntryId == entryId }) else { continue }
            if run.status == "running" {
                episodes[entryId] = CaptureEpisode(revision: "", text: "", eligible: false)
                continue
            }
            let end = entries[(start + 1)...].firstIndex(where: { jsonString($0["kind"]?["type"]) == "user" })
                ?? entries.count
            var text = ""
            for item in entries[start..<end] {
                guard let kind = capturedKind(item) else { continue }
                text += String(decoding: kind.compactData(), as: UTF8.self)
                text += "\n"
            }
            episodes[entryId] = CaptureEpisode(
                revision: "conversation-v1:" + SessionFiles.digest(Data(text.utf8)),
                text: text,
                eligible: run.startedAt >= since)
        }
        return episodes
    }

    /// Retires shared whole-session records whose episode changed or disappeared. Records the user edited are kept.
    /// Local-only records are never retired here, as in the Rust store.
    private static func retireStaleSpans(
        _ database: MemoryDatabase, session: StoredSession, workspace: String, episodes: [String: CaptureEpisode]
    ) throws {
        let schema = Privacy.shared.schema
        let bodies = try database.rows(
            "SELECT body FROM \(schema).records WHERE workspace=? AND kind='whole-session' AND body IS NOT NULL",
            [.text(workspace)]
        ).compactMap { MemoryStore.sqlText($0.first) }
        for body in bodies {
            let record = try MemoryRecord(json: memoryJSON(parsing: body))
            guard let source = record.source, source.sessionId == session.id, !record.edited else { continue }
            if let episode = episodes[source.windowId], episode.revision == source.sourceRevision { continue }
            try MemoryStore.clearDerived(database, .shared, record.id)
            try database.run(
                "UPDATE \(schema).records SET body=NULL,source_key=NULL,revision=revision+1 WHERE id=?",
                [.text(record.id)])
        }
    }

    /// Inserts one record for each span of each eligible episode, skipping spans already captured or suppressed.
    private static func insertSpans(
        _ database: MemoryDatabase, session: StoredSession, workspace: String, episodes: [String: CaptureEpisode]
    ) throws -> Int {
        let scope = MemoryScope.workspace(workspace)
        var inserted = 0
        // Windows are visited in byte order, so the same transcript always captures in the same order.
        let ordered = episodes.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
        for (window, episode) in ordered where episode.eligible {
            for chunk in try chunkText(episode.text, maxChars: 3_200, overlapChars: 320) {
                let source = MemorySource(
                    sessionId: session.id, windowId: window, sourceRevision: episode.revision,
                    start: UInt64(chunk.start), end: UInt64(chunk.end))
                let key = MemoryStore.sourceKey(scope: scope, kind: .wholeSession, source: source)
                let exists = try database.integer("""
                    SELECT EXISTS(SELECT 1 FROM main.records WHERE source_key=?1
                    UNION ALL SELECT 1 FROM protected.records WHERE source_key=?1)
                    """, [.text(key)]) == 1
                let hidden = try MemoryStore.suppressed(database, scope: scope, source: source)
                if exists || hidden { continue }
                let input = SaveMemory(
                    kind: .wholeSession, scope: scope, privacy: .shared, text: chunk.text, tags: [], source: source)
                try input.validate()
                guard inserted < 100_000 else { throw MemoryError.captureCapacity }
                let now = SessionTimestamp.now().rfc3339Text
                let record = MemoryRecord(
                    id: UUID().uuidString.lowercased(), revision: 1, kind: input.kind, scope: input.scope,
                    privacy: input.privacy, text: input.text, tags: input.tags, source: input.source,
                    edited: false, createdAt: now, updatedAt: now, indexingStatus: "pending")
                try MemoryStore.insertRecord(database, record, sourceKey: key)
                inserted += 1
            }
        }
        return inserted
    }
}

/// The part of one conversation entry that memory may keep, or `nil` for entries it must not keep. Reasoning, activity,
/// and system entries are never kept, and neither are calls to the memory tools.
private func capturedKind(_ entry: JSONValue) -> JSONValue? {
    guard let kind = entry["kind"] else { return nil }
    switch jsonString(kind["type"]) {
    case "user", "skill", "mcp":
        return kind
    case "assistant":
        var calls: [JSONValue] = []
        if case .array(let items)? = kind["toolCalls"] {
            calls = items.filter { !isMemoryCall($0) }
        }
        return .object([
            JSONMember("type", .string("assistant")),
            JSONMember("content", kind["content"] ?? .string("")),
            JSONMember("toolCalls", .array(calls)),
        ])
    case "toolCall":
        guard let call = kind["toolCall"], !isMemoryCall(call) else { return nil }
        return kind
    default:
        return nil
    }
}

private func isMemoryCall(_ call: JSONValue) -> Bool {
    jsonString(call["name"])?.hasPrefix("memory_") == true
}

private func requireId(_ entry: JSONValue) throws -> String {
    guard let id = jsonString(entry["id"]) else { throw MemoryError.corrupt("conversation entry") }
    return id
}

private func jsonString(_ value: JSONValue?) -> String? {
    guard case .string(let text)? = value else { return nil }
    return text
}

extension SessionStore {
    /// The memory store directory, only when the store already exists. Nothing here creates it, so a session store alone
    /// never makes one.
    fileprivate var existingMemoryDirectory: URL? {
        let memoryDirectory = directory.deletingLastPathComponent().appendingPathComponent("memory", isDirectory: true)
        guard FileManager.default.fileExists(atPath: memoryDirectory.appendingPathComponent("shared.sqlite3").path) else {
            return nil
        }
        return memoryDirectory
    }

    /// Captures `session` into the memory store when that store already exists. The transcript committed before this
    /// runs, so a failure here is dropped rather than reported.
    func captureMemory(_ session: StoredSession) async {
        guard let memoryDirectory = existingMemoryDirectory,
              let memory = try? MemoryStore(directory: memoryDirectory)
        else { return }
        _ = try? await memory.captureSession(session)
    }

    /// Starts the restart-time reconcile of `workspace` on a background task, or returns `nil` when no memory store
    /// exists yet. The task holds no session lock and starts no provider. Cancelling the returned task stops it between
    /// sessions. Its errors are dropped, as the Rust service drops them.
    public func startMemoryReconcile(workspace: URL) -> Task<Void, Never>? {
        guard let memoryDirectory = existingMemoryDirectory else { return nil }
        let sessions = self
        return Task.detached(priority: .background) {
            guard let memory = try? MemoryStore(directory: memoryDirectory) else { return }
            _ = try? await memory.reconcileWorkspace(sessions: sessions, workspace: workspace)
        }
    }
}
