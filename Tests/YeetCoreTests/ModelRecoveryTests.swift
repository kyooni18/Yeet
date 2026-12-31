import Testing
import Foundation
import GenericAI
@testable import YeetCore

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class ScriptedStreamProvider: Provider, @unchecked Sendable {
    typealias Handler = @Sendable (_ attempt: Int, _ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error>
    private let lock = NSLock()
    private var attempts = 0
    private var stored: [ChatRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    var requests: [ChatRequest] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.lock()
        attempts += 1
        let attempt = attempts
        stored.append(request)
        lock.unlock()
        return handler(attempt, request)
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

private func events(_ list: [StreamEvent], error: Error? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
    AsyncThrowingStream { continuation in
        for event in list { continuation.yield(event) }
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }
}

private func reply(_ text: String, _ finish: FinishReason = .stop) -> StreamEvent {
    .done(ChatResponse(message: .assistant(text), finishReason: finish))
}

@Suite struct ModelRecoveryTests {
    @Test func partialReplyIsDiscardedAndRetriedWithoutDuplication() async throws {
        let provider = ScriptedStreamProvider { attempt, _ in
            if attempt == 1 {
                return events([.text("부분")], error: GenericAIError.provider("stream ended unexpectedly"))
            }
            return events([.text("완성"), reply("완성")])
        }
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.modelStreamRetryDelaySeconds = 0
            $0.modelStreamRetryLimit = 3
        }
        var timeline: [String] = []
        var result: Harness.Result?
        for try await event in await harness.run("go", model: "mock/m") {
            switch event {
            case .text(let text): timeline.append("text:\(text)")
            case .discardText: timeline.append("discard")
            case .retrying(let attempt, let limit, _, let error):
                timeline.append("retry:\(attempt)/\(limit):\(error)")
            case .finished(let finished): result = finished
            default: break
            }
        }
        #expect(timeline == ["text:부분", "discard", "retry:1/3:Provider error: stream ended unexpectedly", "text:완성"])
        #expect(provider.calls == 2)
        #expect(result?.messages.filter { $0.role == .assistant }.map(\.text) == ["완성"])
        #expect(result?.messages.contains { $0.text.contains("부분") } == false)
    }

    @Test func idleStreamTimesOutAndRetriesWithoutWaitingForever() async throws {
        let provider = ScriptedStreamProvider { attempt, _ in
            if attempt == 1 {
                return AsyncThrowingStream { continuation in
                    continuation.yield(.text("부분"))
                    let producer = Task {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        continuation.yield(.text("뒤"))
                        continuation.yield(reply("부분뒤"))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in producer.cancel() }
                }
            }
            return events([.text("완성"), reply("완성")])
        }
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.modelStreamIdleTimeoutSeconds = 0.15
            $0.modelStreamRetryDelaySeconds = 0
            $0.modelStreamRetryLimit = 2
        }
        let started = ContinuousClock.now
        var discarded = false
        var retryError: String?
        var result: Harness.Result?
        for try await event in await harness.run("go", model: "mock/m") {
            switch event {
            case .discardText: discarded = true
            case .retrying(_, _, _, let error): retryError = error
            case .finished(let finished): result = finished
            default: break
            }
        }
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(discarded)
        #expect(retryError == "model stream timed out: no provider data for 0.15s")
        #expect(result?.messages.filter { $0.role == .assistant }.map(\.text) == ["완성"])
        #expect(provider.calls == 2)
        #expect(ModelStreamTimeoutError(seconds: 300).description == "model stream timed out: no provider data for 300s")
    }

    @Test func toolEvidenceSurvivesStreamFailureWithoutRerunningTools() async throws {
        let executions = LockedCounter()
        let provider = ScriptedStreamProvider { attempt, _ in
            if attempt == 1 {
                let call = ToolCall(id: "t1", name: "echo", arguments: ["x": "once"])
                return events([.done(ChatResponse(message: Message(.assistant, parts: [.toolCall(call)]),
                                                  finishReason: .toolCalls))])
            }
            if attempt == 2 {
                return events([.text("다시")], error: GenericAIError.provider("connection reset by peer"))
            }
            return events([.text("완성"), reply("완성")])
        }
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.modelStreamRetryDelaySeconds = 0
            $0.modelStreamRetryLimit = 2
        }
        await harness.setTools([Tool("echo", "echo", parameters: .object(["x": .string()])) { _ in
            executions.increment()
            return "ok"
        }])
        var result: Harness.Result?
        for try await event in await harness.run("go", model: "mock/m", tools: []) {
            if case .finished(let finished) = event { result = finished }
        }
        #expect(executions.value == 1)
        #expect(provider.calls == 3)
        let retried = provider.requests[2]
        #expect(retried.messages.contains { $0.toolResults.contains { $0.text == "ok" } })
        #expect(!retried.messages.contains { $0.text.contains("다시") })
        #expect(result?.messages.filter { $0.role == .assistant }.map(\.text) == ["", "완성"])
        #expect(result?.messages.filter { $0.role == .tool }.count == 1)
    }

    @Test func permanentErrorsSurfaceWithoutRetry() async throws {
        let provider = ScriptedStreamProvider { _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: GenericAIError.http(status: 401, body: "invalid api key"))
            }
        }
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.modelStreamRetryDelaySeconds = 0
            $0.modelStreamRetryLimit = 3
        }
        var retried = false
        do {
            for try await event in await harness.run("go", model: "mock/m") {
                if case .retrying = event { retried = true }
            }
            Issue.record("expected the permanent error to be thrown")
        } catch {
            #expect(String(describing: error) == "HTTP 401: invalid api key")
        }
        #expect(provider.calls == 1)
        #expect(!retried)
    }

    @Test func retriesStopAtTheLimit() async throws {
        let provider = ScriptedStreamProvider { _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: GenericAIError.provider("service unavailable"))
            }
        }
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.modelStreamRetryDelaySeconds = 0
            $0.modelStreamRetryLimit = 2
        }
        var retries: [Int] = []
        do {
            for try await event in await harness.run("go", model: "mock/m") {
                if case .retrying(let attempt, let limit, _, _) = event {
                    retries.append(attempt)
                    #expect(limit == 2)
                }
            }
            Issue.record("expected the retry limit to end the run")
        } catch {
            #expect(String(describing: error) == "Provider error: service unavailable")
        }
        #expect(provider.calls == 3)
        #expect(retries == [1, 2])
    }

    @Test func retryWaitStopsWhenCancelled() async throws {
        let provider = ScriptedStreamProvider { _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: GenericAIError.provider("connection reset"))
            }
        }
        let harness = Harness(settings: .init())
        await harness.register(provider, as: "mock")
        await harness.update {
            $0.modelStreamRetryDelaySeconds = 10
            $0.modelStreamRetryLimit = 5
        }
        let started = ContinuousClock.now
        let task = Task {
            do {
                for try await _ in await harness.run("go", model: "mock/m") {}
                return Task.isCancelled
            } catch {
                return Task.isCancelled || error is CancellationError
            }
        }
        while provider.calls < 1 { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        let cancelled = await task.value
        #expect(cancelled)
        #expect(started.duration(to: .now) < .seconds(2))
    }

    @Test func recoveryClassificationMatchesTheRustRules() {
        #expect(ModelRecovery.isRetryable(GenericAIError.http(status: 503, body: "busy")))
        #expect(ModelRecovery.isRetryable(GenericAIError.http(status: 429, body: "slow down")))
        #expect(!ModelRecovery.isRetryable(GenericAIError.http(status: 400, body: "bad request")))
        #expect(ModelRecovery.isRetryable(GenericAIError.provider("overloaded")))
        #expect(!ModelRecovery.isRetryable(GenericAIError.provider("invalid api key")))
        #expect(!ModelRecovery.isRetryable(GenericAIError.missingAPIKey("openai")))
        #expect(ModelRecovery.isRetryable(GenericAIError.noResponse))
        #expect(ModelRecovery.isRetryable(ModelStreamTimeoutError(seconds: 300)))
        #expect(!ModelRecovery.isRetryable(CancellationError()))
        #expect(!ModelRecovery.isRetryable(Harness.HarnessError.emptyResponse))
        #expect(ModelRecovery.isRetryable(message: "gateway timeout"))
        #expect(ModelRecovery.isRetryable(message: "status 599"))
        #expect(!ModelRecovery.isRetryable(message: "HTTP 600: nope"))
        #expect(!ModelRecovery.isRetryable(message: "request id 1503"))
        #expect(!ModelRecovery.isRetryable(message: "authentication failed with timeout"))
        #expect(!ModelRecovery.isRetryable(message: "insufficient_quota"))
        #expect(ModelRecovery.isRetryable(message: "rate limit reached"))
    }

    @Test func recoveryWaitStopsOnGateAndCancel() async throws {
        let started = ContinuousClock.now
        let allowed = try await ModelRecovery.wait(delay: 10, gate: { false })
        #expect(!allowed)
        #expect(started.duration(to: .now) < .seconds(1))

        let task = Task { try await ModelRecovery.wait(delay: 10) }
        try await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        let result = try? await task.value
        #expect(result == nil)
    }
}
