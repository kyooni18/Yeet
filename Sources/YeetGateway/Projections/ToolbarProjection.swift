import GenericAI

// Port of Yeet/UI/toolbar.rs (ToolbarRuntime + view) and the toolbar half of application_session.rs
// (prepare_toolbar). Commands are FrontendCommand JSON values for the host to deliver.

/// `crate::model::reasoning_levels_for_model`.
public func reasoningLevels(forModel model: String) -> [String] {
    let standard = ["auto", "low", "medium", "high"]
    let extended = ["auto", "low", "medium", "high", "xhigh", "max"]
    let (provider, providerModel): (String, String) = {
        guard let slash = model.firstIndex(of: "/") else { return ("", model) }
        return (String(model[..<slash]), String(model[model.index(after: slash)...]))
    }()
    var routed = providerModel
    if ["openrouter", "opencode", "opencode-go"].contains(provider), let slash = providerModel.firstIndex(of: "/") {
        routed = String(providerModel[providerModel.index(after: slash)...])
    }
    if provider == "exaone" { return extended }
    if routed.hasPrefix("gpt-") {
        let numeric = routed.dropFirst(4).prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        let parts = numeric.split(separator: ".", omittingEmptySubsequences: false)
        let major = parts.first.flatMap { UInt32($0) } ?? 0
        let minor = parts.count > 1 ? UInt32(parts[1]) ?? 0 : 0
        if major > 5 || (major == 5 && minor >= 6) { return extended }
    }
    let extendedPrefixes = ["claude-fable-5", "claude-mythos-5", "claude-opus-5", "claude-sonnet-5", "claude-opus-4.7",
                            "claude-opus-4-7", "claude-opus-4.8", "claude-opus-4-8"]
    if extendedPrefixes.contains(where: routed.hasPrefix) { return extended }
    return standard
}

/// Toolbar inputs read from BridgeState (`ToolbarRuntime::update`).
struct ToolbarRuntime {
    var model = ""
    var reasoning = ""
    var goal = false
    var goalValue = "false"
    var streaming = false
    var sandbox = false
    var sandboxPreset = ""
    var sandboxAutoApprove = false
    var sandboxWorking = false
    var workspaceChoices: [JSON] = []
    var workspaceSource = ""
    var context = false

    init(_ state: JSON) {
        model = state["active_model"]?.string ?? ""
        reasoning = state["active_reasoning_level"]?.string ?? ""
        goal = state["goal_mode"]?.bool ?? false
        goalValue = (state["autonomy_mode"]?.string == "infinite" && goal) ? "infinite" : (goal ? "true" : "false")
        streaming = state["is_streaming"]?.bool ?? false
        let sandboxSettings = shellNonNull(state["sandbox_settings"])
        sandbox = sandboxSettings != nil
        sandboxPreset = sandboxSettings?["preset"]?.string ?? ""
        sandboxAutoApprove = sandboxSettings?["auto_approve"]?.bool ?? false
        sandboxWorking = state["sandbox_working"]?.bool ?? false
        let workspaces = state["known_workspaces"]?.array ?? []
        workspaceSource = workspaces.first { $0["is_current"]?.bool == true }?["path"]?.string ?? ""
        workspaceChoices = workspaces.map { workspace in
            let path = workspace["path"]?.string ?? ""
            return ["id": workspace["id"] ?? "", "path": .string(path), "label": workspace["display_name"] ?? "",
                    "selected": .bool(workspace["is_current"]?.bool == true || path == workspaceSource)]
        }
        let contextLength = state["active_model_context_length"]?.double ?? 0
        context = !(state["current_context_tokens"]?.isNull ?? true) && contextLength > 0
    }

    /// `ToolbarView` as JSON. `permissionsPending` mirrors `!composer.permissions.is_empty()`;
    /// `available` is the composer environment's availability (true on Remote).
    func view(shell: ShellState, permissionsPending: Bool, available: Bool) -> JSON {
        func option(_ value: String, _ label: String, _ description: String) -> JSON {
            ["value": .string(value), "label": .string(label), "description": .string(description)]
        }
        func control(_ id: String, _ label: String, _ icon: String, _ enabled: Bool, _ pressed: Bool?,
                     kind: String = "button", value: String = "", options: [JSON] = []) -> JSON {
            ["id": .string(id), "label": .string(label), "icon": .string(icon), "kind": .string(kind),
             "value": .string(value), "enabled": .bool(enabled), "pressed": .optional(pressed), "options": .array(options)]
        }
        let reasoningOptions = reasoningLevels(forModel: model).map { level -> JSON in
            let description = ["auto": "Model default", "low": "Faster responses", "medium": "Balanced reasoning",
                               "high": "Deeper reasoning", "xhigh": "Extended reasoning", "max": "Maximum reasoning"][level] ?? ""
            let label = level == "xhigh" ? "Extra High" : level.prefix(1).uppercased() + level.dropFirst()
            return option(level, label, description)
        }
        let reasoningControl = control("reasoning", "Reasoning", "reasoning", available, nil, kind: "choice",
                                       value: reasoning.isEmpty ? "auto" : reasoning, options: reasoningOptions)
        let goalControl = control("goal", "Goal mode", "goal", available, goal, kind: "toggle", value: goalValue, options: [
            option("true", "ON", "Strict success judged execution"),
            option("infinite", "INFINITE", "Strict and never gives up: retries API errors indefinitely, no blocker pause"),
            option("false", "OFF", "Normal completion behavior"),
        ])
        let modelControl = control("models", "Model", "model", available, nil, value: model)
        var sections: [JSON] = ["workspace", "response"]
        if permissionsPending { sections.append("permissions") }
        if sandbox { sections.append("sandbox") }
        if context { sections.append("context") }
        sections.append("usage")
        let sandboxEnabled = available && sandbox && !sandboxWorking
        let presetControl = control("sandbox_preset", "Preset", "settings", sandboxEnabled, nil, kind: "choice", value: sandboxPreset, options: [
            option("safe", "Safe", "strict shell isolation · workspace shell access disabled"),
            option("balanced", "Balanced", "sandboxed shell · workspace reads · restricted writes ask first"),
            option("unlimited", "Unlimited", "normal user authority · approvals handled automatically"),
        ])
        let autoApproveControl = control("auto_approve", "Auto approve", "settings", sandboxEnabled, sandboxAutoApprove, kind: "toggle",
                                         value: sandboxAutoApprove ? "true" : "false", options: [
            option("true", "On", "Approve sandbox actions automatically"),
            option("false", "Off", "Ask before sandbox actions"),
        ])
        func group(_ id: String, _ controls: [JSON]) -> JSON { ["id": .string(id), "controls": .array(controls)] }
        return [
            "groups": [
                group("header_leading", [control("navigation", "Open sidebar", "menu", true, shell.navigation)]),
                group("header_actions", [
                    control("new_session", "New chat", "new_session", available, nil),
                    control("quick_controls", "Quick settings", "controls", true, shell.inspector),
                ]),
                group("session_actions", [control("interrupt", "Interrupt run", "interrupt", available && streaming, nil)]),
                group("quick_response", [modelControl, reasoningControl, goalControl]),
                group("quick_footer", [control("settings", "Settings", "settings", true, nil)]),
                group("native_navigation", [
                    control("sessions", "Sessions", "sessions", available, nil),
                    control("files", "Files", "files", true, nil),
                    control("capabilities", "Capabilities", "capabilities", available, nil),
                ]),
            ],
            "quick_title": .string(streaming ? "Working" : "Controls"),
            "quick_sections": .array(sections),
            "sandbox_controls": sandbox ? [presetControl, autoApproveControl] : [],
            "workspace_choices": .array(workspaceChoices),
            "workspace_source": .string(workspaceSource),
        ]
    }
}

/// `ToolbarAction` (serde `tag = "type", content = "value"`).
public enum ToolbarAction: Sendable, Equatable {
    case activate(String)
    case choose(id: String, value: String)
    case chooseWorkspace(id: String, sourceWorkspace: String)

    public init?(json: JSON) {
        let value = json["value"]
        switch json["type"]?.string {
        case "activate": guard let id = value?.string else { return nil }; self = .activate(id)
        case "choose":
            guard let id = value?["id"]?.string, let choice = value?["value"]?.string else { return nil }
            self = .choose(id: id, value: choice)
        case "choose_workspace":
            guard let id = value?["id"]?.string, let source = value?["source_workspace"]?.string else { return nil }
            self = .chooseWorkspace(id: id, sourceWorkspace: source)
        default: return nil
        }
    }
}

/// Result of `ApplicationShell.prepare(toolbarAction:)`; mirrors Rust `PreparedToolbarAction`.
public struct PreparedToolbarAction: Sendable {
    /// FrontendCommand JSON the host must deliver before committing.
    public var command: JSON?
    /// `ComposerDestination` (snake_case) the client should open, e.g. "models".
    public var destination: String?
    /// `{id, path, source_workspace}` for a `workspace_switch_requested` message.
    public var workspaceSwitch: JSON?
    enum Route: Sendable { case none, shell(ShellAction), composer(String) }
    var route: Route = .none
}
