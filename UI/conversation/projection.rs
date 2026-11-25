//! One transcript ordering and visibility policy; adapters only paint its items.
use super::*;
use crate::harness::HarnessState;
use crate::model::{
    ConversationEntry, ConversationKind, ConversationToolCall, ModelActivity, ToolCallStatus,
};
use std::collections::HashSet;

fn terminal_label(text: &str) -> bool {
    matches!(
        text.trim().to_lowercase().as_str(),
        "done" | "completed" | "complete"
    )
}
pub fn should_display_reasoning(content: &str, summary: Option<&str>) -> bool {
    !(terminal_label(content) && summary.is_none_or(terminal_label)
        || content.trim().is_empty() && summary.is_some_and(terminal_label))
}
pub fn should_display_activity(activity: &ModelActivity) -> bool {
    if !activity
        .phase
        .as_str()
        .is_some_and(|phase| phase.trim().eq_ignore_ascii_case("done"))
    {
        return true;
    }
    let detail = activity
        .detail
        .as_deref()
        .map(str::trim)
        .unwrap_or_default();
    if terminal_label(&activity.title) && (detail.is_empty() || terminal_label(detail)) {
        return false;
    }
    !(matches!(
        activity.title.trim().to_lowercase().as_str(),
        "reasoning" | "추론" | "reasoning status"
    ) && !detail.is_empty()
        && terminal_label(detail))
}
/// The mutable run activity mirrors a real tool call, not a separate action.
/// Its failure echo is redundant too: the actual call retains its error/status.
/// Keep suppression notices because suppressed calls themselves are hidden.
/// "Thinking" is run state, not work: summaries the model writes arrive as
/// reasoning items, so the placeholder phase never becomes a transcript row.
fn thinking_phase(activity: &ModelActivity) -> bool {
    matches!(activity.phase.as_str(), Some("thinking" | "reasoning"))
}
fn routine_tool_phase(activity: &ModelActivity) -> bool {
    matches!(
        activity.phase.as_str(),
        Some("tool" | "tool-complete" | "tool-failed")
    )
}

/// A provider can update the first activity row throughout a turn, while
/// appending the actual tool calls later. Find those real calls once per turn
/// so the projection remains linear even for long-running sessions.
fn turns_with_visible_tools(entries: &[ConversationEntry]) -> Vec<bool> {
    let mut has_tool = vec![false; entries.len()];
    let mut turn_start = 0;
    let mut any_tool = false;
    for (index, entry) in entries.iter().enumerate() {
        if matches!(entry.kind, ConversationKind::User { .. }) {
            has_tool[turn_start..index].fill(any_tool);
            turn_start = index;
            any_tool = false;
        }
        any_tool |= match &entry.kind {
            ConversationKind::ToolCall { tool_call } => {
                !matches!(tool_call.status, ToolCallStatus::Suppressed)
            }
            ConversationKind::Assistant { tool_calls, .. } => tool_calls
                .iter()
                .any(|tool| !matches!(tool.status, ToolCallStatus::Suppressed)),
            _ => false,
        };
    }
    has_tool[turn_start..].fill(any_tool);
    has_tool
}

fn readable(text: &str) -> String {
    text.trim().replace("****", "\n\n").replace("**", "")
}
fn useful_line(text: &str, last: bool) -> String {
    let lines: Vec<_> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if last {
        lines.last().copied().unwrap_or_default().to_owned()
    } else {
        lines.first().copied().unwrap_or_default().to_owned()
    }
}
fn details(title: &str, content: &str) -> Vec<DetailSection> {
    if content.is_empty() {
        Vec::new()
    } else {
        vec![DetailSection {
            title: title.into(),
            content: content.into(),
            monospaced: false,
            is_error: false,
            has_background: false,
        }]
    }
}
fn trace(
    state: &ConversationState,
    id: &str,
    title: &str,
    summary: Option<String>,
    icon: ConversationIcon,
    active: bool,
    sections: Vec<DetailSection>,
) -> TraceView {
    TraceView {
        id: id.into(),
        title: title.into(),
        summary,
        status_label: None,
        metadata: None,
        icon,
        active,
        expanded: state.expanded_for(id, false),
        details: sections
            .iter()
            .flat_map(|section| {
                let mut readable = super::readable::sections(&section.title, &section.content);
                for item in &mut readable {
                    item.is_error = section.is_error;
                }
                readable
            })
            .collect(),
        rich: Vec::new(),
        raw: sections
            .iter()
            .filter(|section| serde_json::from_str::<serde_json::Value>(&section.content).is_ok())
            .cloned()
            .collect(),
        raw_expanded: state.expanded_for(&format!("raw:{id}"), false),
        label: String::new(),
        context: None,
        attention: None,
        has_details: false,
    }
}
fn append_tool(
    pending: &mut Vec<ActivityEvent>,
    seen: &mut HashSet<String>,
    tool: &ConversationToolCall,
    state: &ConversationState,
) {
    if matches!(tool.status, ToolCallStatus::Suppressed) || !seen.insert(tool.id.clone()) {
        return;
    }
    let view = project_tool(tool);
    let key = format!("tool:{}", tool.id);
    let trace = TraceView {
        id: key.clone(),
        title: view.title.clone(),
        summary: view.summary.clone(),
        status_label: view.status_label.clone(),
        metadata: view.metadata.clone(),
        icon: view.icon,
        active: view.active,
        expanded: state.expanded_for(&key, false),
        details: view.details.clone(),
        rich: view.rich.clone(),
        raw: view.raw.clone(),
        // Raw inspection is opted into per tool; "expand all" does not open it.
        raw_expanded: state
            .expanded
            .get(&format!("raw:{key}"))
            .copied()
            .unwrap_or(false),
        label: String::new(),
        context: None,
        attention: None,
        has_details: false,
    };
    pending.push(ActivityEvent::Tool {
        key,
        tool: tool.clone(),
        view,
        trace,
    });
}
/// Thinking that precedes work. With the model's text it goes inside that work's dropdown;
/// without text its summary heads the dropdown; without work it stands on its own.
struct PendingThinking {
    entry_id: String,
    content: String,
    summary: String,
}

/// What an ordinary message needs from the projection as a whole.
struct EntryContext<'a> {
    harness: &'a HarnessState,
    last_user: Option<&'a str>,
    last_assistant: Option<&'a str>,
}

/// Closes the work collected so far. Assistant text waits here until it is known whether
/// tool calls follow it: then it heads their dropdown, otherwise it is an ordinary message.
fn flush(
    pending: &mut Vec<ActivityEvent>,
    pending_thinking: &mut Option<PendingThinking>,
    pending_text: &mut Option<&ConversationEntry>,
    items: &mut Vec<DisplayItem>,
    state: &ConversationState,
    context: &EntryContext<'_>,
) {
    let Some(first) = pending.first() else {
        if let Some(thinking) = pending_thinking.take() {
            append_reasoning(
                items,
                &thinking.entry_id,
                &thinking.content,
                Some(&thinking.summary),
                false,
                state,
            );
        }
        if let Some(entry) = pending_text.take() {
            append_entry(
                items,
                entry,
                state,
                context.harness,
                context.last_user,
                context.last_assistant,
            );
        }
        return;
    };
    let text = pending_text.take().and_then(|entry| match &entry.kind {
        ConversationKind::Assistant { content, .. } => {
            Some((entry.id.clone(), readable(content))).filter(|(_, text)| !text.is_empty())
        }
        _ => None,
    });
    let dropdown = match (text, pending_thinking.take()) {
        (Some((entry_id, text)), thinking) => {
            Some((entry_id, text, thinking.map(|thinking| thinking.summary)))
        }
        (None, Some(thinking)) => Some((thinking.entry_id, thinking.summary, None)),
        (None, None) => None,
    };
    if let Some((entry_id, narration, thinking)) = dropdown {
        let id = format!("narration:{entry_id}");
        let active = pending.iter().any(|event| event.trace().active);
        let failed = pending.iter().any(ActivityEvent::failed);
        let awaits_permission = pending.iter().any(ActivityEvent::awaits_permission);
        let expanded = state.expanded_for(&id, awaits_permission);
        let mut labels = Vec::new();
        if awaits_permission {
            labels.push("Awaiting approval");
        }
        for event in pending.iter() {
            if let Some(label) = event.trace().attention_label()
                && !labels.contains(&label)
            {
                labels.push(label);
            }
        }
        let status_label = (!labels.is_empty()).then(|| labels.join(" · "));
        let events = std::mem::take(pending);
        items.push(DisplayItem::Activity {
            id: id.clone(),
            group: ActivityGroup {
                id,
                events,
                summary: narration.clone(),
                narration: Some(narration),
                thinking,
                status_label,
                active,
                failed,
                awaits_permission,
                expanded,
            },
        });
        return;
    }
    if state.individual_work_rows {
        for event in pending.drain(..) {
            let id = event.key().to_owned();
            let trace = event.trace();
            let active = trace.active;
            let failed = event.failed();
            let awaits_permission = event.awaits_permission();
            let summary = match trace.summary.as_deref().filter(|value| !value.is_empty()) {
                Some(summary) if summary != trace.title => {
                    format!("{} · {summary}", trace.title)
                }
                _ => trace.title.clone(),
            };
            let status_label = trace.attention_label().map(str::to_owned);
            let expanded =
                state.expanded_for(&id, awaits_permission || (state.inspect_work && active));
            items.push(DisplayItem::Activity {
                id: id.clone(),
                group: ActivityGroup {
                    id,
                    events: vec![event],
                    summary,
                    narration: None,
                    thinking: None,
                    status_label,
                    active,
                    failed,
                    awaits_permission,
                    expanded,
                },
            });
        }
        return;
    }
    let id = format!("activity-group:{}", first.key());
    let active = pending.iter().any(|event| event.trace().active);
    let failed = pending.iter().any(ActivityEvent::failed);
    let awaits_permission = pending.iter().any(ActivityEvent::awaits_permission);
    // Prefer work requiring attention, then live work, then the latest event.
    // Completed tool-only groups must not lose their action to an "Activity" label.
    let lead = pending
        .iter()
        .rev()
        .find(|event| event.awaits_permission())
        .or_else(|| pending.iter().rev().find(|event| event.failed()))
        .or_else(|| {
            pending
                .iter()
                .rev()
                .find(|event| event.trace().attention_label().is_some())
        })
        .or_else(|| pending.iter().rev().find(|event| event.trace().active))
        .unwrap_or_else(|| pending.last().expect("nonempty group"));
    let trace = lead.trace();
    let summary = match trace.summary.as_deref().filter(|value| !value.is_empty()) {
        Some(summary) if summary != trace.title => format!("{} · {summary}", trace.title),
        _ => trace.title.clone(),
    };
    let expanded = state.expanded_for(&id, awaits_permission || (state.inspect_work && active));
    let mut labels = Vec::new();
    // Keep approval first when it coexists with a failed/background tool.
    if awaits_permission {
        labels.push("Awaiting approval");
    }
    for event in pending.iter() {
        if let Some(label) = event.trace().attention_label()
            && !labels.contains(&label)
        {
            labels.push(label);
        }
    }
    let status_label = (!labels.is_empty()).then(|| labels.join(" · "));
    let events = std::mem::take(pending);
    items.push(DisplayItem::Activity {
        id: id.clone(),
        group: ActivityGroup {
            id,
            events,
            summary,
            narration: None,
            thinking: None,
            status_label,
            active,
            failed,
            awaits_permission,
            expanded,
        },
    });
}
pub fn project(
    entries: &[ConversationEntry],
    harness: &HarnessState,
    state: &ConversationState,
) -> ConversationView {
    let last_user_id = entries
        .iter()
        .rev()
        .find(|entry| matches!(entry.kind, ConversationKind::User { .. }))
        .map(|entry| entry.id.clone());
    let last_assistant_id = entries
        .iter()
        .rev()
        .find(|entry| matches!(entry.kind, ConversationKind::Assistant { .. }))
        .map(|entry| entry.id.clone());
    let mut items = Vec::new();
    let mut pending = Vec::new();
    let mut pending_thinking: Option<PendingThinking> = None;
    let mut pending_text: Option<&ConversationEntry> = None;
    let context = EntryContext {
        harness,
        last_user: last_user_id.as_deref(),
        last_assistant: last_assistant_id.as_deref(),
    };
    let mut seen = HashSet::new();
    let tool_backed_turn = turns_with_visible_tools(entries);
    for (index, entry) in entries.iter().enumerate() {
        if harness.is_streaming
            && (harness.active_assistant_entry_id.as_deref() == Some(entry.id.as_str())
                || harness.active_reasoning_entry_id.as_deref() == Some(entry.id.as_str()))
        {
            continue;
        }
        match &entry.kind {
            ConversationKind::Reasoning { content, summary } => {
                flush(
                    &mut pending,
                    &mut pending_thinking,
                    &mut pending_text,
                    &mut items,
                    state,
                    &context,
                );
                if should_display_reasoning(content, summary.as_deref())
                    && let Some(summary_text) = summary
                        .as_deref()
                        .map(readable)
                        .filter(|value| !value.is_empty())
                {
                    pending_thinking = Some(PendingThinking {
                        entry_id: entry.id.clone(),
                        content: content.clone(),
                        summary: summary_text,
                    });
                }
            }
            ConversationKind::ToolCall { tool_call } => {
                append_tool(&mut pending, &mut seen, tool_call, state)
            }
            ConversationKind::Activity { activity }
                if should_display_activity(activity)
                    && !thinking_phase(activity)
                    && !(routine_tool_phase(activity) && tool_backed_turn[index]) =>
            {
                let key = format!("activity:{}", entry.id);
                let active = harness.is_streaming
                    && harness.active_activity_entry_id.as_deref() == Some(entry.id.as_str());
                let trace = trace(
                    state,
                    &key,
                    &activity.title,
                    activity
                        .detail
                        .as_deref()
                        .map(|detail| useful_line(detail, true)),
                    ConversationIcon::Activity,
                    active,
                    details("Activity", activity.detail.as_deref().unwrap_or_default()),
                );
                pending.push(ActivityEvent::Activity {
                    id: entry.id.clone(),
                    key,
                    activity: activity.clone(),
                    is_active: active,
                    trace,
                });
            }
            ConversationKind::Skill {
                name,
                content,
                status,
            } => {
                let key = format!("skill:{}", entry.id);
                let active = matches!(status.as_deref(), Some("running" | "started"));
                let mut trace = trace(
                    state,
                    &key,
                    name,
                    Some(useful_line(content, false)),
                    ConversationIcon::Skill,
                    active,
                    details("Skill", content),
                );
                trace.status_label = status.clone();
                pending.push(ActivityEvent::Skill {
                    id: entry.id.clone(),
                    key,
                    name: name.clone(),
                    content: content.clone(),
                    status: status.clone(),
                    trace,
                });
            }
            ConversationKind::Mcp {
                server,
                name,
                content,
                is_error,
            } => {
                let key = format!("mcp:{}", entry.id);
                let mut trace = trace(
                    state,
                    &key,
                    &format!("{server} · {name}"),
                    Some(useful_line(content, false)),
                    if *is_error {
                        ConversationIcon::Error
                    } else {
                        ConversationIcon::Mcp
                    },
                    false,
                    details("MCP", content),
                );
                trace.status_label = is_error.then(|| "Failed".into());
                for detail in &mut trace.details {
                    detail.is_error = *is_error;
                }
                pending.push(ActivityEvent::Mcp {
                    id: entry.id.clone(),
                    key,
                    server: server.clone(),
                    name: name.clone(),
                    content: content.clone(),
                    is_error: *is_error,
                    trace,
                });
            }
            ConversationKind::Assistant {
                content,
                tool_calls,
            } => {
                if !content.is_empty() {
                    // Text closes earlier work (collected tools, or text that got none) and
                    // heads the tool calls that follow it. Waiting thinking stays to pair with it.
                    if !pending.is_empty() || pending_text.is_some() {
                        flush(
                            &mut pending,
                            &mut pending_thinking,
                            &mut pending_text,
                            &mut items,
                            state,
                            &context,
                        );
                    }
                    pending_text = Some(entry);
                    for tool in tool_calls {
                        append_tool(&mut pending, &mut seen, tool, state);
                    }
                } else if tool_calls.is_empty() {
                    flush(
                        &mut pending,
                        &mut pending_thinking,
                        &mut pending_text,
                        &mut items,
                        state,
                        &context,
                    );
                } else {
                    for tool in tool_calls {
                        append_tool(&mut pending, &mut seen, tool, state);
                    }
                }
            }
            ConversationKind::User { .. } | ConversationKind::System { .. } => {
                flush(
                    &mut pending,
                    &mut pending_thinking,
                    &mut pending_text,
                    &mut items,
                    state,
                    &context,
                );
                append_entry(
                    &mut items,
                    entry,
                    state,
                    context.harness,
                    context.last_user,
                    context.last_assistant,
                );
            }
            _ => {}
        }
    }
    if harness.is_streaming
        && (!harness.active_reasoning_text.trim().is_empty()
            || !harness.active_reasoning_summary.trim().is_empty())
    {
        flush(
            &mut pending,
            &mut pending_thinking,
            &mut pending_text,
            &mut items,
            state,
            &context,
        );
        append_reasoning(
            &mut items,
            harness
                .active_reasoning_entry_id
                .as_deref()
                .unwrap_or("live"),
            &harness.active_reasoning_text,
            Some(&harness.active_reasoning_summary),
            true,
            state,
        );
    }
    flush(
        &mut pending,
        &mut pending_thinking,
        &mut pending_text,
        &mut items,
        state,
        &context,
    );
    let has_streaming_activity = items.last().is_some_and(|item| {
        matches!(item,DisplayItem::Activity{group,..} if !group.events.is_empty())
            || matches!(
                item,
                DisplayItem::Reasoning {
                    is_active: true,
                    ..
                }
            )
    });
    let streaming_text = if harness.is_streaming && harness.active_assistant_entry_id.is_some() {
        harness.active_assistant_text.clone()
    } else {
        String::new()
    };
    // Presentation fields are derived once here so no host re-parses status copy.
    for item in &mut items {
        match item {
            DisplayItem::Activity { group, .. } => {
                for event in &mut group.events {
                    event.trace_mut().finish();
                }
            }
            DisplayItem::Reasoning { trace, .. } => trace.finish(),
            DisplayItem::Entry { .. } => {}
        }
    }
    let preparing = harness.is_streaming && streaming_text.is_empty() && !has_streaming_activity;
    let thinking = preparing
        && harness
            .active_activity_entry_id
            .as_deref()
            .and_then(|id| entries.iter().find(|entry| entry.id == id))
            .is_some_and(|entry| {
                matches!(&entry.kind, ConversationKind::Activity { activity } if thinking_phase(activity))
            });
    ConversationView {
        items,
        last_user_id,
        last_assistant_id,
        preparing,
        preparing_label: if thinking {
            "Thinking"
        } else {
            "Preparing response"
        }
        .into(),
        thinking,
        streaming_text,
        streaming: harness.is_streaming,
        error: harness.error_message.clone(),
        selected: state.selected.clone(),
    }
}
fn append_reasoning(
    items: &mut Vec<DisplayItem>,
    entry_id: &str,
    content: &str,
    summary: Option<&str>,
    active: bool,
    state: &ConversationState,
) {
    let content = readable(content);
    let summary = summary.map(readable).filter(|value| !value.is_empty());
    if summary.is_none() {
        return;
    }
    let id = format!("reasoning:{entry_id}");
    let mut sections = Vec::new();
    if let Some(summary) = &summary {
        sections.extend(details("Model summary", summary));
    }
    sections.extend(details("Reasoning", &content));
    let mut trace = trace(
        state,
        &id,
        "",
        summary.clone(),
        ConversationIcon::Reasoning,
        active,
        sections,
    );
    trace.expanded = false;
    items.push(DisplayItem::Reasoning {
        id,
        content,
        summary,
        is_active: active,
        trace,
    });
}
fn append_entry(
    items: &mut Vec<DisplayItem>,
    entry: &ConversationEntry,
    state: &ConversationState,
    harness: &HarnessState,
    last_user: Option<&str>,
    last_assistant: Option<&str>,
) {
    let mut controls = Vec::new();
    if matches!(
        entry.kind,
        ConversationKind::User { .. } | ConversationKind::Assistant { .. }
    ) {
        controls.push(MessageControl {
            label: "Copy message".into(),
            icon: ConversationIcon::Copy,
            action: ConversationAction::Copy(entry.id.clone()),
            enabled: true,
        });
        if !harness.is_streaming
            && last_user == Some(entry.id.as_str())
            && matches!(entry.kind, ConversationKind::User { .. })
        {
            controls.push(MessageControl {
                label: "Edit message".into(),
                icon: ConversationIcon::Edit,
                action: ConversationAction::Edit(entry.id.clone()),
                enabled: true,
            });
        }
        if !harness.is_streaming
            && last_assistant == Some(entry.id.as_str())
            && matches!(entry.kind, ConversationKind::Assistant { .. })
        {
            controls.push(MessageControl {
                label: "Regenerate response".into(),
                icon: ConversationIcon::Refresh,
                action: ConversationAction::Regenerate(entry.id.clone()),
                enabled: true,
            });
        }
    }
    let prompt = match &entry.kind {
        ConversationKind::User { content } => {
            prompt_preview(content).map(|preview| PromptDisclosure {
                preview,
                expanded: state.expanded_for(&format!("entry:{}", entry.id), false),
            })
        }
        _ => None,
    };
    items.push(DisplayItem::Entry {
        id: format!("entry:{}", entry.id),
        entry: entry.clone(),
        controls,
        prompt,
    });
}

/// Bound previews by both characters and lines, independent of client viewport.
fn prompt_preview(content: &str) -> Option<String> {
    let mut end = content.len();
    let mut lines = 1;
    for (count, (offset, ch)) in content.char_indices().enumerate() {
        if count == 400 || (ch == '\n' && lines == 6) {
            end = offset;
            break;
        }
        if ch == '\n' {
            lines += 1;
        }
    }
    (end < content.len()).then(|| format!("{}…", content[..end].trim_end()))
}
