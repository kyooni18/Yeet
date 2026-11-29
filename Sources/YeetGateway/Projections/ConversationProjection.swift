import Foundation

// Port of UI/conversation/projection.rs: one transcript ordering and visibility policy; adapters only paint its items.

private func terminalLabel(_ text: String) -> Bool {
    ["done", "completed", "complete"].contains(conversationTrim(text).lowercased())
}

func conversationShouldDisplayReasoning(_ content: String, _ summary: String?) -> Bool {
    !((terminalLabel(content) && (summary.map(terminalLabel) ?? true))
        || (conversationTrim(content).isEmpty && (summary.map(terminalLabel) ?? false)))
}

func conversationShouldDisplayActivity(_ activity: ConversationModelActivity) -> Bool {
    guard let phase = activity.phaseString, conversationASCIILowercase(conversationTrim(phase)) == "done" else {
        return true
    }
    let detail = activity.detail.map(conversationTrim) ?? ""
    if terminalLabel(activity.title) && (detail.isEmpty || terminalLabel(detail)) { return false }
    return !(["reasoning", "추론", "reasoning status"].contains(conversationTrim(activity.title).lowercased())
        && !detail.isEmpty && terminalLabel(detail))
}

/// "Thinking" is run state, not work.
private func thinkingPhase(_ activity: ConversationModelActivity) -> Bool {
    activity.phaseString == "thinking" || activity.phaseString == "reasoning"
}

private func routineToolPhase(_ activity: ConversationModelActivity) -> Bool {
    ["tool", "tool-complete", "tool-failed"].contains(activity.phaseString ?? "")
}

/// Which entries belong to a turn (user message to user message) that has a real, visible tool call.
private func turnsWithVisibleTools(_ entries: [ConversationEntry]) -> [Bool] {
    var hasTool = Array(repeating: false, count: entries.count)
    var turnStart = 0
    var anyTool = false
    for (index, entry) in entries.enumerated() {
        if entry.isUser {
            for i in turnStart..<index { hasTool[i] = anyTool }
            turnStart = index
            anyTool = false
        }
        switch entry.kind {
        case .toolCall(let call): anyTool = anyTool || call.status != .suppressed
        case .assistant(_, let calls): anyTool = anyTool || calls.contains { $0.status != .suppressed }
        default: break
        }
    }
    for i in turnStart..<entries.count { hasTool[i] = anyTool }
    return hasTool
}

private func readable(_ text: String) -> String {
    conversationTrim(text).replacingOccurrences(of: "****", with: "\n\n").replacingOccurrences(of: "**", with: "")
}

private func usefulLine(_ text: String, last: Bool) -> String {
    let lines = conversationLines(text).map(conversationTrim).filter { !$0.isEmpty }
    return (last ? lines.last : lines.first) ?? ""
}

private func details(_ title: String, _ content: String) -> [ConversationDetailSection] {
    content.isEmpty ? [] : [ConversationDetailSection(title: title, content: content)]
}

private func trace(_ state: ConversationState, _ id: String, _ title: String, _ summary: String?,
                   _ icon: ConversationIcon, _ active: Bool, _ sections: [ConversationDetailSection])
    -> ConversationTraceView {
    ConversationTraceView(
        id: id, title: title, summary: summary, statusLabel: nil, metadata: nil, icon: icon, active: active,
        expanded: state.expandedFor(id, default: false),
        details: sections.flatMap { section in
            ConversationReadable.sections(section.title, section.content).map { item in
                var item = item
                item.isError = section.isError
                return item
            }
        },
        raw: sections.filter { ConversationRawValue.parse($0.content) != nil },
        rawExpanded: state.expandedFor("raw:\(id)", default: false))
}

private struct PendingThinking {
    var entryId: String
    var content: String
    var summary: String
}

private struct Projector {
    let entries: [ConversationEntry]
    let harness: ConversationHarness
    let state: ConversationState
    let lastUser: String?
    let lastAssistant: String?
    var items: [ConversationDisplayItem] = []
    var pending: [ConversationActivityEvent] = []
    var pendingThinking: PendingThinking?
    var pendingText: ConversationEntry?
    var seen: Set<String> = []

    mutating func appendTool(_ tool: ConversationToolCall) {
        guard tool.status != .suppressed, seen.insert(tool.id).inserted else { return }
        let view = ConversationTools.project(tool)
        let key = "tool:\(tool.id)"
        let trace = ConversationTraceView(
            id: key, title: view.title, summary: view.summary, statusLabel: view.statusLabel, metadata: view.metadata,
            icon: view.icon, active: view.active, expanded: state.expandedFor(key, default: false),
            details: view.details, rich: view.rich, raw: view.raw,
            // Raw inspection is opted into per tool; "expand all" does not open it.
            rawExpanded: state.expanded["raw:\(key)"] ?? false)
        pending.append(.tool(key: key, tool: tool, view: view, trace: trace))
    }

    private func statusLabel(_ awaitsPermission: Bool) -> String? {
        var labels: [String] = []
        // Keep approval first when it coexists with a failed/background tool.
        if awaitsPermission { labels.append("Awaiting approval") }
        for event in pending {
            if let label = event.trace.attentionLabel, !labels.contains(label) { labels.append(label) }
        }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }

    private static func rowSummary(_ trace: ConversationTraceView) -> String {
        if let summary = trace.summary, !summary.isEmpty, summary != trace.title { return "\(trace.title) · \(summary)" }
        return trace.title
    }

    /// Closes the work collected so far. Assistant text waits here until it is known whether tool calls follow it.
    mutating func flush() {
        guard let first = pending.first else {
            if let thinking = pendingThinking {
                pendingThinking = nil
                appendReasoning(thinking.entryId, thinking.content, thinking.summary, active: false)
            }
            if let entry = pendingText {
                pendingText = nil
                appendEntry(entry)
            }
            return
        }
        var text: (String, String)?
        if let entry = pendingText, case .assistant(let content, _) = entry.kind {
            let body = readable(content)
            if !body.isEmpty { text = (entry.id, body) }
        }
        pendingText = nil
        let thinking = pendingThinking
        pendingThinking = nil
        var dropdown: (String, String, String?)?
        if let (entryId, body) = text {
            dropdown = (entryId, body, thinking?.summary)
        } else if let thinking {
            dropdown = (thinking.entryId, thinking.summary, nil)
        }
        let active = pending.contains { $0.trace.active }
        let failed = pending.contains { $0.failed }
        let awaitsPermission = pending.contains { $0.awaitsPermission }
        if let (entryId, narration, thinkingSummary) = dropdown {
            let id = "narration:\(entryId)"
            let group = ConversationActivityGroup(
                id: id, events: pending, summary: narration, narration: narration, thinking: thinkingSummary,
                statusLabel: statusLabel(awaitsPermission), active: active, failed: failed,
                awaitsPermission: awaitsPermission, expanded: state.expandedFor(id, default: awaitsPermission))
            pending = []
            items.append(.activity(id: id, group: group))
            return
        }
        if state.individualWorkRows {
            for event in pending {
                let id = event.key
                let trace = event.trace
                let expanded = state.expandedFor(
                    id, default: event.awaitsPermission || (state.inspectWork && trace.active))
                items.append(.activity(id: id, group: ConversationActivityGroup(
                    id: id, events: [event], summary: Self.rowSummary(trace), narration: nil, thinking: nil,
                    statusLabel: trace.attentionLabel, active: trace.active, failed: event.failed,
                    awaitsPermission: event.awaitsPermission, expanded: expanded)))
            }
            pending = []
            return
        }
        let id = "activity-group:\(first.key)"
        // Prefer work requiring attention, then live work, then the latest event.
        let reversed = pending.reversed()
        let lead = reversed.first(where: { $0.awaitsPermission })
            ?? reversed.first(where: { $0.failed })
            ?? reversed.first(where: { $0.trace.attentionLabel != nil })
            ?? reversed.first(where: { $0.trace.active })
            ?? pending[pending.count - 1]
        let expanded = state.expandedFor(id, default: awaitsPermission || (state.inspectWork && active))
        let group = ConversationActivityGroup(
            id: id, events: pending, summary: Self.rowSummary(lead.trace), narration: nil, thinking: nil,
            statusLabel: statusLabel(awaitsPermission), active: active, failed: failed,
            awaitsPermission: awaitsPermission, expanded: expanded)
        pending = []
        items.append(.activity(id: id, group: group))
    }

    mutating func appendReasoning(_ entryId: String, _ content: String, _ summary: String?, active: Bool) {
        let content = readable(content)
        guard let summary = summary.map(readable), !summary.isEmpty else { return }
        let id = "reasoning:\(entryId)"
        let sections = details("Model summary", summary) + details("Reasoning", content)
        var trace = trace(state, id, "", summary, .reasoning, active, sections)
        trace.expanded = false
        items.append(.reasoning(id: id, content: content, summary: summary, isActive: active, trace: trace))
    }

    mutating func appendEntry(_ entry: ConversationEntry) {
        var controls: [ConversationMessageControl] = []
        if entry.isUser || entry.isAssistant {
            controls.append(ConversationMessageControl(label: "Copy message", icon: .copy, action: .copy(entry.id),
                                                       enabled: true))
            if !harness.isStreaming && lastUser == entry.id && entry.isUser {
                controls.append(ConversationMessageControl(label: "Edit message", icon: .edit,
                                                           action: .edit(entry.id), enabled: true))
            }
            if !harness.isStreaming && lastAssistant == entry.id && entry.isAssistant {
                controls.append(ConversationMessageControl(label: "Regenerate response", icon: .refresh,
                                                           action: .regenerate(entry.id), enabled: true))
            }
        }
        var prompt: (String, Bool)?
        if case .user(let content) = entry.kind, let preview = promptPreview(content) {
            prompt = (preview, state.expandedFor("entry:\(entry.id)", default: false))
        }
        items.append(.entry(id: "entry:\(entry.id)", entry: entry, controls: controls, prompt: prompt))
    }

    mutating func run() -> ConversationView {
        let toolBackedTurn = turnsWithVisibleTools(entries)
        for (index, entry) in entries.enumerated() {
            if harness.isStreaming
                && (harness.activeAssistantEntryId == entry.id || harness.activeReasoningEntryId == entry.id) {
                continue
            }
            switch entry.kind {
            case .reasoning(let content, let summary):
                flush()
                if conversationShouldDisplayReasoning(content, summary), let summaryText = summary.map(readable),
                   !summaryText.isEmpty {
                    pendingThinking = PendingThinking(entryId: entry.id, content: content, summary: summaryText)
                }
            case .toolCall(let call):
                appendTool(call)
            case .activity(let activity):
                guard conversationShouldDisplayActivity(activity), !thinkingPhase(activity),
                      !(routineToolPhase(activity) && toolBackedTurn[index]) else { break }
                let key = "activity:\(entry.id)"
                let active = harness.isStreaming && harness.activeActivityEntryId == entry.id
                let trace = trace(state, key, activity.title, activity.detail.map { usefulLine($0, last: true) },
                                  .activity, active, details("Activity", activity.detail ?? ""))
                pending.append(.activity(id: entry.id, key: key, activity: activity, isActive: active, trace: trace))
            case .skill(let name, let content, let status):
                let key = "skill:\(entry.id)"
                let active = status == "running" || status == "started"
                var trace = trace(state, key, name, usefulLine(content, last: false), .skill, active,
                                  details("Skill", content))
                trace.statusLabel = status
                pending.append(.skill(id: entry.id, key: key, name: name, content: content, status: status,
                                      trace: trace))
            case .mcp(let server, let name, let content, let isError):
                let key = "mcp:\(entry.id)"
                var trace = trace(state, key, "\(server) · \(name)", usefulLine(content, last: false),
                                  isError ? .error : .mcp, false, details("MCP", content))
                trace.statusLabel = isError ? "Failed" : nil
                for i in trace.details.indices { trace.details[i].isError = isError }
                pending.append(.mcp(id: entry.id, key: key, server: server, name: name, content: content,
                                    isError: isError, trace: trace))
            case .assistant(let content, let calls):
                if !content.isEmpty {
                    // Text closes earlier work and heads the tool calls that follow it.
                    if !pending.isEmpty || pendingText != nil { flush() }
                    pendingText = entry
                    for call in calls { appendTool(call) }
                } else if calls.isEmpty {
                    flush()
                } else {
                    for call in calls { appendTool(call) }
                }
            case .user, .system:
                flush()
                appendEntry(entry)
            }
        }
        if harness.isStreaming
            && (!conversationTrim(harness.activeReasoningText).isEmpty
                || !conversationTrim(harness.activeReasoningSummary).isEmpty) {
            flush()
            appendReasoning(harness.activeReasoningEntryId ?? "live", harness.activeReasoningText,
                            harness.activeReasoningSummary, active: true)
        }
        flush()
        let hasStreamingActivity: Bool
        switch items.last {
        case .activity(_, let group)?: hasStreamingActivity = !group.events.isEmpty
        case .reasoning(_, _, _, let isActive, _)?: hasStreamingActivity = isActive
        default: hasStreamingActivity = false
        }
        let streamingText = harness.isStreaming && harness.activeAssistantEntryId != nil
            ? harness.activeAssistantText : ""
        // Presentation fields are derived once here so no host re-parses status copy.
        for i in items.indices {
            switch items[i] {
            case .activity(let id, var group):
                for j in group.events.indices { group.events[j].trace.finish() }
                items[i] = .activity(id: id, group: group)
            case .reasoning(let id, let content, let summary, let isActive, var trace):
                trace.finish()
                items[i] = .reasoning(id: id, content: content, summary: summary, isActive: isActive, trace: trace)
            case .entry: break
            }
        }
        let preparing = harness.isStreaming && streamingText.isEmpty && !hasStreamingActivity
        var thinking = false
        if preparing, let activeId = harness.activeActivityEntryId,
           let entry = entries.first(where: { $0.id == activeId }), case .activity(let activity) = entry.kind {
            thinking = thinkingPhase(activity)
        }
        return ConversationView(
            items: items, lastUserId: lastUser, lastAssistantId: lastAssistant, streamingText: streamingText,
            streaming: harness.isStreaming, preparing: preparing,
            preparingLabel: thinking ? "Thinking" : "Preparing response", thinking: thinking,
            error: harness.errorMessage, selected: state.selected)
    }
}

/// `projection::project`.
func conversationProject(_ entries: [ConversationEntry], _ harness: ConversationHarness,
                         _ state: ConversationState) -> ConversationView {
    var projector = Projector(
        entries: entries, harness: harness, state: state,
        lastUser: entries.last(where: { $0.isUser })?.id, lastAssistant: entries.last(where: { $0.isAssistant })?.id)
    return projector.run()
}

/// Bound previews by both characters and lines, independent of client viewport.
private func promptPreview(_ content: String) -> String? {
    var lines = 1
    var count = 0
    let scalars = content.unicodeScalars
    for index in scalars.indices {
        let ch = scalars[index]
        if count == 400 || (ch == "\n" && lines == 6) {
            return conversationTrimEnd(String(scalars[..<index])) + "…"
        }
        if ch == "\n" { lines += 1 }
        count += 1
    }
    return nil
}
