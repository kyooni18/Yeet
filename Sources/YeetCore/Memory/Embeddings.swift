import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where an embedding profile's vectors are computed (Rust `EmbeddingExecution`).
public enum EmbeddingExecution: String, Sendable {
    case cloud
    case managedLocal = "managed-local"
}

/// An immutable encoder definition (Rust `EmbeddingProfile`). Vectors are only ever compared within one fingerprint.
public struct EmbeddingProfile: Equatable, Sendable {
    public var id: String
    public var execution: EmbeddingExecution
    public var model: String
    /// Endpoint identity returned by transport, not a secret URL.
    public var source: String
    public var resolvedModel: String
    public var dimensions: Int
    public var preprocessingRevision: String

    public init(id: String, execution: EmbeddingExecution, model: String, source: String, resolvedModel: String,
                dimensions: Int, preprocessingRevision: String) {
        self.id = id
        self.execution = execution
        self.model = model
        self.source = source
        self.resolvedModel = resolvedModel
        self.dimensions = dimensions
        self.preprocessingRevision = preprocessingRevision
    }

    /// SHA-256 over the compact JSON tuple `[execution, model, source, resolvedModel, dimensions, preprocessing]`, the
    /// bytes serde writes in Rust, so profiles registered by either build share a vector space.
    public func fingerprint() throws -> String {
        let validID = !id.isEmpty && id.utf8.count <= 128
            && id.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 || $0 == 46 }
        guard validID, !source.isEmpty, !model.isEmpty, !resolvedModel.isEmpty, !preprocessingRevision.isEmpty,
              (1...65536).contains(dimensions) else { throw MemoryError.invalid("invalid embedding profile") }
        let identity = JSONValue.array([
            .string(execution.rawValue), .string(model), .string(source), .string(resolvedModel),
            .integer(Int64(dimensions)), .string(preprocessingRevision),
        ])
        return SessionFiles.digest(identity.compactData())
    }

    public var json: JSONValue {
        .object([
            JSONMember("id", .string(id)),
            JSONMember("execution", .string(execution.rawValue)),
            JSONMember("model", .string(model)),
            JSONMember("source", .string(source)),
            JSONMember("resolvedModel", .string(resolvedModel)),
            JSONMember("dimensions", .integer(Int64(dimensions))),
            JSONMember("preprocessingRevision", .string(preprocessingRevision)),
        ])
    }

    init(json: JSONValue) throws {
        let fields = try MemoryFields(json, "profile")
        try fields.rejectUnknown(["id", "execution", "model", "source", "resolvedModel", "dimensions", "preprocessingRevision"])
        guard let execution = EmbeddingExecution(rawValue: try fields.string("execution")) else {
            throw MemoryError.corrupt("profile.execution is invalid")
        }
        let dimensions = try fields.unsigned("dimensions")
        guard dimensions <= 65536 else { throw MemoryError.corrupt("profile.dimensions is out of range") }
        self.init(id: try fields.string("id"), execution: execution, model: try fields.string("model"),
                  source: try fields.string("source"), resolvedModel: try fields.string("resolvedModel"),
                  dimensions: Int(dimensions), preprocessingRevision: try fields.string("preprocessingRevision"))
    }
}

/// `count` vectors of `dimensions` finite values each, none all-zero (Rust `validate_vectors`).
public func validateEmbeddingVectors(_ vectors: [[Float]], count: Int, dimensions: Int) throws {
    guard count > 0, count <= 64, (1...65536).contains(dimensions), vectors.count == count else {
        throw MemoryError.invalid("invalid embedding shape")
    }
    guard vectors.allSatisfy({ v in v.count == dimensions && v.allSatisfy(\.isFinite) && v.contains { $0 != 0 } }) else {
        throw MemoryError.invalid("invalid embedding values")
    }
}

/// One provider embedding response (Rust `EmbeddingBatch`, TypeScript `EmbeddingResult`).
public struct EmbeddingBatch: Sendable {
    public var model: String
    public var resolvedModel: String
    public var source: String
    public var vectors: [[Float]]
}

/// An embeddings endpoint behind a provider's existing credential: OpenAI-compatible `/embeddings`, or Gemini
/// `batchEmbedContents`.
public struct EmbeddingEndpoint: Sendable {
    public enum Format: String, Sendable { case openai, gemini }
    public var baseURL: String
    public var headers: [String: String]
    public var format: Format

    public init(baseURL: String, headers: [String: String], format: Format) {
        self.baseURL = baseURL
        self.headers = headers
        self.format = format
    }
}

public enum CloudEmbeddings {
    /// Calls the endpoint (`fetchEmbeddings` in `RuntimeSource/src/embeddings.ts`). Text and vectors are never logged.
    /// `providerModel` is the model without its provider prefix; `model` is the full `provider/model` the batch reports.
    public static func fetch(_ endpoint: EmbeddingEndpoint, model: String, providerModel: String, input: [String],
                             session: URLSession = .shared) async throws -> EmbeddingBatch {
        guard (1...64).contains(input.count),
              input.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf16.count <= 32000 }) else {
            throw MemoryError.invalid("Embedding input must contain 1..64 nonempty strings of at most 32000 characters")
        }
        let bare = providerModel.hasPrefix("models/") ? String(providerModel.dropFirst(7)) : providerModel
        let url: String
        let body: [String: Any]
        switch endpoint.format {
        case .gemini:
            let escaped = bare.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))) ?? bare
            url = "\(endpoint.baseURL)/models/\(escaped):batchEmbedContents"
            body = ["requests": input.map { ["model": "models/\(bare)", "content": ["parts": [["text": $0]]]] }]
        case .openai:
            url = "\(endpoint.baseURL)/embeddings"
            body = ["model": providerModel, "input": input, "encoding_format": "float"]
        }
        guard let target = URL(string: url) else { throw MemoryError.invalid("invalid embedding endpoint") }
        var request = URLRequest(url: target, timeoutInterval: 60)
        request.httpMethod = "POST"
        for (k, v) in endpoint.headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw MemoryError.invalid("Embedding request failed (\(status))")
        }
        let raw = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        var vectors: [[Any]]
        switch endpoint.format {
        case .gemini:
            vectors = ((raw["embeddings"] as? [[String: Any]]) ?? []).map { ($0["values"] as? [Any]) ?? [] }
        case .openai:
            guard let rows = raw["data"] as? [[String: Any]] else { throw MemoryError.invalid("Embedding response has no data") }
            let sorted = rows.sorted { (($0["index"] as? Int) ?? -1) < (($1["index"] as? Int) ?? -1) }
            guard sorted.enumerated().allSatisfy({ $0.element["index"] as? Int == $0.offset }) else {
                throw MemoryError.invalid("Embedding indices are missing or duplicated")
            }
            vectors = sorted.map { ($0["embedding"] as? [Any]) ?? [] }
        }
        let parsed: [[Float]] = vectors.map { $0.compactMap { ($0 as? NSNumber).flatMap { $0 is Bool ? nil : $0.floatValue } } }
        let dimensions = parsed.first?.count ?? 0
        guard parsed.count == input.count, (1...65536).contains(dimensions),
              zip(parsed, vectors).allSatisfy({ $0.count == $1.count && $0.count == dimensions && $0.allSatisfy(\.isFinite) && $0.contains { $0 != 0 } })
        else { throw MemoryError.invalid("Invalid embedding vectors or dimensions") }
        return EmbeddingBatch(model: model, resolvedModel: (raw["model"] as? String) ?? model,
                              source: SessionFiles.digest(Data("\(endpoint.format.rawValue)\0\(endpoint.baseURL)".utf8)),
                              vectors: parsed)
    }

    /// Validates a cloud encoder with a bundled, non-sensitive fixture only (Rust `probe_cloud_profile`). No memory,
    /// history or search query is ever sent. The caller has the user's permission to contact the endpoint.
    public static func probeProfile(id: String, model: String, endpoint: EmbeddingEndpoint,
                                    session: URLSession = .shared) async throws -> EmbeddingProfile {
        guard !id.isEmpty, let slash = model.firstIndex(of: "/") else {
            throw MemoryError.invalid("profile ID and provider/model are required")
        }
        let input = ["Yeet embedding compatibility probe: document.", "Yeet embedding compatibility probe: query."]
        let batch = try await fetch(endpoint, model: model, providerModel: String(model[model.index(after: slash)...]),
                                    input: input, session: session)
        let dimensions = batch.vectors.first?.count ?? 0
        try validateEmbeddingVectors(batch.vectors, count: 2, dimensions: dimensions)
        guard batch.model == model else { throw MemoryError.invalid("embedding model mismatch") }
        let profile = EmbeddingProfile(id: id, execution: .cloud, model: model, source: batch.source,
                                       resolvedModel: batch.resolvedModel, dimensions: dimensions,
                                       preprocessingRevision: "plain-text-v1")
        _ = try profile.fingerprint()
        return profile
    }
}
