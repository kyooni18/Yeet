import Foundation

/// One session as `list` reports it: the fields the CLI prints, taken from the session's metadata.
public struct SessionSummary: Equatable, Sendable {
    public let id: String
    public let title: String
    public let model: String
    public let updatedAt: SessionTimestamp
    public let messageCount: Int
}

/// A workspace as the catalog reports it (Rust `WorkspaceSummary`). `path` is where the workspace was last found.
public struct WorkspaceSummary: Equatable, Sendable {
    public let id: String
    public let path: String
    public let displayName: String
    /// The newest session update in the workspace, or `nil` when it has no sessions.
    public let updatedAt: SessionTimestamp?
    public let sessionCount: Int
    public let isCurrent: Bool
}

/// The sessions of one workspace, most recently updated first (Rust `WorkspaceSessionGroup`).
public struct WorkspaceSessionGroup: Equatable, Sendable {
    public let workspaceId: String
    public let sessions: [SessionSummary]
}

/// Every workspace the store can find, with its sessions. The current workspace is listed even when it has none.
public struct WorkspaceCatalog: Equatable, Sendable {
    public let workspaces: [WorkspaceSummary]
    public let sessionGroups: [WorkspaceSessionGroup]
}

/// Listing the sessions of a workspace (Rust `SessionStore::list`, spec §12.3).
extension SessionStore {
    /// The sessions attached to `workspace`, most recently updated first.
    ///
    /// A session belongs to the workspace whose identity marker it records. A session with no recorded identity belongs
    /// to the workspace whose marker sits at the path it recorded. Sessions whose metadata cannot be read are skipped,
    /// as the Rust scan does. A session in the pre-version-4 layout is an error instead: its workspace cannot be known
    /// without reading that layout, and skipping it could hide the session the caller asked for.
    ///
    /// The listing also rewrites the workspace registry, as the Rust store does.
    public func list(workspace: URL) throws -> [SessionSummary] {
        var resolver = try openResolver(current: workspace)
        var owned: [SessionSummary] = []
        for record in try listRecords() {
            guard let owner = resolver.resolve(workspaceId: record.workspaceId, root: record.workspaceRoot),
                  owner.id == resolver.currentId
            else { continue }
            owned.append(record.summary)
        }
        try resolver.finish()
        return Self.newestFirst(owned)
    }

    /// The workspaces the store knows, with the current workspace first.
    public func listWorkspaces(current workspace: URL) throws -> [WorkspaceSummary] {
        try listWorkspaceCatalog(current: workspace).workspaces
    }

    /// Groups sessions by workspace identity rather than absolute path, so a moved workspace keeps its sessions and a
    /// deleted one drops out.
    public func listWorkspaceCatalog(current workspace: URL) throws -> WorkspaceCatalog {
        var resolver = try openResolver(current: workspace)
        let currentId = resolver.currentId
        var groups: [String: (path: String, sessions: [SessionSummary])] = [
            currentId: (path: resolver.currentPath, sessions: []),
        ]
        for record in try listRecords() {
            guard let owner = resolver.resolve(workspaceId: record.workspaceId, root: record.workspaceRoot) else {
                continue
            }
            groups[owner.id, default: (path: owner.path, sessions: [])].sessions.append(record.summary)
        }
        try resolver.finish()

        let summaries = groups.map { id, group in
            WorkspaceSummary(
                id: id,
                path: group.path,
                displayName: Self.displayName(of: group.path),
                updatedAt: group.sessions.map(\.updatedAt).max(),
                sessionCount: group.sessions.count,
                isCurrent: id == currentId)
        }.sorted(by: Self.workspaceOrder)
        let sessionGroups = summaries.map { summary in
            WorkspaceSessionGroup(
                workspaceId: summary.id,
                sessions: Self.newestFirst(groups[summary.id]?.sessions ?? []))
        }
        return WorkspaceCatalog(workspaces: summaries, sessionGroups: sessionGroups)
    }

    /// The ids of the session directories in the store. A pre-version-4 session is reported as an error, see `list`.
    private func sessionIds() throws -> [String] {
        var ids: [String] = []
        let root = directory.path
        for name in try FileManager.default.contentsOfDirectory(atPath: root) {
            let path = root + "/" + name
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                guard Self.isValidId(name) else { continue }
                if FileManager.default.fileExists(atPath: path + "/" + SessionLayout.manifestFile) {
                    ids.append(name)
                } else if FileManager.default.fileExists(atPath: path + "/metadata.json") {
                    throw SessionStoreError.legacyLayoutUnsupported(name)
                }
            } else if (name as NSString).pathExtension == "json" {
                let stem = (name as NSString).deletingPathExtension
                guard Self.isValidId(stem) else { continue }
                throw SessionStoreError.legacyLayoutUnsupported(stem)
            }
        }
        return ids
    }

    /// Every readable session record, in directory order. Sessions whose metadata cannot be read are skipped.
    ///
    /// A record is kept by the identity of its manifest file (inode, size and modification time). A manifest is replaced
    /// whole on every commit, so a listing only reads the sessions whose manifest changed since the last one, however many
    /// sessions the store holds: opening the picker, refreshing after a run and the startup scan stay quick.
    private func listRecords() throws -> [ListRecord] {
        defer { MessageCountCache.shared.save(to: messageCountsURL) }
        let ids = try sessionIds()
        let counts = MessageCountCache.shared
        counts.prepare(messageCountsURL)
        let root = directory.path
        var records = [ListRecord?](repeating: nil, count: ids.count)
        var missing: [(index: Int, id: String, stamp: ManifestStamp)] = []
        for (index, id) in ids.enumerated() {
            // Paths as strings: this loop runs for every session in the store on every listing.
            let manifest = root + "/" + id + "/" + SessionLayout.manifestFile
            guard let stamp = ManifestStamp(manifest) else {
                // The manifest went away since the directory was read: the session is gone.
                listRecordCache[id] = nil
                continue
            }
            if let cached = listRecordCache[id], cached.stamp == stamp {
                records[index] = cached.record
                // A conversation's count is only kept for digests a listing asked about, so ask again.
                if let digest = cached.digest { _ = counts.count(for: digest) }
            } else {
                missing.append((index, id, stamp))
            }
        }
        // Sessions removed since the last listing leave the cache.
        if listRecordCache.count > ids.count {
            let present = Set(ids)
            listRecordCache = listRecordCache.filter { present.contains($0.key) }
        }
        guard !missing.isEmpty else { return records.compactMap { $0 } }
        let directory = self.directory
        let countsURL = messageCountsURL
        let reads = Self.readListRecords(missing.map(\.id), directory: directory, countsURL: countsURL)
        for (offset, entry) in missing.enumerated() {
            let read = offset < reads.count ? reads[offset] : nil
            records[entry.index] = read?.record
            listRecordCache[entry.id] = CachedRecord(stamp: entry.stamp, record: read?.record, digest: read?.digest)
        }
        return records.compactMap { $0 }
    }

    /// Reads records for `ids` at once, one thread per session: each session's files are its own, and the store lock is
    /// shared. An unreadable record comes back nil, as `try?` did for each session.
    private nonisolated static func readListRecords(
        _ ids: [String], directory: URL, countsURL: URL
    ) -> [ReadRecord?] {
        guard !ids.isEmpty else { return [] }
        let results = ReadResults(count: ids.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: ids.count) { index in
            let read = try? readListRecord(ids[index], directory: directory, countsURL: countsURL)
            lock.lock()
            results.values[index] = read
            lock.unlock()
        }
        return results.values
    }

    /// Reads the metadata component of one session through the same hash-verified path as `load`. Only that component is
    /// read, so a damaged conversation does not hide the session from the list. `nil` means no committed metadata.
    private nonisolated static func readListRecord(
        _ id: String, directory: URL, countsURL: URL
    ) throws -> ReadRecord? {
        try withSessionLock(id, directory: directory, exclusive: false) { () throws -> ReadRecord? in
            let root = directory.appendingPathComponent(id, isDirectory: true)
            guard let manifestData = try Self.readIfPresent(root.appendingPathComponent(SessionLayout.manifestFile)) else {
                return nil
            }
            let manifest = try SessionManifest(data: manifestData)
            guard let digest = manifest.digests[.metadata] else { return nil }
            let objects = root.appendingPathComponent(SessionLayout.objectsDirectory, isDirectory: true)
            let metadata = try Self.readObject(digest, named: SessionComponent.metadata.rawValue, in: objects)
            let conversation = manifest.digests[.conversation]
            let count = messageCount(manifest, objects, countsURL: countsURL)
            return ReadRecord(record: ListRecord(id: id, metadata: metadata, messageCount: count), digest: conversation)
        }
    }

    /// The message count the list shows: the conversation's length in entries, as the spec and the Rust list show it. A
    /// conversation that cannot be read counts as empty, so it does not hide the session.
    ///
    /// A conversation object is named by the digest of its content, so a count found once for a digest holds for good. The
    /// counts are kept by digest, in memory and in a small file beside the sessions, and the list reads and parses only the
    /// conversations it has not counted before. Without that, every listing read every conversation in the store.
    private nonisolated static func messageCount(_ manifest: SessionManifest, _ objects: URL, countsURL: URL) -> Int {
        guard let digest = manifest.digests[.conversation] else { return 0 }
        if let known = MessageCountCache.shared.count(for: digest, file: countsURL) { return known }
        guard case .array(let entries)? = try? Self.readObject(digest, named: SessionComponent.conversation.rawValue,
                                                                in: objects)
        else { return 0 }
        MessageCountCache.shared.record(entries.count, for: digest)
        return entries.count
    }

    /// A manifest file's identity. A manifest is committed whole, so a different inode, size or modification time means
    /// the session may have changed and its record is read again. `stat` is called directly: the Foundation attributes
    /// call builds a dictionary and costs about fifty times as much, and a listing takes one stamp per session.
    struct ManifestStamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modifiedNanos: UInt64

        init?(_ path: String) {
            #if os(Windows)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let seconds = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            modifiedNanos = UInt64(max(seconds, 0) * 1_000_000_000)
            #else
            var info = stat()
            guard stat(path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return nil }
            #if canImport(Darwin)
            let modified = info.st_mtimespec
            #else
            let modified = info.st_mtim
            #endif
            inode = UInt64(info.st_ino)
            size = UInt64(max(info.st_size, 0))
            modifiedNanos = modified.tv_sec >= 0
                ? UInt64(modified.tv_sec) * 1_000_000_000 + UInt64(modified.tv_nsec) : 0
            #endif
        }
    }

    /// A record read for a listing, and the conversation digest its message count belongs to.
    struct ReadRecord: Sendable {
        let record: ListRecord?
        let digest: String?
    }

    /// A listing record kept until its manifest changes.
    struct CachedRecord {
        let stamp: ManifestStamp
        let record: ListRecord?
        let digest: String?
    }

    /// The records the threads of one listing read, gathered under a lock.
    private final class ReadResults: @unchecked Sendable {
        var values: [ReadRecord?]

        init(count: Int) {
            values = Array(repeating: nil, count: count)
        }
    }

    /// The file the message counts are kept in, in the config directory beside the sessions directory.
    private var messageCountsURL: URL {
        directory.deletingLastPathComponent().appendingPathComponent("session-counts.cache.json")
    }

    /// The registry sits in the config directory, beside the sessions directory (Rust `registry_path`).
    private var registryURL: URL {
        directory.deletingLastPathComponent().appendingPathComponent(SessionLayout.workspaceRegistryFile)
    }

    private func openResolver(current workspace: URL) throws -> WorkspaceResolver {
        try PrivateFiles.prepareDirectory(directory)
        return try WorkspaceResolver(registryURL: registryURL, workspace: workspace)
    }

    private static func isValidId(_ text: String) -> Bool {
        SessionLayout.isValidIdentifier(text)
    }

    /// Most recently updated first. Equal times fall back to the id, so the order is stable.
    private static func newestFirst(_ sessions: [SessionSummary]) -> [SessionSummary] {
        sessions.sorted { lhs, rhs in
            lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : lhs.id < rhs.id
        }
    }

    /// The current workspace first, then the most recently updated, then display name and path in UTF-8 order.
    private static func workspaceOrder(_ lhs: WorkspaceSummary, _ rhs: WorkspaceSummary) -> Bool {
        if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
        if lhs.updatedAt != rhs.updatedAt { return isNewer(lhs.updatedAt, than: rhs.updatedAt) }
        if lhs.displayName != rhs.displayName { return utf8Precedes(lhs.displayName, rhs.displayName) }
        return utf8Precedes(lhs.path, rhs.path)
    }

    /// Whether `lhs` is a later update than `rhs`. A workspace with no sessions has no update, so it sorts after any
    /// workspace that has one.
    private static func isNewer(_ lhs: SessionTimestamp?, than rhs: SessionTimestamp?) -> Bool {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): return lhs > rhs
        case (_?, nil): return true
        default: return false
        }
    }

    /// The last path component, or the whole path when there is none, as the Rust catalog names a workspace.
    private static func displayName(of path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// The metadata fields the listing reads. A record missing any of them is unreadable.
    struct ListRecord: Sendable {
        let summary: SessionSummary
        let workspaceId: String?
        let workspaceRoot: String

        init?(id: String, metadata: JSONValue, messageCount: Int) {
            guard case .string(let title)? = metadata["title"],
                  case .string(let model)? = metadata["model"],
                  case .string(let stamp)? = metadata["updatedAt"],
                  let updatedAt = SessionTimestamp(rfc3339: stamp),
                  case .string(let root)? = metadata["workspaceRoot"]
            else { return nil }
            switch metadata["workspaceId"] {
            case .string(let value)?: workspaceId = value
            case .null?, nil: workspaceId = nil
            default: return nil
            }
            summary = SessionSummary(
                id: id, title: title, model: model, updatedAt: updatedAt, messageCount: messageCount)
            workspaceRoot = root
        }
    }
}

/// The conversation lengths the session list has counted, by the digest of the conversation object. Shared by every store in
/// the process and kept in a file between runs. A count is a display hint, so a cache file that cannot be read or written is
/// ignored.
final class MessageCountCache: @unchecked Sendable {
    static let shared = MessageCountCache()

    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var loaded: Set<URL> = []
    private var dirty = false
    /// The digests a listing asked about since the last save. A save keeps only these, so counts of conversations that
    /// were since rewritten fall away.
    private var touched: Set<String> = []

    /// Loads the counts kept at `file`, once per process. A listing reads its sessions after one call of this, instead of
    /// hashing the file's URL for every session.
    func prepare(_ file: URL) {
        lock.lock()
        defer { lock.unlock() }
        loadLocked(file)
    }

    private func loadLocked(_ file: URL) {
        if !loaded.contains(file) {
            loaded.insert(file)
            if let data = try? Data(contentsOf: file),
               let stored = try? JSONDecoder().decode([String: Int].self, from: data) {
                counts.merge(stored) { current, _ in current }
            }
        }
    }

    func count(for digest: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        touched.insert(digest)
        return counts[digest]
    }

    func count(for digest: String, file: URL) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        loadLocked(file)
        touched.insert(digest)
        return counts[digest]
    }

    func record(_ count: Int, for digest: String) {
        lock.lock()
        defer { lock.unlock() }
        counts[digest] = count
        dirty = true
    }

    func save(to file: URL) {
        lock.lock()
        let kept = counts.filter { touched.contains($0.key) }
        let changed = dirty || kept.count != counts.count
        counts = kept
        touched = []
        dirty = false
        lock.unlock()
        guard changed else { return }
        let snapshot = kept
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? PrivateFiles.replace(data, at: file, tempName: ".session-counts.\(UUID().uuidString).tmp")
    }
}
