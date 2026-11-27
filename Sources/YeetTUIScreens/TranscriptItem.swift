import Foundation
import YeetCore

/// One item of a session's transcript, in the order the Rust projection draws it. An ordinary entry stands alone. Assistant
/// text that tool calls follow heads a narration group: its first line is the header, its other lines follow, and the calls
/// sit behind the header's disclosure. Tool calls with no text form a group of flat rows.
public enum TranscriptItem: Equatable, Sendable {
    case entry(TranscriptEntry)
    case narration(id: String, text: String, tools: [TranscriptEntry])
    case tools([TranscriptEntry])

    /// The items for a flat list of entries. Consecutive tool entries form one group of flat rows.
    public static func grouping(_ entries: [TranscriptEntry]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        for entry in entries {
            if entry.kind == .tool, case .tools(let tools)? = items.last {
                items[items.count - 1] = .tools(tools + [entry])
            } else if entry.kind == .tool {
                items.append(.tools([entry]))
            } else {
                items.append(.entry(entry))
            }
        }
        return items
    }

    /// The entries these items hold, in order. A narration counts as its text followed by its tool calls.
    public var entries: [TranscriptEntry] {
        switch self {
        case .entry(let entry): return [entry]
        case .narration(_, let text, let tools): return [TranscriptEntry(.assistant, text)] + tools
        case .tools(let tools): return tools
        }
    }

    /// The items a stored conversation shows, projected as the Rust `project` orders them. Assistant text waits until it is
    /// known whether tool calls follow it: then it heads their group, and otherwise it is an ordinary entry. A user message or
    /// a reasoning row closes the work before it. Activity rows are not drawn yet, so they are skipped.
    public static func items(from conversation: [JSONValue]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        var pending: [TranscriptEntry] = []
        var pendingText: (id: String, content: String)?
        var seenCalls: Set<String> = []

        func flush() {
            defer {
                pending = []
                pendingText = nil
            }
            guard !pending.isEmpty else {
                if let pendingText {
                    items.append(.entry(TranscriptEntry(.assistant, pendingText.content)))
                }
                return
            }
            if let pendingText, !readable(pendingText.content).isEmpty {
                items.append(.narration(id: "narration:\(pendingText.id)", text: readable(pendingText.content), tools: pending))
            } else {
                items.append(.tools(pending))
            }
        }

        func addCall(_ call: JSONValue) {
            if TranscriptEntry.string(call["status"]) == "suppressed" { return }
            if let id = TranscriptEntry.string(call["id"]), !seenCalls.insert(id).inserted { return }
            pending.append(TranscriptEntry.toolEntry(call))
        }

        for stored in conversation {
            guard let kind = stored["kind"], let type = TranscriptEntry.string(kind["type"]) else { continue }
            switch type {
            case "user", "system":
                flush()
                if let entry = TranscriptEntry.entry(stored) { items.append(.entry(entry)) }
            case "assistant":
                let content = TranscriptEntry.string(kind["content"]) ?? ""
                var calls: [JSONValue] = []
                if case .array(let values)? = kind["toolCalls"] { calls = values }
                if !content.isEmpty {
                    if !pending.isEmpty || pendingText != nil { flush() }
                    pendingText = (TranscriptEntry.string(stored["id"]) ?? "", content)
                    calls.forEach(addCall)
                } else if calls.isEmpty {
                    flush()
                } else {
                    calls.forEach(addCall)
                }
            case "toolCall":
                if let call = kind["toolCall"] { addCall(call) }
            case "skill", "mcp":
                if let entry = TranscriptEntry.entry(stored) { pending.append(entry) }
            case "reasoning":
                flush()
            default:
                break
            }
        }
        flush()
        return items
    }

    /// The text the Rust `readable` shows for assistant text: trimmed, a run of four stars as a paragraph break, and bold
    /// markers removed.
    private static func readable(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "****", with: "\n\n")
            .replacingOccurrences(of: "**", with: "")
    }
}
