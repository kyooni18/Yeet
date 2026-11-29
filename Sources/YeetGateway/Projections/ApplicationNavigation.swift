import GenericAI

// Port of Yeet/UI/navigation.rs (NavigationState, the parts the application view needs), workbench.rs
// (WorkbenchTab + LAUNCHER identities) and application.rs (ApplicationView). Tab header controls, tab
// ordering/drag (`WorkbenchResources::tabs/moved/dropped`) and `cycle_tab` are native-only and not ported.

/// `navigation::Screen` (serde default: variant names).
public enum Screen: String, Sendable, Equatable {
    case Chat, Debate, Models, Reasoning, Goal, Sessions, Capabilities, CapabilityDetail, Auth, AuthKey, Providers,
         ProviderEdit, Settings, SandboxPresets, SandboxPolicy, SettingsEdit, Status, Help, Files, Diff, Agents,
         AgentGroup, Views

    var isWorkbenchMode: Bool { [.Chat, .Files, .Diff, .Agents].contains(self) }
}

/// `workbench::WorkbenchTab`; surface identities are `SurfaceId` (u64).
public enum WorkbenchTab: Sendable, Equatable {
    case home, session, conversation(UInt64), closeConversation(UInt64), newConversation, files, closeFiles, closeAgents
    case file(UInt64), closeFile(UInt64), diff(UInt64), closeDiff(UInt64), newDiff, agents, launcher
}

/// `workbench::LAUNCHER` order (actions only; labels are rendered by clients).
let launcherActions: [WorkbenchTab] = [.home, .session, .files, .newDiff, .agents, .newConversation]

/// The resource inventory a host reports after performing a surface operation (`WorkbenchResources`, subset).
public struct WorkbenchResources: Sendable, Equatable {
    public var agents = false
    public var files: [UInt64]?
    public var activeFile: UInt64?
    public var diffs: [UInt64] = []
    public var activeDiff: UInt64?
    public var sessions: [UInt64] = []
    public var activeSession: UInt64?
    public init() {}
}

public struct NavigationState: Sendable, Equatable {
    public var mode: Screen = .Chat
    public var homeOverride: Bool?
    var workbenchMode: Screen = .Chat
    public var viewsOrigin: Screen = .Chat
    public var viewsIndex = 0
    public init() {}

    public var json: JSON {
        ["mode": .string(mode.rawValue), "home_override": .optional(homeOverride), "workbench_mode": .string(workbenchMode.rawValue),
         "views_origin": .string(viewsOrigin.rawValue), "views_index": .int(viewsIndex)]
    }

    public mutating func setMode(_ new: Screen) {
        workbenchMode = primaryMode
        mode = new
        if new.isWorkbenchMode { workbenchMode = new }
    }
    public var primaryMode: Screen { mode.isWorkbenchMode ? mode : workbenchMode }
    public mutating func dismissPanel() { mode = primaryMode }
    public var homeVisible: Bool { homeOverride ?? true }

    public func activeTab(_ resources: WorkbenchResources) -> WorkbenchTab {
        switch primaryMode {
        case .Agents: return .agents
        case .Diff: return resources.activeDiff.map(WorkbenchTab.diff) ?? .home
        case .Files: return resources.activeFile.map(WorkbenchTab.file) ?? .files
        default: return homeVisible ? .home : (resources.activeSession.map(WorkbenchTab.conversation) ?? .session)
        }
    }

    public mutating func activated(_ tab: WorkbenchTab) {
        switch tab {
        case .home, .session, .conversation, .newConversation:
            homeOverride = tab == .home
            setMode(.Chat)
        case .files, .file: setMode(.Files)
        case .diff, .newDiff: setMode(.Diff)
        case .agents: setMode(.Agents)
        case .launcher: openLauncher()
        case .closeFile, .closeDiff, .closeConversation, .closeFiles, .closeAgents: break
        }
    }

    public mutating func diffClosed(remaining: Int) {
        if remaining == 0 && mode == .Diff { activated(.home) }
    }

    public mutating func openLauncher() {
        viewsOrigin = mode
        let item: WorkbenchTab = switch primaryMode {
        case .Agents: .agents
        case .Diff: .newDiff
        case .Files: .files
        default: homeVisible ? .home : .session
        }
        viewsIndex = launcherActions.firstIndex(of: item) ?? 0
        setMode(.Views)
    }

    public mutating func dismissLauncher() { setMode(viewsOrigin) }
}

/// `ApplicationView::from_navigation` as JSON.
public func projectApplicationView(_ navigation: NavigationState) -> JSON {
    let content: String = switch navigation.primaryMode {
    case .Chat where navigation.homeVisible: "home"
    case .Files: "files"
    case .Diff: "diff"
    case .Agents: "agents"
    default: "session"
    }
    let panel = navigation.mode == .Views ? navigation.viewsOrigin : navigation.mode
    var overlays: [JSON] = switch panel {
    case .Chat, .Files, .Diff, .Agents: []
    case .SettingsEdit: [.string(Screen.SandboxPolicy.rawValue), .string(Screen.SettingsEdit.rawValue)]
    default: [.string(panel.rawValue)]
    }
    if navigation.mode == .Views { overlays.append(.string(Screen.Views.rawValue)) }
    return ["content": .string(content), "surfaces": [], "overlays": .array(overlays), "workspace_children": workspaceChildren]
}
