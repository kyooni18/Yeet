import Foundation
import YeetCore

/// `yeet memory`, ported from `src/cli/memory.rs`. Local user management of the native memory store, embedding
/// profiles, explicit cloud probing and managed local models (downloaded only with `--download`).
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
            return print(.array(try await store.profiles().map(\.json)))
        case let a where a.count == 4 && a[0] == "probe-cloud" && a[3] == "--allow-cloud":
            let endpoint = try await Harness(settingsDirectory: config.directory).embeddingEndpoint(a[2])
            let profile = try await CloudEmbeddings.probeProfile(id: a[1], model: a[2], endpoint: endpoint, session: .shared)
            try await store.registerProfile(access, profile)
            return print(profile.json)
        case let a where a.first == "local":
            return try await localModel(Array(a.dropFirst()), store: store, access: access, print: print)
        default:
            throw CLIError("invalid memory command; use `yeet memory help`")
        }
    }

    private func localModel(_ a: [String], store: MemoryStore, access: MemoryAccess,
                            print: (JSONValue) -> [String]) async throws -> [String] {
        let models = ManagedModels(root: config.directory.appendingPathComponent("memory-models", isDirectory: true))
        switch a {
        case ["catalog"]:
            return print(.array(LocalModelManifest.catalog.map(\.json)))
        case let a where a.count == 2 && a[0] == "status":
            return print(try models.status(a[1]).json)
        case let a where a.count == 3 && a[0] == "install" && a[2] == "--download":
            var last: [String: UInt64] = [:]
            let status = try await models.install(a[1]) { name, done, total in
                if done == total || done >= (last[name] ?? 0) + 4 * 1024 * 1024 {
                    last[name] = done
                    FileHandle.standardError.write(Data("\(name): \(done)/\(total) bytes\n".utf8))
                }
            }
            return print(status.json)
        case let a where a.count == 3 && a[0] == "remove" && a[2] == "--confirm":
            try models.remove(a[1])
            return print(try models.status(a[1]).json)
        case let a where a.count == 3 && a[0] == "validate":
            let embedder = try LocalEmbedder(models: models, modelId: a[1], profileId: a[2])
            let v = try embedder.embed(["A puppy plays with a dog.", "A dog and puppy are playing.",
                                        "Database transaction durability."])
            let dot = { (x: [Float], y: [Float]) in zip(x, y).reduce(0.0) { $0 + Double($1.0) * Double($1.1) } }
            let related = dot(v[0], v[1]), unrelated = dot(v[0], v[2])
            guard related > unrelated else { throw CLIError("local model retrieval fixture failed") }
            try await store.registerProfile(access, embedder.profile)
            return print(.object([
                JSONMember("state", .string("ready")), JSONMember("profile", embedder.profile.json),
                JSONMember("relatedSimilarity", .double(related)), JSONMember("unrelatedSimilarity", .double(unrelated)),
            ]))
        case let a where a.count == 3 && a[0] == "index":
            let embedder = try LocalEmbedder(models: models, modelId: a[1], profileId: a[2])
            try await store.registerProfile(access, embedder.profile)
            var indexed = 0
            var blocked: [JSONValue] = []
            var cursor: String?
            repeat {
                let page = try await store.list(access, MemoryFilter(after: cursor, limit: 100))
                for record in page.records {
                    do {
                        let chunks = try embedder.chunks(record.text)
                        var leaves: [EmbeddedLeaf] = []
                        for start in stride(from: 0, to: chunks.count, by: 64) {
                            let batch = Array(chunks[start..<min(start + 64, chunks.count)])
                            let vectors = try embedder.embed(batch.map(\.text))
                            leaves += zip(batch, vectors).map { EmbeddedLeaf(start: $0.start, end: $0.end, text: $0.text, vector: $1) }
                        }
                        try await store.putVectors(access, id: record.id, revision: record.revision,
                                                   profile: embedder.profile, leaves: leaves)
                        indexed += 1
                    } catch {
                        blocked.append(.string(record.id))
                    }
                }
                cursor = page.nextCursor
            } while cursor != nil
            return print(.object([
                JSONMember("indexed", .integer(Int64(indexed))), JSONMember("blocked", .array(blocked)),
                JSONMember("note", .string("Complete model-aware leaf coverage; no text is silently truncated.")),
            ]))
        case let a where a.count == 4 && a[0] == "recall":
            let embedder = try LocalEmbedder(models: models, modelId: a[1], profileId: a[2])
            let vector = try embedder.embed([a[3]])[0]
            let hits = try await store.recall(access, query: a[3], semantic: (embedder.profile, vector), limit: 10)
            return print(.array(hits.map(\.json)))
        default:
            throw CLIError("invalid local model command; use `yeet memory help`")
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
