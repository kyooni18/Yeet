import Foundation
import GenericAI
import Testing
@testable import YeetCore
@testable import YeetService

private final class FlakyGoalProvider: Provider, @unchecked Sendable {
    private let lock = NSLock()
    private var modelCalls = 0
    private var failModel = true

    func stopFailing() {
        lock.lock()
        failModel = false
        lock.unlock()
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let isJudge = request.messages.first?.text.hasPrefix("You are Yeet's strict goal-success judge") == true
        if isJudge {
            return AsyncThrowingStream { continuation in
                let verdict = #"{"verdict":"success","evidence":["done"],"remaining":[]}"#
                continuation.yield(.done(ChatResponse(message: .assistant(verdict), finishReason: .stop)))
                continuation.finish()
            }
        }
        lock.lock()
        modelCalls += 1
        let shouldFail = failModel
        lock.unlock()
        if shouldFail {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: GenericAIError.provider("connection reset by peer"))
            }
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.done(ChatResponse(message: .assistant("worked"), finishReason: .stop)))
            continuation.finish()
        }
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

private func collect(_ stream: AsyncStream<RunUpdate>) async -> (RunOutcome?, [RunUpdate]) {
    var updates: [RunUpdate] = []
    for await update in stream {
        updates.append(update)
        if case .settled(let outcome) = update { return (outcome, updates) }
    }
    return (nil, updates)
}

private func settle(_ stream: AsyncStream<RunUpdate>) async -> RunOutcome? {
    await collect(stream).0
}

private func sawRetryingInTranscript(_ updates: [RunUpdate]) -> Bool {
    for update in updates {
        guard case .transcript(let entries) = update else { continue }
        for entry in entries {
            let kind = entry["kind"]
            if kind?["type"] == .string("activity"),
               kind?["activity"]?["phase"] == .string("retrying"),
               kind?["activity"]?["title"] == .string("API · retrying") {
                return true
            }
        }
    }
    return false
}

@Suite struct ModelRecoveryServiceTests {
    private func setup(provider: any Provider, retryLimit: Int, retryDelay: TimeInterval)
        async throws -> (root: URL, store: SessionStore, runner: SessionRunner)
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.defaultModel = "mock/m"
            $0.modelStreamRetryLimit = retryLimit
            $0.modelStreamRetryDelaySeconds = retryDelay
        }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        return (root, store, runner)
    }

    @Test func exhaustedGoalRunPausesAndResumesOnTheNextPrompt() async throws {
        let provider = FlakyGoalProvider()
        let (root, store, runner) = try await setup(provider: provider, retryLimit: 1, retryDelay: 0)
        defer { try? FileManager.default.removeItem(at: root) }
        let (updates1, cont1) = AsyncStream<RunUpdate>.makeStream()
        let id = try await runner.start("finish the job", goalMode: true) { cont1.yield($0) }
        let first = await settle(updates1)
        guard case .failed(let message)? = first?.status else {
            Issue.record("expected the first run to fail after retries")
            return
        }
        #expect(message.contains("connection reset"))
        let paused = try #require(await store.goalJob(id))
        #expect(paused.job.status == .paused)
        #expect(paused.job.reason?.contains("API recovery exhausted") == true)

        provider.stopFailing()
        let (updates2, cont2) = AsyncStream<RunUpdate>.makeStream()
        _ = try await runner.start("continue", in: id, goalMode: true) { cont2.yield($0) }
        let second = await settle(updates2)
        #expect(second?.status == .completed)
        let finished = try #require(await store.goalJob(id))
        #expect(finished.job.status == .succeeded)
        #expect(finished.epoch == 1)
        #expect(try await store.goalMode(id) == false)
    }

    @Test func turningGoalOffEndsRetryWaitAndKeepsGoalResumable() async throws {
        let provider = FlakyGoalProvider()
        let (root, store, runner) = try await setup(provider: provider, retryLimit: 5, retryDelay: 5)
        defer { try? FileManager.default.removeItem(at: root) }
        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let started = ContinuousClock.now
        let id = try await runner.start("finish the job", goalMode: true) { continuation.yield($0) }
        var recovering = false
        for _ in 0..<200 {
            if let job = await store.goalJob(id), job.job.status == .recovering {
                recovering = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(recovering)
        try await store.setGoalMode(id, enabled: false)
        let (outcome, seen) = await collect(updates)
        #expect(started.duration(to: .now) < .seconds(3))
        if case .failed? = outcome?.status {} else { Issue.record("expected a failed run after the wait ended") }
        let paused = try #require(await store.goalJob(id))
        #expect(paused.job.status == .paused)
        #expect(paused.job.reason?.contains("API recovery exhausted") == true)
        #expect(sawRetryingInTranscript(seen))
    }

    @Test func cancellingDuringRetryWaitSettlesQuickly() async throws {
        let provider = FlakyGoalProvider()
        let (root, store, runner) = try await setup(provider: provider, retryLimit: 5, retryDelay: 10)
        defer { try? FileManager.default.removeItem(at: root) }
        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let started = ContinuousClock.now
        let id = try await runner.start("do the work") { continuation.yield($0) }
        for _ in 0..<200 {
            let conversation = (try? await store.load(id))?.conversation ?? []
            if conversation.contains(where: { $0["kind"]?["activity"]?["phase"] == .string("retrying") }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        runner.cancel()
        let outcome = await settle(updates)
        #expect(started.duration(to: .now) < .seconds(3))
        #expect(outcome?.status == .cancelled)
    }
}
