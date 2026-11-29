import Foundation
import GenericAI

// Port of Yeet UI/settings/types.rs (protocol.ts: SettingsView, SettingsAction, SettingsUiEffect).

public enum SettingsIcon: String, Sendable {
    case appearance, settings, memory, web, model, reasoning, context, theme, policy, agents, permissions, provider,
         capabilities
}

public enum SettingsDestination: String, Sendable, CaseIterable {
    case memories, models, reasoning, agents, permissions, auth, providers, capabilities
}

public enum SettingsEditorKind: String, Sendable, CaseIterable {
    case contextLength = "context_length"
    case darkTheme = "dark_theme"
    case lightTheme = "light_theme"
    case webEndpoint = "web_endpoint"
}

public enum SettingsFeature: String, Sendable {
    case serviceBackends = "service_backends"
}

public struct SettingsEnvironment: Sendable, Equatable {
    public var supportedFeatures: [SettingsFeature]
    public var available: Bool
    public var supportedDestinations: [SettingsDestination]
    public var supportedEditors: [SettingsEditorKind]

    public init(supportedFeatures: [SettingsFeature] = [.serviceBackends], available: Bool = true,
                supportedDestinations: [SettingsDestination] = [], supportedEditors: [SettingsEditorKind] = []) {
        self.supportedFeatures = supportedFeatures
        self.available = available
        self.supportedDestinations = supportedDestinations
        self.supportedEditors = supportedEditors
    }

    /// The Remote host configuration (Rust `configure_composer_host` in src/remote/ui_host.rs).
    public static var remoteHost: SettingsEnvironment {
        SettingsEnvironment(
            supportedDestinations: [.models, .reasoning, .agents, .permissions, .auth, .providers, .capabilities],
            supportedEditors: [.contextLength, .webEndpoint, .darkTheme, .lightTheme])
    }
}

/// Port of Rust `SettingsAction` (serde `{"type": ..., "value": ...}`).
public enum SettingsAction: Sendable, Equatable {
    case select(String?)
    case moveSelection(Int)
    case activate(String)
    case setChoice(id: String, value: String)
    case setToggle(id: String, enabled: Bool)
    case submitEditor(String)
    case cancelEditor
    case refresh

    public init?(json: JSON) {
        let value = json["value"]
        switch json["type"]?.string {
        case "select": self = .select(value?.string)
        case "move_selection":
            guard let delta = value?.double else { return nil }
            self = .moveSelection(Int(delta))
        case "activate":
            guard let id = value?.string else { return nil }
            self = .activate(id)
        case "set_choice":
            guard let id = value?["id"]?.string, let v = value?["value"]?.string else { return nil }
            self = .setChoice(id: id, value: v)
        case "set_toggle":
            guard let id = value?["id"]?.string, let enabled = value?["enabled"]?.bool else { return nil }
            self = .setToggle(id: id, enabled: enabled)
        case "submit_editor":
            guard let v = value?.string else { return nil }
            self = .submitEditor(v)
        case "cancel_editor": self = .cancelEditor
        case "refresh": self = .refresh
        default: return nil
        }
    }

    public var json: JSON {
        switch self {
        case .select(let id): return ["type": "select", "value": .optional(id)]
        case .moveSelection(let delta): return ["type": "move_selection", "value": .int(delta)]
        case .activate(let id): return ["type": "activate", "value": .string(id)]
        case .setChoice(let id, let value): return ["type": "set_choice", "value": ["id": .string(id), "value": .string(value)]]
        case .setToggle(let id, let enabled): return ["type": "set_toggle", "value": ["id": .string(id), "enabled": .bool(enabled)]]
        case .submitEditor(let value): return ["type": "submit_editor", "value": .string(value)]
        case .cancelEditor: return ["type": "cancel_editor"]
        case .refresh: return ["type": "refresh"]
        }
    }
}

public enum SettingsControlKind: String, Sendable {
    case toggle, choice, navigation, editor
}

public struct SettingsOption: Sendable, Equatable {
    public var value: String
    public var label: String
    public var selected: Bool
    public var action: SettingsAction

    var json: JSON { ["value": .string(value), "label": .string(label), "selected": .bool(selected), "action": action.json] }
}

public struct SettingsControl: Sendable, Equatable {
    public var provider: String?
    public var actionLabel: String
    public var id: String
    public var label: String
    public var detail: String
    public var icon: SettingsIcon
    public var kind: SettingsControlKind
    public var value: String
    public var checked: Bool?
    public var enabled: Bool
    public var options: [SettingsOption]
    public var action: SettingsAction

    var json: JSON {
        ["provider": .optional(provider), "action_label": .string(actionLabel), "id": .string(id), "label": .string(label),
         "detail": .string(detail), "icon": .string(icon.rawValue), "kind": .string(kind.rawValue), "value": .string(value),
         "checked": .optional(checked), "enabled": .bool(enabled), "options": .array(options.map(\.json)),
         "action": action.json]
    }
}

public struct SettingsSection: Sendable, Equatable {
    public var id: String
    public var label: String
    public var icon: SettingsIcon
    public var controls: [SettingsControl]

    var json: JSON {
        ["id": .string(id), "label": .string(label), "icon": .string(icon.rawValue), "controls": .array(controls.map(\.json))]
    }
}

public struct SettingsEditorView: Sendable, Equatable {
    public var kind: SettingsEditorKind
    public var label: String
    public var value: String
    public var hint: String

    public var json: JSON {
        ["kind": .string(kind.rawValue), "label": .string(label), "value": .string(value), "hint": .string(hint)]
    }
}

public struct SettingsView: Sendable, Equatable {
    public var title: String
    public var subtitle: String
    public var sections: [SettingsSection]
    public var selected: String?
    public var editor: SettingsEditorView?
    public var notice: String?
    public var working: Bool

    public var controls: [SettingsControl] { sections.flatMap(\.controls) }

    public var json: JSON {
        ["title": .string(title), "subtitle": .string(subtitle), "sections": .array(sections.map(\.json)),
         "selected": .optional(selected), "editor": editor?.json ?? .null, "notice": .optional(notice),
         "working": .bool(working)]
    }
}

/// Port of Rust `SettingsEffect`: `command` is the FrontendCommand JSON for the backend; the rest is `SettingsUiEffect`.
public struct SettingsEffect: Sendable, Equatable {
    public var command: JSON?
    public var destination: SettingsDestination?
    public var acceptedEditor: SettingsEditorView?

    public init() {}

    /// The `SettingsUiEffect` JSON.
    public var ui: JSON {
        ["destination": .optional(destination?.rawValue), "accepted_editor": acceptedEditor?.json ?? .null]
    }
}
