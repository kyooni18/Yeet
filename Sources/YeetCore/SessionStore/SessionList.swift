import Foundation

/// One session as `list` reports it: the fields the CLI prints, taken from the session's metadata.
public struct SessionSummary: Equatable, Sendable {
    public let id: String
    public let title: String
    public let model: String
    public let updatedAt: SessionTimestamp
}

/// Listing the sessions of a workspace (Rust `SessionStore::list`, spec §12.3).
extension SessionStore {
    /// The sessions attached to `workspace`, most recently updated first.
    ///
    /// A session belongs to the workspace whose identity marker it records. A session with no recorded identity belongs
    /// to the workspace whose marker sits at the path it recorded. Sessions whose metadata cannot be read are skipped,
    /// as the Rust scan does. A session in the pre-version-4 layout is an error instead: its workspace cannot be known
    /// without reading that layout, and skipping it could hide the session the caller asked for.
    public func list(workspace: URL) throws -> [SessionSummary] {
        try PrivateFiles.prepareDirectory(directory)
        let root = URL(fileURLWithPath: try SessionFiles.canonicalPath(workspace), isDirectory: true)
        let currentId = try SessionWorkspace.ensureId(at: root)

        var sessions: [SessionSummary] = []
        for id in try sessionIds() {
            guard let record = try? readListRecord(id) else { continue }
            let owner = record.workspaceId
                ?? SessionWorkspace.readId(at: URL(fileURLWithPath: record.workspaceRoot, isDirectory: true))
            if owner == currentId {
                sessions.append(record.summary)
            }
        }
        return sessions.sorted { lhs, rhs in
            lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : lhs.id < rhs.id
        }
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

    /// Reads the metadata component of one session through the same hash-verified path as `load`. Only that component is
    /// read, so a damaged conversation does not hide the session from the list. `nil` means no committed metadata.
    private func readListRecord(_ id: String) throws -> ListRecord? {
        try withSessionLock(id, exclusive: false) { () throws -> ListRecord? in
            let root = directory.appendingPathComponent(id, isDirectory: true)
            guard let manifestData = try Self.readIfPresent(root.appendingPathComponent(SessionLayout.manifestFile)),
                  let digest = try SessionManifest(data: manifestData).digests[.metadata]
            else { return nil }
            let objects = root.appendingPathComponent(SessionLayout.objectsDirectory, isDirectory: true)
            let metadata = try Self.readObject(digest, named: SessionComponent.metadata.rawValue, in: objects)
            return ListRecord(id: id, metadata: metadata)
        }
    }

    private static func isValidId(_ text: String) -> Bool {
        (try? SessionLayout.validateId(text)) != nil
    }

    /// The metadata fields `list` reads. A record missing any of them is unreadable.
    private struct ListRecord {
        let summary: SessionSummary
        let workspaceId: String?
        let workspaceRoot: String

        init?(id: String, metadata: JSONValue) {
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
            summary = SessionSummary(id: id, title: title, model: model, updatedAt: updatedAt)
            workspaceRoot = root
        }
    }
}
