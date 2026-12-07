import Foundation
import GenericAI

// Port of Yeet UI/composer/state.rs. `harness` is the Rust BridgeState JSON.

public struct ComposerState: Sendable, Equatable {
    public var editor = EditorSnapshot()

    public init() {}

    public func view(_ env: ComposerEnvironment, harness: JSON) -> JSON {
        let streaming = harness["is_streaming"]?.bool ?? false
        let canSubmit = composerEligible(editor, env, harness)
        let editing = editor.mode.isEditing
        let permissionViews = composerPermissions(harness, available: env.available)
        let primary: JSON = streaming
            ? composerControl("Stop", "stop", .interrupt, env.available)
            : composerControl("Send", "send", .submit(editor), canSubmit)
        var editBanner: JSON = .null
        var cancelControl: JSON = .null
        if editing {
            editBanner = editor.mode == .editLast(hasAttachments: true)
                ? "Editing last message · Existing attachments will be preserved."
                : "Editing last message"
            cancelControl = composerControl("Cancel editing", "close", .cancelEdit(editor), true)
        }
        var question: JSON = .null
        if let pending = harness["pending_user_question"], case .object = pending {
            question = ["id": pending["id"] ?? "", "question": pending["question"] ?? "",
                        "options": pending["options"] ?? [], "allow_custom": pending["allow_custom"] ?? true,
                        "enabled": .bool(env.available)]
        }
        return [
            "context": env.context.json,
            "editor": editor.json,
            "placeholder": .string(streaming ? "Draft your next message…" : !env.available ? "Draft while reconnecting…" : "Message"),
            "editable": .bool(!env.freezeEditorForPermissions || permissionViews.isEmpty),
            "can_submit": .bool(canSubmit),
            "primary_control": primary,
            "edit_banner": editBanner,
            "cancel_edit_control": cancelControl,
            "permissions": .array(permissionViews.map(\.json)),
            "question": question,
            "suggestions": .array(composerSuggestions(editor.text, harness: harness).map(\.json)),
        ]
    }

    public mutating func reconcile(_ env: ComposerEnvironment) {
        if editor.context != env.context {
            editor = EditorSnapshot(context: env.context)
        }
    }

    public mutating func apply(_ action: ComposerAction, env: ComposerEnvironment, harness: JSON) -> ComposerEffect {
        var effect = ComposerEffect()
        let streaming = harness["is_streaming"]?.bool ?? false
        switch action {
        case .updateEditor(let next):
            if next.context == env.context && next.revision >= editor.revision { editor = next }
        case .selectSuggestion(let snapshot, let command):
            if snapshot.context != env.context || snapshot.revision < editor.revision { return effect }
            guard let suggestion = composerSuggestions(snapshot.text, harness: harness).first(where: { $0.command == command })
            else { return effect }
            if let destination = suggestion.destination, env.supportedDestinations.contains(destination) {
                var submitted = snapshot
                submitted.text = command
                effect = apply(.submit(submitted), env: env, harness: harness)
                if effect.acceptedEditor != nil { effect.acceptedEditor = snapshot }
            } else {
                effect.replaceEditor = (snapshot, command + (suggestion.arguments != nil ? " " : ""))
            }
        case .submit(let snapshot):
            if snapshot.revision < editor.revision || !composerEligible(snapshot, env, harness) { return effect }
            let text = snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if snapshot.mode.isEditing {
                effect.command = ["type": "edit_last", "text": .string(text)]
            } else if let destination = composerDestination(text), env.supportedDestinations.contains(destination) {
                effect.destination = destination
            } else if text == "/new" {
                effect.command = ["type": "new_session"]
            } else if let command = extensionCommandInvocation(text, harness: harness) {
                effect.command = command
            } else {
                var command: JSON = ["type": "submit", "text": .string(text)]
                let ids = snapshot.attachments.compactMap(\.attachmentID)
                if !ids.isEmpty { command["attachment_ids"] = .array(ids.map { .string($0) }) }
                effect.command = command
            }
            effect.acceptedEditor = snapshot
            editor = EditorSnapshot(context: snapshot.context, revision: snapshot.revision)
        case .cancelEdit(let snapshot):
            if snapshot.context == env.context && snapshot.revision >= editor.revision && snapshot.mode.isEditing {
                effect.cancelEdit = snapshot
                editor = EditorSnapshot(context: snapshot.context, revision: snapshot.revision)
            }
        case .newSession where env.available:
            effect.command = ["type": "new_session"]
        case .interrupt where env.available && streaming:
            effect.command = ["type": "interrupt"]
        case .respondPermission(let target, let allow, let session) where env.available:
            if composerPermissions(harness, available: true).contains(where: { $0.target == target }) {
                effect.command = ["type": "resolve_permission", "request_id": .string(target.id), "granted": .bool(allow),
                                  "session": .bool(session)]
            }
        case .answerQuestion(let id, let answer) where env.available:
            guard let question = harness["pending_user_question"], question["id"]?.string == id else { return effect }
            let trimmed = answer.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            let allowCustom = question["allow_custom"]?.bool ?? true
            let options = (question["options"]?.array ?? []).compactMap(\.string)
            if trimmed.map({ allowCustom || options.contains($0) }) ?? true {
                effect.command = ["type": "answer_question", "request_id": .string(id), "answer": .optional(trimmed)]
            }
        default:
            break
        }
        return effect
    }
}

func composerControl(_ label: String, _ icon: String, _ action: ComposerAction, _ enabled: Bool) -> JSON {
    ["label": .string(label), "icon": .string(icon), "action": action.json, "enabled": .bool(enabled)]
}

func composerEligible(_ editor: EditorSnapshot, _ env: ComposerEnvironment, _ harness: JSON) -> Bool {
    if !env.available || editor.context != env.context { return false }
    let text = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let streaming = harness["is_streaming"]?.bool ?? false
    if streaming && !(env.allowCommandsWhileStreaming && editor.mode == .draft && (text.hasPrefix("/") || text == "?")) {
        return false
    }
    switch editor.mode {
    case .editLast(let hasAttachments):
        return !streaming && (!text.isEmpty || hasAttachments)
    case .draft:
        return editor.attachments.allSatisfy { $0.ready && $0.error == nil && $0.attachmentID != nil }
            && (!text.isEmpty || !editor.attachments.isEmpty)
    }
}

func composerDestination(_ text: String) -> ComposerDestination? {
    switch text {
    case "/model": return .models
    case "/sessions": return .sessions
    case "/settings": return .settings
    case "/memories": return .memories
    case "/tasks": return .tasks
    case "/reasoning", "/effort": return .reasoning
    case "/goal": return .goal
    case "/agent-group": return .agents
    case "/files": return .files
    case "/views": return .views
    case "/capabilities": return .capabilities
    case "/permissions": return .permissions
    case "/status": return .status
    case "/login": return .auth
    case "/provider", "/providers": return .providers
    case "/debate": return .debate
    case "?": return .help
    default: return nil
    }
}

/// Port of Rust `extension_command_invocation`: an `extension_command` FrontendCommand when the first word names a
/// registered extension command (ASCII case-insensitive).
public func extensionCommandInvocation(_ text: String, harness: JSON) -> JSON? {
    let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let name = parts.first else { return nil }
    let lowered = gatewayASCIILowercased(name)
    let known = (harness["extension_commands"]?.array ?? []).contains {
        gatewayASCIILowercased($0["command"]?.string ?? "") == lowered
    }
    guard known else { return nil }
    return ["type": "extension_command", "command": .string(String(name.drop { $0 == "/" })),
            "args": .array(parts.dropFirst().map { .string($0) })]
}

struct ComposerPermissionView {
    var target: PermissionTarget
    var title: String
    var detail: String
    var operation: String
    var reason: String
    var icon: String
    var available: Bool

    var json: JSON {
        let controls: [JSON] = [
            composerControl("Deny", "deny", .respondPermission(target: target, allow: false, session: false), available),
            composerControl("Allow once", "allow", .respondPermission(target: target, allow: true, session: false), available),
            composerControl("Allow for session", "allow", .respondPermission(target: target, allow: true, session: true), available),
        ]
        return ["target": target.json, "title": .string(title), "detail": .string(detail),
                "operation": .string(operation), "reason": .string(reason), "icon": .string(icon),
                "controls": .array(controls)]
    }
}

func composerPermissions(_ harness: JSON, available: Bool) -> [ComposerPermissionView] {
    var views: [ComposerPermissionView] = []
    // Native application requests have richer identity; both requests remain explicit so adapters never infer which
    // command a displayed action targets.
    if let p = harness["pending_native_app_permission"], case .object = p {
        let app = p["appName"]?.string ?? p["server"]?.string ?? ""
        views.append(ComposerPermissionView(
            target: PermissionTarget(kind: .nativeApp, id: p["id"]?.string ?? ""),
            title: "Native app permission requested", detail: "\(app) · \(p["tool"]?.string ?? "")",
            operation: p["operation"]?.string ?? "", reason: p["reason"]?.string ?? "", icon: "application",
            available: available))
    }
    if let p = harness["pending_shell_permission"], case .object = p {
        views.append(ComposerPermissionView(
            target: PermissionTarget(kind: .shell, id: p["id"]?.string ?? ""),
            title: "Shell permission requested", detail: p["command"]?.string ?? "",
            operation: p["operation"]?.string ?? "", reason: p["reason"]?.string ?? "", icon: "terminal",
            available: available))
    }
    return views
}

private let composerCommands: [(String, String)] = [
    ("/debate", "Debate with independent Pro, Con and Jury models"),
    ("/new", "Start a new session"),
    ("/model", "Select model"),
    ("/reasoning", "Select reasoning level"),
    ("/effort", "Select reasoning level (alias of /reasoning)"),
    ("/login", "Manage provider authentication"),
    ("/provider", "Manage custom API endpoints"),
    ("/providers", "Manage custom API endpoints"),
    ("/settings", "Runtime and application settings"),
    ("/memories", "Manage native memories (local TUI)"),
    ("/tasks", "Manage scheduled tasks (TUI)"),
    ("/permissions", "Sandbox and permission settings"),
    ("/sessions", "Browse saved chats"),
    ("/files", "Browse workspace files"),
    ("/views", "Switch view"),
    ("/capabilities", "Toggle skills, capabilities, and MCP"),
    ("/image", "Queue an image for the next turn"),
    ("/compact", "Compact model context now"),
    ("/context", "Show or override model context length"),
    ("/status", "Show detailed runtime and usage status"),
    ("/goal", "Continue until a strict success judge accepts concrete evidence"),
    ("/agent-group", "Agent Group: coordinate member work and synthesize results"),
    ("/attach", "Attach an optional capability"),
    ("/detach", "Detach an optional capability"),
    ("/allow", "Allow pending shell command once"),
    ("/deny", "Deny pending shell command"),
    ("/permission", "Respond to pending permission"),
    ("/workspace", "Manage session workspace"),
    ("/cd", "Change session working directory"),
    ("/help", "Show commands"),
    ("/clear", "Dismiss latest system notice"),
]

private func suggestionArguments(_ command: String) -> String? {
    switch command {
    case "/debate": return "TOPIC"
    case "/model": return "MODEL_ID"
    case "/reasoning", "/effort": return "auto|low|medium|high"
    case "/goal": return "on|off|infinite|toggle|status"
    case "/context": return "LENGTH|auto"
    case "/workspace": return "list|cd|add|remove|reset PATH"
    case "/cd": return "PATH"
    case "/attach", "/detach": return "ID"
    case "/image": return "PATH|clear"
    case "/permission": return "allow|deny"
    default: return nil
    }
}

/// Application command suggestions (Rust `suggestions`); adapters may limit visible rows to fit.
public func composerSuggestions(_ text: String, harness: JSON) -> [ComposerSuggestion] {
    guard text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return [] }
    let query = gatewayASCIILowercased(text)
    var items = composerCommands.map {
        ComposerSuggestion(command: $0.0, description: $0.1, arguments: suggestionArguments($0.0),
                           destination: composerDestination($0.0))
    }
    for command in harness["extension_commands"]?.array ?? [] {
        let name = command["command"]?.string ?? ""
        if !items.contains(where: { gatewayASCIILowercased($0.command) == gatewayASCIILowercased(name) }) {
            items.append(ComposerSuggestion(command: name, description: command["description"]?.string ?? "",
                                            arguments: nil, destination: nil))
        }
    }
    // Rust sorts by byte order.
    items.sort { Array($0.command.utf8).lexicographicallyPrecedes(Array($1.command.utf8)) }
    return items.filter { gatewayASCIILowercased($0.command).hasPrefix(query) }
}
