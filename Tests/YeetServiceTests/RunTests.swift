import Foundation
import GenericAI
import Testing
@testable import YeetCore
@testable import YeetService

/// Answers every request with one assistant message and no tool calls.
struct Replying: Provider {
    let reply: String

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.done(ChatResponse(message: .assistant(reply), finishReason: .stop)))
            continuation.finish()
        }
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

/// Answers with the number of messages it was sent, so a test can tell how much history a request carried.
struct Counting: Provider {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.done(ChatResponse(message: .assistant("\(request.messages.count)"), finishReason: .stop)))
            continuation.finish()
        }
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

private struct UsingTool: Provider {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let finished = request.messages.last?.role == .tool
            let message: Message = finished ? .assistant("Done") : Message(.assistant, parts: [
                .text("Checking"), .toolCall(ToolCall(id: "call", name: "echo", arguments: ["text": "hello"])),
            ])
            continuation.yield(.done(ChatResponse(message: message, finishReason: finished ? .stop : .toolCalls,
                                                    usage: Usage(inputTokens: 100, outputTokens: 15, cachedInputTokens: 40, cacheWriteTokens: 5))))
            continuation.finish()
        }
    }
}

/// Streams "first " and stops at the token limit, then "second" and stops the way `finish` says.
private struct CutOff: Provider {
    let finish: FinishReason

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let continued = request.messages.contains { $0.role == .assistant }
            let text = continued ? "second" : "first "
            continuation.yield(.text(text))
            continuation.yield(.done(ChatResponse(message: .assistant(text), finishReason: continued ? finish : .length)))
            continuation.finish()
        }
    }
}

/// The text of one stored conversation entry.
private func storedText(_ entry: JSONValue) -> String? {
    guard case .string(let text)? = entry["kind"]?["content"] else { return nil }
    return text
}

/// Starts a run and waits for it to settle. Nil only when the updates end without a settlement.
private func settle(_ runner: SessionRunner, _ prompt: String, in sessionID: String? = nil) async throws -> RunOutcome? {
    let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
    _ = try await runner.start(prompt, in: sessionID) { continuation.yield($0) }
    for await update in updates {
        if case .settled(let outcome) = update { return outcome }
    }
    return nil
}

@Suite struct RunTests {
    /// One run holds the slot at a time, a cancel reaches the run that holds it, and releasing the slot frees it.
    @Test func oneRunAtATimeAndCancelReachesIt() {
        let runs = RunManager()
        guard let token = runs.admit("run-1") else {
            Issue.record("the first run was refused")
            return
        }
        #expect(runs.admit("run-2") == nil)
        runs.cancelActive()
        #expect(token.isCancelled)
        runs.release(token)
        #expect(!runs.isBusy)
    }

    /// A prompt becomes a saved session holding the user's message and the reply, and the caller hears the settlement.
    @Test func promptIsSavedWithItsReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let harness = Harness(settings: .init())
        await harness.register(Replying(reply: "pong"), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)

        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let id = try await runner.start("ping") { continuation.yield($0) }
        var outcome: RunOutcome?
        for await update in updates {
            if case .settled(let settled) = update {
                outcome = settled
                break
            }
        }
        let settled = try #require(outcome)
        #expect(settled.sessionID == id && settled.status == .completed)
        #expect(!runner.isBusy)

        let saved = try await store.load(id)
        // The user's turn, the reply, then the run's activity entry.
        #expect(saved.title == "ping" && saved.conversation.count == 3)
        #expect(saved.conversation.last?["kind"]?["activity"]?["phase"] == .string("done"))
        guard case .string(let reply)? = saved.conversation[1]["kind"]?["content"] else {
            Issue.record("the reply was not saved")
            return
        }
        #expect(reply == "pong")
        // The run record is written as running, then settled as completed, and the model turn reaches the event log.
        #expect(saved.runs.count == 1 && saved.runs[0]["status"] == .string("completed"))
        let events = try await store.readEvents(sessionId: id)
        #expect(events.contains { $0["type"] == .string("agent-model-turn") })
    }

    @Test func toolActivityStreamsAndSurvivesReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = Harness(settings: .init())
        await harness.register(UsingTool(), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        await harness.setTools([Tool("echo") { args in args["text"]?.string ?? "" }])
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let id = try await runner.start("Try it") { continuation.yield($0) }
        var calls: [JSONValue] = []
        var stream = AgentEvents(), events: [JSONValue] = []
        for await update in updates {
            if case .settled = update { break }
            if case .transcript(let entries) = update, let call = entries.last?["kind"]?["toolCall"] {
                calls.append(call)
                events += stream.read(entries)
            }
        }
        #expect(calls.map { $0["status"] } == [.string("running"), .string("completed")])
        let saved = try await store.load(id)
        let usage = saved.usageSnapshot()
        #expect(usage.input == 200 && usage.output == 30 && usage.cacheRead == 80 && usage.cacheWrite == 10)
        #expect(usage.context == Compaction.estimate(saved.messages))
        #expect(saved.conversation.compactMap(storedText) == ["Try it", "Checking", "Done"])
        #expect(saved.conversation.compactMap { $0["kind"]?["toolCall"] } == Array(calls.suffix(1)))
        #expect(calls.last?["result"] == .string("hello"))
        // `yeet agent --stream-json` reads the same snapshots and says each thing once.
        events += stream.read(saved.conversation)
        #expect(events.map { $0["type"] } == ["text", "tool_start", "tool_end", "text"].map { .string($0) })
        #expect(events[1]["arguments"]?["text"] == .string("hello") && events[2]["output"] == .string("hello"))
    }

    @Test func interruptWhileWaitingForPermissionKeepsTheSessionRunnable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = Harness(settings: .init())
        let broker = harness.permissions
        broker.isAnswerable = true
        await harness.register(UsingTool(), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        await harness.setTools([Tool("echo") { _ in
            let approved = await broker.request(kind: "test", target: "echo", operation: "echo", reason: "Approval test")
            #expect(!approved)
            return "Denied"
        }])
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let id = try await runner.start("Try it") { continuation.yield($0) }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            continuation.finish()
        }
        defer { watchdog.cancel() }
        // The request can be pending before the runner has recorded the call; a person only cancels what is on screen.
        for await update in updates {
            if case .transcript(let entries) = update, entries.contains(where: { $0["kind"]?["toolCall"] != nil }) { break }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while broker.pending == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = try #require(broker.pending)
        defer { broker.resolve(request.id, .deny) }

        runner.cancel()
        runner.cancel()
        var status: RunOutcome.Status?
        for await update in updates {
            if case .settled(let outcome) = update {
                status = outcome.status
                break
            }
        }
        #expect(status == .cancelled)
        #expect(broker.pending == nil)
        let saved = try await store.load(id)
        #expect(saved.conversation.compactMap(storedText) == ["Try it", "Checking"])
        #expect(saved.conversation.compactMap { $0["kind"]?["toolCall"]?["status"] } == [.string("cancelled")])
        let result = try #require(saved.messages.last?.toolResults.first)
        #expect(result.callID == "call" && result.isError)

        await harness.register(Replying(reply: "Follow-up"), as: "mock")
        #expect(try await settle(runner, "Continue", in: id)?.status == .completed)
    }

    /// A follow-up writes into the same session, and the model reads the earlier turns before the new prompt.
    @Test func followUpContinuesTheSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let harness = Harness(settings: .init())
        await harness.register(Counting(), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)

        let first = try #require(try await settle(runner, "one"))
        let second = try #require(try await settle(runner, "two", in: first.sessionID))
        #expect(second.sessionID == first.sessionID && second.status == .completed)

        let saved = try await store.load(first.sessionID)
        let turns = saved.conversation.filter { $0["kind"]?["type"] != .string("activity") }
        #expect(turns.count == 4)
        let firstCount = try #require(storedText(turns[1]).flatMap { Int($0) })
        let secondCount = try #require(storedText(turns[3]).flatMap { Int($0) })
        // The second request carries the first exchange: the user's turn and the reply, one more message each.
        #expect(secondCount == firstCount + 2)
    }

    /// The saved reply keeps the part before a continuation, and a reply that stays cut off says so.
    @Test func continuedReplyIsSavedWholeAndACutOneIsMarked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = Harness(settings: .init())
        await harness.register(CutOff(finish: .stop), as: "whole")
        await harness.register(CutOff(finish: .length), as: "cut")
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)

        await harness.update { $0.defaultModel = "whole/m" }
        let whole = try #require(try await settle(runner, "go"))
        #expect(try await store.load(whole.sessionID).conversation.compactMap(storedText) == ["go", "first second"])

        await harness.update { $0.defaultModel = "cut/m" }
        let cut = try #require(try await settle(runner, "go"))
        let texts = try await store.load(cut.sessionID).conversation.compactMap(storedText)
        #expect(texts.count == 3 && texts[1] == "first second" && texts.last?.contains("cut off") == true)
    }
}
