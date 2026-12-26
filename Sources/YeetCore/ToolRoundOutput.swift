import GenericAI

/// Bounds the UTF-8 text in one model-facing tool round. Attachments travel separately.
enum ToolRoundOutput {
    private static let singleLimit = 20 * 1024
    private static let roundLimit = 12 * 1024
    private static let previewLimit = 8 * 1024
    private static let shortLocatorBytes = "[read_artifact 00000000-0000-0000-0000-000000000000]".utf8.count

    static func bound(_ results: [ToolResult], store: ArtifactStore) -> [ToolResult] {
        let text = results.map(\.text)
        var remaining = budget(for: results.count)
        if !results.isEmpty, remaining / results.count < shortLocatorBytes {
            // An unusually wide round cannot fit a locator in every result. One shared index
            // keeps every result recoverable without exceeding the same aggregate limit.
            guard text.reduce(0, { $0 + $1.utf8.count }) > remaining else { return results }
            return archiveRound(results, text: text, store: store)
        }
        return results.enumerated().map { index, result in
            let share = remaining / (results.count - index)
            let output = text[index]
            guard output.utf8.count > share else {
                remaining -= output.utf8.count
                return result
            }
            let visible = archive(output, tool: result.name, limit: share, store: store)
            remaining -= visible.utf8.count
            return replacingText(result, with: visible)
        }
    }

    /// Older sessions and interrupted runs can have full tool output in the saved model history.
    static func boundHistory(_ message: Message, store: ArtifactStore) -> Message {
        let results = message.toolResults
        guard results.reduce(0, { $0 + $1.text.utf8.count }) > budget(for: results.count) else { return message }
        var bounded = bound(results, store: store).makeIterator()
        var copy = message
        copy.parts = message.parts.map { part in
            if case .toolResult = part, let result = bounded.next() { return .toolResult(result) }
            return part
        }
        return copy
    }

    private static func budget(for count: Int) -> Int { count <= 1 ? singleLimit : roundLimit }

    private static func archive(_ text: String, tool: String?, limit: Int, store: ArtifactStore) -> String {
        guard let exact = try? store.store(text, kind: "tool-output", mediaType: "text/plain", source: tool,
                                           metadata: ["modelVisibleBoundaryBytes": limit,
                                                      "defaultModelVisibleBoundaryBytes": singleLimit]) else {
            return render(text, note: "[response shortened; saving full output failed]", limit: limit)
        }
        var id = exact
        var lineCount = ArtifactText.lineCount(text)
        let isSourceRead = tool == "read_file" || tool == "read_files"
        if isSourceRead, let payload = JSON(parsing: text) {
            let entries = payload.array ?? [payload]
            let lines = entries.compactMap { $0["lines"]?.string }.filter { !$0.isEmpty }.joined(separator: "\n")
            let count = ArtifactText.lineCount(lines)
            if count > 1, let source = try? store.store(lines, kind: "tool-output-lines", mediaType: "text/plain",
                                                       source: tool, metadata: ["exactArtifactId": exact]) {
                id = source
                lineCount = count
            }
        }
        let exactHint = id == exact ? "" : ". Use artifact_info for the exact response ID"
        let sourceHint = isSourceRead ? ". Reread required file ranges with read_file before editing" : ""
        let note = "[response shortened; complete response (\(lineCount) lines) in artifact \(id); use read_artifact with a narrow range\(exactHint)\(sourceHint)]"
        return render(text, note: note.utf8.count <= limit ? note : "[read_artifact \(id)]", limit: limit)
    }

    private static func archiveRound(_ results: [ToolResult], text: [String], store: ArtifactStore) -> [ToolResult] {
        let index = zip(results, text).map { result, output in
            ToolJSON.encode(["callId": result.callID, "tool": result.name ?? "", "isError": result.isError, "content": output])
        }.joined(separator: "\n")
        let id = try? store.store(index, kind: "tool-output-round", mediaType: "application/x-ndjson", source: nil, metadata: [:])
        let note = id.map { "[round shortened; use read_artifact with id \($0) for one JSON result per line in call order]" }
            ?? "[round shortened; saving full output failed]"
        return results.enumerated().map { replacingText($0.element, with: $0.offset == 0 ? note : "") }
    }

    private static func replacingText(_ result: ToolResult, with text: String) -> ToolResult {
        var copy = result
        copy.content = [.text(text)] + result.content.filter { if case .text = $0 { false } else { true } }
        return copy
    }

    private static func render(_ text: String, note: String, limit: Int) -> String {
        let room = min(max(0, limit - note.utf8.count - 1), previewLimit)
        var bytes = text.utf8.prefix(room)
        // The first excluded continuation byte means the slice ends mid-scalar.
        while !bytes.isEmpty, bytes.endIndex != text.utf8.endIndex, text.utf8[bytes.endIndex] & 0xC0 == 0x80 {
            bytes = bytes.dropLast()
        }
        if let newline = bytes.lastIndex(of: 0x0A) { bytes = bytes[..<newline] }
        return bytes.isEmpty ? note : String(decoding: bytes, as: UTF8.self) + "\n" + note
    }
}
