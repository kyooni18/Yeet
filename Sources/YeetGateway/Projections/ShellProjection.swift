import GenericAI

// Port of Yeet/UI/shell.rs: shared application shell interaction and layout semantics.

public enum ShellLayout: String, Sendable, Equatable {
    case compact, expanded
}

public enum ShellSurface: String, Sendable, Equatable {
    case navigation, inspector, models, settings, agents
}

/// `ShellAction` (serde `tag = "type"`, snake_case).
public enum ShellAction: Sendable, Equatable {
    case setLayout(ShellLayout)
    case openNavigation, closeNavigation, toggleInspector, closeInspector
    case openModels, closeModels, openSettings, closeSettings, openAgents, closeAgents, dismiss

    /// Decodes the wire shape, e.g. `{"type":"set_layout","layout":"expanded"}`. Nil when unknown.
    public init?(json: JSON) {
        switch json["type"]?.string {
        case "set_layout":
            guard let layout = json["layout"]?.string.flatMap(ShellLayout.init(rawValue:)) else { return nil }
            self = .setLayout(layout)
        case "open_navigation": self = .openNavigation
        case "close_navigation": self = .closeNavigation
        case "toggle_inspector": self = .toggleInspector
        case "close_inspector": self = .closeInspector
        case "open_models": self = .openModels
        case "close_models": self = .closeModels
        case "open_settings": self = .openSettings
        case "close_settings": self = .closeSettings
        case "open_agents": self = .openAgents
        case "close_agents": self = .closeAgents
        case "dismiss": self = .dismiss
        default: return nil
        }
    }
}

/// Shared workspace composition used by graphical and terminal adapters.
let workspaceChildren: JSON = ["session_header", "conversation", "composer"]

public struct ShellState: Sendable, Equatable {
    public var layout: ShellLayout = .compact
    public var navigation = false
    public var inspector = false
    public var models = false
    public var settings = false
    public var agents = false
    /// `#[serde(skip)]` in Rust: whether a layout report was received yet.
    var layoutInitialized = false

    public init() {}

    /// Seeds from the serialized shell state (`ui_state.state`). The layout counts as initialized when present.
    public init(json: JSON) {
        layout = json["layout"]?.string.flatMap(ShellLayout.init(rawValue:)) ?? .compact
        navigation = json["navigation"]?.bool ?? false
        inspector = json["inspector"]?.bool ?? false
        models = json["models"]?.bool ?? false
        settings = json["settings"]?.bool ?? false
        agents = json["agents"]?.bool ?? false
        layoutInitialized = json["layout"] != nil
    }

    public var json: JSON {
        ["layout": .string(layout.rawValue), "navigation": .bool(navigation), "inspector": .bool(inspector),
         "models": .bool(models), "settings": .bool(settings), "agents": .bool(agents)]
    }

    /// Returns the surface closed by this action, when one was closed.
    @discardableResult
    public mutating func apply(_ action: ShellAction) -> ShellSurface? {
        switch action {
        case .setLayout(let new):
            if !layoutInitialized && new == .expanded {
                navigation = true
            } else if layoutInitialized && layout != new && new == .compact {
                navigation = false
                inspector = false
            }
            layout = new
            layoutInitialized = true
            return nil
        case .openNavigation:
            if layout == .compact { inspector = false }
            navigation = true
            return nil
        case .closeNavigation: return close(.navigation)
        case .toggleInspector:
            if layout == .compact { navigation = false }
            if inspector { return close(.inspector) }
            inspector = true
            return nil
        case .closeInspector: return close(.inspector)
        case .openModels: models = true; return nil
        case .closeModels: return close(.models)
        case .openSettings: settings = true; return nil
        case .closeSettings: return close(.settings)
        case .openAgents:
            inspector = false
            agents = true
            return nil
        case .closeAgents: return close(.agents)
        case .dismiss:
            guard let target = dismissTarget else { return nil }
            return close(target)
        }
    }

    private mutating func close(_ surface: ShellSurface) -> ShellSurface? {
        let wasOpen: Bool
        switch surface {
        case .navigation: wasOpen = navigation; navigation = false
        case .inspector: wasOpen = inspector; inspector = false
        case .models: wasOpen = models; models = false
        case .settings: wasOpen = settings; settings = false
        case .agents: wasOpen = agents; agents = false
        }
        return wasOpen ? surface : nil
    }

    var dismissTarget: ShellSurface? {
        [(models, ShellSurface.models), (settings, .settings), (agents, .agents), (inspector, .inspector),
         (navigation, .navigation)].first { $0.0 }?.1
    }

    /// `ShellView` as JSON.
    public var view: JSON {
        let expanded = layout == .expanded
        let overlay = models || settings || agents
        func panel(_ open: Bool) -> String {
            if !open || (!expanded && overlay) { return "hidden" }
            return expanded ? "docked" : "overlay"
        }
        func sheet(_ open: Bool) -> String { open ? "overlay" : "hidden" }
        let navigationPlacement = panel(navigation)
        let inspectorPlacement = panel(inspector)
        func view(_ kind: String, _ placement: String, _ children: JSON = []) -> JSON {
            ["kind": .string(kind), "placement": .string(placement), "children": children]
        }
        return [
            "layout": .string(layout.rawValue),
            "views": [
                view("navigation", navigationPlacement),
                view("workspace", "content", workspaceChildren),
                view("inspector", inspectorPlacement),
                view("models", sheet(models)),
                view("settings", sheet(settings)),
                view("agents", sheet(agents)),
            ],
            "skip_conversation": .bool(navigationPlacement != "overlay" && inspectorPlacement != "overlay" && !models && !settings),
            "dismiss": .optional(dismissTarget?.rawValue),
        ]
    }

    /// Placement of one view kind in `view` ("hidden" when absent).
    public func placement(_ kind: String) -> String {
        view["views"]?.array?.first { $0["kind"]?.string == kind }?["placement"]?.string ?? "hidden"
    }
}

/// The value unless it is absent or JSON null.
func shellNonNull(_ value: JSON?) -> JSON? {
    guard let value, !value.isNull else { return nil }
    return value
}
