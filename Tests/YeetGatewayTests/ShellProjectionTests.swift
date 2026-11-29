import Foundation
import GenericAI
import Testing
@testable import YeetGateway

/// Strips time-dependent `age` labels (Rust computed them against its wall clock at capture time).
private func withoutAges(_ json: JSON) -> JSON {
    switch json {
    case .object(var object):
        if object["age"] != nil, object["target"] != nil { object["age"] = "" }
        return .object(object.mapValues(withoutAges))
    case .array(let array): return .array(array.map(withoutAges))
    default: return json
    }
}

@Suite struct ShellProjectionFixtureTests {
    @Test func uiStateMatchesRust() throws {
        let fixtures = try RustFixture.all("ui_state")
        #expect(!fixtures.isEmpty)
        for fixture in fixtures {
            let app = ApplicationShell(state: fixture.state, shell: ShellState(json: fixture.message["state"]!))
            let body = app.uiState(fixture.state)
            for key in ["toolbar", "application", "state", "view"] {
                let difference = firstJSONDifference(body[key]!, fixture.message[key]!)
                #expect(difference == nil, "ui_state.\(key): \(difference ?? "")")
            }
        }
    }

    @Test func homeMatchesRust() throws {
        let fixtures = try RustFixture.all("ui_home")
        #expect(!fixtures.isEmpty)
        for fixture in fixtures {
            let workspace = fixture.state["known_workspaces"]?.array?.first { $0["is_current"]?.bool == true }?["path"]?.string ?? ""
            // The capture ran outside a Git repository; GitSnapshot is host-collected input.
            let git = GitSnapshot(workspace: workspace, root: workspace,
                                  message: "fatal: not a git repository (or any of the parent directories): .git")
            var app = ApplicationShell(state: fixture.state)
            app.updateHome(state: fixture.state, git: git)
            let difference = firstJSONDifference(withoutAges(app.homeView), withoutAges(fixture.message["view"]!))
            #expect(difference == nil, "ui_home.view: \(difference ?? "")")
        }
    }

    @Test func diffAndAgentsMatchRust() throws {
        for fixture in try RustFixture.all("ui_diff") {
            let app = ApplicationShell(state: fixture.state)
            #expect(firstJSONDifference(app.diffViewsJSON(), fixture.message["views"]!) == nil)
        }
        let agents = try RustFixture.all("ui_agents")
        #expect(!agents.isEmpty)
        for fixture in agents {
            let app = ApplicationShell(state: fixture.state)
            let difference = firstJSONDifference(app.agentsView, fixture.message["view"]!)
            #expect(difference == nil, "ui_agents.view: \(difference ?? "")")
        }
    }
}

@Suite struct ShellBehaviorTests {
    /// shell.rs: compact_panels_restore_after_sheets_and_dismiss_in_existing_order
    @Test func compactPanelsRestoreAfterSheetsAndDismissInOrder() {
        var state = ShellState()
        state.apply(.openNavigation); state.apply(.openAgents); state.apply(.openSettings); state.apply(.openModels)
        #expect(state.placement("navigation") == "hidden")
        for surface in [ShellSurface.models, .settings, .agents, .navigation] {
            let dismissed = state.apply(.dismiss)
            #expect(dismissed == surface)
        }
        let none = state.apply(.dismiss)
        #expect(none == nil)
        state.apply(.openNavigation); state.apply(.openModels); state.apply(.closeModels)
        #expect(state.placement("navigation") == "overlay")
        state.apply(.toggleInspector)
        #expect(state.placement("navigation") == "hidden")
        #expect(state.placement("inspector") == "overlay")
    }

    /// shell.rs: layout_initialization_and_transitions_preserve_panel_intent
    @Test func layoutInitializationAndTransitions() {
        var state = ShellState()
        state.apply(.setLayout(.expanded)); state.apply(.toggleInspector); state.apply(.openModels)
        #expect(state.placement("navigation") == "docked" && state.placement("inspector") == "docked")
        state.apply(.setLayout(.compact))
        #expect(!state.navigation && !state.inspector && state.models)
        state.apply(.openNavigation); state.apply(.setLayout(.compact))
        #expect(state.navigation, "same layout reports preserve navigation on reconnect")
        state.apply(.closeNavigation); state.apply(.setLayout(.expanded))
        #expect(!state.navigation)
    }

    /// toolbar.rs: ordered_controls_validate_live_choices_and_delegate_composer_commands (+ sandbox/workspace guards)
    @Test func toolbarValidatesChoicesAndCommitsOnlyAfterDelivery() {
        var state: JSON = ["active_model": "openai/gpt-5.6-sol", "is_streaming": true,
                           "sandbox_settings": ["preset": "balanced", "auto_approve": false],
                           "known_workspaces": [
                               ["id": "current-id", "path": "/work/current", "display_name": "Current", "is_current": true],
                               ["id": "target-id", "path": "/work/target", "display_name": "Target", "is_current": false],
                           ]]
        var app = ApplicationShell(state: state)
        #expect(app.prepare(toolbarAction: .activate("interrupt"), state: state).command == ["type": "interrupt"])
        #expect(app.prepare(toolbarAction: .choose(id: "reasoning", value: "bogus"), state: state).command == nil)
        #expect(app.prepare(toolbarAction: .choose(id: "reasoning", value: "max"), state: state).command
            == ["type": "select_reasoning", "level": "max"])
        #expect(app.prepare(toolbarAction: .choose(id: "goal", value: "infinite"), state: state).command
            == ["type": "set_autonomy_mode", "mode": "infinite"])
        #expect(app.prepare(toolbarAction: .choose(id: "sandbox_preset", value: "custom"), state: state).command == nil)
        #expect(app.prepare(toolbarAction: .choose(id: "sandbox_preset", value: "safe"), state: state).command
            == ["type": "update_sandbox", "action": ["type": "apply_preset", "preset": "safe"]])

        let before = app.uiRevision
        let prepared = app.prepare(toolbarAction: .activate("models"), state: state)
        #expect(!app.shell.models && app.uiRevision == before, "preparing does not mutate UI before delivery")
        let destination = app.commit(toolbar: prepared, state: state)
        #expect(destination == "models")
        #expect(app.shell.models && app.uiRevision > before)

        let switched = app.apply(toolbarAction: ["type": "choose_workspace", "value": ["id": "target-id", "source_workspace": "/work/current"]], state: state)
        #expect(switched.workspaceSwitch == ["id": "target-id", "path": "/work/target", "source_workspace": "/work/current"])
        for (id, source) in [("missing", "/work/current"), ("target-id", "/work/old"), ("current-id", "/work/current")] {
            #expect(app.prepare(toolbarAction: .chooseWorkspace(id: id, sourceWorkspace: source), state: state).workspaceSwitch == nil)
        }

        state["is_streaming"] = false
        state["sandbox_working"] = true
        #expect(app.prepare(toolbarAction: .activate("interrupt"), state: state).command == nil)
        #expect(app.prepare(toolbarAction: .choose(id: "sandbox_preset", value: "safe"), state: state).command == nil)
    }

    /// application_session.rs: shell dismiss shares agent intent; home/diff revisions advance only on change.
    @Test func revisionsAndAgentSheetFollowRust() {
        let state: JSON = ["agent_group": ["groupId": "g", "status": "idle"]]
        var app = ApplicationShell(state: state)
        app.apply(shellAction: ["type": "open_agents"], state: state)
        #expect(app.shell.agents && app.agentState.open)
        app.apply(shellAction: ["type": "open_models"], state: state)
        app.apply(shellAction: ["type": "dismiss"], state: state)
        #expect(app.agentState.open, "dismissing Models must preserve Agents")
        app.apply(shellAction: ["type": "dismiss"], state: state)
        #expect(!app.shell.agents && !app.agentState.open)
        let refreshed = app.refresh(state)
        #expect(!refreshed)

        let git = GitSnapshot(workspace: "/workspace/yeet", branch: "main")
        let sessions: JSON = ["saved_sessions": [["id": "s1", "title": "First session", "updated_at": "", "model": "m", "message_count": 1]]]
        let installed = app.updateHome(state: sessions, git: git)
        #expect(installed)
        #expect(app.homeRevision == 1)
        #expect(app.homeView["summary"] == "yeet  ·  main  ·  working tree clean")
        #expect(app.homeView["selected"] == ResourceTargets.session("s1"))
        let unchanged = app.updateHome(state: sessions, git: git)
        #expect(!unchanged)
        let stale = app.apply(homeAction: ["type": "open", "value": ResourceTargets.session("gone")], state: state)
        #expect(stale.open == nil)

        let content = DiffContent(id: 1, root: "/w", files: ["/w/a", "/w/b"], selected: "/w/a")
        let first = app.updateDiff(content: content, state: state), second = app.updateDiff(content: content, state: state)
        #expect(first && !second)
        let missing = app.apply(diffAction: ["type": "select_file", "value": ["view": 1, "target": "/w/missing"]], state: state)
        let selected = app.apply(diffAction: ["type": "select_file", "value": ["view": 1, "target": "/w/b"]], state: state)
        #expect(missing == nil && selected == true)
        #expect(app.diffViews[0].selected == "/w/b" && app.diffRevision == 2)
    }
}
