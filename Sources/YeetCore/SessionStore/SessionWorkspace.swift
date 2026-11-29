import Foundation

/// The workspace identity marker, `.yeet/workspace.json` (spec §12.3). A session follows its folder through this id,
/// not through the folder's path, so the session still matches after the folder moves.
public enum SessionWorkspace {
    static let markerDirectory = ".yeet"
    static let markerFile = "workspace.json"

    /// The workspace id stored under `root`, or `nil` when there is none or it cannot be read.
    public static func readId(at root: URL) -> String? {
        let marker = root.appendingPathComponent(markerDirectory).appendingPathComponent(markerFile)
        guard let data = try? Data(contentsOf: marker),
              let document = try? JSONValue(parsing: data),
              case .string(let text)? = document["id"],
              let uuid = UUID(uuidString: text)
        else { return nil }
        return uuid.uuidString.lowercased()
    }

    /// Returns the workspace id, creating the marker when the workspace has none.
    ///
    /// The marker is published by a hard link to a fully written temporary file. The link fails if another creator
    /// already won, so readers never see a partial marker.
    public static func ensureId(at root: URL) throws -> String {
        if let existing = readId(at: root) {
            return existing
        }
        let directory = root.appendingPathComponent(markerDirectory, isDirectory: true)
        guard !PrivateFiles.isSymbolicLink(directory) else {
            throw SessionStoreError.symlinkedWorkspace(directory.path)
        }
        try PrivateFiles.prepareDirectory(directory)

        let id = UUID().uuidString.lowercased()
        let data = JSONValue.object([JSONMember("id", .string(id))]).prettyData()
        let marker = directory.appendingPathComponent(markerFile)
        let temporary = SessionFiles.temporaryURL(beside: marker, suffix: "tmp")
        defer { try? SessionFiles.removeIfExists(temporary) }
        try SessionFiles.writeNew(data, to: temporary)
        if try SessionFiles.linkExclusive(temporary, to: marker) {
            return id
        }
        if let existing = readId(at: root) {
            return existing
        }
        // Only a crash in an older, non-atomic writer leaves an unreadable marker. Replace it so the workspace opens.
        try SessionFiles.writePrivate(data, to: marker)
        guard let replaced = readId(at: root) else {
            throw SessionStoreError.workspaceMarkerUnreadable
        }
        return replaced
    }
}
