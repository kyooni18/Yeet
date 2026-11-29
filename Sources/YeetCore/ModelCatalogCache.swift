import Foundation

/// A model in the catalog cache, as Rust's `ModelCatalogItem`. JSON keys are snake_case, as in Rust.
public struct ModelCatalogItem: Equatable, Sendable {
    public let id: String
    public let provider: String
    public let model: String
    public let contextLength: UInt64?

    public init(id: String, provider: String, model: String, contextLength: UInt64?) {
        self.id = id
        self.provider = provider
        self.model = model
        self.contextLength = contextLength
    }
}

/// Port of `model_catalog_cache` and `set_model_catalog_cache` in `src/config.rs`. The file is `model-catalog.json`.
extension ConfigStore {
    public var modelCatalogURL: URL {
        directory.appendingPathComponent("model-catalog.json")
    }

    /// The cached models in Rust's order. A malformed file reads as empty. Invalid entries are dropped, the rest sort by
    /// lowercased ASCII id, and an entry whose id repeats the previous kept entry is dropped.
    public func modelCatalogCache() throws -> [ModelCatalogItem] {
        try PrivateFiles.prepareDirectory(directory)
        guard FileManager.default.fileExists(atPath: modelCatalogURL.path) else { return [] }
        try PrivateFiles.setMode(modelCatalogURL, 0o600)
        let data = try Data(contentsOf: modelCatalogURL)
        guard let models = Self.decodeCatalog(data) else { return [] }
        return Self.normalizeCatalog(models)
    }

    /// Writes `models` as given. Like Rust, this neither filters nor sorts.
    public func setModelCatalogCache(_ models: [ModelCatalogItem]) throws {
        try PrivateFiles.prepareDirectory(directory)
        var data = Self.catalogJSON(models).prettyData()
        data.append(UInt8(ascii: "\n"))
        do {
            try PrivateFiles.replace(
                data,
                at: modelCatalogURL,
                tempName: ".model-catalog.json.\(ProcessInfo.processInfo.processIdentifier).tmp"
            )
        } catch let error as FileWriteError {
            throw ConfigError(error.description)
        }
    }

    /// Nil for anything that is not Rust's document shape, including a repeated known field, which serde rejects.
    private static func decodeCatalog(_ data: Data) -> [ModelCatalogItem]? {
        guard let json = try? JSONValue(parsing: data),
              case .object(let members) = json,
              !repeatsKnownField(members, ["version", "models"]) else { return nil }
        switch json["version"] {
        case nil, .unsignedInteger?: break
        case .integer(let number)? where number >= 0: break
        default: return nil
        }
        let entries: [JSONValue]
        switch json["models"] {
        case nil: entries = []
        case .array(let values)?: entries = values
        default: return nil
        }
        var models: [ModelCatalogItem] = []
        for entry in entries {
            guard let item = decodeItem(entry) else { return nil }
            models.append(item)
        }
        return models
    }

    private static func decodeItem(_ json: JSONValue) -> ModelCatalogItem? {
        guard case .object(let members) = json,
              !repeatsKnownField(members, ["id", "provider", "model", "context_length"]),
              case .string(let id)? = json["id"],
              case .string(let provider)? = json["provider"],
              case .string(let model)? = json["model"] else { return nil }
        let contextLength: UInt64?
        switch json["context_length"] {
        case nil, .null?: contextLength = nil
        case .unsignedInteger(let number)?: contextLength = number
        case .integer(let number)? where number >= 0: contextLength = UInt64(number)
        default: return nil
        }
        return ModelCatalogItem(id: id, provider: provider, model: model, contextLength: contextLength)
    }

    /// Rust's `retain`, then a stable sort by lowercased id, then `dedup_by`, which compares only adjacent entries.
    /// Ids compare by UTF-8 bytes, as Rust `String` does.
    private static func normalizeCatalog(_ models: [ModelCatalogItem]) -> [ModelCatalogItem] {
        let valid = models.enumerated().filter { entry in
            let item = entry.element
            return !item.id.isEmpty && !item.provider.isEmpty && !item.model.isEmpty
                && sameBytes(item.id, "\(item.provider)/\(item.model)")
        }
        let sorted = valid.sorted { lhs, rhs in
            let left = asciiLowercased(lhs.element.id), right = asciiLowercased(rhs.element.id)
            if utf8Precedes(left, right) { return true }
            if utf8Precedes(right, left) { return false }
            return lhs.offset < rhs.offset
        }
        var result: [ModelCatalogItem] = []
        for entry in sorted {
            if let last = result.last, sameBytes(last.id, entry.element.id) { continue }
            result.append(entry.element)
        }
        return result
    }

    private static func catalogJSON(_ models: [ModelCatalogItem]) -> JSONValue {
        let entries = models.map { item -> JSONValue in
            let contextLength = item.contextLength.map { JSONValue.unsignedInteger($0) } ?? JSONValue.null
            return .object([
                JSONMember("id", .string(item.id)),
                JSONMember("provider", .string(item.provider)),
                JSONMember("model", .string(item.model)),
                JSONMember("context_length", contextLength),
            ])
        }
        return .object([
            JSONMember("version", .unsignedInteger(1)),
            JSONMember("models", .array(entries)),
        ])
    }

    /// True when one of the `known` field names appears twice. Repeats of unknown keys are ignored, as in serde.
    private static func repeatsKnownField(_ members: [JSONMember], _ known: Set<String>) -> Bool {
        var seen = Set<String>()
        return members.contains { member in
            known.contains(member.key) && !seen.insert(member.key).inserted
        }
    }

    private static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }
}
