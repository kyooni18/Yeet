import Foundation
import GenericAI
import Testing
@testable import YeetCore
@testable import YeetService

/// Works with a short reply, and judges as failure the first time and success after that.
private final class GoalScript: Provider, @unchecked Sendable {
    private let lock = NSLock()
    private var judged = 0

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let isJudge = request.messages.first?.text.hasPrefix("You are Yeet's strict goal-success judge") == true
        var text = "worked"
        if isJudge {
            lock.lock(); judged += 1; let n = judged; lock.unlock()
            text = n == 1 ? #"{"verdict":"failure","evidence":[],"remaining":["write tests"]}"#
                : #"{"verdict":"success","evidence":["tests pass"],"remaining":[]}"#
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.done(ChatResponse(message: .assistant(text), finishReason: .stop)))
            continuation.finish()
        }
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

@Suite struct GoalRunTests {
    /// A goal run continues past a rejected checkpoint, stops when the judge accepts, and turns Goal mode off.
    @Test func goalRunsUntilJudgeAccepts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = Harness(settings: .init())
        await harness.register(GoalScript(), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)

        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let id = try await runner.start("add tests", goalMode: true) { continuation.yield($0) }
        var outcome: RunOutcome?
        for await update in updates {
            if case .settled(let settled) = update { outcome = settled; break }
        }
        #expect(outcome?.status == .completed)
        let texts = try await store.load(id).conversation.compactMap { entry -> String? in
            guard case .string(let text)? = entry["kind"]?["content"] else { return nil }
            return text
        }
        #expect(texts == ["add tests", "worked", "Goal checkpoint 1: write tests", "worked", "Goal met: strict judge accepted: tests pass"])
        #expect(try await store.goalMode(id) == false)
        // The job is saved with the session; a later goal prompt to a finished job starts fresh.
        let saved = try #require(await store.goalJob(id))
        #expect(saved.epoch == 2)
        #expect(GoalRun.start(previous: saved, input: "next").epoch == 0)
    }
}
