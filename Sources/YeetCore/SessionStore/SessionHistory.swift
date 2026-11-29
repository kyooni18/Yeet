import Foundation
import GenericAI

extension StoredSession {
    /// The conversation as the model reads it. The model history (`model-history.json`, saved at every step of a run with
    /// each tool call and result) comes first; after the last run's activity entry only the new prompts follow, since the
    /// history already holds that run's replies, even a run that crashed. A session with no model history replays its user
    /// and assistant text turns. A compaction checkpoint (a system entry with a `compaction` object) replaces everything
    /// before it with its summary, keeping its last `keptMessages` messages.
    public var messages: [Message] { messages(excludingEntry: nil) }

    /// `messages`, ignoring the entry `excludingEntry`: the activity entry of the run that is reading them.
    public func messages(excludingEntry excluded: String?) -> [Message] {
        var result = ModelHistory.decode(modelHistory)
        let covered = !result.isEmpty
        var entries = conversation[...]
        if covered {
            // With no activity entry the history covers the whole conversation.
            let last = conversation.lastIndex {
                $0["kind"]?["type"] == .string("activity") && $0["id"] != excluded.map(JSONValue.string)
            }
            entries = last.map { conversation[($0 + 1)...] } ?? conversation[conversation.endIndex...]
        }
        for entry in entries {
            guard case .string(let kind)? = entry["kind"]?["type"] else { continue }
            if kind == "system", let checkpoint = entry["kind"]?["compaction"],
               case .string(let summary)? = checkpoint["summary"] {
                var kept = 0
                if case .unsignedInteger(let n)? = checkpoint["keptMessages"] { kept = Int(n) }
                else if case .integer(let n)? = checkpoint["keptMessages"] { kept = max(Int(n), 0) }
                result = [Message.user(Compaction.header + summary)] + result.suffix(kept)
                continue
            }
            guard case .string(let text)? = entry["kind"]?["content"], !text.isEmpty else { continue }
            switch kind {
            case "user": result.append(.user(text))
            case "assistant" where !covered: result.append(.assistant(text))
            default: break
            }
        }
        return result
    }
}

/// The model transcript in the Rust `model-history.json` form: one message per role turn with `content`, assistant
/// `toolCalls` (`id`, `name`, object `arguments`), and one `tool` message per result (`toolCallId`, `name`). System
/// messages and request-only messages are not replayed.
public enum ModelHistory {
    public static func encode(_ messages: [Message]) -> JSONValue {
        var out: [JSONValue] = []
        for message in messages where message.role != .system {
            if message.role == .tool {
                for result in message.toolResults {
                    let text = result.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
                    var members = [JSONMember("role", .string("tool")), JSONMember("content", .string(text)),
                                   JSONMember("toolCallId", .string(result.callID))]
                    if let name = result.name { members.append(JSONMember("name", .string(name))) }
                    if result.isError { members.append(JSONMember("isError", .bool(true))) }
                    out.append(.object(members))
                }
                continue
            }
            var members = [JSONMember("role", .string(message.role.rawValue)), JSONMember("content", .string(message.text))]
            let calls = message.toolCalls
            if !calls.isEmpty {
                members.append(JSONMember("toolCalls", .array(calls.map { call in
                    .object([JSONMember("id", .string(call.id)), JSONMember("name", .string(call.name)),
                             JSONMember("arguments", value(call.arguments))])
                })))
            }
            out.append(.object(members))
        }
        return .array(out)
    }

    public static func decode(_ value: JSONValue) -> [Message] {
        guard case .array(let items) = value else { return [] }
        var out: [Message] = []
        for item in items {
            guard case .string(let roleName)? = item["role"], let role = Role(rawValue: roleName), role != .system,
                  item["requestOnly"] != .bool(true) else { continue }
            let text: String = if case .string(let t)? = item["content"] { t } else { "" }
            switch role {
            case .tool:
                guard case .string(let callID)? = item["toolCallId"] else { continue }
                let name: String? = if case .string(let n)? = item["name"] { n } else { nil }
                let result = ToolResult(callID: callID, name: name, content: [.text(text)], isError: item["isError"] == .bool(true))
                // Results of one assistant turn share one tool message.
                if let last = out.last, last.role == .tool { out[out.count - 1].parts.append(.toolResult(result)) }
                else { out.append(.tool(result)) }
            default:
                var parts: [Part] = text.isEmpty ? [] : [.text(text)]
                if case .array(let calls)? = item["toolCalls"] {
                    for call in calls {
                        guard case .string(let id)? = call["id"], case .string(let name)? = call["name"] else { continue }
                        var arguments = call["arguments"].map(json) ?? [:]
                        // Arguments saved as a JSON string are parsed back into an object.
                        if case .string(let raw) = arguments, let parsed = JSON(parsing: raw) { arguments = parsed }
                        parts.append(.toolCall(ToolCall(id: id, name: name, arguments: arguments)))
                    }
                }
                out.append(Message(role, parts: parts))
            }
        }
        return out
    }
}

extension ModelHistory {
    static func value(_ json: JSON) -> JSONValue {
        switch json {
        case .null: .null
        case .bool(let b): .bool(b)
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? .integer(Int64(n)) : .double(n)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map(value))
        case .object(let o): .object(o.keys.sorted().map { JSONMember($0, value(o[$0]!)) })
        }
    }

    static func json(_ value: JSONValue) -> JSON {
        switch value {
        case .null: .null
        case .bool(let b): .bool(b)
        case .integer(let n): .number(Double(n))
        case .unsignedInteger(let n): .number(Double(n))
        case .double(let n): .number(n)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map(json))
        case .object(let m): .object(Dictionary(m.map { ($0.key, json($0.value)) }, uniquingKeysWith: { _, b in b }))
        }
    }
}
