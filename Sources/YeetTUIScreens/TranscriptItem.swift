import Foundation
import YeetCore

/// One item of a session's transcript, in the order the Rust projection draws it. An ordinary entry stands alone. Assistant
/// text that tool calls follow heads a narration group: its first line is the header, its other lines follow, and the calls
/// sit behind the header's disclosure. Tool calls with no text form a group of flat rows. Reasoning with a summary stands
/// alone as muted lines, or, when tool calls follow it with no text, heads their group; with text, it reads first in the group.
public enum TranscriptItem: Equatable, Sendable {
    case entry(TranscriptEntry)
    case narration(id: String, text: String, thinking: String?, tools: [TranscriptEntry])
    case tools([TranscriptEntry])
    case reasoning(id: String, summary: String)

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
        case .narration(_, let text, _, let tools): return [TranscriptEntry(.assistant, text)] + tools
        case .tools(let tools): return tools
        case .reasoning: return []
        }
    }

    /// The items a stored conversation shows, projected as the Rust `project` orders them. Assistant text waits until it is
    /// known whether tool calls follow it: then it heads their group, and otherwise it is an ordinary entry. Reasoning waits
    /// the same way: with text it reads first in the group, with tool calls alone it heads them, and otherwise it stands
    /// before the entry that follows. A user message closes the work before it. Activity rows are not drawn yet, so they are
    /// skipped.
    public static func items(from conversation: [JSONValue]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        var pending: [TranscriptEntry] = []
        var pendingText: (id: String, content: String)?
        var pendingThinking: (id: String, summary: String)?
        var seenCalls: Set<String> = []

        func flush() {
            defer {
                pending = []
                pendingText = nil
                pendingThinking = nil
            }
            guard !pending.isEmpty else {
                if let pendingThinking {
                    items.append(.reasoning(id: pendingThinking.id, summary: pendingThinking.summary))
                }
                if let pendingText {
                    items.append(.entry(TranscriptEntry(.assistant, pendingText.content)))
                }
                return
            }
            let text = pendingText.map { readable($0.content) }.flatMap { $0.isEmpty ? nil : $0 }
            switch (text, pendingThinking) {
            case (let text?, let thinking):
                items.append(.narration(id: "narration:\(pendingText?.id ?? "")", text: text,
                                        thinking: thinking?.summary, tools: pending))
            case (nil, let thinking?):
                items.append(.narration(id: "narration:\(thinking.id)", text: thinking.summary, thinking: nil, tools: pending))
            case (nil, nil):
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
                let content = TranscriptEntry.string(kind["content"]) ?? ""
                let summary = TranscriptEntry.string(kind["summary"])
                if shouldDisplayReasoning(content: content, summary: summary),
                   let summaryText = summary.map(readable), !summaryText.isEmpty {
                    pendingThinking = (TranscriptEntry.string(stored["id"]) ?? "", summaryText)
                }
            default:
                break
            }
        }
        flush()
        return items
    }

    /// The phase the task row reads: the last activity row of the latest turn, which starts at the latest user message. Rows of
    /// other phases are skipped, as the Rust `TaskStatus` skips them. Nil when the turn has no such row.
    public static func turnPhase(from conversation: [JSONValue]) -> String? {
        let start = conversation.lastIndex { TranscriptEntry.string($0["kind"]?["type"]) == "user" } ?? 0
        for stored in conversation[start...].reversed() where TranscriptEntry.string(stored["kind"]?["type"]) == "activity" {
            if let phase = TranscriptEntry.string(stored["kind"]?["activity"]?["phase"]),
               ["done", "failed", "interrupted"].contains(phase) {
                return phase
            }
        }
        return nil
    }

    /// The text the Rust `readable` shows for assistant text: trimmed, a run of four stars as a paragraph break, and bold
    /// markers removed.
    private static func readable(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "****", with: "\n\n")
            .replacingOccurrences(of: "**", with: "")
    }

    /// The Rust `should_display_reasoning`: a reasoning row that only says it is done is hidden.
    private static func shouldDisplayReasoning(content: String, summary: String?) -> Bool {
        let contentIsTerminal = terminalLabel(content)
        let summaryIsTerminal = summary.map(terminalLabel) ?? true
        let contentIsEmpty = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let onlySummaryIsTerminal = summary.map(terminalLabel) ?? false
        return !((contentIsTerminal && summaryIsTerminal) || (contentIsEmpty && onlySummaryIsTerminal))
    }

    private static func terminalLabel(_ text: String) -> Bool {
        ["done", "completed", "complete"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}
