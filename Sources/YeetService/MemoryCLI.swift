import Foundation
import YeetCore

/// `yeet memory`, ported from `src/cli/memory.rs`. Local user management of the native memory store; no model is invoked.
/// Embedding profiles, cloud probing and managed local models are not in the Swift store yet, so `probe-cloud` and
/// `local` are refused by name and `profiles` lists none.
extension CLICommands {
    func memory(_ args: [String]) async throws -> [String] {
        if args.isEmpty || args == ["help"] || args == ["--help"] {
            return MemoryHelp.text.components(separatedBy: "\n")
        }
        let id = try SessionWorkspace.ensureId(at: workspace)
        let access = try MemoryAccess.localManagement(workspaceId: id)
        let store = try MemoryStore(directory: config.directory.appendingPathComponent("memory", isDirectory: true))
        let print = { (value: JSONValue) -> [String] in
            String(decoding: value.prettyData(), as: UTF8.self).components(separatedBy: "\n")
        }
        let page = { (page: MemoryPage) -> [String] in
            print(.object([
                JSONMember("records", .array(page.records.map(\.json))),
                JSONMember("nextCursor", page.nextCursor.map { .string($0) } ?? .null),
            ]))
        }

        switch args {
        case ["reconcile"]:
            let sessions = SessionStore(configDirectory: config.directory)
            let captured = try await store.reconcileWorkspace(sessions: sessions, workspace: workspace)
            return print(.object([
                JSONMember("captured", .integer(Int64(captured))),
                JSONMember("historicalBackfill", .bool(false)),
            ]))
        case ["list"]:
            return page(try await store.list(access, MemoryFilter()))
        case let a where a.count == 2 && (a[0] == "list" || a[0] == "search"):
            return page(try await store.list(access, MemoryFilter(query: a[1])))
        case let a where a.count == 2 && a[0] == "get":
            return print(try await store.get(access, id: a[1]).json)
        case let a where a.first == "save" && (a.count == 2 || (a.count == 3 && a[2] == "--local-only")):
            let record = try await store.save(access, SaveMemory(
                kind: .explicit, scope: .workspace(id), privacy: a.count == 3 ? .localOnly : .shared,
                text: try Self.readMemoryText(a[1]), tags: [], source: nil))
            return print(record.json)
        case let a where a.count == 4 && a[0] == "edit":
            let revision = try Self.parseUnsigned(a[2])
            return print(try await store.edit(access, id: a[1], revision: revision, text: try Self.readMemoryText(a[3]), tags: []).json)
        case let a where a.count == 4 && a[0] == "delete" && a[3] == "--confirm":
            try await store.delete(access, id: a[1], revision: try Self.parseUnsigned(a[2]))
            return print(.object([JSONMember("deleted", .string(a[1]))]))
        case let a where a.count == 4 && a[0] == "privacy" && a[3] == "local-only":
            return print(try await store.setPrivacy(
                access, id: a[1], revision: try Self.parseUnsigned(a[2]), privacy: .localOnly, confirmDeclassification: false).json)
        case let a where a.count == 5 && a[0] == "privacy" && a[3] == "shared" && a[4] == "--confirm-declassification":
            return print(try await store.setPrivacy(
                access, id: a[1], revision: try Self.parseUnsigned(a[2]), privacy: .shared, confirmDeclassification: true).json)
        case ["settings"]:
            return print(try await store.settings(workspaceId: id).json)
        case let a where a.count == 2 && a[0] == "settings":
            let text = try Self.readMemoryText(a[1])
            let settings = try MemorySettings(json: JSONValue(parsing: Data(text.utf8)))
            return print(try await store.updateSettings(access, settings).json)
        case ["profiles"]:
            return print(.array([]))
        case let a where a.first == "probe-cloud" || a.first == "local":
            throw CLIError("'memory \(a[0])' is not ported to the Swift harness yet")
        default:
            throw CLIError("invalid memory command; use `yeet memory help`")
        }
    }

    /// Reads at most 128 KiB from a file, or from stdin for `-`.
    private static func readMemoryText(_ path: String) throws -> String {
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
        guard let text = String(data: data, encoding: .utf8) else {
            throw CLIError("stream did not contain valid UTF-8")
        }
        return text
    }
}
