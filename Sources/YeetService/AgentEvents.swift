import Foundation
import YeetCore

/// Turns a run's conversation snapshots into events, each sent once, for `yeet agent --stream-json`:
/// `text`, `tool_start` (`id`, `name`, `arguments`) and `tool_end` (`id`, `status`, `output`).
/// A program that runs Yeet headless has no other way to show what it is doing before it ends.
struct AgentEvents {
    private var started: Set<String> = []
    private var ended: Set<String> = []
    private var reported = JSONValue.null

    /// The run's token totals so far, once each time they change. A run that is killed has no `result` line to say them.
    mutating func read(usage: JSONValue) -> [JSONValue] {
        guard usage != reported else { return [] }
        reported = usage
        return [.object([JSONMember("type", .string("usage")), JSONMember("tokenUsage", usage)])]
    }

    mutating func read(_ conversation: [JSONValue]) -> [JSONValue] {
        conversation.flatMap { entry -> [JSONValue] in
            guard case .string(let id)? = entry["id"], !ended.contains(id), let kind = entry["kind"] else { return [] }
            switch kind["type"] {
            case .string("assistant"):
                ended.insert(id)
                guard case .string(let text)? = kind["content"],
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
                return [.object([JSONMember("type", .string("text")), JSONMember("text", .string(text))])]
            case .string("toolCall"):
                guard let call = kind["toolCall"], let status = call["status"] else { return [] }
                var events: [JSONValue] = []
                if started.insert(id).inserted {
                    var arguments = call["arguments"] ?? .null
                    if case .string(let text) = arguments, let parsed = try? JSONValue(parsing: Data(text.utf8)) { arguments = parsed }
                    events.append(.object([
                        JSONMember("type", .string("tool_start")), JSONMember("id", .string(id)),
                        JSONMember("name", call["name"] ?? .null), JSONMember("arguments", arguments),
                    ]))
                }
                if status != .string("running") {
                    ended.insert(id)
                    events.append(.object([
                        JSONMember("type", .string("tool_end")), JSONMember("id", .string(id)), JSONMember("status", status),
                        JSONMember("output", call["result"] ?? call["error"] ?? .string("")),
                    ]))
                }
                return events
            default:
                return []
            }
        }
    }
}

/// Writes `AgentEvents` to standard output, one JSON object per line, as the run sends its updates.
final class AgentEventWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var events = AgentEvents()

    func write(_ conversation: [JSONValue]) {
        lock.withLock { send(events.read(conversation)) }
    }

    func write(usage: JSONValue) {
        lock.withLock { send(events.read(usage: usage)) }
    }

    private func send(_ list: [JSONValue]) {
        for event in list { CLICommands.writeStdout(String(decoding: event.compactData(), as: UTF8.self) + "\n") }
    }
}
