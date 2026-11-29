import Foundation
import GenericAI

// Port of UI/conversation/types.rs. Rich details are built directly as their wire JSON (see ConversationRich.swift); the
// projection only needs to know whether there are any.

enum ConversationIcon: String {
    case terminal, edit, file, search, folder, screen, web, mcp, skill, tool, reasoning, info, error, copy, refresh
    case activity
}

struct ConversationDetailSection: Equatable {
    var title: String
    var content: String
    var monospaced = false
    var isError = false
    var hasBackground = false

    var json: JSON {
        ["title": .string(title), "content": .string(content), "monospaced": .bool(monospaced),
         "is_error": .bool(isError), "has_background": .bool(hasBackground)]
    }
}

/// `820 ms` below one second, `1.4 s` above.
func conversationFormatDurationMs(_ duration: UInt64) -> String {
    duration < 1000 ? "\(duration) ms" : String(format: "%.1f s", Double(duration) / 1000.0)
}

struct ConversationToolView {
    var rawTool: ConversationToolCall
    var title: String
    var summary: String?
    var statusLabel: String?
    var metadata: String?
    var active: Bool
    var failed: Bool
    var awaitsPermission: Bool
    var icon: ConversationIcon
    var details: [ConversationDetailSection]
    var rich: [JSON]
    var raw: [ConversationDetailSection]

    var json: JSON {
        var object: [String: JSON] = [
            "raw_tool": rawTool.json, "title": .string(title), "summary": .optional(summary),
            "status_label": .optional(statusLabel), "metadata": .optional(metadata), "active": .bool(active),
            "failed": .bool(failed), "awaits_permission": .bool(awaitsPermission), "icon": .string(icon.rawValue),
            "details": .array(details.map(\.json)),
        ]
        if !rich.isEmpty { object["rich"] = .array(rich) }
        if !raw.isEmpty { object["raw"] = .array(raw.map(\.json)) }
        return .object(object)
    }
}

/// Some providers report only a count and a generic phase ("6 · Running"). That is not a description of work.
func conversationIsOpaqueWorkLabel(_ label: String) -> Bool {
    let phases: Set<String> = ["running", "working", "preparing", "pending", "in progress"]
    let units: Set<String> = ["action", "actions", "activities", "tool", "tools", "call", "calls", "event", "events"]
    return label.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "·" || $0 == "•" || $0 == "." })
        .map { conversationTrim(String($0)) }
        .filter { !$0.isEmpty }
        .allSatisfy { part in
            let part = conversationASCIILowercase(part)
            if phases.contains(part) { return true }
            let digits = String(part.drop(while: { $0.isASCII && $0.isNumber }))
            return digits.utf8.count < part.utf8.count && (digits.isEmpty || units.contains(conversationTrim(digits)))
        }
}

struct ConversationTraceView {
    var id: String
    var title: String
    var summary: String?
    var statusLabel: String?
    var metadata: String?
    var icon: ConversationIcon
    var active: Bool
    var expanded: Bool
    var details: [ConversationDetailSection]
    var rich: [JSON] = []
    var raw: [ConversationDetailSection] = []
    var rawExpanded = false
    var label = ""
    var context: String?
    var attention: (label: String, approval: Bool)?
    var hasDetails = false

    /// Whether opening the row reveals anything.
    var revealsDetails: Bool { !details.isEmpty || metadata != nil || !rich.isEmpty }

    /// Derives the presentation fields from the semantic ones.
    mutating func finish() {
        let summary = self.summary.flatMap { !$0.isEmpty && $0 != title ? $0 : nil }
        let full = summary.map { "\(title) · \($0)" } ?? title
        let opaque = conversationIsOpaqueWorkLabel(full)
        context = opaque ? nil : summary
        label = opaque ? "Working" : title
        attention = attentionLabel.map { label in
            let lower = conversationASCIILowercase(label)
            return (label, lower.contains("approv") || lower.contains("permission"))
        }
        hasDetails = revealsDetails
    }

    /// Stable ID of the raw-inspection disclosure shown beneath a rich view.
    var rawId: String? { !rich.isEmpty && !raw.isEmpty ? "raw:\(id)" : nil }

    /// Only exceptional states need visible status copy beside the action.
    var attentionLabel: String? {
        guard let label = statusLabel else { return nil }
        let lower = conversationASCIILowercase(label)
        let words = ["permission", "approv", "fail", "error", "denied", "timed", "cancel", "interrupt"]
        return words.contains(where: { lower.contains($0) }) ? label : nil
    }

    var json: JSON {
        var object: [String: JSON] = [
            "id": .string(id), "title": .string(title), "summary": .optional(summary),
            "status_label": .optional(statusLabel), "metadata": .optional(metadata), "icon": .string(icon.rawValue),
            "active": .bool(active), "expanded": .bool(expanded), "details": .array(details.map(\.json)),
            "raw_expanded": .bool(rawExpanded), "label": .string(label), "has_details": .bool(hasDetails),
        ]
        if !rich.isEmpty { object["rich"] = .array(rich) }
        if !raw.isEmpty { object["raw"] = .array(raw.map(\.json)) }
        if let context { object["context"] = .string(context) }
        if let attention {
            object["attention"] = ["label": .string(attention.label), "kind": attention.approval ? "approval" : "problem"]
        }
        return .object(object)
    }
}

enum ConversationActivityEvent {
    case activity(id: String, key: String, activity: ConversationModelActivity, isActive: Bool, trace: ConversationTraceView)
    case tool(key: String, tool: ConversationToolCall, view: ConversationToolView, trace: ConversationTraceView)
    case skill(id: String, key: String, name: String, content: String, status: String?, trace: ConversationTraceView)
    case mcp(id: String, key: String, server: String, name: String, content: String, isError: Bool,
             trace: ConversationTraceView)

    var key: String {
        switch self {
        case .activity(_, let key, _, _, _), .tool(let key, _, _, _), .skill(_, let key, _, _, _, _),
             .mcp(_, let key, _, _, _, _, _): return key
        }
    }

    var trace: ConversationTraceView {
        get {
            switch self {
            case .activity(_, _, _, _, let t), .tool(_, _, _, let t), .skill(_, _, _, _, _, let t),
                 .mcp(_, _, _, _, _, _, let t): return t
            }
        }
        set {
            switch self {
            case .activity(let a, let b, let c, let d, _): self = .activity(id: a, key: b, activity: c, isActive: d, trace: newValue)
            case .tool(let a, let b, let c, _): self = .tool(key: a, tool: b, view: c, trace: newValue)
            case .skill(let a, let b, let c, let d, let e, _):
                self = .skill(id: a, key: b, name: c, content: d, status: e, trace: newValue)
            case .mcp(let a, let b, let c, let d, let e, let f, _):
                self = .mcp(id: a, key: b, server: c, name: d, content: e, isError: f, trace: newValue)
            }
        }
    }

    var failed: Bool {
        switch self {
        case .tool(_, _, let view, _): return view.failed
        case .mcp(_, _, _, _, _, let isError, _): return isError
        default: return false
        }
    }

    var awaitsPermission: Bool {
        if case .tool(_, _, let view, _) = self { return view.awaitsPermission }
        return false
    }

    var json: JSON {
        switch self {
        case .activity(let id, let key, let activity, let isActive, let trace):
            return ["type": "activity", "id": .string(id), "key": .string(key), "activity": activity.json,
                    "is_active": .bool(isActive), "trace": trace.json]
        case .tool(let key, let tool, let view, let trace):
            return ["type": "tool", "key": .string(key), "tool": tool.json, "view": view.json, "trace": trace.json]
        case .skill(let id, let key, let name, let content, let status, let trace):
            return ["type": "skill", "id": .string(id), "key": .string(key), "name": .string(name),
                    "content": .string(content), "status": .optional(status), "trace": trace.json]
        case .mcp(let id, let key, let server, let name, let content, let isError, let trace):
            return ["type": "mcp", "id": .string(id), "key": .string(key), "server": .string(server),
                    "name": .string(name), "content": .string(content), "is_error": .bool(isError),
                    "trace": trace.json]
        }
    }
}

struct ConversationActivityGroup {
    var id: String
    var events: [ConversationActivityEvent]
    var summary: String
    var narration: String?
    var thinking: String?
    var statusLabel: String?
    var active: Bool
    var failed: Bool
    var awaitsPermission: Bool
    var expanded: Bool

    /// A singleton is one disclosure, not a group wrapped around the same row.
    var singleTrace: ConversationTraceView? {
        guard narration == nil, events.count == 1 else { return nil }
        var trace = events[0].trace
        trace.id = id
        trace.expanded = expanded
        return trace
    }

    var json: JSON {
        var object: [String: JSON] = [
            "id": .string(id), "events": .array(events.map(\.json)), "summary": .string(summary),
            "active": .bool(active), "failed": .bool(failed), "awaits_permission": .bool(awaitsPermission),
            "expanded": .bool(expanded),
        ]
        if let narration { object["narration"] = .string(narration) }
        if let thinking { object["thinking"] = .string(thinking) }
        if let statusLabel { object["status_label"] = .string(statusLabel) }
        return .object(object)
    }
}

/// `ConversationAction`, serialized adjacently tagged: `{"type": "toggle", "value": "tool:1"}`.
public enum ConversationAction: Equatable, Sendable {
    case toggle(String)
    case select(String?)
    case moveSelection(Int)
    case setExpandAll(Bool)
    case setInspectWork(Bool)
    case copy(String)
    case edit(String)
    case regenerate(String)
    case reset

    /// Decodes the wire form; nil when it is not a conversation action.
    public init?(json: JSON) {
        let value = json["value"]
        switch json["type"]?.string {
        case "toggle": guard let v = value?.string else { return nil }; self = .toggle(v)
        case "select":
            guard let value else { return nil }
            if value.isNull { self = .select(nil) } else if let v = value.string { self = .select(v) } else { return nil }
        case "move_selection":
            guard let v = value?.double, v.rounded() == v else { return nil }; self = .moveSelection(Int(v))
        case "set_expand_all": guard let v = value?.bool else { return nil }; self = .setExpandAll(v)
        case "set_inspect_work": guard let v = value?.bool else { return nil }; self = .setInspectWork(v)
        case "copy": guard let v = value?.string else { return nil }; self = .copy(v)
        case "edit": guard let v = value?.string else { return nil }; self = .edit(v)
        case "regenerate": guard let v = value?.string else { return nil }; self = .regenerate(v)
        case "reset": self = .reset
        default: return nil
        }
    }

    public var json: JSON {
        switch self {
        case .toggle(let v): return ["type": "toggle", "value": .string(v)]
        case .select(let v): return ["type": "select", "value": .optional(v)]
        case .moveSelection(let v): return ["type": "move_selection", "value": .int(v)]
        case .setExpandAll(let v): return ["type": "set_expand_all", "value": .bool(v)]
        case .setInspectWork(let v): return ["type": "set_inspect_work", "value": .bool(v)]
        case .copy(let v): return ["type": "copy", "value": .string(v)]
        case .edit(let v): return ["type": "edit", "value": .string(v)]
        case .regenerate(let v): return ["type": "regenerate", "value": .string(v)]
        case .reset: return ["type": "reset"]
        }
    }
}

struct ConversationMessageControl {
    var label: String
    var icon: ConversationIcon
    var action: ConversationAction
    var enabled: Bool

    var json: JSON {
        ["label": .string(label), "icon": .string(icon.rawValue), "action": action.json, "enabled": .bool(enabled)]
    }
}

enum ConversationDisplayItem {
    case entry(id: String, entry: ConversationEntry, controls: [ConversationMessageControl],
               prompt: (preview: String, expanded: Bool)?)
    case activity(id: String, group: ConversationActivityGroup)
    case reasoning(id: String, content: String, summary: String?, isActive: Bool, trace: ConversationTraceView)

    var id: String {
        switch self {
        case .entry(let id, _, _, _), .activity(let id, _), .reasoning(let id, _, _, _, _): return id
        }
    }

    var json: JSON {
        switch self {
        case .entry(let id, let entry, let controls, let prompt):
            var object: [String: JSON] = ["type": "entry", "id": .string(id), "entry": entry.json,
                                          "controls": .array(controls.map(\.json))]
            if let prompt { object["prompt"] = ["preview": .string(prompt.preview), "expanded": .bool(prompt.expanded)] }
            return .object(object)
        case .activity(let id, let group):
            return ["type": "activity", "id": .string(id), "group": group.json]
        case .reasoning(let id, let content, let summary, let isActive, let trace):
            return ["type": "reasoning", "id": .string(id), "content": .string(content), "summary": .optional(summary),
                    "is_active": .bool(isActive), "trace": trace.json]
        }
    }
}

struct ConversationView {
    var items: [ConversationDisplayItem]
    var lastUserId: String?
    var lastAssistantId: String?
    var streamingText: String
    var streaming: Bool
    var preparing: Bool
    var preparingLabel: String
    var thinking: Bool
    var error: String?
    var selected: String?

    /// Visible work disclosures, in the same order as native row geometry.
    var workIds: [String] {
        var ids: [String] = []
        for item in items {
            switch item {
            case .entry(let id, _, _, let prompt): if prompt != nil { ids.append(id) }
            case .reasoning: break
            case .activity(let id, let group):
                if group.narration != nil {
                    ids.append(id)
                    if group.expanded {
                        for event in group.events where event.trace.revealsDetails {
                            ids.append(event.key)
                            if event.trace.expanded, let raw = event.trace.rawId { ids.append(raw) }
                        }
                    }
                } else if group.events.count > 1 {
                    // Headerless groups expose each call regardless of the legacy aggregate expansion flag.
                    for event in group.events where !event.trace.details.isEmpty || event.trace.metadata != nil {
                        ids.append(event.key)
                        if event.trace.expanded, let raw = event.trace.rawId { ids.append(raw) }
                    }
                } else if let trace = group.singleTrace {
                    ids.append(id)
                    if trace.expanded, let raw = trace.rawId { ids.append(raw) }
                }
            }
        }
        return ids
    }

    var json: JSON {
        ["items": .array(items.map(\.json)), "last_user_id": .optional(lastUserId),
         "last_assistant_id": .optional(lastAssistantId), "streaming_text": .string(streamingText),
         "streaming": .bool(streaming), "preparing": .bool(preparing), "preparing_label": .string(preparingLabel),
         "thinking": .bool(thinking), "error": .optional(error), "selected": .optional(selected)]
    }
}

/// `ConversationEffect`: what an action asks of the host. `regenerateLast` stands for
/// `HarnessCommand::RegenerateLast`, which the host must deliver before committing the action.
public struct ConversationEffect: Equatable, Sendable {
    public var regenerateLast = false
    public var copy: (entryId: String, text: String)?
    public var editDraft: String?

    public init() {}

    public static func == (lhs: ConversationEffect, rhs: ConversationEffect) -> Bool {
        lhs.regenerateLast == rhs.regenerateLast && lhs.copy?.entryId == rhs.copy?.entryId
            && lhs.copy?.text == rhs.copy?.text && lhs.editDraft == rhs.editDraft
    }

    /// `ConversationUiEffect`: the clipboard/editor part sent to clients as the message's `effect`.
    public var uiJSON: JSON {
        ["copy": copy.map { ["entry_id": .string($0.entryId), "text": .string($0.text)] } ?? .null,
         "edit_draft": .optional(editDraft)]
    }
}

// MARK: - Rust string semantics

/// `str::trim` (Unicode White_Space).
func conversationTrim(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

func conversationTrimEnd(_ text: String) -> String {
    var scalars = Substring(text).unicodeScalars
    while let last = scalars.last, CharacterSet.whitespacesAndNewlines.contains(last) { scalars.removeLast() }
    return String(scalars)
}

/// `to_ascii_lowercase`.
func conversationASCIILowercase(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
        (65...90).contains(scalar.value) ? Unicode.Scalar(scalar.value + 32)! : scalar
    }))
}

/// `str::lines`: split on `\n`, dropping one trailing `\r` per line and a final empty line.
func conversationLines(_ text: String) -> [String] {
    conversationSplitNewlines(text, dropTrailingEmpty: true).map { line in
        var line = line
        if line.unicodeScalars.last == "\r" { line.unicodeScalars.removeLast() }
        return line
    }
}

/// `str::split('\n')` on Unicode scalars (a Swift `Character` would treat `\r\n` as one).
func conversationSplitNewlines(_ text: String, dropTrailingEmpty: Bool = false) -> [String] {
    if dropTrailingEmpty && text.isEmpty { return [] }
    var lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        .map { String(String.UnicodeScalarView($0)) }
    if dropTrailingEmpty, text.unicodeScalars.last == "\n" { lines.removeLast() }
    return lines
}
