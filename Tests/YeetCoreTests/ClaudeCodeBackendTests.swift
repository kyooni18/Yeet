import Foundation
import GenericAI
import Testing
@testable import YeetCore

#if !os(Windows)
/// Runs `ClaudeCodeRun` against a shell script that speaks the parts of the `claude -p` protocol Yeet uses.
@Suite struct ClaudeCodeBackendTests {
    /// The script records its arguments and every stdin line, asks to run `command` (or a question), and replies with
    /// what it was told.
    private func fake(_ request: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-cc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        cd "\(dir.path)"
        echo "$@" >> args
        case "$*" in *"--resume gone"*)
          echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: gone"]}'
          exit 1;;
        esac
        read init; read user; echo "$user" >> input
        echo '{"type":"system","subtype":"init","session_id":"cc-1","model":"m"}'
        echo '{"type":"assistant","session_id":"cc-1","message":{"id":"a","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"touch x"}}]}}'
        echo '{"type":"control_request","request_id":"r1","request":\(request)}'
        read answer; echo "$answer" >> answers
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"ran"}]}}'
        echo '{"type":"assistant","message":{"id":"b","content":[{"type":"text","text":"done"}]}}'
        echo '{"type":"result","subtype":"success","stop_reason":"end_turn","usage":{"input_tokens":3,"output_tokens":2}}'
        """
        let file = dir.appendingPathComponent("claude")
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private let bash = #"{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"t","input":{"command":"touch x"}}"#

    private func run(_ script: URL, _ history: [Message], permissions: PermissionBroker = PermissionBroker(),
                     questions: UserQuestionBroker = UserQuestionBroker()) -> ClaudeCodeRun {
        let dir = script.deletingLastPathComponent()
        return ClaudeCodeRun(history: history, model: "haiku", workingDirectory: dir, contextRoots: [], policy: SandboxPolicy(),
                             permissions: permissions, questions: questions,
                             linkFile: dir.appendingPathComponent("link.json"), executable: script.path)
    }

    private func read(_ script: URL, _ name: String) -> String {
        (try? String(contentsOf: script.deletingLastPathComponent().appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    @Test func approvalRequestReachesTheBrokerAfterTheCallIsShown() async throws {
        let script = try fake(bash)
        let permissions = PermissionBroker()
        permissions.isAnswerable = true
        let seen = Events()
        permissions.setChangeHandler {
            guard let pending = permissions.pending else { return }
            seen.add("asked \(pending.target) \(pending.callID ?? "-")")
            permissions.resolve(pending.id, .once)
        }
        let result = try await run(script, [.user("go")], permissions: permissions).execute { event in
            if case .toolCall(let call) = event { seen.add("call \(call.name)") }
        }
        #expect(seen.all == ["call Bash", "asked touch x t"])
        #expect(read(script, "answers").contains(#""behavior":"allow""#))
        #expect(result.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(result.messages.last?.text == "done")
    }

    @Test func approvalIsRefusedWhenNobodyCanAnswer() async throws {
        let script = try fake(bash)
        _ = try await run(script, [.user("go")]).execute { _ in }
        #expect(read(script, "answers").contains(#""behavior":"deny""#))
        #expect(read(script, "args").contains("--disallowedTools AskUserQuestion"))
    }

    @Test func questionsAreAnsweredThroughTheQuestionBroker() async throws {
        let script = try fake(#"{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which?","options":[{"label":"A"},{"label":"B"}]}]}}"#)
        let questions = UserQuestionBroker()
        questions.isAnswerable = true
        questions.setChangeHandler { if let q = questions.pending { questions.resolve(q.id, q.options[1]) } }
        _ = try await run(script, [.user("go")], questions: questions).execute { _ in }
        #expect(read(script, "answers").contains(#""answers":{"Which?":"B"}"#))
    }

    @Test func nextTurnResumesAndSendsOnlyTheNewPrompt() async throws {
        let script = try fake(bash)
        let first = try await run(script, [.user("first prompt")]).execute { _ in }
        _ = try await run(script, first.messages + [.user("second prompt")]).execute { _ in }
        let args = read(script, "args").split(separator: "\n")
        #expect(!args[0].contains("--resume") && args[1].contains("--resume cc-1"))
        let input = read(script, "input").split(separator: "\n")
        #expect(input[1].contains("second prompt") && !input[1].contains("first prompt"))
    }

    @Test func historyFromAnotherModelStartsANewSessionWithATranscript() async throws {
        let script = try fake(bash)
        let first = try await run(script, [.user("first prompt")]).execute { _ in }
        let elsewhere = first.messages + [.user("asked another model"), .assistant("its answer"), .user("back")]
        _ = try await run(script, elsewhere).execute { _ in }
        #expect(!read(script, "args").contains("--resume"))
        let input = read(script, "input").split(separator: "\n")
        #expect(input[1].contains("its answer") && input[1].contains("back"))
    }

    @Test func missingSessionStartsOver() async throws {
        let script = try fake(bash)
        let dir = script.deletingLastPathComponent()
        ClaudeCodeLink(sessionID: "gone", cwd: dir.path, userCount: 1, lastUserHash: ClaudeCodeLink.hash(.user("first")))
            .save(dir.appendingPathComponent("link.json"))
        let result = try await run(script, [.user("first"), .assistant("reply"), .user("second")]).execute { _ in }
        #expect(result.messages.last?.text == "done")
        #expect(read(script, "input").contains("reply"))
    }

    @Test func sessionGrantsDoNotCoverChainedCommands() {
        func operation(_ command: String) -> String {
            ClaudeCodeRun.permission("Bash", .object(["command": .string(command)])).operation
        }
        #expect(operation("git status -s") == operation("git status"))
        #expect(operation("git status && rm -rf build") != operation("git status"))
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }
}
#endif
