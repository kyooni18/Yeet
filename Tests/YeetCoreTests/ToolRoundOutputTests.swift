import Foundation
import GenericAI
import Testing
@testable import YeetCore

private struct ToolRoundProbe: Provider {
    var reply: @Sendable (ChatRequest) -> Message

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { stream in
            let message = reply(request)
            stream.yield(.done(ChatResponse(message: message, finishReason: message.toolCalls.isEmpty ? .stop : .toolCalls)))
            stream.finish()
        }
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

struct ToolRoundOutputTests {
    @Test func roundIsBoundedWithOrderedResultsAndPersistentLocators() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root)
        let fullOutput = String(repeating: "한국어", count: 3000) + " tail"
        let calls = [ToolCall(id: "slow", name: "slow"), ToolCall(id: "error", name: "fail"),
                     ToolCall(id: "small", name: "small")]
        let harness = Harness()
        await harness.useDocumentTools(Workspace(root: root))
        await harness.setToolGate { $0.name == "fail" ? .deny(fullOutput) : .allow }
        await harness.register(ToolRoundProbe { request in
            let results = request.messages.flatMap(\.toolResults)
            if results.isEmpty { return Message(.assistant, parts: calls.map(Part.toolCall)) }
            #expect(results.map(\.callID) == calls.map(\.id))
            #expect(results.map(\.isError) == [false, true, false])
            #expect(results.reduce(0) { $0 + $1.text.utf8.count } <= 12 * 1024)
            #expect(results.last?.text == "small unmodified result")
            return .assistant("done")
        }, as: "mock")
        let tools = [
            Tool("slow") { (_: JSON) in
                try await Task.sleep(for: .milliseconds(20))
                return fullOutput
            },
            Tool("small") { (_: JSON) in "small unmodified result" },
        ]
        var saved: [Message] = []
        var events: [ToolResult] = []
        let stream = await harness.run([.user("go")], model: "mock/m", tools: tools, artifacts: try store.artifacts(for: "session"))
        for try await event in stream {
            if case .finished(let run) = event { saved = run.messages }
            if case .toolResult(let result) = event { events.append(result) }
        }
        #expect(events.first { $0.callID == "slow" }?.text == fullOutput)
        let bounded = saved.flatMap(\.toolResults)
        try #require(bounded.count == calls.count)
        for result in bounded.prefix(2) {
            let words = result.text.split(separator: " ").map { $0.trimmingCharacters(in: .punctuationCharacters) }
            let id = try #require(words.first { UUID(uuidString: $0) != nil })
            let reopened = try store.artifacts(for: "session")
            let page = try reopened.readPage(id, start: 1, end: 1, offset: 9000, limit: 40)
            #expect(JSON(parsing: page)?["content"]?.string == " tail")
            #expect(try reopened.info(id)["source"] as? String == result.name)
            #expect(throws: ArgumentError.self) {
                try store.artifacts(for: "other-session").info(id)
            }
        }
    }

    @Test func unusuallyWideRoundKeepsOneLocatorWithinTheAggregateLimit() throws {
        let store = ArtifactStore()
        let results = (0..<300).map { index in
            ToolResult(callID: "call-\(index)", name: "tool", String(repeating: "가", count: 64), isError: index == 299)
        }
        let bounded = ToolRoundOutput.bound(results, store: store)
        #expect(bounded.map(\.callID) == results.map(\.callID))
        #expect(bounded.map(\.isError) == results.map(\.isError))
        #expect(bounded.reduce(0) { $0 + $1.text.utf8.count } <= 12 * 1024)
        let marker = try #require(bounded.first?.text.split(separator: " ").first { UUID(uuidString: String($0)) != nil })
        let last = try store.readPage(String(marker), start: 300, end: 300, offset: 0, limit: 512)
        #expect(JSON(parsing: last)?["content"]?.string == results.last?.text)
        #expect(JSON(parsing: last)?["isError"]?.bool == true)
    }
}
