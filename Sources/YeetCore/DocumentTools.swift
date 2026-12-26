import Foundation
import GenericAI
#if canImport(PDFKit)
import PDFKit
#endif

/// A document's text and the metadata `read_document` reports about it.
struct DocumentContent {
    var text: String
    var kind: String
    var mediaType: String
    var metadata: [String: Any]
}

/// Reads a local document the way the Rust `read_document` does for the formats YeetCore can parse: PDF (PDFKit where it
/// exists), CSV and TSV, JSON, Markdown and plain text. DOCX and spreadsheets need a zip and XML reader YeetCore lacks.
enum DocumentReader {
    /// Spreadsheet-style documents keep this many rows and columns in the text, as the Rust reader does.
    static let delimitedRows = 250
    static let delimitedColumns = 64

    static func read(_ url: URL, path: String) throws -> DocumentContent {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw ArgumentError("document path is not a file: \(path)")
        }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "pdf":
            return try pdf(url, path: path)
        case "docx":
            throw ArgumentError("DOCX documents are not supported by YeetCore yet; convert the file to PDF, Markdown or text")
        case "xlsx", "xls", "xlsb", "ods":
            throw ArgumentError("spreadsheet documents (.\(ext)) are not supported by YeetCore; export the sheet as CSV")
        case "csv", "tsv":
            return try delimited(url, tsv: ext == "tsv")
        case "json", "jsonl", "ndjson":
            let text = try utf8(url, path: path)
            return DocumentContent(text: text, kind: "json", mediaType: "application/json", metadata: textMetadata(text))
        case "md", "markdown":
            let text = try utf8(url, path: path)
            return DocumentContent(text: text, kind: "markdown", mediaType: "text/markdown", metadata: textMetadata(text))
        case "txt", "text", "log", "rtf", "html", "htm", "xml", "yaml", "yml", "toml":
            let text = try utf8(url, path: path)
            return DocumentContent(text: text, kind: "text", mediaType: mediaType(ext), metadata: textMetadata(text))
        default:
            // Any other extension is read as UTF-8 text when it decodes; otherwise it is an unsupported format.
            guard let text = try? utf8(url, path: path) else {
                throw ArgumentError("unsupported document format .\(ext.isEmpty ? "?" : ext) for \(path); supported formats include PDF, CSV/TSV, JSON, Markdown, and UTF-8 text")
            }
            return DocumentContent(text: text, kind: "text", mediaType: "text/plain", metadata: textMetadata(text))
        }
    }

    private static func pdf(_ url: URL, path: String) throws -> DocumentContent {
        #if canImport(PDFKit)
        guard let document = PDFDocument(url: url) else {
            throw ArgumentError("failed to extract PDF text from \(path)")
        }
        let text = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }.joined(separator: "\n")
        return DocumentContent(text: text, kind: "pdf", mediaType: "application/pdf", metadata: textMetadata(text))
        #else
        throw ArgumentError("PDF text extraction is not available on this platform")
        #endif
    }

    /// The header line, then up to 250 rows of 64 cells, tab-separated. Anything cut off is noted at the end.
    private static func delimited(_ url: URL, tsv: Bool) throws -> DocumentContent {
        let dataset = try DataAnalysis.loadDelimited(url, delimiter: tsv ? 9 : 44)
        var lines = [dataset.columns.joined(separator: "\t")]
        for row in dataset.rows.prefix(delimitedRows) {
            lines.append(row.prefix(delimitedColumns).map { $0 ?? "" }.joined(separator: "\t"))
        }
        let truncated = dataset.rows.count > delimitedRows || dataset.columns.count > delimitedColumns
        if truncated { lines.append("[additional data omitted]") }
        let text = lines.map { $0 + "\n" }.joined()
        return DocumentContent(text: text, kind: "delimited-data",
                               mediaType: tsv ? "text/tab-separated-values" : "text/csv",
                               metadata: ["rows": dataset.rows.count, "columns": dataset.columns, "truncated": truncated])
    }

    private static func utf8(_ url: URL, path: String) throws -> String {
        guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else {
            throw ArgumentError("failed to read \(path) as UTF-8")
        }
        return text
    }

    private static func mediaType(_ ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html"
        case "xml": return "application/xml"
        case "yaml", "yml": return "application/yaml"
        case "toml": return "application/toml"
        case "rtf": return "application/rtf"
        default: return "text/plain"
        }
    }

    static func textMetadata(_ text: String) -> [String: Any] {
        ["characters": text.unicodeScalars.count, "lines": ArtifactText.lineCount(text)]
    }
}

/// `read_document` and `analyze_data`, with the artifact tools over the store they write their full output to.
enum DocumentTools {
    static func all(_ workspace: Workspace, store: ArtifactStore) -> [Tool] {
        [readDocument(workspace, store), analyzeData(workspace, store)] + ArtifactTools.all(store)
    }

    private static func readDocument(_ ws: Workspace, _ store: ArtifactStore) -> Tool {
        Tool("read_document",
             "Extract local document content (PDF, CSV/TSV, JSON, Markdown, markup/config text). Full output is stored as a typed artifact for bounded follow-up reads.",
             parameters: schema(#"{"type":"object","properties":{"path":{"type":"string"},"maxChars":{"type":"integer","minimum":1000,"maximum":16000}},"required":["path"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let path = a["path"]?.string else { throw ArgumentError("missing string argument path") }
            let url = try await ws.resolveAccess(path, reason: "The model wants to read \(path), which is outside the workspace.")
            let document = try DocumentReader.read(url, path: path)
            let store = ArtifactStore.current ?? store
            let artifactId = try store.store(document.text, kind: document.kind, mediaType: document.mediaType,
                                             source: path, metadata: document.metadata)
            // The reply is clamped to 64000 characters; the Rust schema advertises 16000, and this follows the implementation.
            let requested = a["maxChars"]?.int.flatMap { $0 >= 0 ? $0 : nil } ?? 8000
            let maxChars = min(max(requested, 1000), 64000)
            let total = document.text.unicodeScalars.count
            let truncated = total > maxChars
            let content = truncated
                ? String(String.UnicodeScalarView(document.text.unicodeScalars.prefix(maxChars)))
                : document.text
            return ToolJSON.encode([
                "path": path, "artifactKind": document.kind, "mediaType": document.mediaType,
                "metadata": document.metadata, "characters": total, "content": content,
                "truncated": truncated, "artifactId": artifactId,
            ] as [String: Any])
        }
    }

    private static func analyzeData(_ ws: Workspace, _ store: ArtifactStore) -> Tool {
        Tool("analyze_data",
             "Analyze local CSV/TSV/JSON-array data without code or writes: describe, value_counts, group_by, or Pearson correlation.",
             parameters: schema(#"{"type":"object","properties":{"path":{"type":"string"},"sheet":{"type":"string"},"operation":{"type":"string","enum":["describe","value_counts","group_by","correlation"]},"column":{"type":"string"},"with":{"type":"string"},"groupBy":{"type":"string"},"valueColumn":{"type":"string"},"aggregation":{"type":"string","enum":["count","sum","mean","min","max"]},"maxGroups":{"type":"integer","minimum":1,"maximum":200}},"required":["path"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let path = a["path"]?.string else { throw ArgumentError("missing string argument path") }
            let url = try await ws.resolveAccess(path, reason: "The model wants to analyze \(path), which is outside the workspace.")
            var payload = try DataAnalysis.analyze(url, path: path, options: a)
            let operation = a["operation"]?.string ?? "describe"
            let sheet: Any = a["sheet"]?.string ?? NSNull()
            let store = ArtifactStore.current ?? store
            let artifactId = try store.store(ToolJSON.encode(payload, pretty: true), kind: "data-analysis",
                                             mediaType: "application/json", source: path,
                                             metadata: ["operation": operation, "sheet": sheet])
            payload["path"] = path
            payload["artifactId"] = artifactId
            payload["artifactKind"] = "data-analysis"
            return try externalizeIfLarge(store, payload, threshold: 12 * 1024)
        }
    }

    /// The Rust `externalize_if_large`: a payload over `threshold` bytes is stored whole and replaced by a bounded preview.
    static func externalizeIfLarge(_ store: ArtifactStore, _ payload: [String: Any], threshold: Int) throws -> String {
        let encoded = ToolJSON.encode(payload)
        guard encoded.utf8.count > threshold else { return encoded }
        let artifactId = try store.store(encoded, kind: "externalized-output", mediaType: "application/json",
                                         source: nil, metadata: [:])
        let preview = boundedUTF8(encoded, maxBytes: 4 * 1024)
        return ToolJSON.encode([
            "artifactId": artifactId, "externalized": true, "bytes": encoded.utf8.count, "preview": preview,
            "previewBytes": preview.utf8.count,
            "hint": "Large output was externalized. Reuse this bounded preview; use a narrow read_artifact range for specific missing evidence, and search_artifact only when the needed text cannot be located by range.",
        ] as [String: Any])
    }

    /// At most `maxBytes` of `value`, cut back to a character boundary, with a marker when it was cut.
    static func boundedUTF8(_ value: String, maxBytes: Int) -> String {
        let bytes = Array(value.utf8)
        guard bytes.count > maxBytes else { return value }
        var end = maxBytes
        while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 }
        return String(decoding: bytes[..<end], as: UTF8.self) + "\n...[externalized output preview truncated]..."
    }

    private static func schema(_ text: String) -> Schema { .raw(JSON(parsing: text)!) }
}

extension Harness {
    /// Adds `read_document`, `analyze_data` and the artifact tools, replacing any tool of the same name.
    /// Standalone runs share a temporary store until the harness is released.
    public func useDocumentTools(_ workspace: Workspace) {
        var workspace = workspace
        workspace.permissions = workspace.permissions ?? permissions
        let store = artifactStore ?? ArtifactStore()
        artifactStore = store
        let built = DocumentTools.all(workspace, store: store)
        let names = Set(built.map(\.name))
        tools = tools.filter { !names.contains($0.name) } + built
    }
}
