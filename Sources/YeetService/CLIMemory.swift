import Foundation
import YeetCore

/// `yeet memory ...`, as `src/cli/memory.rs`: local management of the native memory store, printed as pretty JSON.
/// Embedding profiles (probe-cloud, managed local models) are not part of the Swift store, so those commands fail with
/// the store's own "not supported" error instead of pretending to work.
extension CLICommands {
    func memory(_ args: [String]) async throws -> [String] {
        if args.isEmpty || args == ["help"] || args == ["--help"] {
            return MemoryHelp.text.components(separatedBy: "\n")
        }
        do {
            return try await memoryCommand(args)
        } catch let error as MemoryError {
            throw CLIError(error.description)
        }
    }

    private func memoryCommand(_ args: [String]) async throws -> [String] {
        let id = try SessionWorkspace.ensureId(at: workspace)
        let access = try MemoryAccess.localManagement(workspaceId: id)
        let store = try MemoryStore(directory: config.directory.appendingPathComponent("memory", isDirectory: true))
        func out(_ value: JSONValue) -> [String] {
            String(decoding: value.prettyData(), as: UTF8.self).components(separatedBy: "\n")
        }
        func revision(_ text: String) throws -> UInt64 {
            guard let value = UInt64(text) else { throw CLIError("invalid digit found in string") }
            return value
        }
        switch args {
        case ["reconcile"]:
            let sessions = SessionStore(configDirectory: config.directory)
            let captured = try await store.reconcileWorkspace(sessions: sessions, workspace: workspace)
            return out(.object([
                JSONMember("captured", .integer(Int64(captured))),
                JSONMember("historicalBackfill", .bool(false)),
            ]))
        case ["list"]:
            return out(try await store.list(access, MemoryFilter()).json)
        case let a where a.count == 2 && (a[0] == "list" || a[0] == "search"):
            return out(try await store.list(access, MemoryFilter(query: a[1])).json)
        case let a where a.count == 2 && a[0] == "get":
            return out(try await store.get(access, id: a[1]).json)
        case let a where a.first == "save" && (a.count == 2 || (a.count == 3 && a[2] == "--local-only")):
            let record = try await store.save(access, SaveMemory(
                kind: .explicit, scope: .workspace(id), privacy: a.count == 3 ? .localOnly : .shared,
                text: try Self.readMemoryText(a[1]), tags: [], source: nil))
            return out(record.json)
        case let a where a.count == 4 && a[0] == "edit":
            return out(try await store.edit(access, id: a[1], revision: try revision(a[2]),
                                            text: try Self.readMemoryText(a[3]), tags: []).json)
        case let a where a.count == 4 && a[0] == "delete" && a[3] == "--confirm":
            try await store.delete(access, id: a[1], revision: try revision(a[2]))
            return out(.object([JSONMember("deleted", .string(a[1]))]))
        case let a where a.count == 4 && a[0] == "privacy" && a[3] == "local-only":
            return out(try await store.setPrivacy(access, id: a[1], revision: try revision(a[2]),
                                                  privacy: .localOnly, confirmDeclassification: false).json)
        case let a where a.count == 5 && a[0] == "privacy" && a[3] == "shared" && a[4] == "--confirm-declassification":
            return out(try await store.setPrivacy(access, id: a[1], revision: try revision(a[2]),
                                                  privacy: .shared, confirmDeclassification: true).json)
        case ["settings"]:
            return out(try await store.settings(workspaceId: id).json)
        case let a where a.count == 2 && a[0] == "settings":
            let settings = try MemorySettings(json: JSONValue(parsing: Data(try Self.readMemoryText(a[1]).utf8)))
            return out(try await store.updateSettings(access, settings).json)
        case ["profiles"]:
            return ["[]"]
        case let a where a.first == "probe-cloud" || a.first == "local":
            if a == ["local", "catalog"] { return ["[]"] }
            throw MemoryError.embeddingProfilesUnsupported
        default:
            throw CLIError("invalid memory command; use `yeet memory help`")
        }
    }

    /// The text of FILE, or stdin for `-`, at most 128 KiB.
    static func readMemoryText(_ path: String) throws -> String {
        let limit = 128 * 1024
        let data: Data
        if path == "-" {
            data = FileHandle.standardInput.readData(ofLength: limit + 1)
        } else {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            if let size = attributes[.size] as? Int, size > limit { throw CLIError("input exceeds 128 KiB") }
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        }
        guard data.count <= limit else { throw CLIError("input exceeds 128 KiB") }
        return String(decoding: data, as: UTF8.self)
    }
}
