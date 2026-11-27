import Foundation
import YeetCore

/// One conversation entry as the session view reads it: who spoke or what ran, and the text to show. Reasoning and activity
/// entries are left out of the view.
public struct TranscriptEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case user
        case assistant
        case system
        /// A tool, skill, or MCP call, shown as one line with its label.
        case tool
    }

    public let kind: Kind
    public let text: String
    /// A tool call's status as the Rust view words it, such as "Completed" or "Failed". Nil for other entries.
    public let status: String?
    /// The Nerd Font glyph of a tool call's kind, as the Rust view draws it. Nil for other entries.
    public let icon: String?
    /// Whether a tool call has details the Rust view would show behind a chevron. Nil or false for other entries.
    public let expandable: Bool

    public init(_ kind: Kind, _ text: String, status: String? = nil, icon: String? = nil, expandable: Bool = false) {
        self.kind = kind
        self.text = text
        self.status = status
        self.icon = icon
        self.expandable = expandable
    }

    /// The glyph for a tool name, as the Rust `icon_for_tool` picks it: a terminal for shell tools, a file for reads, and so
    /// on. A name outside those kinds, including an MCP or skill call, has the default gear.
    static func toolIcon(name: String?) -> String {
        let bare = (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
        switch bare {
        case "run_shell", "shell_job", "request_shell_permission": return "\u{f120}"
        case "apply_file_edits": return "\u{f040}"
        case "read_file", "read_files", "read_artifact", "outline", "read_document", "artifact_info": return "\u{f15c}"
        case "search_workspace", "find_symbol", "search_artifact": return "\u{f002}"
        case "list_files": return "\u{f07b}"
        case "web_search", "web_read": return "\u{f0ac}"
        case "computer_use", "computer_use_reset", "desktop_control": return "\u{f108}"
        default: return "\u{f013}"
        }
    }

    /// The row title the Rust view gives a tool call: the noun of its kind, such as "Read file" or "Command". A tool outside
    /// the built-in table, and not an MCP, skill, or worker call, keeps the provider's label, or its name read as words.
    static func toolTitle(name: String?, label: String?) -> String {
        let bare = (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
        switch bare {
        case "read_file", "read_files": return "Read file"
        case "search_workspace": return "Code search"
        case "apply_file_edits": return "Edit files"
        case "run_shell", "shell_job": return "Command"
        case "read_artifact": return "Read output"
        case "web_search": return "Web search"
        case "web_read": return "Web page"
        case "ask_user": return "Question"
        case "search_tools": return "Tool search"
        case "find_capabilities": return "Capability search"
        case "activate_capability": return "Capability"
        case "outline": return "Outline"
        case "find_symbol": return "Symbol search"
        case "read_document": return "Read document"
        case "analyze_data": return "Data analysis"
        case "artifact_info": return "Output info"
        case "search_artifact": return "Output search"
        case "request_shell_permission": return "Shell permission"
        case "memory_save", "memory_search", "memory_get", "memory_forget": return "Memory"
        case "computer_use", "computer_use_reset", "desktop_control": return "Screen control"
        case "context_status", "new_context": return "Context"
        case "context_history": return "Context history"
        case "list_files": return "File list"
        default:
            if bare.hasPrefix("mcp_") { return "MCP" }
            if bare.hasPrefix("skill_") { return "Skill" }
            if bare.hasPrefix("worker_") { return "Worker" }
            if let label = label?.trimmingCharacters(in: .whitespaces), !label.isEmpty { return label }
            return bare.isEmpty ? "Tool call" : bare.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// The label the Rust view shows for a stored tool call status. A status it does not know has no label.
    static func toolStatus(_ raw: String?) -> String? {
        switch raw {
        case "preparing": return "Preparing"
        case "awaiting_permission": return "Awaiting approval"
        case "running": return "running"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        case "interrupted": return "Interrupted"
        case "timed_out": return "Timed out"
        default: return nil
        }
    }

    /// The arguments of a stored tool call, read from their JSON text. Arguments that are not an object have none.
    static func toolArguments(_ raw: String?) -> JSONValue? {
        guard let raw, let value = try? JSONValue(parsing: Data(raw.utf8)) else { return nil }
        guard case .object = value else { return nil }
        return value
    }

    /// The argument a tool row shows after its title, as the Rust view picks it for each tool: a shell command, the file a
    /// read names, a search query, or the URL a web read fetches. Nil when the call has none, or it is blank.
    static func toolSummary(name: String?, arguments: JSONValue?, result: String?, detail: String?) -> String? {
        guard let summary = rawToolSummary(name: name, arguments: arguments, result: result, detail: detail),
              !summary.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return summary
    }

    private static func rawToolSummary(name: String?, arguments: JSONValue?, result: String?, detail: String?) -> String? {
        func field(_ keys: [String]) -> String? { argument(arguments, keys) }
        let nonEmptyDetail = detail.flatMap { $0.isEmpty ? nil : $0 }
        let fallback: () -> String? = { field(["purpose"]) ?? nonEmptyDetail }
        let bare = (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
        switch bare {
        case "run_shell":
            return field(["command"]) ?? nonEmptyDetail
        case "apply_file_edits":
            let files = editedFiles(arguments: arguments, result: result)
            guard let first = files.first else { return fallback() }
            let text = [compactPath(first.path), delta(first)].compactMap { $0 }.joined(separator: " ")
            return files.count > 1 ? "\(text) · +\(files.count - 1) files" : text
        case "read_file", "read_files", "read_artifact", "read_document":
            let paths = readPaths(arguments)
            guard let first = paths.first else { return fallback() }
            return paths.count > 1 ? "\(compactPath(first)) · +\(paths.count - 1) files" : compactPath(first)
        case "web_search", "search_workspace", "search_artifact", "search_tools":
            return field(["query", "q", "search", "text", "pattern"]) ?? fallback()
        case "web_read":
            return field(["url", "href", "ref_id", "refId"]) ?? fallback()
        default:
            return fallback() ?? field(["query", "path", "url", "service", "name", "id", "action"])
        }
    }

    /// The files a read names: its `path`, then the `path` of each request in `requests`, without repeats.
    private static func readPaths(_ arguments: JSONValue?) -> [String] {
        var paths: [String] = []
        if let path = string(arguments?["path"]), !path.isEmpty {
            paths.append(path)
        }
        if case .array(let requests)? = arguments?["requests"] {
            for request in requests {
                if let path = string(request["path"]), !path.isEmpty, !paths.contains(path) {
                    paths.append(path)
                }
            }
        }
        return paths
    }

    /// A file an edit changed: its path, and the lines it added and removed when its result gives a diff.
    private struct EditedFile {
        var path: String
        var added: Int?
        var removed: Int?
    }

    /// The files an edit changed, as the Rust view reads them: the files its result lists, with the lines each added and
    /// removed, then the files its `changes` argument names that the result does not list.
    private static func editedFiles(arguments: JSONValue?, result: String?) -> [EditedFile] {
        var argumentFiles: [EditedFile] = []
        if case .array(let changes)? = arguments?["changes"] {
            for change in changes {
                guard let source = string(change["path"]), !source.isEmpty else { continue }
                let path = trimmed(change["fileOp"]?["destination"]) ?? source
                argumentFiles.append(EditedFile(path: path, added: nil, removed: nil))
            }
        }
        var files: [EditedFile] = []
        if case .array(let entries)? = toolArguments(result)?["files"] {
            for entry in entries {
                guard let path = trimmed(entry["destination"]) ?? trimmed(entry["path"]) else { continue }
                var file = EditedFile(path: path, added: nil, removed: nil)
                if case .array(let hunks)? = entry["diff"]?["hunks"] {
                    var added = 0
                    var removed = 0
                    for hunk in hunks {
                        guard case .array(let lines)? = hunk["lines"] else { continue }
                        for case .string(let line) in lines {
                            if line.hasPrefix("+") { added += 1 }
                            if line.hasPrefix("-") { removed += 1 }
                        }
                    }
                    file.added = added
                    file.removed = removed
                }
                files.append(file)
            }
        }
        if files.isEmpty { return argumentFiles }
        for file in argumentFiles where !files.contains(where: { $0.path == file.path }) {
            files.append(file)
        }
        return files
    }

    /// The line counts of an edit as the Rust view words them: "+3", "−1", or "+3 −1". Nil when nothing changed or the
    /// counts are unknown.
    private static func delta(_ file: EditedFile) -> String? {
        guard let added = file.added, let removed = file.removed else { return nil }
        switch (added, removed) {
        case (0, 0): return nil
        case (_, 0): return "+\(added)"
        case (0, _): return "−\(removed)"
        default: return "+\(added) −\(removed)"
        }
    }

    /// The trimmed text of a value, or nil when it is not text or is empty.
    private static func trimmed(_ value: JSONValue?) -> String? {
        guard let text = string(value)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// The first of `keys` that holds text in the arguments, trimmed and not empty.
    private static func argument(_ arguments: JSONValue?, _ keys: [String]) -> String? {
        for key in keys {
            if let text = string(arguments?[key])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private static func bareToolName(_ name: String?) -> String {
        (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
    }

    /// Whether a tool call has details, so the Rust view puts a chevron on its row. A call has details when it has a command,
    /// a working directory, or the files a read names; when its arguments are not an empty object (for a tool that shows
    /// them compactly); when it has a result, an error, or a duration.
    static func toolExpandable(name: String?, rawArguments: String?, arguments: JSONValue?, call: JSONValue) -> Bool {
        func hasText(_ value: JSONValue?) -> Bool {
            string(value)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        let bare = bareToolName(name)
        let raw = (rawArguments ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = bare == "run_shell" || bare == "apply_file_edits"
            || ["read_file", "read_files", "read_artifact", "read_document"].contains(bare)
        let specific: Bool
        switch bare {
        case "run_shell":
            specific = argument(arguments, ["command"]) != nil
                || argument(arguments, ["workingDirectory", "working_directory", "cwd"]) != nil
        case "read_file", "read_files", "read_artifact", "read_document":
            specific = !readPaths(arguments).isEmpty
        default:
            specific = false
        }
        let duration: Bool
        switch call["durationMs"] {
        case .integer?, .unsignedInteger?, .double?: duration = true
        default: duration = false
        }
        return specific || (!raw.isEmpty && (!compact || raw != "{}"))
            || hasText(call["result"]) || hasText(call["error"]) || duration
    }

    /// The last two parts of a path, with backslashes read as slashes, as the Rust view shortens it. A short path stays whole.
    static func compactPath(_ value: String) -> String {
        let normalized = value.replacingOccurrences(of: "\\", with: "/")
        let pieces = normalized.split(separator: "/")
        return pieces.count > 2 ? pieces.suffix(2).joined(separator: "/") : normalized
    }

    /// The entries a stored conversation shows, in order. An entry the view does not know is skipped.
    public static func entries(from conversation: [JSONValue]) -> [TranscriptEntry] {
        conversation.compactMap(entry)
    }

    private static func entry(_ stored: JSONValue) -> TranscriptEntry? {
        guard let kind = stored["kind"], let type = string(kind["type"]) else { return nil }
        switch type {
        case "user": return message(.user, kind)
        case "assistant": return message(.assistant, kind)
        case "system": return message(.system, kind)
        case "toolCall":
            guard let call = kind["toolCall"] else { return nil }
            let name = string(call["name"])
            let rawArguments = string(call["arguments"])
            let arguments = toolArguments(rawArguments)
            let title = toolTitle(name: name, label: string(call["label"]))
            let summary = toolSummary(
                name: name, arguments: arguments, result: string(call["result"]), detail: string(call["detail"]))
            return TranscriptEntry(
                .tool, summary.map { "\(title) · \($0)" } ?? title,
                status: toolStatus(string(call["status"])), icon: toolIcon(name: name),
                expandable: toolExpandable(name: name, rawArguments: rawArguments, arguments: arguments, call: call))
        case "skill":
            return TranscriptEntry(.tool, "skill \(string(kind["name"]) ?? "")")
        case "mcp":
            return TranscriptEntry(.tool, "\(string(kind["server"]) ?? "") \(string(kind["name"]) ?? "")")
        default:
            return nil
        }
    }

    /// A message entry, or nil when its text is empty. An assistant turn that only called tools has no text to show.
    private static func message(_ kind: Kind, _ payload: JSONValue) -> TranscriptEntry? {
        guard let text = string(payload["content"]), !text.isEmpty else { return nil }
        return TranscriptEntry(kind, text)
    }

    private static func string(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value else { return nil }
        return text
    }
}
