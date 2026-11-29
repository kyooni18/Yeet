import Foundation
import GenericAI
import Testing
@testable import YeetGateway

struct ComposerProjectionTests {
    @Test func matchesRustFixtures() throws {
        let fixtures = try RustFixture.all("ui_composer")
        #expect(!fixtures.isEmpty)
        for fixture in fixtures {
            let expected = try #require(fixture.message["view"])
            var session = ComposerSession()
            let workspace = expected["context"]?["workspace"]?.string ?? ""
            session.configure(.remoteHost(workspace: workspace, state: fixture.state), state: fixture.state)
            // The editor is client state; seed it the way the client did.
            _ = session.apply(ComposerAction.updateEditor(EditorSnapshot(json: expected["editor"])).json, state: fixture.state)
            let difference = firstJSONDifference(session.view(fixture.state), expected)
            #expect(difference == nil, "\(difference ?? "")")
        }
    }

    private let environment = ComposerEnvironment(context: ComposerContext(workspace: "workspace", sessionID: "s"),
                                                  supportedDestinations: [.models])
    private func editor(_ text: String, revision: UInt64 = 1) -> EditorSnapshot {
        EditorSnapshot(context: environment.context, text: text, revision: revision)
    }

    @Test func submitRoutesPanelsAndPreservesNewerTyping() {
        let harness: JSON = [:]
        var session = ComposerSession()
        session.configure(environment, state: harness)
        session.commit(session.prepare(.updateEditor(editor("old draft")), state: harness), state: harness)
        let submitted = session.prepare(.submit(editor("old draft")), state: harness)
        #expect(submitted.effect.command == ["type": "submit", "text": "old draft"])
        session.commit(session.prepare(.updateEditor(editor("new typing", revision: 2)), state: harness), state: harness)
        let (view, effect) = session.commit(submitted, state: harness)
        #expect(view["editor"]?["text"] == "new typing")
        #expect(effect.acceptedEditor?.text == "old draft")
        #expect(session.prepare(.submit(editor("old draft")), state: harness).effect.command == JSON?.none)

        let panel = session.prepare(.submit(editor("/model", revision: 3)), state: harness).effect
        #expect(panel.destination == .models && panel.command == JSON?.none)
        let selected = session.prepare(.selectSuggestion(editor: editor("/mod", revision: 3), command: "/model"),
                                       state: harness).effect
        #expect(selected.destination == .models && selected.acceptedEditor?.text == "/mod")
        // Unsupported destinations insert the command (with a trailing space when it takes arguments).
        let replaced = session.prepare(.selectSuggestion(editor: editor("/rea", revision: 3), command: "/reasoning"),
                                       state: harness).effect
        #expect(replaced.replaceEditor?.text == "/reasoning ")
    }

    @Test func suggestionsFilterByPrefixAndIncludeExtensions() {
        let harness: JSON = ["extension_commands": [["extensionId": "x", "command": "/mock", "description": "Mock"]]]
        #expect(composerSuggestions("/mo", harness: harness).map(\.command) == ["/mock", "/model"])
        #expect(composerSuggestions("/mo del", harness: harness).isEmpty)
        #expect(extensionCommandInvocation("/MOCK a b", harness: harness)
            == ["type": "extension_command", "command": "MOCK", "args": ["a", "b"]])
    }

    @Test func readinessStreamingAndAttachmentGuards() {
        var harness: JSON = ["is_streaming": false]
        var state = ComposerState()
        var other = editor("send")
        other.context.workspace = "other"
        #expect(state.apply(.submit(other), env: environment, harness: harness).command == JSON?.none)
        var pending = editor("send")
        pending.attachments = [ComposerAttachment(id: "file", name: "file")]
        #expect(state.apply(.submit(pending), env: environment, harness: harness).command == JSON?.none)
        var edit = editor("")
        edit.mode = .editLast(hasAttachments: true)
        #expect(state.apply(.submit(edit), env: environment, harness: harness).command == ["type": "edit_last", "text": ""])
        harness["is_streaming"] = true
        #expect(state.apply(.submit(edit), env: environment, harness: harness).command == JSON?.none)
        #expect(state.apply(.interrupt, env: environment, harness: harness).command == ["type": "interrupt"])
        #expect(state.apply(.submit(editor("/model")), env: environment, harness: harness).destination == nil)
        var inspecting = environment
        inspecting.allowCommandsWhileStreaming = true
        #expect(state.apply(.submit(editor("/model")), env: inspecting, harness: harness).destination == .models)
    }

    @Test func permissionAndQuestionResponsesTargetCurrentRequest() {
        let harness: JSON = [
            "pending_shell_permission": ["id": "new", "kind": "shell", "command": "ls", "operation": "Inspect",
                                         "reason": "requested"],
            "pending_user_question": ["id": "q", "question": "Which?", "options": ["A", "B"], "allow_custom": false],
        ]
        var state = ComposerState()
        func respond(_ id: String) -> ComposerAction {
            .respondPermission(target: PermissionTarget(kind: .shell, id: id), allow: true, session: false)
        }
        #expect(state.apply(respond("old"), env: environment, harness: harness).command == JSON?.none)
        #expect(state.apply(respond("new"), env: environment, harness: harness).command
            == ["type": "resolve_permission", "request_id": "new", "granted": true, "session": false])
        let view = state.view(environment, harness: harness)
        #expect(view["permissions"]?[0]?["controls"]?[0]?["label"] == "Deny")
        #expect(view["editable"] == true)
        var capturing = environment
        capturing.freezeEditorForPermissions = true
        #expect(state.view(capturing, harness: harness)["editable"] == false)

        #expect(state.apply(.answerQuestion(id: "old", answer: "A"), env: environment, harness: harness).command == JSON?.none)
        #expect(state.apply(.answerQuestion(id: "q", answer: "free"), env: environment, harness: harness).command == JSON?.none)
        #expect(state.apply(.answerQuestion(id: "q", answer: " B "), env: environment, harness: harness).command
            == ["type": "answer_question", "request_id": "q", "answer": "B"])
        #expect(state.apply(.answerQuestion(id: "q", answer: nil), env: environment, harness: harness).command
            == ["type": "answer_question", "request_id": "q", "answer": nil])
    }
}
