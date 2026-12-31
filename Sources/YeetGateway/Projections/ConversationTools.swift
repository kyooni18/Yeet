import Foundation

// Port of UI/conversation/tools.rs: shared tool trace copy and semantic details.

enum ConversationTools {
    typealias Value = ConversationRawValue

    /// One icon per semantic tool kind, shared by every renderer.
    static func icon(for kind: ConversationToolKind) -> ConversationIcon {
        switch kind {
        case .shell: return .terminal
        case .edit: return .edit
        case .read: return .file
        case .search: return .search
        case .listing: return .folder
        case .web: return .web
        case .screen: return .screen
        case .mcp: return .mcp
        case .skill: return .skill
        default: return .tool
        }
    }

    private static func record(_ value: String) -> Value? {
        guard let parsed = Value.parse(value), parsed.isObject else { return nil }
        return parsed
    }

    private static func field(_ value: Value?, _ keys: [String]) -> String? {
        for key in keys {
            if let text = value?[key]?.asString.map(conversationTrim), !text.isEmpty { return text }
        }
        return nil
    }

    private static func nonempty(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : $0 } }

    /// The count of the other files in a grouped row, worded as the Rust view words it: "+1 file", "+2 files". The TUI keeps
    /// the same wording in `TranscriptEntry.extraFiles`.
    private static func extraFiles(_ count: Int) -> String { "+\(count) \(count == 1 ? "file" : "files")" }

    private static func compactPath(_ value: String) -> String {
        let normalized = value.replacingOccurrences(of: "\\", with: "/")
        let pieces = normalized.split(separator: "/", omittingEmptySubsequences: true)
        return pieces.count > 2 ? pieces.suffix(2).joined(separator: "/") : normalized
    }

    private static func readPaths(_ args: Value?) -> [String] {
        var paths: [String] = []
        if let path = args?["path"]?.asString, !path.isEmpty { paths.append(path) }
        for request in args?["requests"]?.asArray ?? [] {
            if let path = request["path"]?.asString, !path.isEmpty, !paths.contains(path) { paths.append(path) }
        }
        return paths
    }

    private struct EditFile {
        var path: String
        var operation: String?
        var added: Int?
        var removed: Int?
        var preview: [String] = []
    }

    private static func editFiles(_ tool: ConversationToolCall, _ args: Value?) -> [EditFile] {
        let argumentFiles: [EditFile] = (args?["changes"]?.asArray ?? []).compactMap { change in
            guard let source = change["path"]?.asString, !source.isEmpty else { return nil }
            let fileOp = change["fileOp"]
            return EditFile(path: field(fileOp, ["destination"]) ?? source,
                            operation: field(fileOp, ["kind"]) ?? "update")
        }
        let result = tool.result.flatMap(record)
        var files: [EditFile] = (result?["files"]?.asArray ?? []).compactMap { file in
            guard let path = field(file, ["destination", "path"]) else { return nil }
            var item = EditFile(path: path, operation: field(file, ["operation"]))
            if let hunks = file["diff"]?["hunks"]?.asArray {
                var added = 0, removed = 0
                for line in hunks.compactMap({ $0["lines"]?.asArray }).joined().compactMap(\.asString) {
                    let first = line.unicodeScalars.first
                    if first == "+" { added += 1 }
                    if first == "-" { removed += 1 }
                    if item.preview.count < 8 && (first == "+" || first == "-") { item.preview.append(line) }
                }
                item.added = added
                item.removed = removed
            }
            return item
        }
        if files.isEmpty { return argumentFiles }
        for item in argumentFiles where !files.contains(where: { $0.path == item.path }) { files.append(item) }
        return files
    }

    private static func delta(_ file: EditFile) -> String? {
        guard let added = file.added, let removed = file.removed else { return nil }
        switch (added, removed) {
        case (0, 0): return nil
        case (_, 0): return "+\(added)"
        case (0, _): return "−\(removed)"
        default: return "+\(added) −\(removed)"
        }
    }

    private static func summary(_ tool: ConversationToolCall, _ args: Value?, _ files: [EditFile]) -> String? {
        let fallback = { field(args, ["purpose"]) ?? nonempty(tool.detail) }
        switch tool.name {
        case "run_shell", "Bash":
            return field(args, ["command"]) ?? nonempty(tool.detail)
        case "Read", "Edit", "Write", "NotebookEdit":
            return field(args, ["file_path", "notebook_path"]).map(compactPath) ?? fallback()
        case "Grep", "Glob":
            return field(args, ["pattern"]) ?? fallback()
        case "apply_file_edits":
            if let file = files.first {
                let text = ([compactPath(file.path)] + [delta(file)].compactMap { $0 }).joined(separator: " ")
                return files.count == 1 ? text : "\(text) · \(extraFiles(files.count - 1))"
            }
            return fallback()
        case "read_file", "read_files", "read_artifact", "read_document":
            let paths = readPaths(args)
            if let path = paths.first {
                return paths.count > 1 ? "\(compactPath(path)) · \(extraFiles(paths.count - 1))" : compactPath(path)
            }
            return fallback()
        case "web_search", "search_workspace", "search_artifact", "search_tools":
            return field(args, ["query", "q", "search", "text", "pattern"]) ?? fallback()
        case "web_read":
            return field(args, ["url", "href", "ref_id", "refId"]) ?? fallback()
        default:
            return fallback() ?? field(args, ["query", "path", "url", "service", "name", "id", "action"])
        }
    }

    private static func section(_ title: String, _ content: String, _ monospaced: Bool) -> ConversationDetailSection {
        ConversationDetailSection(title: title, content: content, monospaced: monospaced)
    }

    private static func details(_ tool: ConversationToolCall, _ args: Value?, _ files: [EditFile])
        -> [ConversationDetailSection] {
        var sections: [ConversationDetailSection] = []
        let trimmedResult = tool.result.map(conversationTrim).flatMap { $0.isEmpty ? nil : $0 }
        switch tool.name {
        case "run_shell":
            if let command = field(args, ["command"]) { sections.append(section("Command", command, true)) }
            if let cwd = field(args, ["workingDirectory", "working_directory", "cwd"]) {
                sections.append(section("Working directory", cwd, true))
            }
            if let result = trimmedResult { sections.append(section("Output", result, true)) }
        case "apply_file_edits":
            if !files.isEmpty {
                let changed = files.map { file -> String in
                    if let delta = delta(file) { return "\(file.path)  \(delta)" }
                    return file.operation.map { "\(file.path)  [\($0)]" } ?? file.path
                }
                sections.append(section("Changed files", changed.joined(separator: "\n"), true))
                let preview = files.filter { !$0.preview.isEmpty }
                    .flatMap { ["--- \(compactPath($0.path))"] + $0.preview }
                    .joined(separator: "\n")
                if !preview.isEmpty {
                    var item = section("Diff", preview, true)
                    item.hasBackground = true
                    sections.append(item)
                }
            }
        case "read_file", "read_files", "read_artifact", "read_document":
            let paths = readPaths(args)
            if !paths.isEmpty {
                sections.append(section(paths.count == 1 ? "File" : "Files", paths.joined(separator: "\n"), true))
            }
        default:
            let raw = conversationTrim(tool.arguments)
            if !raw.isEmpty { sections.append(section("Input", args?.prettyText ?? raw, true)) }
            if let result = trimmedResult { sections.append(section("Result", result, tool.name == "shell_job")) }
        }
        // Preserve full arguments and output for inspection.
        let raw = conversationTrim(tool.arguments)
        if !raw.isEmpty && raw != "{}" && !sections.contains(where: { $0.title == "Input" }) {
            sections.append(section("Input", args?.prettyText ?? raw, true))
        }
        if let result = trimmedResult, !sections.contains(where: { conversationTrim($0.content) == result }) {
            sections.append(section("Output", result, true))
        }
        if let error = tool.error.map(conversationTrim), !error.isEmpty {
            var item = section("Error", error, tool.name == "run_shell")
            item.isError = true
            sections.append(item)
        }
        return sections
    }

    /// `project_tool`.
    static func project(_ tool: ConversationToolCall) -> ConversationToolView {
        let name = conversationTrim(tool.name)
        let (kind, specTitle) = conversationToolPresentation(name)
        let title: String
        if kind == .other {
            title = nonempty(tool.label) ?? (name.isEmpty ? "Tool call" : name.replacingOccurrences(of: "_", with: " "))
        } else {
            title = specTitle
        }
        let statusLabel: String
        switch tool.status {
        case .completed: statusLabel = "Completed"
        case .failed: statusLabel = "Failed"
        case .timedOut: statusLabel = "Timed out"
        case .awaitingPermission: statusLabel = "Awaiting approval"
        case .cancelled: statusLabel = "Cancelled"
        case .interrupted: statusLabel = "Interrupted"
        case .suppressed: statusLabel = "suppressed"
        case .preparing: statusLabel = "Preparing"
        case .running: statusLabel = "running"
        }
        let args = record(tool.arguments)
        let files = editFiles(tool, args)
        let (rich, raw) = ConversationRich.project(tool, args)
        let details: [ConversationDetailSection]
        if rich.isEmpty {
            var readable = ConversationReadable.sections("Input", tool.arguments)
            let output = tool.rawResult.flatMap { Value.parse($0) != nil ? $0 : nil } ?? tool.result
            if let output { readable += ConversationReadable.sections("Output", output) }
            if let error = tool.error {
                readable.append(ConversationDetailSection(title: "Error", content: error, isError: true))
            }
            details = readable
        } else {
            details = self.details(tool, args, files)
        }
        return ConversationToolView(
            rawTool: tool, title: title, summary: summary(tool, args, files), statusLabel: statusLabel,
            metadata: tool.durationMs.map(conversationFormatDurationMs),
            active: tool.status == .preparing || tool.status == .running,
            failed: tool.status == .failed || tool.status == .timedOut,
            awaitsPermission: tool.status == .awaitingPermission,
            icon: icon(for: kind), details: details, rich: rich, raw: raw)
    }
}
