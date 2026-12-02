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
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let url = directory.appendingPathComponent(name)
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                guard Self.isValidId(name) else { continue }
                if FileManager.default.fileExists(atPath: url.appendingPathComponent(SessionLayout.manifestFile).path) {
                    ids.append(name)
                } else if FileManager.default.fileExists(atPath: url.appendingPathComponent("metadata.json").path) {
                    throw SessionStoreError.legacyLayoutUnsupported(name)
                }
            } else if url.pathExtension == "json" {
                let stem = url.deletingPathExtension().lastPathComponent
                guard Self.isValidId(stem) else { continue }
                throw SessionStoreError.legacyLayoutUnsupported(stem)
            }
        }
        return ids
    }

    /// Every readable session record, in directory order. Sessions whose metadata cannot be read are skipped.
    private func listRecords() throws -> [ListRecord] {
        defer { MessageCountCache.shared.save(to: messageCountsURL) }
        return try sessionIds().compactMap { try? readListRecord($0) }
    }

    /// Reads the metadata component of one session through the same hash-verified path as `load`. Only that component is
    /// read, so a damaged conversation does not hide the session from the list. `nil` means no committed metadata.
    private func readListRecord(_ id: String) throws -> ListRecord? {
        try withSessionLock(id, exclusive: false) { () throws -> ListRecord? in
            let root = directory.appendingPathComponent(id, isDirectory: true)
            guard let manifestData = try Self.readIfPresent(root.appendingPathComponent(SessionLayout.manifestFile)) else {
                return nil
            }
            let manifest = try SessionManifest(data: manifestData)
            guard let digest = manifest.digests[.metadata] else { return nil }
            let objects = root.appendingPathComponent(SessionLayout.objectsDirectory, isDirectory: true)
            let metadata = try Self.readObject(digest, named: SessionComponent.metadata.rawValue, in: objects)
            return ListRecord(id: id, metadata: metadata, messageCount: messageCount(manifest, objects))
        }
    }

    /// The message count the list shows: the conversation's length in entries, as the spec and the Rust list show it. A
    /// conversation that cannot be read counts as empty, so it does not hide the session.
    ///
    /// A conversation object is named by the digest of its content, so a count found once for a digest holds for good. The
    /// counts are kept by digest, in memory and in a small file beside the sessions, and the list reads and parses only the
    /// conversations it has not counted before. Without that, every listing read every conversation in the store.
    private func messageCount(_ manifest: SessionManifest, _ objects: URL) -> Int {
        guard let digest = manifest.digests[.conversation] else { return 0 }
        if let known = MessageCountCache.shared.count(for: digest, file: messageCountsURL) { return known }
        guard case .array(let entries)? = try? Self.readObject(digest, named: SessionComponent.conversation.rawValue,
                                                                in: objects)
        else { return 0 }
        MessageCountCache.shared.record(entries.count, for: digest)
        return entries.count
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
        (try? SessionLayout.validateId(text)) != nil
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
    private struct ListRecord {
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

    func count(for digest: String, file: URL) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if !loaded.contains(file) {
            loaded.insert(file)
            if let data = try? Data(contentsOf: file),
               let stored = try? JSONDecoder().decode([String: Int].self, from: data) {
                counts.merge(stored) { current, _ in current }
            }
        }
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
