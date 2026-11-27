import Foundation

/// The workspace registry (`workspaces.json`, Rust `WorkspaceRegistry`). It maps each workspace identity to the root it
/// was last seen at, so a listing can find a workspace whose folder has moved.
struct WorkspaceRegistry: Equatable {
    struct Entry: Equatable {
        var path: String
        var lastSeen: SessionTimestamp
    }

    var entries: [String: Entry]

    init(entries: [String: Entry] = [:]) {
        self.entries = entries
    }

    /// Reads the registry at `url`. A missing or malformed file reads as empty, as the Rust store does.
    static func load(from url: URL) -> WorkspaceRegistry {
        guard let data = try? Data(contentsOf: url),
              let document = try? JSONValue(parsing: data),
              case .object(let members)? = document["workspaces"]
        else { return WorkspaceRegistry() }
        var entries: [String: Entry] = [:]
        for member in members {
            guard case .string(let path)? = member.value["path"],
                  case .string(let stamp)? = member.value["lastSeen"],
                  let lastSeen = SessionTimestamp(rfc3339: stamp)
            else { return WorkspaceRegistry() }
            entries[member.key] = Entry(path: path, lastSeen: lastSeen)
        }
        return WorkspaceRegistry(entries: entries)
    }

    /// Pretty JSON with identities in UTF-8 order, as serde writes a `BTreeMap`.
    func encoded() -> Data {
        let members = entries.sorted { utf8Precedes($0.key, $1.key) }.map { item in
            JSONMember(item.key, .object([
                JSONMember("path", .string(item.value.path)),
                JSONMember("lastSeen", .string(item.value.lastSeen.serdeText)),
            ]))
        }
        return JSONValue.object([JSONMember("workspaces", .object(members))]).prettyData()
    }
}

/// Finds the location of each workspace identity during one listing (Rust `WorkspaceResolver`). An identity is located at
/// its registered path, or at the root a session recorded, but only while the marker there still carries that identity.
/// The listing's own workspace is registered at its current path. An identity that can no longer be found is dropped from
/// the registry. Its sessions stay on disk and show again once the workspace is opened from its new place.
struct WorkspaceResolver {
    let registryURL: URL
    let currentId: String
    let currentPath: String
    private(set) var registry: WorkspaceRegistry
    /// Per identity, the located path, or `nil` when it was not found. Each identity is searched once per listing.
    private var located: [String: String?]

    init(registryURL: URL, workspace: URL) throws {
        let path = try SessionFiles.canonicalPath(workspace)
        let id = try SessionWorkspace.ensureId(at: URL(fileURLWithPath: path, isDirectory: true))
        var registry = WorkspaceRegistry.load(from: registryURL)
        // Whatever used to live at this path has been replaced by the current workspace, so no other identity may keep
        // claiming it.
        registry.entries = registry.entries.filter { $0.key == id || $0.value.path != path }
        registry.entries[id] = WorkspaceRegistry.Entry(path: path, lastSeen: .now())
        self.registryURL = registryURL
        currentId = id
        currentPath = path
        self.registry = registry
        located = [id: path]
    }

    /// The identity and location of the workspace a session belongs to, or `nil` when no workspace can be found for it.
    mutating func resolve(workspaceId: String?, root: String) -> (id: String, path: String)? {
        guard let id = workspaceId ?? SessionWorkspace.readId(at: URL(fileURLWithPath: root, isDirectory: true)),
              let path = locate(id, hint: root)
        else { return nil }
        return (id, path)
    }

    private mutating func locate(_ id: String, hint: String) -> String? {
        if let cached = located[id] {
            return cached
        }
        let registered = registry.entries[id]
        let candidates = [registered?.path, hint].compactMap { $0 }
        let found = candidates
            .compactMap { try? SessionFiles.canonicalPath(URL(fileURLWithPath: $0, isDirectory: true)) }
            .first { SessionWorkspace.readId(at: URL(fileURLWithPath: $0, isDirectory: true)) == id }
        if let found {
            if registered?.path != found {
                registry.entries[id] = WorkspaceRegistry.Entry(path: found, lastSeen: registered?.lastSeen ?? .now())
            }
        } else if registered != nil {
            registry.entries[id] = nil
        }
        located.updateValue(found, forKey: id)
        return found
    }

    /// Writes the registry back. Every listing rewrites it, so the file reflects the last pass.
    func finish() throws {
        try SessionFiles.writePrivate(registry.encoded(), to: registryURL)
    }
}
