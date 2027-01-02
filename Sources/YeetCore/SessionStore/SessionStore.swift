import Foundation

/// The session store: one directory per session, committed by a manifest and guarded by file locks (spec §12.3).
///
/// Every operation takes the store lock shared, then the session lock: exclusive for writes, shared for reads. The
/// actor serializes calls within one process; the file locks serialize processes. Locks are always taken in that order,
/// so two operations cannot deadlock.
public actor SessionStore {
    /// `<config>/sessions`, the directory holding one subdirectory per session plus the lock files.
    public nonisolated let directory: URL
    /// The listing records this process has read, by session id. A record is reused while its manifest is unchanged; see
    /// `listRecords` in the listing extension. Internal only so that extension can keep it.
    var listRecordCache: [String: CachedRecord] = [:]

    public init(configDirectory: URL) {
        directory = configDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    /// Stores tool output beside the session's model history so its locators survive reopening.
    public nonisolated func artifacts(for id: String) throws -> ArtifactStore {
        try SessionLayout.validateId(id)
        return ArtifactStore(sessionDirectory: directory.appendingPathComponent(id, isDirectory: true))
    }

    /// Archived compaction windows beside the session's model history so they survive reopening.
    public nonisolated func contextArchive(for id: String) throws -> ContextWindowArchive {
        try SessionLayout.validateId(id)
        let context = directory.appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("context", isDirectory: true)
        return ContextWindowArchive(root: context)
    }

    /// Creates the store directory, private to the user. Rust's `prepare` also migrates legacy layouts, backfills workspace
    /// ids, and sweeps stale materialization links. Those steps are not ported: this store reads only the current layout.
    public func prepare() throws {
        try PrivateFiles.prepareDirectory(directory)
    }

    public func save(_ session: StoredSession) async throws {
        try withSessionLock(session.id, exclusive: true) {
            try saveUnlocked(session)
        }
        // The transcript has committed and its locks are released, so memory capture runs now. It is best effort.
        await captureMemory(session)
    }

    public func load(_ id: String) throws -> StoredSession {
        try withSessionLock(id, exclusive: false) {
            try loadUnlocked(id)
        }
    }

    /// Renames a session. The title is trimmed and must be a single line.
    public func rename(_ id: String, title: String) throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SessionStoreError.sessionNameEmpty }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw SessionStoreError.sessionNameMultiline
        }
        try withSessionLock(id, exclusive: true) {
            var session = try loadUnlocked(id)
            session.title = trimmed
            session.updatedAt = .now()
            try saveUnlocked(session)
        }
    }

    /// Attaches a session to the workspace at `workspace`, creating the workspace marker there if needed. Paths and
    /// context roots from the old workspace are dropped.
    public func moveToWorkspace(_ id: String, to workspace: URL) throws {
        try SessionLayout.validateId(id)
        guard FileManager.default.fileExists(atPath: workspace.path) else {
            throw SessionStoreError.workspaceMissing
        }
        guard (try? workspace.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw SessionStoreError.workspaceNotDirectory
        }
        let root = try SessionFiles.canonicalPath(workspace)
        try withSessionLock(id, exclusive: true) {
            var session = try loadUnlocked(id)
            let workspaceId = try SessionWorkspace.ensureId(at: URL(fileURLWithPath: root, isDirectory: true))
            guard session.workspaceId != workspaceId else { throw SessionStoreError.alreadyInWorkspace }
            session.workspaceRoot = root
            session.workspaceId = workspaceId
            session.workingDirectory = nil
            session.contextRoots = []
            session.updatedAt = .now()
            try saveUnlocked(session)
        }
    }

    // MARK: - Locking

    /// Runs `body` while holding the store lock (shared) and the session lock. Both are released when `body` returns
    /// or throws, because the lock objects live until `withExtendedLifetime` ends.
    nonisolated func withSessionLock<Output>(_ id: String, exclusive: Bool, _ body: () throws -> Output) throws -> Output {
        try Self.withSessionLock(id, directory: directory, exclusive: exclusive, body)
    }

    /// The same lock around `body` for a caller that runs off the actor, such as a listing that reads sessions in parallel.
    nonisolated static func withSessionLock<Output>(
        _ id: String, directory: URL, exclusive: Bool, _ body: () throws -> Output
    ) throws -> Output {
        try SessionLayout.validateId(id)
        try PrivateFiles.prepareDirectory(directory)
        let storeLock = try SessionFileLock(
            directory.appendingPathComponent(SessionLayout.storeLockFile), exclusive: false)
        let sessionLock = try SessionFileLock(
            directory.appendingPathComponent(SessionLayout.sessionLockFile(id)), exclusive: exclusive)
        return try withExtendedLifetime((storeLock, sessionLock)) {
            try body()
        }
    }

    /// Claims session `id` for a run, in this process or another. The claim is an exclusive lock on a file beside the
    /// session, so it is held until released or until the process holding it ends. A detached run keeps its claim while its
    /// window is gone. Throws `SessionStoreError.sessionRunning` while another run holds the claim.
    ///
    /// A busy lock is retried for a moment, because `isRunInProgress` holds the lock for an instant while it looks. A probe
    /// that is not retried passes `retrying: false`.
    public func claimRun(_ id: String, retrying: Bool = true) async throws -> SessionRunClaim {
        try SessionLayout.validateId(id)
        try PrivateFiles.prepareDirectory(directory)
        let url = directory.appendingPathComponent(SessionLayout.runLockFile(id))
        var attempts = 0
        while true {
            do {
                return SessionRunClaim(try SessionFileLock(url, exclusive: true, waiting: false))
            } catch is SessionFileLockBusy {
                attempts += 1
                guard retrying, attempts < 10 else { throw SessionStoreError.sessionRunning(id) }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Which of `ids` a run holds right now, in this process or another: one probe per id, without a task hop between
    /// them, so a picker listing hundreds of sessions stays quick. `isRunInProgress` answers the same for one id.
    public func runningSessionIDs(_ ids: [String]) -> Set<String> {
        var running: Set<String> = []
        for id in ids {
            guard (try? SessionLayout.validateId(id)) != nil else { continue }
            let url = directory.appendingPathComponent(SessionLayout.runLockFile(id))
            do {
                let claim = SessionRunClaim(try SessionFileLock(url, exclusive: true, waiting: false))
                withExtendedLifetime(claim) {}
            } catch is SessionFileLockBusy {
                running.insert(id)
            } catch {
                continue
            }
        }
        return running
    }

    /// Whether a run holds session `id`, in this process or another. The probe takes the claim and lets it go at once.
    public func isRunInProgress(_ id: String) async -> Bool {
        do {
            _ = try await claimRun(id, retrying: false)
            return false
        } catch SessionStoreError.sessionRunning {
            return true
        } catch {
            return false
        }
    }


    // MARK: - Commit

    /// Writes every component as a content-addressed object, points each component's view at it, and then commits
    /// by replacing the manifest. Only the manifest rename changes what a reader sees.
    func saveUnlocked(_ session: StoredSession) throws {
        let root = directory.appendingPathComponent(session.id, isDirectory: true)
        try PrivateFiles.prepareDirectory(root)
        for name in ["tasks", "debates", "runs", SessionLayout.objectsDirectory] {
            try PrivateFiles.prepareDirectory(root.appendingPathComponent(name, isDirectory: true))
        }
        let objects = root.appendingPathComponent(SessionLayout.objectsDirectory, isDirectory: true)

        var digests: [SessionComponent: String] = [:]
        for (component, value) in session.componentValues() {
            let data = value.prettyData()
            let digest = SessionFiles.digest(data)
            let object = objects.appendingPathComponent(digest)
            if !FileManager.default.fileExists(atPath: object.path) {
                try SessionFiles.writePrivate(data, to: object)
            }
            try PrivateFiles.setMode(object, 0o400)
            try SessionFiles.materialize(object, at: root.appendingPathComponent(component.rawValue))
            digests[component] = digest
        }
        // A component absent from this generation must not keep a view from an older one.
        for component in SessionComponent.allCases where digests[component] == nil {
            try SessionFiles.removeIfExists(root.appendingPathComponent(component.rawValue))
        }
        try SessionFiles.writePrivate(
            SessionManifest(digests: digests).encoded(),
            to: root.appendingPathComponent(SessionLayout.manifestFile))
        Self.collectUnreferencedObjects(in: objects, keeping: Set(digests.values))
    }

    /// Deletes objects that no committed generation references. Best effort: a leftover object is harmless, and a
    /// failed cleanup must not turn a committed save into an error.
    private static func collectUnreferencedObjects(in objects: URL, keeping referenced: Set<String>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: objects.path) else { return }
        for name in names where !referenced.contains(name) {
            try? FileManager.default.removeItem(at: objects.appendingPathComponent(name))
        }
    }

    // MARK: - Reading

    func loadUnlocked(_ id: String) throws -> StoredSession {
        let root = directory.appendingPathComponent(id, isDirectory: true)
        guard let manifestData = try Self.readIfPresent(root.appendingPathComponent(SessionLayout.manifestFile)) else {
            throw missingManifestError(id, root: root)
        }
        let manifest = try SessionManifest(data: manifestData)
        let objects = root.appendingPathComponent(SessionLayout.objectsDirectory, isDirectory: true)

        var values: [SessionComponent: JSONValue] = [:]
        for component in SessionComponent.allCases {
            guard let digest = manifest.digests[component] else {
                if component.isRequired {
                    throw SessionStoreError.manifestMissingComponent(component.rawValue)
                }
                continue
            }
            values[component] = try Self.readObject(digest, named: component.rawValue, in: objects)
        }
        return try StoredSession(
            metadata: values[.metadata] ?? .null,
            conversation: values[.conversation] ?? .null,
            modelHistory: values[.modelHistory] ?? .null,
            runs: values[.runs],
            retainedDebateKnowledge: values[.retainedKnowledge],
            debate: values[.debateState])
    }

    /// A session without a manifest is either absent or stored in a layout this build cannot read yet. Such a layout
    /// is reported rather than guessed at.
    private func missingManifestError(_ id: String, root: URL) -> SessionStoreError {
        let legacyPaths = [
            root.appendingPathComponent("metadata.json"),
            root.appendingPathComponent("current"),
            directory.appendingPathComponent("\(id).json"),
        ]
        if legacyPaths.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            return .legacyLayoutUnsupported(id)
        }
        return .sessionNotFound(id)
    }

    /// Reads an object by its manifest digest. Content whose hash differs from the digest is rejected, even if it
    /// parses, so a modified view cannot pass as committed state.
    static func readObject(_ digest: String, named name: String, in objects: URL) throws -> JSONValue {
        guard isDigest(digest) else { throw SessionStoreError.invalidObjectDigest(name) }
        guard let data = try readIfPresent(objects.appendingPathComponent(digest)) else {
            throw SessionStoreError.missingObject(name)
        }
        guard SessionFiles.digest(data) == digest else {
            throw SessionStoreError.objectChecksumMismatch(name)
        }
        do {
            return try JSONValue(parsing: data)
        } catch {
            throw SessionStoreError.invalidField(name)
        }
    }

    /// Reads `url` if it exists. Any other failure is thrown, so a damaged file is never mistaken for a missing one.
    static func readIfPresent(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    /// Lowercase hex SHA-256: exactly 64 characters, so a digest can never name a path outside `.objects`.
    private static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
}
