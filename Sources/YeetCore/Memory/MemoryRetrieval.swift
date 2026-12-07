import Foundation

/// One recall result with its fused rank score (Rust `MemoryHit`).
public struct MemoryHit: Sendable {
    public var record: MemoryRecord
    public var rankScore: Double

    public var json: JSONValue {
        .object([JSONMember("record", record.json), JSONMember("rankScore", .double(rankScore))])
    }
}

/// A byte range of a record's text with its embedding (Rust `(Chunk, Vec<f32>)`).
public struct EmbeddedLeaf: Sendable {
    public var start: Int
    public var end: Int
    public var text: String
    public var vector: [Float]

    public init(start: Int, end: Int, text: String, vector: [Float]) {
        self.start = start
        self.end = end
        self.text = text
        self.vector = vector
    }
}

/// Encoder-specific vector storage and bounded hybrid retrieval, ported from `Harness/memory/retrieval.rs`. No network
/// access: callers authorize inputs before asking an embedding backend.
extension MemoryStore {
    /// Profiles are immutable. A different fingerprint needs a new ID rather than overwriting a live vector space.
    public func registerProfile(_ access: MemoryAccess, _ profile: EmbeddingProfile) throws {
        guard access.management else { throw MemoryError.managementRequired }
        _ = try profile.fingerprint()
        try database.transaction {
            if let old = try MemoryStore.storedProfile(database, id: profile.id) {
                guard old == profile else { throw MemoryError.invalid("profile_immutable: use a new profile ID") }
            } else {
                try database.run("INSERT INTO profiles VALUES (?,?)", [.text(profile.id), .text(compactText(profile.json))])
            }
        }
    }

    public func profiles() throws -> [EmbeddingProfile] {
        try database.rows("SELECT body FROM profiles ORDER BY id").map {
            guard let body = MemoryStore.sqlText($0.first) else { throw MemoryError.corrupt("profile body is missing") }
            return try EmbeddingProfile(json: memoryJSON(parsing: body))
        }
    }

    /// Stores complete leaf coverage of the exact still-active revision. A late response cannot undo an edit, move or
    /// deletion.
    public func putVectors(_ access: MemoryAccess, id: String, revision: UInt64, profile: EmbeddingProfile,
                           leaves: [EmbeddedLeaf]) throws {
        guard access.management else { throw MemoryError.managementRequired }
        guard !leaves.isEmpty, leaves.count <= 1024 else { throw MemoryError.invalid("invalid embedding leaf count") }
        let fingerprint = try profile.fingerprint()
        try database.transaction {
            guard let registered = try MemoryStore.storedProfile(database, id: profile.id) else { throw MemoryError.notFound }
            guard registered == profile else { throw MemoryError.invalid("profile_mismatch") }
            guard var record = try MemoryStore.findRecord(database, id: id), access.allows(record.scope, record.privacy) else {
                throw MemoryError.notFound
            }
            guard record.revision == revision else { throw MemoryError.revisionConflict }
            guard record.privacy != .localOnly || profile.execution == .managedLocal else {
                throw MemoryError.invalid("local_only_blocked")
            }
            let schema = record.privacy.schema
            try database.run("DELETE FROM \(schema).vectors WHERE id=? AND fingerprint=?", [.text(id), .text(fingerprint)])
            let bytes = Array(record.text.utf8)
            var covered = 0
            for leaf in leaves {
                guard leaf.start <= covered, leaf.end > covered, leaf.end <= bytes.count,
                      Array(leaf.text.utf8) == Array(bytes[leaf.start..<leaf.end]) else {
                    throw MemoryError.invalid("invalid embedding source coverage")
                }
                try validateEmbeddingVectors([leaf.vector], count: 1, dimensions: profile.dimensions)
                try database.run("INSERT INTO \(schema).vectors VALUES (?,?,?,?,?,?)", [
                    .text(id), try MemoryStore.sqlInteger(revision), .text(fingerprint),
                    .integer(Int64(leaf.start)), .integer(Int64(leaf.end)),
                    .text(compactText(.array(leaf.vector.map { .double(Double($0)) }))),
                ])
                covered = leaf.end
            }
            guard covered == bytes.count else { throw MemoryError.invalid("incomplete embedding source coverage") }
            try database.run("UPDATE \(schema).jobs SET status='ready' WHERE id=? AND revision=?",
                             [.text(id), try MemoryStore.sqlInteger(revision)])
            record.indexingStatus = "ready"
            try database.run("UPDATE \(schema).records SET body=? WHERE id=? AND revision=?",
                             [.text(compactText(record.json)), .text(id), try MemoryStore.sqlInteger(revision)])
        }
    }

    /// Fuses lexical (BM25) and, with `semantic`, vector ranks by reciprocal rank. Similarity is never compared across
    /// encoders: the query vector must come from this exact profile.
    public func recall(_ access: MemoryAccess, query: String, semantic: (profile: EmbeddingProfile, vector: [Float])?,
                       limit: Int) throws -> [MemoryHit] {
        let limit = min(max(limit, 1), 20)
        guard query.utf8.count <= 1024 else { throw MemoryError.queryTooLarge }
        let stop: Set<String> = ["the", "and", "for", "are", "was", "with", "that", "this", "what", "how", "our", "you",
                                 "can", "does", "have", "from", "please"]
        let terms = query.split { !($0.isLetter || $0.isNumber || $0 == "_") }
            .filter { $0.unicodeScalars.count > 1 && !stop.contains($0.lowercased()) }
            .prefix(32).map { "\"\($0)\"" }
        var hits: [String: MemoryHit] = [:]
        let settings = try MemoryStore.readSettings(database, workspaceId: access.workspaceId)
        if !terms.isEmpty {
            for privacy in [Privacy.shared, .localOnly] {
                if privacy == .localOnly && !access.management { continue }
                let schema = privacy.schema
                let rows = try database.rows("""
                    SELECT r.body FROM \(schema).search JOIN \(schema).records r ON r.id=search.id
                    WHERE search MATCH ?1 AND r.body IS NOT NULL AND (r.workspace=?2 OR r.workspace='')
                    AND (?3=1 OR (r.kind='explicit' AND ?4=1) OR (r.kind='whole-session' AND ?5=1))
                    ORDER BY bm25(search),r.id LIMIT 100
                    """, [
                        .text(terms.joined(separator: " OR ")), .text(access.workspaceId),
                        .integer(access.management ? 1 : 0), .integer(settings.explicit.enabled ? 1 : 0),
                        .integer(settings.wholeSession.enabled ? 1 : 0),
                    ])
                for (rank, row) in rows.enumerated() {
                    guard let body = MemoryStore.sqlText(row.first) else { continue }
                    let record = try MemoryRecord(json: memoryJSON(parsing: body))
                    hits[record.id] = MemoryHit(record: record, rankScore: 1 / (60 + Double(rank)))
                }
            }
        }
        if let (profile, vector) = semantic {
            try validateEmbeddingVectors([vector], count: 1, dimensions: profile.dimensions)
            let fingerprint = try profile.fingerprint()
            var candidates: [(Double, MemoryRecord)] = []
            for privacy in [Privacy.shared, .localOnly] {
                if privacy == .localOnly && (!access.management || profile.execution != .managedLocal) { continue }
                let schema = privacy.schema
                let rows = try database.rows("""
                    SELECT r.body,v.vector FROM \(schema).vectors v JOIN \(schema).records r ON r.id=v.id AND r.revision=v.revision
                    WHERE r.body IS NOT NULL AND (r.workspace=?1 OR r.workspace='') AND v.fingerprint=?2 LIMIT 10001
                    """, [.text(access.workspaceId), .text(fingerprint)])
                guard rows.count <= 10000 else {
                    throw MemoryError.invalid("semantic_search_capacity: narrow the corpus or rebuild a scalable index")
                }
                for row in rows {
                    guard let body = MemoryStore.sqlText(row.first), let values = MemoryStore.sqlText(row.last) else { continue }
                    let record = try MemoryRecord(json: memoryJSON(parsing: body))
                    if (try? MemoryStore.authorizeKind(database, access, record.kind)) == nil { continue }
                    if !access.management && settings.kind(record.kind).sharedProfileId != profile.id { continue }
                    let stored = try MemoryStore.vector(values)
                    try validateEmbeddingVectors([stored], count: 1, dimensions: profile.dimensions)
                    candidates.append((cosine(vector, stored), record))
                }
            }
            candidates.sort { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.id < $1.1.id }
            var seen = Set<String>()
            candidates = candidates.filter { seen.insert($0.1.id).inserted }
            for (rank, (_, record)) in candidates.prefix(100).enumerated() {
                hits[record.id, default: MemoryHit(record: record, rankScore: 0)].rankScore += 1 / (60 + Double(rank))
            }
        }
        let ranked = hits.values.sorted { $0.rankScore != $1.rankScore ? $0.rankScore > $1.rankScore : $0.record.id < $1.record.id }
        // Fence moves and deletions between candidate generation and return.
        return ranked.prefix(limit).filter { hit in
            (try? get(access, id: hit.record.id)).map { $0.revision == hit.record.revision } ?? false
        }
    }

    static func storedProfile(_ database: MemoryDatabase, id: String) throws -> EmbeddingProfile? {
        guard let body = sqlText(try database.rows("SELECT body FROM profiles WHERE id=?", [.text(id)]).first?.first) else {
            return nil
        }
        return try EmbeddingProfile(json: memoryJSON(parsing: body))
    }

    static func vector(_ text: String) throws -> [Float] {
        guard case .array(let items) = try memoryJSON(parsing: text) else { throw MemoryError.corrupt("vector is not an array") }
        return try items.map {
            switch $0 {
            case .double(let d): return Float(d)
            case .integer(let i): return Float(i)
            case .unsignedInteger(let u): return Float(u)
            default: throw MemoryError.corrupt("vector value is not a number")
            }
        }
    }
}

private func cosine(_ a: [Float], _ b: [Float]) -> Double {
    var dot = 0.0, na = 0.0, nb = 0.0
    for (x, y) in zip(a, b) {
        dot += Double(x) * Double(y)
        na += Double(x) * Double(x)
        nb += Double(y) * Double(y)
    }
    return dot / (na.squareRoot() * nb.squareRoot())
}
