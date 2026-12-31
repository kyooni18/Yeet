import Foundation
import GenericAI

// Port of Yeet UI/settings/projection.rs. `harness` is the Rust BridgeState JSON.

/// Human-readable provider labels (Rust UI/presentation.rs `provider_name`); unknown identifiers stay unchanged.
public func providerDisplayName(_ provider: String) -> String {
    switch gatewayASCIILowercased(provider) {
    case "openai": return "OpenAI API"
    case "codex", "codex-cli": return "OpenAI Codex"
    case "grok-cli": return "Grok Build"
    case "anthropic": return "Claude API"
    case "claude", "claude-code": return "Claude Code"
    case "google", "gemini": return "Gemini API"
    case "gemini-web": return "Gemini Web"
    case "antigravity": return "Google Antigravity"
    case "mistral": return "Mistral Vibe"
    case "opencode": return "Opencode"
    case "opencode-go": return "Opencode Go"
    case "openrouter": return "Openrouter"
    case "exaone": return "EXAONE API"
    default: return provider
    }
}

private func control(_ id: String, _ label: String, _ detail: String, _ icon: SettingsIcon, _ kind: SettingsControlKind,
                     _ value: String, _ enabled: Bool) -> SettingsControl {
    SettingsControl(provider: nil, actionLabel: "Open", id: id, label: label, detail: detail, icon: icon, kind: kind,
                    value: value, checked: nil, enabled: enabled, options: [], action: .activate(id))
}

private func choice(_ id: String, _ label: String, _ detail: String, _ icon: SettingsIcon, _ value: String,
                    _ values: [(String, String)], _ enabled: Bool) -> SettingsControl {
    var c = control(id, label, detail, icon, .choice, value, enabled)
    c.options = values.map {
        SettingsOption(value: $0.0, label: $0.1, selected: $0.0 == value, action: .setChoice(id: id, value: $0.0))
    }
    return c
}

private func toggle(_ id: String, _ label: String, _ detail: String, _ icon: SettingsIcon, _ checked: Bool,
                    _ enabled: Bool) -> SettingsControl {
    var c = control(id, label, detail, icon, .toggle, checked ? "on" : "off", enabled)
    c.checked = checked
    c.action = .setToggle(id: id, enabled: !checked)
    return c
}

func projectSettings(_ state: SettingsState, _ env: SettingsEnvironment, _ harness: JSON) -> SettingsView {
    let working = harness["settings_working"]?.bool ?? false
    let enabled = env.available && !working
    let runtime = harness["runtime_settings"] ?? [:]
    let activeModel = harness["active_model"]?.string ?? ""
    let authProviders = harness["auth_providers"]?.array ?? []
    let capabilities = harness["available_capabilities"]?.array ?? []
    let flex = activeModel.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).count == 2
        && activeModel.prefix { $0 != "/" } == "openai"
        && authProviders.contains {
            $0["provider"]?.string == "openai" && $0["authenticated"]?.bool == true
                && ["api-key", "environment"].contains($0["method"]?.string ?? "")
        }

    var appearance = [choice("appearance", "Appearance", "Choose application appearance", .appearance,
                             runtime["appearance"]?.string ?? "", [("auto", "Auto"), ("light", "Light"), ("dark", "Dark")],
                             enabled)]
    for (kind, id, label, key) in [(SettingsEditorKind.darkTheme, "theme_dark", "Dark theme", "themeDark"),
                                   (.lightTheme, "theme_light", "Light theme", "themeLight")]
    where env.supportedEditors.contains(kind) {
        appearance.append(control(id, label, runtime[key + "Warning"]?.string ?? "Built-in name or JSON/Lua theme path",
                                  .theme, .editor, runtime[key]?.string ?? "", enabled))
    }
    var sections = [
        SettingsSection(id: "appearance", label: "Appearance", icon: .appearance, controls: appearance),
        SettingsSection(id: "runtime", label: "Runtime", icon: .settings, controls: [
            toggle("openai_flex", "OpenAI Flex",
                   flex ? "Use flex processing when available" : "Requires OpenAI API billing authentication",
                   .settings, harness["openai_flex"]?.bool ?? false, enabled && flex),
        ]),
    ]
    // Advanced destination support describes available host capabilities, not a platform switch.
    if env.supportedFeatures.contains(.serviceBackends) {
        let enabled = enabled && !(harness["web_search_working"]?.bool ?? false)
        let detail: String
        if let message = harness["web_test_result"]?["message"]?.string {
            detail = message
        } else if let status = harness["web_status"], case .object = status {
            let provider = status["selectedProvider"]?.string ?? "none detected"
            let error: String?
            if status["backend"]?.string == "mcp" {
                error = status["mcp"]?["error"]?.string
            } else if status["selectedProvider"]?.string == nil {
                error = status["searxng"]?["error"]?.string
            } else {
                error = nil
            }
            detail = "Preferred: \(provider). \(error ?? "Run a search test to verify operation.")"
        } else {
            detail = "Checking status; run a search test to verify operation."
        }
        var controls = [
            control("web_status", "Status", detail, .web, .navigation, "refresh", enabled),
            control("web_setup", "Set up or repair", "Check installed providers and prerequisites", .web, .navigation,
                    "setup", enabled),
            control("web_test", "Test connection", "Run a real search", .web, .navigation, "test", enabled),
        ]
        controls[0].actionLabel = "Refresh"
        controls[1].actionLabel = "Set Up"
        controls[2].actionLabel = "Test"
        if let web = capabilities.first(where: { $0["id"]?.string == "web-search" }) {
            controls.insert(toggle("capability:web-search", "Web Search", web["description"]?.string ?? "", .web,
                                   web["enabled"]?.bool ?? false, enabled), at: 0)
        }
        if let plan = harness["web_setup_plan"], let target = plan["install"]?.string {
            let missing = (plan["missingDependencies"]?.array ?? []).compactMap(\.string)
            let detail = missing.isEmpty ? plan["message"]?.string ?? ""
                : "Install prerequisites first: \(missing.joined(separator: ", "))"
            var install = control("web_install", "Approve installation", detail, .web, .navigation, target,
                                  enabled && missing.isEmpty)
            install.actionLabel = "Install"
            controls.append(install)
        }
        var advanced = control("web_advanced", "Advanced", "Provider and connection settings", .settings, .navigation,
                               "open", enabled)
        advanced.actionLabel = state.webAdvanced ? "Hide" : "Open"
        controls.append(advanced)
        if state.webAdvanced {
            controls.append(choice("web_backend", "Provider", "Automatic is recommended", .web,
                                   harness["web_backend"]?.string ?? "",
                                   [("auto", "Automatic"), ("agent-reach", "Agent-Reach/Exa"), ("searxng", "SearXNG"),
                                    ("mcp", "MCP")], enabled))
            let servers = (harness["web_mcp_servers"]?.array ?? []).compactMap(\.string)
            controls.append(choice("web_server", "MCP server",
                                   harness["web_mcp_error"]?.string ?? "Only servers with web_search and web_read are shown",
                                   .web, harness["web_server"]?.string ?? "", servers.map { ($0, $0) }, enabled))
            controls.append(control("web_endpoint", "SearXNG endpoint", "HTTP or HTTPS URL; blank uses the default", .web,
                                    .editor, harness["web_searxng_url"]?.string ?? "", enabled))
        }
        sections.append(SettingsSection(id: "web_search", label: "Web Search", icon: .web, controls: controls))
    }
    var model: [SettingsControl] = []
    for (destination, id, label, value, icon) in [
        (SettingsDestination.models, "model", "Model", activeModel, SettingsIcon.model),
        (.reasoning, "reasoning", "Reasoning", harness["active_reasoning_level"]?.string ?? "", .reasoning),
    ] where env.supportedDestinations.contains(destination) {
        model.append(control(id, label, "Persistent default", icon, .navigation, value, enabled))
    }
    if env.supportedEditors.contains(.contextLength) {
        let value = runtime["contextLengthOverride"]?.double.map { String(UInt64($0)) } ?? "auto"
        model.append(control("context_length", "Context window", "Current-model override; auto uses the model default",
                             .context, .editor, value, enabled))
    }
    if !model.isEmpty {
        sections.append(SettingsSection(id: "model", label: "Model", icon: .model, controls: model))
    }
    for (kind, id, label) in [("builtin", "optional_features", "Optional built-in features"), ("skill", "skills", "Skills"),
                              ("mcp", "mcp_servers", "MCP servers"), ("capability", "extensions", "Other extensions")] {
        let toggles = capabilities
            .filter { $0["kind"]?.string == kind && $0["id"]?.string != "web-search" }
            .map {
                toggle("capability:\($0["id"]?.string ?? "")", $0["name"]?.string ?? "", $0["description"]?.string ?? "",
                       .capabilities, $0["enabled"]?.bool ?? false, enabled)
            }
        if !toggles.isEmpty {
            sections.append(SettingsSection(id: id, label: label, icon: .capabilities, controls: toggles))
        }
    }
    let providers = authProviders.map { item -> SettingsControl in
        let provider = item["provider"]?.string ?? ""
        let authenticated = item["authenticated"]?.bool ?? false
        var c = control("provider:\(provider)", providerDisplayName(provider),
                        authenticated ? item["method"]?.string ?? "" : item["error"]?.string ?? "Not signed in",
                        .provider, .navigation, "", enabled)
        c.provider = provider
        c.actionLabel = authenticated ? "Log out" : "Log in"
        return c
    }
    if !providers.isEmpty {
        sections.append(SettingsSection(id: "providers", label: "Providers", icon: .provider, controls: providers))
    }
    var advanced: [SettingsControl] = []
    for (destination, id, label, icon) in [
        (SettingsDestination.memories, "memories", "Manage memories", SettingsIcon.memory),
        (.agents, "agents", "Agent Group", .agents),
        (.permissions, "permissions", "Sandbox & permissions", .permissions),
        (.auth, "auth", "Authentication", .provider),
        (.providers, "providers", "Custom providers", .provider),
        (.capabilities, "capabilities", "Manage capabilities", .capabilities),
    ] where env.supportedDestinations.contains(destination) {
        advanced.append(control(id, label, "Open detailed controls", icon, .navigation, "open", enabled))
    }
    if !advanced.isEmpty {
        sections.append(SettingsSection(id: "advanced", label: "Advanced", icon: .settings, controls: advanced))
    }
    return SettingsView(title: "Settings", subtitle: "Runtime controls", sections: sections, selected: state.selected,
                        editor: state.editor, notice: state.error ?? harness["settings_notice"]?.string,
                        working: working)
}
