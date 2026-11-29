import Foundation

/// The outcome of exporting a session (Rust `SessionExportResult`).
public struct SessionExportResult: Equatable, Sendable {
    public let sessionId: String
    /// Where the archive was published.
    public let path: String
    /// Lowercase hex SHA-256 of the archive bytes.
    public let sha256: String
    public let bytes: UInt64
    /// Whether the session directory was removed. That happens only when the caller asks for it.
    public let sourceDeleted: Bool
}

/// Session export and archival (Rust `session_store/export.rs`).
///
/// An export is an uncompressed tar of the session directory. It is written under a temporary name, read back and
/// verified, and only then renamed into place. Deleting the source moves it to `trash` after the archive is published,
/// so a failed deletion never leaves the only copy unreachable.
extension SessionStore {
    /// Exports `id` to `destination`, or to `<config>/exports/<id>.tar` when none is given. The archive must be a new file
    /// outside the session's own directory, and the active session is never deleted.
    public func exportSession(
        _ id: String,
        to destination: URL? = nil,
        deleteSource: Bool,
        activeSessionId: String? = nil
    ) throws -> SessionExportResult {
        try withSessionLock(id, exclusive: true) {
            try exportUnlocked(id, to: destination, deleteSource: deleteSource, activeSessionId: activeSessionId)
        }
    }

    /// Whether an entry is left out of every export: macOS metadata, earlier exports, and the export folder itself
    /// (Rust `ignored_archive_name`).
    static func isIgnoredArchiveName(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == "exports"
            || name.hasSuffix(".tar") || name.hasSuffix(".tar.gz")
    }

    private func exportUnlocked(
        _ id: String, to destination: URL?, deleteSource: Bool, activeSessionId: String?
    ) throws -> SessionExportResult {
        let root = directory.appendingPathComponent(id, isDirectory: true)
        guard let manifestData = try Self.readIfPresent(root.appendingPathComponent(SessionLayout.manifestFile)) else {
            throw SessionStoreError.sessionNotFound(id)
        }
        if deleteSource && activeSessionId == id {
            throw SessionStoreError.activeSessionDeletion(id)
        }
        let rootAttributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard (rootAttributes[.type] as? FileAttributeType) == .typeDirectory else {
            throw SessionStoreError.archiveEntryUnsupported(root.path)
        }
        // An interrupted save can leave views from a generation that was never committed. Verify the committed
        // generation, then point every view at it, so the archive holds exactly what the manifest commits.
        _ = try loadUnlocked(id)
        try materializeCommitted(root, manifest: try SessionManifest(data: manifestData))

        let target = try exportTarget(id, to: destination, root: root)
        let archive = try publishArchive(of: root, id: id, to: target)
        var sourceDeleted = false
        if deleteSource {
            try quarantineSource(root, destination: target)
            sourceDeleted = true
        }
        return SessionExportResult(
            sessionId: id,
            path: target.path,
            sha256: SessionFiles.digest(archive),
            bytes: UInt64(archive.count),
            sourceDeleted: sourceDeleted)
    }

    /// Points each component view at its committed object, or removes the view when the generation has no such component.
    private func materializeCommitted(_ root: URL, manifest: SessionManifest) throws {
        let objects = root.appendingPathComponent(SessionLayout.objectsDirectory, isDirectory: true)
        for component in SessionComponent.allCases {
            let view = root.appendingPathComponent(component.rawValue)
            if let digest = manifest.digests[component] {
                try PrivateFiles.prepareDirectory(view.deletingLastPathComponent())
                try SessionFiles.materialize(objects.appendingPathComponent(digest), at: view)
            } else {
                try SessionFiles.removeIfExists(view)
            }
        }
    }

    /// The absolute, normalized destination. It must be a new file outside the session's own directory.
    private func exportTarget(_ id: String, to destination: URL?, root: URL) throws -> URL {
        let exports = directory.deletingLastPathComponent().appendingPathComponent("exports", isDirectory: true)
        try PrivateFiles.prepareDirectory(exports)
        let target = (destination ?? exports.appendingPathComponent("\(id).tar")).standardizedFileURL
        let rootPaths = [
            root.standardizedFileURL.path,
            (try? SessionFiles.canonicalPath(root)) ?? root.standardizedFileURL.path,
        ]
        guard !rootPaths.contains(where: { target.path == $0 || target.path.hasPrefix($0 + "/") }) else {
            throw SessionStoreError.exportInsideSession
        }
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw SessionStoreError.exportDestinationExists(target.path)
        }
        try PrivateFiles.prepareDirectory(target.deletingLastPathComponent())
        return target
    }

    /// Writes the archive beside `target`, reads it back and verifies it, and renames it into place. Returns the bytes
    /// that were published. A failed attempt leaves no temporary file behind.
    private func publishArchive(of root: URL, id: String, to target: URL) throws -> Data {
        let temporary = SessionFiles.temporaryURL(beside: target, suffix: "tmp")
        do {
            try writeArchive(of: root, id: id, to: temporary)
            let archive = try Data(contentsOf: temporary)
            try verifyArchive(archive, id: id)
            try SessionFiles.commit(temporary, to: target)
            return archive
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func writeArchive(of root: URL, id: String, to file: URL) throws {
        try Data().write(to: file, options: .withoutOverwriting)
        try PrivateFiles.setMode(file, 0o600)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let writer = SessionArchive.Writer(handle: handle)
        try appendTree(root, as: id, to: writer)
        try writer.finish()
        try handle.synchronize()
    }

    /// Appends `source` and everything under it. Children are sorted by name, as the Rust export sorts them, so the same
    /// session exports to the same bytes.
    private func appendTree(_ source: URL, as name: String, to writer: SessionArchive.Writer) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        try writer.appendDirectory(name, mode: Self.mode(attributes), modified: Self.modified(attributes))
        let children = try FileManager.default.contentsOfDirectory(atPath: source.path)
            .sorted { utf8Precedes($0, $1) }
        for child in children where !Self.isIgnoredArchiveName(child) {
            let path = source.appendingPathComponent(child)
            let archived = "\(name)/\(child)"
            let childAttributes = try FileManager.default.attributesOfItem(atPath: path.path)
            let type = childAttributes[.type] as? FileAttributeType
            if type == .typeDirectory {
                try appendTree(path, as: archived, to: writer)
            } else if type == .typeRegular {
                try writer.appendFile(
                    archived,
                    contents: Data(contentsOf: path),
                    mode: Self.mode(childAttributes),
                    modified: Self.modified(childAttributes))
            } else {
                // Symbolic links and devices would archive something other than the session, so they are refused.
                throw SessionStoreError.archiveEntryUnsupported(path.path)
            }
        }
    }

    /// Reads the archive back as the reader will see it: the session's required files are present, and no excluded
    /// metadata leaked in.
    private func verifyArchive(_ archive: Data, id: String) throws {
        let names = try SessionArchive.entryNames(in: archive)
        guard names.contains("\(id)/metadata.json"), names.contains("\(id)/conversation.json") else {
            throw SessionStoreError.archiveVerificationFailed("required session files are missing")
        }
        let leaked = names.contains { name in
            Self.isIgnoredArchiveName(String(name.split(separator: "/").last ?? ""))
        }
        guard !leaked else {
            throw SessionStoreError.archiveVerificationFailed("excluded metadata leaked into the export")
        }
    }

    /// Moves the session directory into `trash` and removes it. Called only after the archive is published.
    private func quarantineSource(_ root: URL, destination: URL) throws {
        let trashRoot = directory.deletingLastPathComponent().appendingPathComponent("trash", isDirectory: true)
        try PrivateFiles.prepareDirectory(trashRoot)
        let trash = trashRoot.appendingPathComponent(
            "\(root.lastPathComponent)-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.moveItem(at: root, to: trash)
        } catch {
            throw SessionStoreError.exportSourceNotRemoved(destination: destination.path, source: root.path)
        }
        do {
            try FileManager.default.removeItem(at: trash)
        } catch {
            throw SessionStoreError.exportSourceNotRemoved(destination: destination.path, source: trash.path)
        }
    }

    private static func mode(_ attributes: [FileAttributeKey: Any]) -> UInt16 {
        let bits = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        return UInt16(truncatingIfNeeded: bits) & 0o7777
    }

    private static func modified(_ attributes: [FileAttributeKey: Any]) -> Int64 {
        let seconds = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Int64(min(max(seconds, 0), 8_000_000_000))
    }
}
