import Foundation
import GenericAI
import YeetCore

/// The UI projections of one client runtime (Rust `ApplicationSession` on a Remote host): the shell, conversation,
/// composer and settings sessions, and the cached Home and Diff views. Every UI change sends all seven `ui_*` messages,
/// in Rust's order.
struct ApplicationSession {
    var shell: ApplicationShell
    var conversation: ConversationSession
    var composer: ComposerSession
    var settings: SettingsSession
    let workspace: URL

    init(state: JSON, workspace: URL) {
        self.workspace = workspace
        shell = ApplicationShell(state: state)
        conversation = ConversationSession(state)
        composer = ComposerSession(state: state)
        composer.configure(.remoteHost(workspace: workspace.path, state: state), state: state)
        settings = SettingsSession(state: state)
        settings.configure(.remoteHost, state: state)
        installSeams()
        shell.refresh(state)
        refreshHome(state)
    }

    /// Points the shell's seams at the current composer, conversation and settings views.
    private mutating func installSeams() {
        let fingerprint: JSON = [
            "conversation": .uint(conversation.revision),
            "composer": composer.currentView,
            "settings": settings.currentView,
        ]
        let composerView = composer.currentView
        shell.seams.externalFingerprint = { fingerprint }
        shell.seams.permissionsPending = { _ in !(composerView["permissions"]?.array?.isEmpty ?? true) }
    }

    /// Reconciles every projection with `state`. True when any view changed.
    mutating func refresh(_ state: JSON) -> Bool {
        // The composer's context follows the current session (Rust reconfigures the composer host on every update), or a
        // submit after the first message, which creates the session, carries a stale context and is dropped.
        var changed = composer.configure(.remoteHost(workspace: workspace.path, state: state), state: state) != nil
        changed = conversation.refresh(state) != nil || changed
        changed = composer.refresh(state) != nil || changed
        changed = settings.refresh(state) != nil || changed
        installSeams()
        changed = shell.refresh(state) || changed
        return changed
    }

    /// Re-reads the workspace's git state into the Home view.
    @discardableResult
    mutating func refreshHome(_ state: JSON) -> Bool {
        let git = YeetCore.GitSnapshot.load(workspace: workspace)
        let snapshot = GitSnapshot(
            workspace: git.workspace, root: git.root, branch: git.branch,
            changes: git.changes.map {
                GitChange(path: $0.path, previousPath: $0.previousPath, status: $0.status,
                          stats: $0.stats.map { (added: $0.added, removed: $0.removed) })
            },
            message: git.message)
        return shell.updateHome(state: state, git: snapshot)
    }

    /// The seven `ui_*` messages. `effects` holds the effect of the one projection an action changed.
    func messages(_ state: JSON, requestID: String?, effects: [String: JSON] = [:]) -> [JSON] {
        let version = JSON.int(RemoteProtocol.version)
        let request = JSON.optional(requestID)
        func message(_ type: String, _ body: JSON, effect: Bool) -> JSON {
            var message = body
            message["type"] = .string(type)
            message["version"] = version
            message["request_id"] = request
            if effect { message["effect"] = effects[type] ?? .null }
            return message
        }
        let projection = conversation.projection
        return [
            message("ui_state", shell.uiState(state), effect: false),
            message("ui_agents", shell.uiAgents, effect: true),
            message("ui_conversation", ["conversation_revision": .uint(projection.conversationRevision), "view": projection.view],
                    effect: true),
            message("ui_composer", ["composer_revision": .uint(composer.revision), "view": composer.currentView], effect: true),
            message("ui_settings", ["settings_revision": .uint(settings.revision), "view": settings.currentView], effect: true),
            message("ui_home", shell.uiHome, effect: false),
            message("ui_diff", shell.uiDiff, effect: false),
        ]
    }

    /// The result of one UI action: the FrontendCommands to run, the effects to report, and a direct answer
    /// (`ui_home_effect`) when the action has one.
    struct Outcome {
        var commands: [JSON] = []
        var effects: [String: JSON] = [:]
        var reply: JSON?
        var workspaceSwitch: JSON?
    }

    /// Applies a `ui_*_action` message. Nil when its type is not a UI action.
    mutating func apply(_ type: String, _ message: JSON, state: JSON) throws -> Outcome? {
        let action = message["action"] ?? .null
        var outcome = Outcome()
        switch type {
        case "ui_action":
            guard shell.apply(shellAction: action, state: state) else { throw CommandError("Unknown UI action") }
        case "ui_toolbar_action":
            let result = shell.apply(toolbarAction: action, state: state)
            outcome.commands = result.commands
            outcome.workspaceSwitch = result.workspaceSwitch
        case "ui_composer_action":
            let result = composer.apply(action, state: state)
            outcome.commands = result.commands
            outcome.effects["ui_composer"] = result.effect ?? .null
        case "ui_settings_action":
            let result = settings.apply(action, state: state)
            outcome.commands = result.commands
            outcome.effects["ui_settings"] = result.effect ?? .null
        case "ui_conversation_action":
            guard let result = conversation.apply(action, state: state) else { throw CommandError("Unknown conversation action") }
            if result.effect.regenerateLast { outcome.commands.append(["type": "regenerate_last"]) }
            outcome.effects["ui_conversation"] = result.effect.uiJSON
        case "ui_diff_action":
            guard shell.apply(diffAction: action, state: state) != nil else { throw CommandError("The diff view is stale") }
        case "ui_home_action":
            let result = shell.apply(homeAction: action, state: state)
            if let command = result.command { outcome.commands.append(command) }
            outcome.reply = ["type": "ui_home_effect", "version": .int(RemoteProtocol.version),
                             "request_id": .optional(message["request_id"]?.string), "open": result.open ?? .null]
        case "ui_agents_action":
            if let effect = shell.apply(agentAction: action, state: state) { outcome.effects["ui_agents"] = effect }
        default:
            return nil
        }
        installSeams()
        shell.refresh(state)
        return outcome
    }
}
