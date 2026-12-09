import Foundation
import GenericAI
import YeetCore

/// Read-only Files and Changes views for Remote clients (Rust `src/remote/workspace_views.rs`). Every path stays inside
/// the connection's workspace.
enum WorkspaceViews {
    static let previewLines = 200
    static let previewBytes = 64 * 1024

    /// Resolves a workspace-relative path, refusing absolute paths, `..`, and symlinks that leave the workspace.
    static func confined(_ workspace: URL, _ relative: String) throws -> URL {
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else {
            throw CommandError("path must be relative to the workspace")
        }
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let resolved = (relative.isEmpty ? root : root.appendingPathComponent(relative)).resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolved.path) else { throw CommandError("No such file or directory") }
        guard resolved.path == root.path || resolved.path.hasPrefix(root.path + "/") else {
            throw CommandError("path is outside the workspace")
        }
        return resolved
    }

    static func relativePath(_ url: URL, root: URL) -> String {
        url.path == root.path ? "" : String(url.path.dropFirst(root.path.count + 1))
    }

    static func unix(_ date: Date?) -> JSON { date.map { .int(Int($0.timeIntervalSince1970)) } ?? .null }

    static func permissions(_ mode: Int?) -> JSON {
        guard let mode else { return .null }
        return .string(String((0..<9).reversed().map { bit -> Character in
            guard mode & (1 << bit) != 0 else { return "-" }
            return bit % 3 == 2 ? "r" : bit % 3 == 1 ? "w" : "x"
        }))
    }

    static func files(workspace: URL, path: String, selected: String?) throws -> JSON {
        let manager = FileManager.default
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let directory = try confined(workspace, path)
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CommandError("not a directory")
        }
        let relative = relativePath(directory, root: root)
        let git = YeetCore.GitSnapshot.load(workspace: directory)
        let gitRoot = URL(fileURLWithPath: git.root).resolvingSymlinksInPath().standardizedFileURL
        // Changes keyed by path relative to `directory`.
        var changes: [String: String] = [:]
        for change in git.changes {
            let absolute = gitRoot.appendingPathComponent(change.path).standardizedFileURL.path
            if absolute.hasPrefix(directory.path + "/") { changes[String(absolute.dropFirst(directory.path.count + 1))] = change.status }
        }
        let names = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0 != ".git" }
        var rows: [(directory: Bool, name: String, json: JSON)] = []
        for name in names {
            let url = directory.appendingPathComponent(name)
            let attributes = (try? manager.attributesOfItem(atPath: url.path)) ?? [:]
            var childDirectory: ObjCBool = false
            manager.fileExists(atPath: url.path, isDirectory: &childDirectory)
            let isDir = childDirectory.boolValue
            let status: String? = isDir ? (changes.keys.contains { $0.hasPrefix(name + "/") } ? " M" : nil) : changes[name]
            let items = isDir ? JSON.int((try? manager.contentsOfDirectory(atPath: url.path).count) ?? 0) : .null
            rows.append((isDir, name, [
                "name": .string(name), "path": .string(relative.isEmpty ? name : relative + "/" + name), "directory": .bool(isDir),
                "size": .int((attributes[.size] as? Int) ?? 0), "items": items,
                "modified": unix(attributes[.modificationDate] as? Date), "status": .optional(status),
            ]))
        }
        rows.sort { $0.directory != $1.directory ? $0.directory : $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var info: JSON = .null
        if let selected {
            let file = try confined(workspace, selected)
            var fileIsDirectory: ObjCBool = false
            if manager.fileExists(atPath: file.path, isDirectory: &fileIsDirectory), !fileIsDirectory.boolValue,
               file.deletingLastPathComponent().standardizedFileURL.path == directory.path {
                let name = file.lastPathComponent
                let attributes = (try? manager.attributesOfItem(atPath: file.path)) ?? [:]
                let stats = git.changes.first { gitRoot.appendingPathComponent($0.path).standardizedFileURL.path == file.path }?.stats
                let (preview, lines) = Self.preview(file)
                info = [
                    "path": .string(relativePath(file, root: root)), "name": .string(name),
                    "size": .int((attributes[.size] as? Int) ?? 0),
                    "modified": unix(attributes[.modificationDate] as? Date), "created": unix(attributes[.creationDate] as? Date),
                    "permissions": permissions((attributes[.posixPermissions] as? NSNumber)?.intValue),
                    "preview": preview, "lines": .optional(lines), "status": .optional(changes[name]),
                    "added": .optional(stats?.added), "removed": .optional(stats?.removed),
                ]
            }
        }
        let parent: JSON = relative.isEmpty ? .null : .string((relative as NSString).deletingLastPathComponent)
        return [
            "root": .string(root.lastPathComponent), "path": .string(relative), "parent": parent,
            "branch": .string(git.message == nil ? git.branch : ""), "entries": .array(rows.map(\.json)),
            "selected": info["path"] ?? .null, "info": info,
        ]
    }

    /// The first lines of a text file and its line count. A binary file has no lines and a message instead.
    ///
    /// Reads at most `previewBytes` of content, so selecting a huge file does not load it whole just to show
    /// the first 200 lines. The line count is exact only within that prefix; a larger file reports the count
    /// in the prefix, which the clients already treat as a lower bound once `truncated` is set.
    static func preview(_ file: URL) -> (JSON, Int?) {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return (["lines": [], "truncated": false, "message": "The file cannot be read"], nil)
        }
        defer { try? handle.close() }
        // `readData(ofLength:)` returns fewer bytes at EOF and never more than asked; it is the
        // oldest Foundation spelling of a bounded read, so there is no newer-API risk here.
        let readData = handle.readData(ofLength: previewBytes)
        var data = readData
        // The prefix can end inside a multi-byte scalar; drop up to 3 trailing bytes so a large text
        // file is not misreported as binary just because the cut landed mid-character.
        var attempts = 0
        while attempts < 3, !data.isEmpty, String(data: data, encoding: .utf8) == nil {
            data.removeLast()
            attempts += 1
        }
        guard !readData.prefix(8192).contains(0), let text = String(data: data, encoding: .utf8) else {
            return (["lines": [], "truncated": false, "message": "Binary file"], nil)
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        let isTruncated = readData.count >= previewBytes
        let count = lines.count
        let truncated = count > previewLines || isTruncated
        let shown = lines.prefix(previewLines).map { JSON.string($0) }
        return (["lines": .array(Array(shown)), "truncated": .bool(truncated), "message": .null], count)
    }

    static func changes(workspace: URL, file: String?, full: Bool) -> JSON {
        let snapshot = YeetCore.GitSnapshot.load(workspace: workspace)
        let rows: [JSON] = snapshot.changes.map {
            ["path": .string($0.path), "status": .string($0.status), "added": .optional($0.stats?.added),
             "removed": .optional($0.stats?.removed)]
        }
        let selected = (file.flatMap { name in snapshot.changes.first { $0.path == name } } ?? snapshot.changes.first)
        var patch: [String] = []
        var message = snapshot.message
        if let change = selected {
            do {
                patch = try GitReview.patch(
                    root: snapshot.root, path: change.path, previousPath: change.previousPath, untracked: change.status == "??",
                    hasBase: !GitReview.identity(root: snapshot.root).base.isEmpty, full: full)
            } catch {
                message = error.message
            }
        }
        return [
            "root": .string(URL(fileURLWithPath: snapshot.root).lastPathComponent), "branch": .string(snapshot.branch),
            "files": .array(rows), "selected": .optional(selected?.path), "full": .bool(full),
            "patch": .array(patch.map { .string($0) }), "message": .optional(message),
        ]
    }
}
