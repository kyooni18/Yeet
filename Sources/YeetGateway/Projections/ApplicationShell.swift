import Foundation
import GenericAI

// Port of the shell/toolbar/home/diff/agents half of Yeet/UI/application_session.rs (`ApplicationSession`).
//
// Not ported here (owned by the conversation/composer/settings ports): ConversationSession, ComposerSession and
// SettingsSession and their prepare/commit/configure entry points, `new_tui`, and `prepare_home`'s composer
// commit. Those sessions plug in through `ApplicationSeams`: the composer handles toolbar `new_session` /
// `interrupt`, and `externalFingerprint` stands in for the conversation revision plus composer and settings
// views inside the revision fingerprint.

/// Closures where ApplicationSession calls the conversation/composer/settings sessions.
public struct ApplicationSeams {
    /// `ComposerSession::prepare` for "new_session" / "interrupt": the FrontendCommand to deliver, if any.
    public var composerPrepare: (_ action: String, _ state: JSON) -> JSON?
    /// `ComposerSession::commit` after the command was delivered.
    public var composerCommit: (_ action: String, _ state: JSON) -> Void
    /// `observe_composer_new_session` (bumps the composer's unsaved generation).
    public var observeNewSession: (_ state: JSON) -> Void
    /// `!composer.projection().view.permissions.is_empty()`.
    public var permissionsPending: (_ state: JSON) -> Bool
    /// `composer.environment().available` (true for Remote hosts).
    public var composerAvailable: () -> Bool
    /// Conversation revision + composer view + settings view, as they enter the Rust fingerprint.
    public var externalFingerprint: () -> JSON

    public init(
        composerPrepare: @escaping (_ action: String, _ state: JSON) -> JSON? = ApplicationSeams.defaultComposerPrepare,
        composerCommit: @escaping (_ action: String, _ state: JSON) -> Void = { _, _ in },
        observeNewSession: @escaping (_ state: JSON) -> Void = { _ in },
        permissionsPending: @escaping (_ state: JSON) -> Bool = ApplicationSeams.defaultPermissionsPending,
        composerAvailable: @escaping () -> Bool = { true },
        externalFingerprint: @escaping () -> JSON = { .null }
    ) {
        self.composerPrepare = composerPrepare
        self.composerCommit = composerCommit
        self.observeNewSession = observeNewSession
        self.permissionsPending = permissionsPending
        self.composerAvailable = composerAvailable
        self.externalFingerprint = externalFingerprint
    }

    /// Mirrors the composer reducer with an available environment.
    public static func defaultComposerPrepare(_ action: String, _ state: JSON) -> JSON? {
        switch action {
        case "new_session": return ["type": "new_session"]
        case "interrupt": return state["is_streaming"]?.bool == true ? ["type": "interrupt"] : nil
        default: return nil
        }
    }

    /// The composer lists a permission view for a pending native-app or shell permission.
    public static func defaultPermissionsPending(_ state: JSON) -> Bool {
        !(state["pending_native_app_permission"]?.isNull ?? true) || !(state["pending_shell_permission"]?.isNull ?? true)
    }
}

/// One application controller: shell placement, navigation, toolbar, Home, Diff and Agents plus their revisions.
public struct ApplicationShell {
    public private(set) var shell: ShellState
    public var navigation = NavigationState()
    public private(set) var agentState = AgentState()
    public private(set) var home = HomeState()
    public private(set) var diffViews: [DiffView] = []
    public var seams: ApplicationSeams

    public private(set) var uiRevision: UInt64 = 0
    public private(set) var homeRevision: UInt64 = 0
    public private(set) var diffRevision: UInt64 = 0
    public private(set) var agentsRevision: UInt64 = 0

    private var toolbar: ToolbarRuntime
    private var permissionsPending: Bool
    private var homeSerialized: JSON
    private var diffSerialized: [DiffView] = []
    private var agentsSerialized: JSON
    private var serialized: JSON = .null

    public init(state: JSON, shell: ShellState = ShellState(), seams: ApplicationSeams = ApplicationSeams()) {
        self.shell = shell
        self.seams = seams
        toolbar = ToolbarRuntime(state)
        permissionsPending = seams.permissionsPending(state)
        homeSerialized = HomeState().project()
        agentsSerialized = AgentState().view(state)
        serialized = fingerprint()
    }

    // MARK: Projections

    /// `ToolbarView` for `state` (`toolbar_view_for`).
    public func toolbarView(_ state: JSON) -> JSON {
        ToolbarRuntime(state).view(shell: shell, permissionsPending: seams.permissionsPending(state), available: seams.composerAvailable())
    }

    /// `ApplicationView` for the current navigation.
    public var applicationView: JSON { projectApplicationView(navigation) }

    /// The `ui_state` message body without `type`, `version` and `request_id`.
    public func uiState(_ state: JSON) -> JSON {
        ["toolbar": toolbarView(state), "application": applicationView, "ui_revision": .uint(uiRevision),
         "state": shell.json, "view": shell.view]
    }

    /// Cached `HomeView`.
    public var homeView: JSON { homeSerialized }
    /// `ui_home` body without `type`, `version` and `request_id`.
    public var uiHome: JSON { ["home_revision": .uint(homeRevision), "view": homeSerialized] }

    /// `DiffView`s as JSON.
    public func diffViewsJSON() -> JSON { .array(diffViews.map(\.json)) }
    /// `ui_diff` body without `type`, `version` and `request_id`.
    public var uiDiff: JSON { ["diff_revision": .uint(diffRevision), "views": diffViewsJSON()] }

    /// `AgentsView` (the projection cached at the last agents commit/refresh).
    public var agentsView: JSON { agentsSerialized }
    /// `AgentsView` recomputed for `state` without touching revisions.
    public func agentsView(_ state: JSON) -> JSON { agentState.view(state) }
    /// `ui_agents` body without `type`, `version`, `request_id` and `effect`.
    public var uiAgents: JSON { ["agents_revision": .uint(agentsRevision), "view": agentsSerialized] }

    // MARK: Shell

    /// `apply_shell`, including the agent-sheet interaction. Returns false for an undecodable action.
    @discardableResult
    public mutating func apply(shellAction json: JSON, state: JSON) -> Bool {
        guard let action = ShellAction(json: json) else { return false }
        apply(shellAction: action, state: state)
        return true
    }

    public mutating func apply(shellAction action: ShellAction, state: JSON) {
        let dismissed = shell.apply(action)
        let agentAction: JSON? = switch action {
        case .openAgents: ["type": "open"]
        case .closeAgents: ["type": "close"]
        case .dismiss where dismissed == .agents: ["type": "close"]
        default: nil
        }
        if let agentAction {
            commitAgent(agentAction, state: state)
            if !shell.agents { leaveAgents() }
        }
        toolbar = ToolbarRuntime(state)
        advance(state)
    }

    // MARK: Toolbar

    /// `prepare_toolbar`: validates against the live toolbar; never mutates.
    public func prepare(toolbarAction action: ToolbarAction, state: JSON) -> PreparedToolbarAction {
        var prepared = PreparedToolbarAction()
        let runtime = ToolbarRuntime(state)
        let view = runtime.view(shell: shell, permissionsPending: seams.permissionsPending(state), available: seams.composerAvailable())
        let id: String, choice: String?
        switch action {
        case .activate(let value): id = value; choice = nil
        case .choose(let value, let chosen): id = value; choice = chosen
        case .chooseWorkspace(let workspaceID, let source):
            guard source == runtime.workspaceSource,
                  let workspace = runtime.workspaceChoices.first(where: { $0["id"]?.string == workspaceID }) else { return prepared }
            if workspace["selected"]?.bool != true {
                prepared.workspaceSwitch = ["id": workspace["id"] ?? "", "path": workspace["path"] ?? "", "source_workspace": .string(source)]
            }
            return prepared
        }
        let controls = (view["groups"]?.array ?? []).flatMap { $0["controls"]?.array ?? [] } + (view["sandbox_controls"]?.array ?? [])
        guard let control = controls.first(where: { $0["id"]?.string == id && $0["enabled"]?.bool == true }) else { return prepared }
        if let value = choice {
            let valid = (control["options"]?.array ?? []).contains { $0["value"]?.string == value }
            guard valid else { return prepared }
            switch id {
            case "sandbox_preset": prepared.command = ["type": "update_sandbox", "action": ["type": "apply_preset", "preset": .string(value)]]
            case "auto_approve": prepared.command = ["type": "update_sandbox", "action": ["type": "set_auto_approve", "enabled": .bool(value == "true")]]
            case "reasoning": prepared.command = ["type": "select_reasoning", "level": .string(value)]
            case "goal": prepared.command = value == "infinite"
                ? ["type": "set_autonomy_mode", "mode": "infinite"] : ["type": "set_goal", "enabled": .bool(value == "true")]
            default: break
            }
            return prepared
        }
        switch id {
        case "auto_approve":
            prepared.command = ["type": "update_sandbox", "action": ["type": "set_auto_approve", "enabled": .bool(!runtime.sandboxAutoApprove)]]
        case "new_session", "interrupt":
            prepared.command = seams.composerPrepare(id, state)
            prepared.route = .composer(id)
        case "navigation": prepared.route = .shell(shell.navigation ? .closeNavigation : .openNavigation)
        case "quick_controls": prepared.route = .shell(.toggleInspector)
        case "models": prepared.route = .shell(.openModels); prepared.destination = "models"
        case "settings": prepared.route = .shell(.openSettings); prepared.destination = "settings"
        case "reasoning", "sessions", "files", "capabilities": prepared.destination = id
        case "goal": prepared.command = ["type": "set_goal", "enabled": .bool(!(state["goal_mode"]?.bool ?? false))]
        default: break
        }
        return prepared
    }

    /// `commit_toolbar`: call after the host delivered `prepared.command`. Returns the UI destination.
    @discardableResult
    public mutating func commit(toolbar prepared: PreparedToolbarAction, state: JSON) -> String? {
        switch prepared.route {
        case .none: break
        case .shell(let action): apply(shellAction: action, state: state)
        case .composer(let action):
            seams.composerCommit(action, state)
            toolbar = ToolbarRuntime(state)
            advance(state)
        }
        if prepared.command?["type"]?.string == "new_session" {
            seams.observeNewSession(state)
            toolbar = ToolbarRuntime(state)
            advance(state)
        }
        toolbar = ToolbarRuntime(state)
        advance(state)
        return prepared.destination
    }

    /// Prepare and commit in one step, for hosts whose command delivery cannot fail. The host executes `commands`
    /// and, when present, sends `workspace_switch_requested` with `workspaceSwitch`.
    public mutating func apply(toolbarAction json: JSON, state: JSON) -> (commands: [JSON], workspaceSwitch: JSON?) {
        guard let action = ToolbarAction(json: json) else { return ([], nil) }
        let prepared = prepare(toolbarAction: action, state: state)
        commit(toolbar: prepared, state: state)
        return (prepared.command.map { [$0] } ?? [], prepared.workspaceSwitch)
    }

    // MARK: Agents

    /// `prepare_agent` + `commit_agent` (Agent Groups are out of product scope; delivery is assumed). Returns the command.
    @discardableResult
    public mutating func apply(agentAction action: JSON, state: JSON) -> JSON? {
        let command = commitAgent(action, state: state)
        switch action["type"]?.string {
        case "open": shell.apply(.openAgents)
        case "close": shell.apply(.closeAgents); leaveAgents()
        default: break
        }
        toolbar = ToolbarRuntime(state)
        advance(state)
        return command
    }

    @discardableResult
    private mutating func commitAgent(_ action: JSON, state: JSON) -> JSON? {
        let command = agentState.apply(action, state: state)
        agentState.reconcile(normalizedGroup(state["agent_group"]))
        agentsRevision &+= 1
        agentsSerialized = agentState.view(state)
        return command
    }

    // MARK: Home

    /// Collects Home content (`WorkspaceContent::collect`) and installs it (`update_home_content`).
    /// Returns true when the application revision advanced.
    @discardableResult
    public mutating func updateHome(state: JSON, recent: [RecentView] = [], git: GitSnapshot, now: Date = Date()) -> Bool {
        updateHome(content: .collect(state: state, recent: recent, git: git, now: now), state: state)
    }

    @discardableResult
    public mutating func updateHome(content: WorkspaceContent, state: JSON) -> Bool {
        home.replace(content: content)
        syncHome()
        if fingerprint() != serialized { advance(state); return true }
        return false
    }

    /// `prepare_home` + `commit_home` for select/open/move_selection. Returns the validated open target and,
    /// for `new_session`, the composer command (the composer half is delegated through `seams`).
    public mutating func apply(homeAction json: JSON, state: JSON) -> (open: JSON?, command: JSON?) {
        guard let action = home.validate(action: json) else { return (nil, nil) }
        var open: JSON?, command: JSON?
        switch action["type"]?.string {
        case "select": home.selected = action["value"]
        case "open": open = action["value"]
        case "move_selection": home.selectNext(action["value"]?.int ?? 0)
        case "new_session":
            command = seams.composerPrepare("new_session", state)
            seams.composerCommit("new_session", state)
            toolbar = ToolbarRuntime(state)
            advance(state)
        default: break
        }
        let changed = syncHome()
        if command?["type"]?.string == "new_session" {
            seams.observeNewSession(state)
            toolbar = ToolbarRuntime(state)
            advance(state)
        } else if changed {
            advance(state)
        }
        return (open, command)
    }

    /// Title of a Home resource, for recording a delivered open in the recent-views history.
    public func homeResourceTitle(_ target: JSON) -> String? { home.content.title(for: target) }

    // MARK: Diff

    /// `update_diff_content`. Returns true when the application revision advanced.
    @discardableResult
    public mutating func updateDiff(content: DiffContent, state: JSON) -> Bool {
        let existing = diffViews.first { $0.id == content.id }
        let selected = existing?.selected.flatMap { content.files.contains($0) ? $0 : nil }
            ?? content.selected.flatMap { content.files.contains($0) ? $0 : nil }
            ?? content.files.first
        let view = DiffView(id: content.id, root: content.root, files: content.files, selected: selected, full: existing?.full ?? false)
        if let index = diffViews.firstIndex(where: { $0.id == view.id }) { diffViews[index] = view } else { diffViews.append(view) }
        syncDiffs()
        if fingerprint() != serialized { advance(state); return true }
        return false
    }

    /// `prepare_diff_action` + `commit_diff_action`. Nil for a stale/unknown action, else whether the view changed.
    public mutating func apply(diffAction json: JSON, state: JSON) -> Bool? {
        guard let action = DiffAction(json: json), let index = diffViews.firstIndex(where: { $0.id == action.view }),
              let updated = action.applied(to: diffViews[index]) else { return nil }
        guard updated != diffViews[index] else { return false }
        diffViews[index] = updated
        syncDiffs()
        advance(state)
        return true
    }

    @discardableResult
    public mutating func removeDiffView(_ id: UInt64, state: JSON) -> Bool {
        guard let index = diffViews.firstIndex(where: { $0.id == id }) else { return false }
        diffViews.remove(at: index)
        syncDiffs()
        advance(state)
        return true
    }

    // MARK: Navigation

    /// `accepted_navigation`: apply only after the host performed the resource operation. False when rejected.
    @discardableResult
    public mutating func acceptedNavigation(_ tab: WorkbenchTab, resources: WorkbenchResources, state: JSON) -> Bool {
        let accepted: Bool = switch tab {
        case .file(let id): resources.activeFile == id && (resources.files?.contains(id) ?? false)
        case .diff(let id): resources.activeDiff == id && resources.diffs.contains(id)
        case .files: resources.files != nil
        case .newDiff: resources.activeDiff != nil
        case .closeFile(let id): !(resources.files?.contains(id) ?? false)
        case .closeDiff(let id): !resources.diffs.contains(id)
        case .conversation(let id): resources.activeSession == id
        case .closeConversation(let id): !resources.sessions.contains(id)
        default: true
        }
        guard accepted else { return false }
        switch tab {
        case .closeDiff: navigation.diffClosed(remaining: resources.diffs.count)
        case .agents:
            shell.apply(.openAgents)
            commitAgent(["type": "open"], state: state)
            navigation.activated(tab)
        default:
            switch tab {
            case .home, .session, .conversation, .newConversation, .files, .file, .diff, .newDiff: shell.apply(.closeAgents)
            default: break
            }
            navigation.activated(tab)
        }
        toolbar = ToolbarRuntime(state)
        advance(state)
        return true
    }

    // MARK: Refresh and revisions

    /// `refresh`: reconcile runtime updates without navigating. Returns true when the revision advanced.
    @discardableResult
    public mutating func refresh(_ state: JSON) -> Bool {
        toolbar = ToolbarRuntime(state)
        permissionsPending = seams.permissionsPending(state)
        agentState.reconcile(normalizedGroup(state["agent_group"]))
        let agents = agentState.view(state)
        if agents != agentsSerialized {
            agentsSerialized = agents
            agentsRevision &+= 1
        }
        let print = fingerprint()
        guard print != serialized else { return false }
        uiRevision &+= 1
        serialized = print
        return true
    }

    @discardableResult
    private mutating func syncHome() -> Bool {
        let projected = home.project()
        guard projected != homeSerialized else { return false }
        homeRevision &+= 1
        homeSerialized = projected
        return true
    }

    private mutating func syncDiffs() {
        if diffViews != diffSerialized {
            diffRevision &+= 1
            diffSerialized = diffViews
        }
    }

    private mutating func leaveAgents() {
        if navigation.mode == .Agents { navigation.activated(.home) }
    }

    private mutating func advance(_ state: JSON) {
        permissionsPending = seams.permissionsPending(state)
        uiRevision &+= 1
        serialized = fingerprint()
    }

    private func fingerprint() -> JSON {
        [toolbar.view(shell: shell, permissionsPending: permissionsPending, available: seams.composerAvailable()),
         navigation.json, shell.json, agentsSerialized, seams.externalFingerprint(), .uint(homeRevision), .uint(diffRevision)]
    }
}
