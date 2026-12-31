import Foundation
import GenericAI

// Port of the parts of Harness/model.rs (ConversationEntry, ConversationToolCall, ModelActivity, BridgeState) and
// Harness/tools/spec.rs (tool kinds and titles) that the conversation projection reads.

enum ConversationToolStatus: String {
    case preparing, awaitingPermission = "awaiting_permission", running, completed, failed, cancelled, interrupted
    case timedOut = "timed_out", suppressed
}

/// `ConversationToolCall`, plus its serde serialization (`raw_tool` and `tool` echo it).
struct ConversationToolCall {
    var id: String
    var index: Int64?
    var callID: String?
    var name: String
    var arguments: String
    var status: ConversationToolStatus
    var label: String?
    var detail: String?
    var startedAt: String?
    var endedAt: String?
    var durationMs: UInt64?
    var attempt: UInt64?
    var parentCallId: String?
    var parallelGroupId: String?
    var jobId: String?
    var result: String?
    var rawResult: String?
    var error: String?

    init(id: String, name: String, arguments: String, status: ConversationToolStatus) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.status = status
    }

    init?(_ json: JSON) {
        guard let id = json["id"]?.string, let name = json["name"]?.string,
              let arguments = json["arguments"]?.string,
              let status = json["status"]?.string.flatMap(ConversationToolStatus.init(rawValue:)) else { return nil }
        self.init(id: id, name: name, arguments: arguments, status: status)
        index = json["index"]?.double.map { Int64($0) }
        callID = json["callID"]?.string
        label = json["label"]?.string
        detail = json["detail"]?.string
        startedAt = json["startedAt"]?.string
        endedAt = json["endedAt"]?.string
        durationMs = json["durationMs"]?.double.flatMap { $0 >= 0 ? UInt64($0) : nil }
        attempt = json["attempt"]?.double.flatMap { $0 >= 0 ? UInt64($0) : nil }
        parentCallId = json["parentCallId"]?.string
        parallelGroupId = json["parallelGroupId"]?.string
        jobId = json["jobId"]?.string
        result = json["result"]?.string
        rawResult = json["rawResult"]?.string
        error = json["error"]?.string
    }

    var json: JSON {
        var object: [String: JSON] = [
            "id": .string(id),
            "index": index.map { .number(Double($0)) } ?? .null,
            "callID": .optional(callID),
            "name": .string(name),
            "arguments": .string(arguments),
            "status": .string(status.rawValue),
        ]
        let optional: [(String, String?)] = [
            ("label", label), ("detail", detail), ("startedAt", startedAt), ("endedAt", endedAt),
            ("parentCallId", parentCallId), ("parallelGroupId", parallelGroupId), ("jobId", jobId),
            ("result", result), ("rawResult", rawResult), ("error", error),
        ]
        for (key, value) in optional { if let value { object[key] = .string(value) } }
        if let durationMs { object["durationMs"] = .uint(durationMs) }
        if let attempt { object["attempt"] = .uint(attempt) }
        return .object(object)
    }
}

struct ConversationModelActivity {
    var phase: JSON
    var title: String
    var detail: String?
    var runId: String?

    var phaseString: String? { phase.string }

    var json: JSON {
        var object: [String: JSON] = ["phase": phase, "title": .string(title), "detail": .optional(detail)]
        if let runId { object["run_id"] = .string(runId) }
        return .object(object)
    }
}

enum ConversationKind {
    case user(content: String)
    case assistant(content: String, toolCalls: [ConversationToolCall])
    case reasoning(content: String, summary: String?)
    case activity(ConversationModelActivity)
    case toolCall(ConversationToolCall)
    case skill(name: String, content: String, status: String?)
    case mcp(server: String, name: String, content: String, isError: Bool)
    case system(content: String)
}

struct ConversationEntry {
    var id: String
    var kind: ConversationKind

    init(id: String, kind: ConversationKind) {
        self.id = id
        self.kind = kind
    }

    /// Entries that would fail Rust deserialization are skipped.
    init?(_ json: JSON) {
        guard let id = json["id"]?.string, let kind = json["kind"], let type = kind["type"]?.string else { return nil }
        self.id = id
        func text(_ key: String) -> String? { kind[key]?.string }
        switch type {
        case "user":
            guard let content = text("content") else { return nil }
            self.kind = .user(content: content)
        case "assistant":
            guard let content = text("content") else { return nil }
            var calls: [ConversationToolCall] = []
            for call in kind["toolCalls"]?.array ?? [] {
                guard let parsed = ConversationToolCall(call) else { return nil }
                calls.append(parsed)
            }
            self.kind = .assistant(content: content, toolCalls: calls)
        case "reasoning":
            guard let content = text("content") else { return nil }
            self.kind = .reasoning(content: content, summary: text("summary"))
        case "activity":
            guard let activity = kind["activity"], let title = activity["title"]?.string else { return nil }
            self.kind = .activity(ConversationModelActivity(
                phase: activity["phase"] ?? .null, title: title, detail: activity["detail"]?.string,
                runId: activity["run_id"]?.string))
        case "toolCall":
            guard let call = kind["toolCall"].flatMap(ConversationToolCall.init) else { return nil }
            self.kind = .toolCall(call)
        case "skill":
            guard let name = text("name"), let content = text("content") else { return nil }
            self.kind = .skill(name: name, content: content, status: text("status"))
        case "mcp":
            guard let server = text("server"), let name = text("name"), let content = text("content"),
                  let isError = kind["isError"]?.bool else { return nil }
            self.kind = .mcp(server: server, name: name, content: content, isError: isError)
        case "system":
            guard let content = text("content") else { return nil }
            self.kind = .system(content: content)
        default:
            return nil
        }
    }

    var isUser: Bool { if case .user = kind { return true }; return false }
    var isAssistant: Bool { if case .assistant = kind { return true }; return false }

    var json: JSON {
        let kindJSON: JSON
        switch kind {
        case .user(let content): kindJSON = ["type": "user", "content": .string(content)]
        case .assistant(let content, let calls):
            kindJSON = ["type": "assistant", "content": .string(content), "toolCalls": .array(calls.map(\.json))]
        case .reasoning(let content, let summary):
            kindJSON = ["type": "reasoning", "content": .string(content), "summary": .optional(summary)]
        case .activity(let activity): kindJSON = ["type": "activity", "activity": activity.json]
        case .toolCall(let call): kindJSON = ["type": "toolCall", "toolCall": call.json]
        case .skill(let name, let content, let status):
            kindJSON = ["type": "skill", "name": .string(name), "content": .string(content), "status": .optional(status)]
        case .mcp(let server, let name, let content, let isError):
            kindJSON = ["type": "mcp", "server": .string(server), "name": .string(name), "content": .string(content),
                        "isError": .bool(isError)]
        case .system(let content): kindJSON = ["type": "system", "content": .string(content)]
        }
        return ["id": .string(id), "kind": kindJSON]
    }
}

/// The `BridgeState` fields the conversation projection reads.
struct ConversationHarness {
    var conversation: [ConversationEntry] = []
    var isStreaming = false
    var activeAssistantEntryId: String?
    var activeAssistantText = ""
    var activeActivityEntryId: String?
    var activeReasoningEntryId: String?
    var activeReasoningText = ""
    var activeReasoningSummary = ""
    var errorMessage: String?

    init() {}

    init(_ state: JSON) {
        conversation = (state["conversation"]?.array ?? []).compactMap(ConversationEntry.init)
        isStreaming = state["is_streaming"]?.bool ?? false
        activeAssistantEntryId = state["active_assistant_entry_id"]?.string
        activeAssistantText = state["active_assistant_text"]?.string ?? ""
        activeActivityEntryId = state["active_activity_entry_id"]?.string
        activeReasoningEntryId = state["active_reasoning_entry_id"]?.string
        activeReasoningText = state["active_reasoning_text"]?.string ?? ""
        activeReasoningSummary = state["active_reasoning_summary"]?.string ?? ""
        errorMessage = state["error_message"]?.string
    }
}

// MARK: - Tool specs (Harness/tools/spec.rs)

/// Semantic family of a tool. Frontends choose one icon per kind, never per tool name.
enum ConversationToolKind {
    case shell, edit, read, search, listing, web, data, screen, capability, memory, question, context, mcp, skill
    case worker, other
}

/// Name → (kind, transcript title) for every built-in tool. Only the title is read by the projection; the active, done and
/// failed phrases belong to the compact (TUI) labels, which are not ported here.
private let conversationToolSpecs: [String: (ConversationToolKind, String)] = [
    "read_file": (.read, "Read file"),
    "view_image": (.read, "View image"),
    "search_workspace": (.search, "Code search"),
    "apply_file_edits": (.edit, "Edit files"),
    "run_shell": (.shell, "Command"),
    "shell_job": (.shell, "Command"),
    "read_artifact": (.read, "Read output"),
    "web_search": (.web, "Web search"),
    "web_read": (.web, "Web page"),
    "ask_user": (.question, "Question"),
    "search_tools": (.capability, "Tool search"),
    "find_capabilities": (.capability, "Capability search"),
    "activate_capability": (.capability, "Capability"),
    "outline": (.read, "Outline"),
    "find_symbol": (.search, "Symbol search"),
    "read_document": (.read, "Read document"),
    "analyze_data": (.data, "Data analysis"),
    "artifact_info": (.read, "Output info"),
    "search_artifact": (.search, "Output search"),
    "request_shell_permission": (.shell, "Shell permission"),
    "memory_save": (.memory, "Memory"),
    "memory_search": (.memory, "Memory"),
    "memory_get": (.memory, "Memory"),
    "memory_forget": (.memory, "Memory"),
    "computer_use": (.screen, "Screen control"),
    "computer_use_reset": (.screen, "Screen control"),
    "context_status": (.context, "Context"),
    "new_context": (.context, "Context"),
    "context_history": (.context, "Context history"),
    "read_files": (.read, "Read file"),
    "list_files": (.listing, "File list"),
    "desktop_control": (.screen, "Screen control"),
    // Claude Code's tools (`claude-code/…` runs).
    "Bash": (.shell, "Command"),
    "Read": (.read, "Read file"),
    "Edit": (.edit, "Edit file"),
    "Write": (.edit, "Write file"),
    "NotebookEdit": (.edit, "Edit file"),
    "Grep": (.search, "Code search"),
    "Glob": (.search, "File search"),
    "WebSearch": (.web, "Web search"),
    "WebFetch": (.web, "Web page"),
    "AskUserQuestion": (.question, "Question"),
    "Agent": (.worker, "Agent"),
    "Task": (.worker, "Agent"),
]

/// `tool_presentation`: kind and title for any tool name. A provider namespace (`functions.read_file`) does not change
/// the tool.
func conversationToolPresentation(_ name: String) -> (kind: ConversationToolKind, title: String) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let base = trimmed.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? trimmed
    if let spec = conversationToolSpecs[base] { return spec }
    if base.hasPrefix("mcp_") { return (.mcp, "MCP") }
    if base.hasPrefix("skill_") { return (.skill, "Skill") }
    if base.hasPrefix("worker_") { return (.worker, "Worker") }
    return (.other, "Tool")
}
