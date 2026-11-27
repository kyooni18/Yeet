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

    public init(_ kind: Kind, _ text: String, status: String? = nil, icon: String? = nil) {
        self.kind = kind
        self.text = text
        self.status = status
        self.icon = icon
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
            return TranscriptEntry(
                .tool, toolTitle(name: string(call["name"]), label: string(call["label"])),
                status: toolStatus(string(call["status"])), icon: toolIcon(name: string(call["name"])))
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
