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
        #expect(saved.title == "ping" && saved.conversation.count == 2)
        guard case .string(let reply)? = saved.conversation.last?["kind"]?["content"] else {
            Issue.record("the reply was not saved")
            return
        }
        #expect(reply == "pong")
    }
}
