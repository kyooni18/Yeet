import Foundation
import GenericAI
import YeetCore

// Port of Yeet UI/settings/state.rs. `harness` is the Rust BridgeState JSON.

public struct SettingsState: Sendable, Equatable {
    public var selected: String?
    public var editor: SettingsEditorView?
    public var error: String?
    public var webAdvanced = false

    public init() {}

    public func view(_ env: SettingsEnvironment, harness: JSON) -> SettingsView { projectSettings(self, env, harness) }

    public mutating func reconcile(_ env: SettingsEnvironment, harness: JSON) {
        let view = view(env, harness: harness)
        if let id = selected, !view.controls.contains(where: { $0.id == id }) { selected = nil }
        if let editor, editor.kind != .webEndpoint, !env.supportedEditors.contains(editor.kind) { self.editor = nil }
    }

    public mutating func apply(_ action: SettingsAction, env: SettingsEnvironment, harness: JSON) -> SettingsEffect {
        var effect = SettingsEffect()
        let view = view(env, harness: harness)
        let controls = view.controls
        switch action {
        case .select(let id):
            selected = id.flatMap { id in controls.contains { $0.id == id } ? id : nil }
        case .moveSelection(let delta):
            let ids = controls.map(\.id)
            let last = max(ids.count - 1, 0)
            let target: Int
            if let id = selected, let index = ids.firstIndex(of: id) {
                target = min(max(index + delta, 0), last)
            } else {
                target = delta < 0 ? last : 0
            }
            selected = ids.indices.contains(target) ? ids[target] : nil
        case .refresh where env.available:
            effect.command = ["type": "request_settings"]
        case .cancelEditor:
            editor = nil
            error = nil
        case .activate(let id):
            guard let control = controls.first(where: { $0.id == id && $0.enabled }) else { return effect }
            selected = id
            switch control.kind {
            case .toggle:
                return apply(control.action, env: env, harness: harness)
            case .choice:
                let next = control.options.firstIndex(where: \.selected).map { ($0 + 1) % control.options.count } ?? 0
                if control.options.indices.contains(next) {
                    return apply(control.options[next].action, env: env, harness: harness)
                }
            case .editor:
                let kind: SettingsEditorKind
                switch id {
                case "context_length": kind = .contextLength
                case "theme_dark": kind = .darkTheme
                case "theme_light": kind = .lightTheme
                case "web_endpoint": kind = .webEndpoint
                default: return effect
                }
                editor = SettingsEditorView(kind: kind, label: control.label, value: control.value, hint: control.detail)
            case .navigation:
                switch id {
                case "web_advanced":
                    webAdvanced.toggle()
                    return effect
                case "web_status":
                    effect.command = ["type": "request_web_search_status"]
                    return effect
                case "web_setup":
                    effect.command = ["type": "plan_web_search_setup"]
                    return effect
                case "web_install":
                    if let target = harness["web_setup_plan"]?["install"]?.string {
                        effect.command = ["type": "install_web_search", "target": .string(target)]
                    }
                    return effect
                case "web_test":
                    effect.command = ["type": "test_web_search"]
                    return effect
                default: break
                }
                if let provider = control.provider {
                    if let item = (harness["auth_providers"]?.array ?? []).first(where: { $0["provider"]?.string == provider }) {
                        let type = item["authenticated"]?.bool == true ? "auth_logout" : "auth_login"
                        effect.command = ["type": .string(type), "provider": .string(provider)]
                    }
                } else {
                    switch id {
                    case "memories": effect.destination = .memories
                    case "model": effect.destination = .models
                    case "reasoning": effect.destination = .reasoning
                    case "agents": effect.destination = .agents
                    case "permissions": effect.destination = .permissions
                    case "auth": effect.destination = .auth
                    case "providers": effect.destination = .providers
                    case "capabilities": effect.destination = .capabilities
                    default: return effect
                    }
                }
            }
        case .setToggle(let id, let enabled):
            guard let control = controls.first(where: { $0.id == id && $0.enabled && $0.kind == .toggle }) else { return effect }
            if id == "openai_flex" {
                effect.command = ["type": "set_open_ai_flex", "enabled": .bool(enabled)]
            } else {
                guard id.hasPrefix("capability:") else { return effect }
                let capabilityID = String(id.dropFirst("capability:".count))
                guard let capability = (harness["available_capabilities"]?.array ?? [])
                    .first(where: { $0["id"]?.string == capabilityID }) else { return effect }
                if (capability["enabled"]?.bool ?? false) == enabled { return effect }
                effect.command = ["type": "toggle_capability", "id": .string(capabilityID)]
            }
            selected = control.id
        case .setChoice(let id, let value):
            guard let control = controls.first(where: { c in
                c.id == id && c.enabled && c.options.contains { $0.value == value }
            }) else { return effect }
            switch id {
            case "appearance":
                effect.command = ["type": "set_appearance", "appearance": .string(value)]
            case "web_server":
                effect.command = ["type": "set_service_backend", "service": "web", "backend": "mcp", "server": .string(value)]
            case "web_backend":
                effect.command = ["type": "set_service_backend", "service": "web", "backend": .string(value),
                                  "server": .string(harness["web_server"]?.string ?? "")]
            default: return effect
            }
            selected = control.id
        case .submitEditor(let value) where env.available && !(harness["settings_working"]?.bool ?? false):
            guard let editor else { return effect }
            switch editor.kind {
            case .contextLength:
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let lowered = gatewayASCIILowercased(trimmed)
                var length: JSON = .null
                if !(trimmed.isEmpty || lowered == "auto" || lowered == "reset") {
                    do {
                        length = .uint(try ConfigStore.parseContextLength(trimmed))
                    } catch {
                        self.error = (error as? ConfigError)?.message ?? "\(error)"
                        return effect
                    }
                }
                effect.command = ["type": "set_context_length", "length": length]
            case .webEndpoint:
                effect.command = ["type": "set_web_search_endpoint", "url": .string(value)]
            case .darkTheme, .lightTheme:
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.error = "Theme name or path cannot be empty"
                    return effect
                }
                effect.command = ["type": "set_theme", "mode": editor.kind == .darkTheme ? "dark" : "light",
                                  "value": .string(trimmed)]
            }
            self.error = nil
            effect.acceptedEditor = editor
            self.editor = nil
        default:
            break
        }
        return effect
    }
}
