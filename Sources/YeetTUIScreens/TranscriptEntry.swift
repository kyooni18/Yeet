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

    public init(_ kind: Kind, _ text: String, status: String? = nil) {
        self.kind = kind
        self.text = text
        self.status = status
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
                .tool, string(call["label"]) ?? string(call["name"]) ?? "tool call",
                status: toolStatus(string(call["status"])))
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
