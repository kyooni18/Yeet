import Foundation
import GenericAI
import Testing
@testable import YeetCore
@testable import YeetService

/// Replies with how many media parts the request's last message carried.
private struct CountingMedia: Provider {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let count = request.messages.last?.parts.filter { if case .media = $0 { true } else { false } }.count ?? 0
        return AsyncThrowingStream { continuation in
            continuation.yield(.done(ChatResponse(message: .assistant("media:\(count)"), finishReason: .stop)))
            continuation.finish()
        }
    }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

@Suite struct ImageRunTests {
    /// Queued images go with the prompt they were sent with, and not with later turns.
    @Test func imagesGoWithTheirPromptOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = Harness(settings: .init())
        await harness.register(CountingMedia(), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        func run(_ prompt: String, in id: String?, images: [Media]) async throws -> String {
            let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
            let started = try await runner.start(prompt, in: id, images: images) { continuation.yield($0) }
            for await update in updates { if case .settled = update { break } }
            return started
        }
        let id = try await run("look", in: nil, images: [.png(Data([0x89, 0x50]))])
        _ = try await run("again", in: id, images: [])
        let replies = try await store.load(id).conversation.compactMap { entry -> String? in
            guard entry["kind"]?["type"] == .string("assistant"), case .string(let text)? = entry["kind"]?["content"] else { return nil }
            return text
        }
        #expect(replies == ["media:1", "media:0"])
    }

    /// `/cd` outside the workspace makes that directory a context root, and reset clears both.
    @Test func changingTheWorkingDirectoryAddsARoot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = Harness(settings: .init())
        await harness.register(CountingMedia(), as: "mock")
        await harness.update { $0.defaultModel = "mock/m" }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config", isDirectory: true))
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let id = try await runner.start("hi") { continuation.yield($0) }
        for await update in updates { if case .settled = update { break } }

        _ = try await runner.changeEnvironment(id, .workingDirectory("../other"))
        let changed = try await store.load(id)
        let resolved = other.resolvingSymlinksInPath().path
        #expect(changed.workingDirectory == resolved && changed.contextRoots == [resolved])
        await #expect(throws: EnvironmentError.self) { try await runner.changeEnvironment(id, .workingDirectory("missing")) }
        _ = try await runner.changeEnvironment(id, .reset)
        let reset = try await store.load(id)
        #expect(reset.workingDirectory == nil && reset.contextRoots.isEmpty)
    }
}
