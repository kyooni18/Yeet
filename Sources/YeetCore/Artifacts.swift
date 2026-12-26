import Foundation
import GenericAI

/// Full tool output kept out of the transcript and read back by id, as the Rust session artifact store does: each artifact
/// is a `{id}.txt` content file and a `{id}.meta.json` record. A standalone store uses a private temporary directory.
public final class ArtifactStore: @unchecked Sendable {
    @TaskLocal static var current: ArtifactStore?

    let root: URL
    private let temporary: Bool

    public init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-artifacts-" + UUID().uuidString.lowercased(), isDirectory: true)
        temporary = true
    }

    init(sessionDirectory: URL) {
        root = sessionDirectory.appendingPathComponent("artifacts", isDirectory: true)
        temporary = false
    }

    deinit {
        if temporary { try? FileManager.default.removeItem(at: root) }
    }

    /// Stores `content` with its type, source and metadata, and returns the new artifact id.
    func store(_ content: String, kind: String, mediaType: String, source: String?, metadata: [String: Any]) throws -> String {
        try PrivateFiles.prepareDirectory(root)
        let id = UUID().uuidString.lowercased()
        let sourceValue: Any = source.map { $0 as Any } ?? NSNull()
        let record: [String: Any] = [
            "id": id, "kind": kind, "mediaType": mediaType, "source": sourceValue,
            "characters": content.unicodeScalars.count, "lines": ArtifactText.lineCount(content), "metadata": metadata,
        ]
        let textURL = contentURL(id)
        let recordURL = root.appendingPathComponent(id + ".meta.json")
        do {
            try Data(content.utf8).write(to: textURL, options: .atomic)
            try PrivateFiles.setMode(textURL, 0o600)
            try Data(ToolJSON.encode(record).utf8).write(to: recordURL, options: .atomic)
            try PrivateFiles.setMode(recordURL, 0o600)
        } catch {
            try? FileManager.default.removeItem(at: textURL)
            try? FileManager.default.removeItem(at: recordURL)
            throw error
        }
        return id
    }

    /// The record of an artifact. An id with content but no record reads as plain tool output, as the Rust store does.
    func info(_ id: String) throws -> [String: Any] {
        let key = try canonicalId(id)
        let recordURL = root.appendingPathComponent(key + ".meta.json")
        guard FileManager.default.fileExists(atPath: recordURL.path) else {
            guard FileManager.default.fileExists(atPath: contentURL(key).path) else { throw ArgumentError("unknown artifact: \(id)") }
            return ["id": key, "kind": "tool-output", "mediaType": "text/plain"]
        }
        guard let data = try? Data(contentsOf: recordURL),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ArgumentError("artifact record is unreadable: \(id)")
        }
        return record
    }

    /// Lines or a character page of the artifact, as `ArtifactText.page` returns them.
    func readPage(_ id: String, start: Int?, end: Int?, offset: Int, limit: Int) throws -> String {
        ArtifactText.page(try content(id), start: start, end: end, offset: offset, limit: limit)
    }

    func search(_ id: String, query: String, maxResults: Int) throws -> [String: Any] {
        try ArtifactText.search(try content(id), id: try canonicalId(id), query: query, maxResults: maxResults)
    }

    private func content(_ id: String) throws -> String {
        let key = try canonicalId(id)
        guard let data = try? Data(contentsOf: contentURL(key)) else { throw ArgumentError("unknown artifact: \(id)") }
        return String(decoding: data, as: UTF8.self)
    }

    private func contentURL(_ key: String) -> URL { root.appendingPathComponent(key + ".txt") }

    /// The canonical lowercase form, which names the files. Any other text is not an artifact id.
    private func canonicalId(_ id: String) throws -> String {
        guard let uuid = UUID(uuidString: id) else { throw ArgumentError("invalid artifact id: \(id)") }
        return uuid.uuidString.lowercased()
    }
}

/// The line and character rules of the Rust artifact stream: CRLF reads as LF, a line is the text between LFs, and
/// offsets count characters (Unicode scalars) across the selected lines with their separators.
enum ArtifactText {
    /// The text with CRLF read as LF. A lone CR stays.
    static func normalized(_ text: String) -> String { text.replacingOccurrences(of: "\r\n", with: "\n") }

    /// The lines of `text`: the pieces between LFs, without the empty piece after a final LF.
    static func lines(_ text: String) -> [String] {
        var pieces = normalized(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if pieces.last == "" { pieces.removeLast() }
        return pieces
    }

    static func lineCount(_ text: String) -> Int { lines(text).count }

    /// `read_artifact`: the selected lines (default 160 from `start`), read from `offset` for at most `limit` characters.
    /// The whole selection comes back as raw text when it fits; otherwise as a JSON page with `nextOffset`.
    static func page(_ text: String, start: Int?, end: Int?, offset: Int, limit: Int) -> String {
        let start = max(start ?? 1, 1)
        var end = end ?? (start > Int.max - 159 ? Int.max : start + 159)
        if end < start { end = start + max(end, 1) - 1 }
        let limit = min(max(limit, 1), 8192)
        let all = lines(text)
        guard start <= all.count else {
            return "[artifact has \(all.count) lines; startLine \(start) is past the end]"
        }
        let selected = Array(all[(start - 1)..<min(end, all.count)]).joined(separator: "\n")
        let total = selected.unicodeScalars.count
        if offset <= 0 && total <= limit { return selected }
        let chars = Array(selected.unicodeScalars)
        let from = min(max(offset, 0), total)
        let to = min(from + limit, total)
        var window = String.UnicodeScalarView()
        window.append(contentsOf: chars[from..<to])
        let next = max(offset, 0) + (to - from)
        let truncated = next < total
        return ToolJSON.encode([
            "content": String(window), "offset": max(offset, 0), "totalChars": total, "truncated": truncated,
            "nextOffset": truncated ? next : NSNull(),
            "hint": "Offsets are characters within the selected line range. Keep startLine/endLine unchanged when paging.",
        ])
    }

    /// `search_artifact`: the first match on each line, with up to 80 characters of context before it and at most 512
    /// characters of excerpt. Lines are matched in order until `maxResults` matches are found.
    static func search(_ text: String, id: String, query: String, maxResults: Int) throws -> [String: Any] {
        guard query.utf8.count <= 32 * 1024 else { throw ArgumentError("Artifact query exceeds 32768 bytes") }
        let needle = Array(query.unicodeScalars)
        var matches: [[String: Any]] = []
        var truncated = false
        let pieces = normalized(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for (index, piece) in pieces.enumerated() {
            if index == pieces.count - 1 && piece.isEmpty { break }
            let line = Array(piece.unicodeScalars)
            guard let matchEnd = needle.isEmpty ? 0 : firstMatchEnd(line, needle) else { continue }
            if matches.count >= maxResults { truncated = true; break }
            let start = max(0, matchEnd - (needle.count + 80))
            var excerpt = String.UnicodeScalarView()
            excerpt.append(contentsOf: line[start..<min(start + 512, line.count)])
            matches.append([
                "line": index + 1, "text": String(excerpt), "offset": start,
                "truncated": start > 0 || line.count > 512,
            ])
        }
        return ["artifactId": id, "matches": matches, "truncated": truncated]
    }

    /// The index just past the first occurrence of `needle` in `line`, by the KMP failure table so long lines stay linear.
    private static func firstMatchEnd(_ line: [Unicode.Scalar], _ needle: [Unicode.Scalar]) -> Int? {
        var failure = [Int](repeating: 0, count: needle.count)
        var prefix = 0
        for at in 1..<needle.count {
            while prefix > 0 && needle[at] != needle[prefix] { prefix = failure[prefix - 1] }
            if needle[at] == needle[prefix] { prefix += 1 }
            failure[at] = prefix
        }
        var matched = 0
        for (index, scalar) in line.enumerated() {
            while matched > 0 && scalar != needle[matched] { matched = failure[matched - 1] }
            if scalar == needle[matched] { matched += 1 }
            if matched == needle.count { return index + 1 }
        }
        return nil
    }
}

/// The artifact tools: `artifact_info`, `read_artifact` and `search_artifact`. They read only artifacts the store holds.
enum ArtifactTools {
    static func all(_ store: ArtifactStore) -> [Tool] { [info(store), read(store), search(store)] }

    private static func info(_ store: ArtifactStore) -> Tool {
        Tool("artifact_info",
             "Inspect artifact type, source, size, and parser/analysis metadata.",
             parameters: schema(#"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let id = a["id"]?.string else { throw ArgumentError("missing string argument id") }
            return ToolJSON.encode(try (ArtifactStore.current ?? store).info(id))
        }
    }

    private static func read(_ store: ArtifactStore) -> Tool {
        Tool("read_artifact",
             "Read lines from a stored artifact. Use a narrow line range or a small maxChars for large results. To continue within a range, use nextOffset as offset.",
             parameters: schema(#"{"type":"object","properties":{"id":{"type":"string"},"startLine":{"type":"integer","minimum":1},"endLine":{"type":"integer","minimum":1},"offset":{"type":"integer","minimum":0},"maxChars":{"type":"integer","minimum":1,"maximum":8192}},"required":["id"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let id = a["id"]?.string else { throw ArgumentError("missing string argument id") }
            return try (ArtifactStore.current ?? store).readPage(id, start: a["startLine"]?.int, end: a["endLine"]?.int,
                                                                offset: max(a["offset"]?.int ?? 0, 0), limit: a["maxChars"]?.int ?? 8192)
        }
    }

    private static func search(_ store: ArtifactStore) -> Tool {
        Tool("search_artifact",
             "Search an artifact for bounded excerpts; use read_artifact on matching lines for full text.",
             parameters: schema(#"{"type":"object","properties":{"id":{"type":"string"},"query":{"type":"string"},"maxResults":{"type":"integer","minimum":1,"maximum":50}},"required":["id","query"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let id = a["id"]?.string else { throw ArgumentError("missing string argument id") }
            guard let query = a["query"]?.string else { throw ArgumentError("missing string argument query") }
            let maxResults = min(max(a["maxResults"]?.int ?? 20, 1), 50)
            return ToolJSON.encode(try (ArtifactStore.current ?? store).search(id, query: query, maxResults: maxResults))
        }
    }

    private static func schema(_ text: String) -> Schema { .raw(JSON(parsing: text)!) }
}

/// The JSON text the tools return: sorted keys, unescaped slashes, and non-finite numbers as null, as serde_json writes them.
enum ToolJSON {
    static func encode(_ value: Any, pretty: Bool = false) -> String {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        let data = (try? JSONSerialization.data(withJSONObject: finite(value), options: options)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func finite(_ value: Any) -> Any {
        switch value {
        case let number as Double: return number.isFinite ? number : NSNull()
        case let number as Float: return number.isFinite ? number : NSNull()
        case let object as [String: Any]: return object.mapValues(finite)
        case let array as [Any]: return array.map(finite)
        default: return value
        }
    }
}
