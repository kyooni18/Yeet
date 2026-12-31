//! `claude-code/<model>`: a run is handed to the `claude` CLI, which keeps its own agent loop, tools, compaction, MCP
//! servers and CLAUDE.md. Yeet shows the events, answers Claude Code's permission requests and questions through its own
//! dialogs, and resumes the same Claude Code session on the next turn. See docs/claude-code-backend/PLAN.md.
import Foundation
import GenericAI

public enum ClaudeCode {
    public static let providerID = "claude-code"
    /// The model aliases `claude --model` accepts. A full model id works too.
    public static let modelAliases = ["fable", "opus", "sonnet", "haiku"]

    public static var isInstalled: Bool { HostCommand.find("claude") != nil }

    /// `claude-code/sonnet` → `sonnet`; nil for a model of another provider.
    public static func model(from id: String) -> String? {
        guard id.hasPrefix(providerID + "/") else { return nil }
        let name = String(id.dropFirst(providerID.count + 1))
        return name.isEmpty ? nil : name
    }

    /// The child's environment. A Yeet started from inside Claude Code must not look like a nested session.
    static func environment() -> [String: String] {
        ProcessInfo.processInfo.environment.filter { $0.key != "CLAUDECODE" && !$0.key.hasPrefix("CLAUDE_CODE_SSE") }
    }

    /// User, project and local settings all load, as they do for `claude` itself. `YEET_CLAUDE_SETTING_SOURCES` narrows them
    /// (for example `project,local` leaves out personal hooks and plugins).
    static func settingSources() -> [String] {
        ProcessInfo.processInfo.environment["YEET_CLAUDE_SETTING_SOURCES"].map { ["--setting-sources", $0] } ?? []
    }
}

// MARK: - Process

/// A running `claude` process: its stdout as lines, a locked stdin, and the tail of its stderr.
final class ClaudeCodeProcess: @unchecked Sendable {
    let lines: AsyncStream<String>
    private let process: Process
    private let stdin = Pipe()
    private let lock = NSLock()
    private var errorTail = Data()
    private var closed = false
    private let errorDone = DispatchSemaphore(value: 0)

    init(executable: String = "claude", arguments: [String], workingDirectory: URL?) throws {
        process = HostCommand.process(executable, arguments)
        process.environment = ClaudeCode.environment()
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let (stream, continuation) = AsyncStream<String>.makeStream()
        lines = stream
        try process.run()
        // Blocking reads on their own threads: they stream on every platform and keep both pipes drained.
        let output = stdout.fileHandleForReading
        Thread.detachNewThread {
            var buffer = Data()
            while case let chunk = output.availableData, !chunk.isEmpty {
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 0x0A) {
                    continuation.yield(String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...end)
                }
            }
            if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
            continuation.finish()
        }
        let errors = stderr.fileHandleForReading
        Thread.detachNewThread { [self] in
            while case let chunk = errors.availableData, !chunk.isEmpty {
                lock.lock()
                errorTail = Data((errorTail + chunk).suffix(2_000))
                lock.unlock()
            }
            errorDone.signal()
        }
    }

    func send(_ message: JSON) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        try? stdin.fileHandleForWriting.write(contentsOf: Data((message.jsonString + "\n").utf8))
    }

    func closeInput() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? stdin.fileHandleForWriting.close()
    }

    func terminate() {
        closeInput()
        if process.isRunning { process.terminate() }
    }

    /// Lets the process exit on its own after its input closed, and ends it if it has not within ten seconds.
    func reap() {
        closeInput()
        let process = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if process.isRunning { process.terminate() } }
    }

    /// Why the process ended without a result.
    func failure() -> String {
        process.waitUntilExit()
        _ = errorDone.wait(timeout: .now() + 2)
        lock.lock(); defer { lock.unlock() }
        let text = String(decoding: errorTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return "claude exited with status \(process.terminationStatus)" + (text.isEmpty ? "" : ": \(text)")
    }
}

// MARK: - Session link

/// The Claude Code session a Yeet session continues, saved beside the session's artifacts.
struct ClaudeCodeLink: Codable, Equatable {
    var sessionID: String
    var cwd: String
    /// The user messages Claude Code has seen, counted and the last one hashed, to tell a continuation from a history that
    /// changed under it (another model answered, the conversation was compacted or rewound).
    var userCount: Int
    var lastUserHash: String

    static func hash(_ message: Message) -> String {
        Hashing.sha256(Data(message.text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The messages not yet in the Claude Code session, or nil when it cannot be continued with `history`.
    func unsent(_ history: [Message]) -> [Message]? {
        let users = history.indices.filter { history[$0].role == .user }
        guard userCount > 0, users.count > userCount, Self.hash(history[users[userCount - 1]]) == lastUserHash else { return nil }
        let first = users[userCount]
        // An assistant reply after a new prompt came from somewhere else.
        guard !history[first...].contains(where: { $0.role == .assistant }) else { return nil }
        return history[first...].filter { $0.role == .user }
    }

    static func load(_ url: URL) -> ClaudeCodeLink? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ClaudeCodeLink.self, from: $0) }
    }

    func save(_ url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? PrivateFiles.prepareDirectory(url.deletingLastPathComponent())
        try? data.write(to: url, options: .atomic)
        try? PrivateFiles.setMode(url, 0o600)
    }
}

// MARK: - Run

/// One agent run through Claude Code.
struct ClaudeCodeRun: Sendable {
    var history: [Message]
    var model: String
    var system: String?
    var effort: String?
    var workingDirectory: URL
    var contextRoots: [URL]
    var policy: SandboxPolicy
    var permissions: PermissionBroker
    var questions: UserQuestionBroker
    /// Where the session link is kept; nil for a run without a saved session.
    var linkFile: URL?
    var executable = "claude"

    /// The arguments of an agent run. Permission requests come back over stdout because of `--permission-prompt-tool stdio`.
    func arguments(resume: String?) -> [String] {
        var args = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-mode", "default", "--permission-prompt-tool", "stdio",
                    "--model", model]
        args += ClaudeCode.settingSources()
        if let effort { args += ["--effort", effort] }
        if let resume { args += ["--resume", resume] }
        if let system, !system.isEmpty { args += ["--append-system-prompt", system] }
        for root in contextRoots where root.path != workingDirectory.path { args += ["--add-dir", root.path] }
        if policy.mode == .sandboxed, !policy.allowedCommands.isEmpty {
            args += ["--allowedTools"] + policy.allowedCommands.map { "Bash(\($0.joined(separator: " ")):*)" }.sorted()
        }
        if !questions.isAnswerable { args += ["--disallowedTools", "AskUserQuestion"] }
        return args
    }

    func execute(_ yield: @escaping @Sendable (Harness.Event) -> Void) async throws -> Harness.Result {
        let link = linkFile.flatMap(ClaudeCodeLink.load)
        if let link, link.cwd == workingDirectory.path, let unsent = link.unsent(history) {
            do {
                return try await attempt(resume: link.sessionID, send: unsent, yield)
            } catch let error as ClaudeCodeError where error.sessionMissing {
                // Deleted, or made on another machine: start over from Yeet's transcript.
                yield(.reasoning("The Claude Code session was not found, so a new one starts from this transcript.\n"))
            }
        }
        return try await attempt(resume: nil, send: opening(), yield)
    }

    /// The first turn of a new Claude Code session: the prompt, preceded by the conversation so far when there is one.
    func opening() -> [Message] {
        var start = history.endIndex
        while start > history.startIndex, history[start - 1].role == .user { start -= 1 }
        let prompts = Array(history[start...])
        guard start > history.startIndex else { return prompts }
        let earlier = "This conversation started outside Claude Code. The earlier turns, for context:\n\n"
            + Compaction.transcript(Array(history[..<start])) + "\n\nThe new message follows."
        return [.user(earlier)] + prompts
    }

    /// One stream-json user message holding the text and images of `messages`.
    static func userLine(_ messages: [Message]) -> JSON {
        var blocks: [JSON] = []
        for part in messages.flatMap(\.parts) {
            switch part {
            case .text(let text) where !text.isEmpty:
                blocks.append(.object(["type": "text", "text": .string(text)]))
            case .media(let media):
                if case .data(let data) = media.source, media.mimeType.hasPrefix("image/") {
                    blocks.append(.object(["type": "image", "source": .object([
                        "type": "base64", "media_type": .string(media.mimeType), "data": .string(data.base64EncodedString()),
                    ])]))
                }
            default: continue
            }
        }
        return .object(["type": "user", "message": .object(["role": "user", "content": .array(blocks)])])
    }

    private func attempt(resume: String?, send: [Message],
                         _ yield: @escaping @Sendable (Harness.Event) -> Void) async throws -> Harness.Result {
        let process = try ClaudeCodeProcess(executable: executable, arguments: arguments(resume: resume),
                                            workingDirectory: workingDirectory)
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                process.send(.object(["type": "control_request", "request_id": "yeet-init",
                                      "request": .object(["subtype": "initialize"])]))
                process.send(Self.userLine(send))
                var mapper = ClaudeCodeEventMapper()
                var linked = false
                for await line in process.lines {
                    try Task.checkCancellation()
                    if let request = JSON(parsing: line), request["type"]?.string == "control_request" {
                        // The call a request is about has been announced to no one yet; show it before asking.
                        for event in mapper.flush() { yield(event) }
                        group.addTask { await answer(request, to: process) }
                        continue
                    }
                    let events: [Harness.Event]
                    do { events = try mapper.map(line: line) } catch {
                        process.terminate()
                        throw error
                    }
                    if !linked, let linkFile, let id = mapper.sessionID, mapper.model != nil {
                        linked = true
                        let users = history.filter { $0.role == .user }
                        ClaudeCodeLink(sessionID: id, cwd: workingDirectory.path, userCount: users.count,
                                       lastUserHash: users.last.map(ClaudeCodeLink.hash) ?? "").save(linkFile)
                    }
                    for event in events {
                        if case .finished(var result) = event {
                            result.messages = history + result.messages
                            process.reap()
                            return result
                        }
                        yield(event)
                    }
                }
                try Task.checkCancellation()
                let reason = process.failure()
                throw ClaudeCodeError(reason, sessionMissing: reason.contains("No conversation found"))
            }
        } onCancel: {
            process.terminate()
        }
    }

    // MARK: Permissions and questions

    private func answer(_ envelope: JSON, to process: ClaudeCodeProcess) async {
        guard let id = envelope["request_id"]?.string, let request = envelope["request"] else { return }
        guard request["subtype"]?.string == "can_use_tool", let tool = request["tool_name"]?.string else {
            process.send(.object(["type": "control_response", "response": .object([
                "subtype": "error", "request_id": .string(id), "error": "Yeet does not handle this request",
            ])]))
            return
        }
        let input = request["input"] ?? .object([:])
        let response: JSON
        if tool == "AskUserQuestion" {
            response = await ask(input)
        } else {
            response = await decide(tool, input, callID: request["tool_use_id"]?.string)
        }
        process.send(.object(["type": "control_response", "response": .object([
            "subtype": "success", "request_id": .string(id), "response": response,
        ])]))
    }

    static func allow(_ input: JSON) -> JSON { .object(["behavior": "allow", "updatedInput": input]) }
    static func deny(_ message: String) -> JSON { .object(["behavior": "deny", "message": .string(message)]) }

    private func decide(_ tool: String, _ input: JSON, callID: String?) async -> JSON {
        // As for Yeet's own tools, an unlimited or auto-approving project runs without asking.
        if policy.mode == .unlimited || policy.autoApprove { return Self.allow(input) }
        let request = Self.permission(tool, input)
        let allowed = await PermissionBroker.$toolCallID.withValue(callID) {
            await permissions.request(kind: request.kind, target: request.target, operation: request.operation,
                                      reason: "Claude Code wants to use \(tool).")
        }
        if allowed { return Self.allow(input) }
        return Self.deny(permissions.isAnswerable
            ? "The user declined this action."
            : "Nobody can approve actions in this run. `yeet sandbox auto-approve on` allows them.")
    }

    /// What a request is about, and what an "allow for this session" answer covers. A simple command is covered by its
    /// first two words; one that chains, substitutes or redirects is covered only as written.
    static func permission(_ tool: String, _ input: JSON) -> (kind: String, target: String, operation: String) {
        if tool == "Bash", let command = input["command"]?.string {
            let compound = command.contains { ";&|<>`$()\n\\".contains($0) }
            let scope = compound ? command : command.split(separator: " ").prefix(2).joined(separator: " ")
            return ("shell", command, "Claude Code: \(scope)")
        }
        if let path = input["file_path"]?.string ?? input["notebook_path"]?.string ?? input["path"]?.string {
            return ("file", path, "Claude Code \(tool)")
        }
        return ("shell", input["url"]?.string ?? input.jsonString, "Claude Code \(tool)")
    }

    private func ask(_ input: JSON) async -> JSON {
        var answers: [String: JSON] = [:]
        for item in input["questions"]?.array ?? [] {
            guard let text = item["question"]?.string else { continue }
            let options = (item["options"]?.array ?? []).compactMap { $0["label"]?.string }
            guard let answer = await questions.ask(UserQuestion(id: UUID().uuidString, question: text, options: options,
                                                                allowCustom: true)) else {
                return Self.deny("The user dismissed the question.")
            }
            answers[text] = .string(answer)
        }
        guard case .object(var updated) = input else { return Self.deny("Yeet could not read the question.") }
        updated["answers"] = .object(answers)
        return Self.allow(.object(updated))
    }
}

// MARK: - Text-only calls

/// Claude Code as a plain model, for the harness's own side calls (summaries, the Goal judge): no tools, no settings, no
/// saved session.
struct ClaudeCodeProvider: Provider {
    func models() async throws -> [ModelInfo] { ClaudeCode.modelAliases.map { ModelInfo(id: $0) } }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let system = request.messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
                    let rest = request.messages.filter { $0.role != .system }
                    let prompt = rest.count == 1 ? rest : [.user(Compaction.transcript(rest))]
                    var arguments = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose",
                                     "--model", request.model, "--tools", "", "--setting-sources", "",
                                     "--strict-mcp-config", "--no-session-persistence"]
                    if !system.isEmpty { arguments += ["--system-prompt", system] }
                    let process = try ClaudeCodeProcess(arguments: arguments, workingDirectory: FileManager.default.temporaryDirectory)
                    try await withTaskCancellationHandler {
                        process.send(ClaudeCodeRun.userLine(prompt))
                        var mapper = ClaudeCodeEventMapper()
                        var text = ""
                        for await line in process.lines {
                            for event in try mapper.map(line: line) {
                                switch event {
                                case .text(let chunk):
                                    text += chunk
                                    continuation.yield(.text(chunk))
                                case .finished(let result):
                                    process.reap()
                                    continuation.yield(.done(ChatResponse(message: .assistant(text), finishReason: result.finishReason,
                                                                          usage: result.usage, model: mapper.model)))
                                    continuation.finish()
                                    return
                                default: break
                                }
                            }
                        }
                        try Task.checkCancellation()
                        throw ClaudeCodeError(process.failure())
                    } onCancel: {
                        process.terminate()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
