import Foundation
import GenericAI

// Port of Yeet/UI/agents/ (state.rs transitions, projection.rs view) and agents_session.rs revisions.
// Agent Groups are out of product scope for now: the view projection is ported in full (it is pure), and the
// transitions are ported so the shell can open/close the sheet; command JSON shapes follow FrontendCommand.

/// `AgentState`.
public struct AgentState: Sendable, Equatable {
    public var open = false
    public var selected: String?
    public var creatingGroup = false
    public var inputFocused = false
    public init() {}

    var json: JSON {
        ["open": .bool(open), "selected": .optional(selected), "creating_group": .bool(creatingGroup), "input_focused": .bool(inputFocused)]
    }

    private func selectedMember(_ group: JSON) -> JSON? {
        guard let id = selected else { return nil }
        return group["members"]?.array?.first { $0["id"]?.string == id }
    }

    mutating func reconcile(_ group: JSON) {
        if selected != nil && selectedMember(group) == nil { selected = nil }
    }

    /// `AgentState::apply`. `action` is the `AgentAction` wire value (`tag/content`). Returns the FrontendCommand, if any.
    @discardableResult
    public mutating func apply(_ action: JSON, state: JSON) -> JSON? {
        let group = normalizedGroup(state["agent_group"])
        reconcile(group)
        let status = group["status"]?.string ?? ""
        let groupID = group["groupId"] ?? ""
        let hasObjective = !(group["objective"]?.isNull ?? true)
        let members = group["members"]?.array ?? []
        switch action["type"]?.string {
        case "open": open = true; inputFocused = false
        case "close": open = false; selected = nil
        case "select":
            selected = action["value"]?.string
            reconcile(group)
            inputFocused = false
        case "steer": inputFocused = true
        case "create_group":
            if status != "running" && status != "paused" { creatingGroup = true; selected = nil; inputFocused = true }
        case "cancel_draft": creatingGroup = false
        case "run_group" where status == "paused": return ["type": "resume_agent_group", "group_id": groupID]
        case "run_group" where hasObjective && ["created", "completed", "failed"].contains(status):
            return ["type": "start_agent_group", "group_id": groupID]
        case "cancel_group" where status == "running": return ["type": "cancel_agent_group", "group_id": groupID]
        case "stop_group" where status == "running" || status == "paused": return ["type": "stop_agent_group", "group_id": groupID]
        case "inspect_group" where groupID.string?.isEmpty == false: return ["type": "inspect_agent_group", "group_id": groupID]
        case "stop":
            if let member = selectedMember(group) {
                return member["status"]?.string != "stopped" ? ["type": "stop_agent", "agent_id": member["id"] ?? .null] : nil
            }
            return status == "running" ? ["type": "cancel_agent_group", "group_id": groupID] : nil
        case "remove":
            if let member = selectedMember(group) {
                selected = nil
                return ["type": "remove_agent", "agent_id": member["id"] ?? .null]
            }
            return members.contains { $0["status"]?.string == "stopped" } ? ["type": "remove_agent", "agent_id": .null] : nil
        case "submit_draft":
            let text = (action["value"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if creatingGroup {
                guard status != "running" && status != "paused" else { return nil }
                creatingGroup = false
                return ["type": "create_agent_group", "objective": .string(text)]
            }
            if let member = selectedMember(group) {
                guard member["status"]?.string != "stopped" else { return nil }
                return ["type": "message_agent", "agent_id": member["id"] ?? "", "message": .string(text)]
            }
            guard state["is_streaming"]?.bool != true else { return nil }
            return ["type": "submit", "text": .string(text), "images": [], "attachment_ids": []]
        default: break // agent_group (opens group settings) and guarded-out actions produce no command.
        }
        return nil
    }

    /// `AgentState::view` → `AgentsView` JSON.
    public func view(_ state: JSON) -> JSON {
        let group = normalizedGroup(state["agent_group"])
        var normalized = self
        normalized.reconcile(group)
        let status = group["status"]?.string ?? ""
        let running = status == "running", paused = status == "paused"
        let hasObjective = !(group["objective"]?.isNull ?? true)
        let members = group["members"]?.array ?? []
        let activity = group["activity"]?.array ?? []
        let events = group["events"]?.array ?? []
        let groupID = group["groupId"]?.string ?? ""

        func control(_ label: String, _ icon: String, _ enabled: Bool, _ action: String) -> JSON {
            let visible: Bool = switch action {
            case "run_group", "cancel_group", "stop_group", "inspect_group": enabled
            case "create_group": enabled && !normalized.creatingGroup
            default: true
            }
            return ["label": .string(label), "icon": .string(icon), "enabled": .bool(enabled), "visible": .bool(visible),
                    "action": ["type": .string(action)]]
        }
        let groupControls: [JSON] = [
            control(paused ? "Resume group" : "Start group", "play",
                    paused || (hasObjective && ["created", "completed", "failed"].contains(status)), "run_group"),
            control("Cancel group", "stop", running, "cancel_group"),
            control("Stop group", "stop", running || paused, "stop_group"),
            control("Refresh state", "refresh", !groupID.isEmpty, "inspect_group"),
        ]
        let selected = normalized.selected.flatMap { id in members.first { $0["id"]?.string == id } }
        let selectedStopped = selected?["status"]?.string == "stopped"
        let selectionControls: [JSON] = [
            control("Steer", "message", selected == nil || !selectedStopped, "steer"),
            control("Stop", "stop", selected.map { _ in !selectedStopped } ?? running, "stop"),
            control("Remove", "remove", selected != nil || members.contains { $0["status"]?.string == "stopped" }, "remove"),
        ]
        let memberViews: [JSON] = members.map { member in
            let isSelected = normalized.selected != nil && normalized.selected == member["id"]?.string
            return ["member": member, "status": memberStatus(member).json, "selected": .bool(isSelected),
                    "select_action": ["type": "select", "value": isSelected ? .null : (member["id"] ?? .null)]]
        }
        let activeCount = members.filter { memberStatus($0).tone == "active" }.count
        let waitingCount = members.filter { memberStatus($0).tone == "waiting" }.count
        func actor(_ id: String?) -> String {
            guard let id else { return "Group coordinator" }
            if let member = members.first(where: { $0["id"]?.string == id }) { return member["description"]?.string ?? "" }
            return "Member \(id.prefix(8))"
        }
        var feed: [(sequence: Double?, json: JSON)]
        if !events.isEmpty {
            feed = events.filter { groupID.isEmpty || $0["groupId"]?.string == groupID }.map { event in
                let kind = event["kind"]?.string ?? ""
                let sequence = event["sequence"]?.double ?? 0
                let memberID = event["memberId"]?.string
                return (sequence, [
                    "id": .string("\(event["groupId"]?.string ?? ""):\(UInt64(sequence))"), "sequence": .number(sequence),
                    "at": event["at"] ?? "", "kind": .string(kind), "detail": event["detail"] ?? "",
                    "member_id": .optional(memberID), "actor": .string(actor(memberID)), "icon": .string(feedIcon(kind)),
                    "running": false, "tool": .null,
                ])
            }
            feed = feed.enumerated().sorted { a, b in
                a.element.sequence != b.element.sequence ? (a.element.sequence ?? 0) < (b.element.sequence ?? 0) : a.offset < b.offset
            }.map(\.element)
        } else {
            feed = activity.enumerated().filter { _, item in
                guard let id = normalized.selected else { return true }
                return item["from"]?.string == id || item["to"]?.string == id
            }.map { index, item in
                let from = item["from"]?.string, to = item["to"]?.string
                let kind = item["kind"]?.string ?? "message"
                var label = from == nil ? (kind == "steer" ? "You" : "Yeet") : actor(from)
                if let to { label += " → \(actor(to))" }
                let isRunning = kind == "tool" && members.contains { member in
                    guard member["activityState"]?.string == "tool_call", let memberID = member["id"]?.string, from == memberID else { return false }
                    return activity.lastIndex { $0["from"]?.string == memberID } == index
                }
                return (nil, [
                    "id": .string("\(item["at"]?.string ?? ""):\(index)"), "sequence": .null, "at": item["at"] ?? "",
                    "kind": .string(kind), "detail": item["text"] ?? "", "actor": .string(label),
                    "member_id": .optional(from ?? to), "icon": .string(feedIcon(kind)), "running": .bool(isRunning),
                    "tool": item["tool"] ?? .null,
                ])
            }
        }
        var feedJSON = Array(feed.map(\.json).reversed().prefix(60))
        if let id = normalized.selected, !events.isEmpty {
            feedJSON.removeAll { $0["member_id"]?.string != id }
        }
        let headline: String
        if let member = selected {
            let description = member["description"]?.string ?? ""
            headline = "\(description) \(memberVerb(member)) \(memberTask(activity, member) ?? description)"
        } else if !hasObjective {
            headline = "No Agent Group objective yet."
        } else {
            headline = "Group is \(status) · \(activeCount) active · \(waitingCount) waiting · \(members.count) members"
        }
        let finalResult = shellNonNull(group["finalResult"])
        let checkpoint = shellNonNull(group["checkpointSummary"])
        let findings = group["sharedFindings"]?.array ?? []
        func section(_ kind: String, _ layout: String, _ label: String, _ visible: Bool) -> JSON {
            ["kind": .string(kind), "layout": .string(layout), "label": .string(label), "visible": .bool(visible)]
        }
        return [
            "state": normalized.json,
            "group": group,
            "group_status": groupStatus(status).json,
            "accessible_label": "Agent Group",
            "empty_title": "No Agent Group yet",
            "settings_control": control("Group Agent settings", "settings", true, "agent_group"),
            "create_control": control(hasObjective ? "New group" : "Create group", "add", !running && !paused, "create_group"),
            "create_hint": .string(normalized.creatingGroup ? "Creating group objective" : running ? "Group is running" : paused ? "Group is paused" : "New group"),
            "composer_hint": .string(normalized.creatingGroup ? "Describe the shared Group Agent objective"
                : selected.map { "Steer \($0["description"]?.string ?? "")" } ?? "Steer the group coordinator"),
            "headline": .string(headline),
            "empty_message": .string(hasObjective
                ? "This shared objective is ready. Start the group to let the coordinator plan and delegate member tasks."
                : "Create a Group Agent objective. The coordinator will plan and delegate member tasks around it."),
            "findings": .array(findings.map { finding in
                ["member_id": finding["memberId"] ?? "", "task_id": finding["taskId"] ?? "", "at": finding["at"] ?? "",
                 "summary": finding["summary"] ?? "", "actor": .string(actor(finding["memberId"]?.string ?? ""))]
            }),
            "title": shellNonNull(group["objective"]) ?? "Agent Group",
            "result": finalResult ?? checkpoint ?? .null,
            "members": .array(memberViews),
            "feed": .array(feedJSON),
            "active_count": .int(activeCount),
            "waiting_count": .int(waitingCount),
            "group_controls": .array(groupControls),
            "selection_controls": .array(selectionControls),
            "sections": [
                section("objective", "full_width", "Shared objective", true),
                section("result", "full_width", finalResult != nil ? "Group result" : "Latest checkpoint", finalResult != nil || checkpoint != nil),
                section("members", "column", "Members", true),
                section("activity", "column", "Activity", true),
                section("findings", "full_width", "Shared findings", !findings.isEmpty),
            ],
        ]
    }
}

/// Fills `AgentGroupItem` serde defaults so a sparse group serializes like Rust's.
func normalizedGroup(_ group: JSON?) -> JSON {
    var result: JSON = ["groupId": "", "objective": .null, "status": "", "finalResult": .null, "checkpointSummary": .null,
                        "members": [], "activity": [], "startedAt": .null, "events": [], "sharedFindings": []]
    for (key, value) in group?.object ?? [:] { result[key] = value }
    return result
}

struct MemberStatus {
    var key: String, label: String, tone: String
    var json: JSON { ["key": .string(key), "label": .string(label), "tone": .string(tone)] }
}

/// `member_status`.
func memberStatus(_ member: JSON) -> MemberStatus {
    let status = member["status"]?.string ?? "", activity = member["activityState"]?.string ?? ""
    let task = member["taskStatus"]?.string ?? ""
    let (key, label, tone): (String, String, String) =
        if task == "failed" { ("failed", "Failed", "error") }
        else if task == "cancelled" { ("cancelled", "Cancelled", "error") }
        else if status == "stopped" { ("stopped", "Stopped", "error") }
        else if activity == "reasoning" { ("reasoning", "Reasoning", "active") }
        else if activity == "tool_call" { ("tool call", "Using a tool", "active") }
        else if activity == "provider_activity" { ("working", "Working", "active") }
        else if activity == "waiting_for_input" { ("input", "Waiting for input", "waiting") }
        else if activity == "queued" { ("queued", "Queued", "active") }
        else if task == "needs_verification" { ("review", "Needs review", "waiting") }
        else if ["verified", "reported", "done"].contains(task) { ("done", "Completed", "complete") }
        else if status == "running" { ("running", "Running", "active") }
        else { ("idle", "Idle", "idle") }
    return MemberStatus(key: key, label: label, tone: tone)
}

/// `member_verb`.
func memberVerb(_ member: JSON) -> String {
    switch memberStatus(member).key {
    case "running", "reasoning", "working", "queued": "is working on:"
    case "tool call": "is calling a tool for:"
    case "input": "is waiting for input on:"
    case "review": "is waiting for review of:"
    case "failed": "failed:"
    case "stopped", "cancelled": "stopped working on:"
    default: "finished:"
    }
}

/// `member_task`: the coordinator's initial assignment.
func memberTask(_ activity: [JSON], _ member: JSON) -> String? {
    activity.first { entry in
        (entry["from"]?.isNull ?? true) && entry["to"] == member["id"] && (entry["kind"]?.string ?? "message") == "message"
    }?["text"]?.string
}

/// `group_status`.
func groupStatus(_ status: String) -> MemberStatus {
    let tone = switch status {
    case "running", "queued": "active"
    case "paused": "waiting"
    case "failed", "cancelled", "stopped": "error"
    case "completed": "complete"
    default: "idle"
    }
    let label = status.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    return MemberStatus(key: status, label: label.isEmpty ? "Idle" : label, tone: tone)
}

private func feedIcon(_ kind: String) -> String {
    switch kind {
    case "tool": "tool"
    case "finished": "complete"
    case "failed": "error"
    case "stopped": "stop"
    default: "message"
    }
}
