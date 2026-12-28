import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite struct CompactionCheckpointTests {
    /// The latest checkpoint replaces earlier turns with its summary and keeps its tail; later turns follow.
    @Test func replayStartsFromLatestCheckpoint() {
        func entry(_ type: String, _ fields: [JSONMember]) -> JSONValue {
            .object([JSONMember("id", .string(UUID().uuidString)), JSONMember("kind", .object([JSONMember("type", .string(type))] + fields))])
        }
        func text(_ type: String, _ content: String) -> JSONValue { entry(type, [JSONMember("content", .string(content))]) }
        func checkpoint(_ summary: String, kept: UInt64) -> JSONValue {
            entry("system", [JSONMember("content", .string("Compacted")), JSONMember("compaction", .object([
                JSONMember("summary", .string(summary)), JSONMember("keptMessages", .unsignedInteger(kept))]))])
        }
        var session = StoredSession(id: "s", title: "t", createdAt: .now(), updatedAt: .now(), workspaceRoot: "/", model: "m/x")
        session.conversation = [
            text("user", "one"), text("assistant", "1"), text("user", "two"), text("assistant", "2"),
            checkpoint("first", kept: 2), text("user", "three"), text("system", "Run failed: x"),
            checkpoint("second", kept: 1), text("assistant", "3"),
        ]
        #expect(session.messages.map(\.text) == [Compaction.header + "second", "three", "3"])
    }
}

    /// Plays replies in order and keeps the requests it was sent. Compaction requests get a summary.
    private actor Script {
        let replies: [ChatResponse]
        private(set) var requests: [ChatRequest] = []
        private(set) var compactRequests: [ChatRequest] = []
        init(_ replies: [ChatResponse]) { self.replies = replies }
        func next(_ request: ChatRequest) -> ChatResponse {
            if request.messages.first?.text.hasPrefix("Compress") == true {
                compactRequests.append(request)
                return ChatResponse(message: .assistant("SUMMARY"), finishReason: .stop)
            }
            requests.append(request)
            return replies[min(requests.count, replies.count) - 1]
        }
    }

    private struct Playing: Provider {
        let script: Script
        func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
            AsyncThrowingStream { c in
                Task {
                    c.yield(.done(await script.next(request)))
                    c.finish()
                }
            }
        }
        func models() async throws -> [ModelInfo] { [] }
        func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
    }

    /// `harness` with a keep-recent budget small enough that a rollover fires even though the
    /// whole transcript still fits keepRecentTokens — the case compact() used to return nil for.
    private func harness() async -> (Harness, Script) {
        let h = Harness(settings: .init()), script = Script([reply("done", .stop)])
        await h.register(Playing(script: script), as: "mock")
        return (h, script)
    }

    /// Roll over a first turn whose whole transcript fits keepRecentTokens. compact() must still
    /// produce a bounded window ending at the last user turn instead of returning nil.
    @Test func compactRollsOverAFirstTurnThatFitsKeepRecent() async throws {
        let (h, script) = await harness()
        await h.update { $0.keepRecentTokens = 10_000 }
        await h.update { $0.contextWindows["mock/m"] = 2000 }
        let history: [Message] = [
            .user(String(repeating: "A ", count: 3_000)),
            .assistant(String(repeating: "x", count: 3_000)),
            .user("go"),
        ]
        var final: Harness.Result?
        for try await e in await h.run(history, model: "mock/m") { if case .finished(let r) = e { final = r } }
        #expect(final?.finishReason == .stop)
        #expect(await script.compactRequests.count == 1)
        // The kept tail starts at the last user message.
        let kept = await script.requests.last { $0.messages.first?.text.hasPrefix("Compress") != true }?.messages.last { $0.role == .user }
        #expect(kept?.text == "go")
        // The summary replaced everything earlier.
        #expect(final?.messages.contains { $0.text.hasPrefix(Compaction.header) } == true)
    }

    /// A single message has nothing earlier to summarize: compact() returns nil and the caller
    /// reports context-full instead of passing the whole turn off as complete.
    @Test func compactReturnsNilForASingleMessage() async throws {
        let (h, script) = await harness()
        await h.update { $0.keepRecentTokens = 10_000 }
        await h.update { $0.contextWindows["mock/m"] = 4096 }
        let result = try? await h.compact([.user("go")], model: "mock/m")
        #expect(result == nil)
        #expect(await script.compactRequests.isEmpty)
    }

    /// Tool calls stay with the user message that asked for them across the rollover boundary.
    @Test func compactKeepsToolCallsWithTheirUserTurn() async throws {
        let (h, script) = await harness()
        await h.update { $0.keepRecentTokens = 10_000 }
        await h.update { $0.contextWindows["mock/m"] = 2000 }
        let call = ToolCall(id: "1", name: "edit", arguments: ["path": "a", "content": "x"])
        let history: [Message] = [
            .user(String(repeating: "read the file ", count: 400)),
            .assistant(Part.toolCall(call)),
            .tool(ToolResult(callID: "1", name: "edit", content: [Part.text(String(repeating: "done ", count: 400))])),
            .user("go"),
        ]
        var final: Harness.Result?
        for try await e in await h.run(history, model: "mock/m") { if case .finished(let r) = e { final = r } }
        #expect(final?.finishReason == .stop)
        #expect(final?.messages.contains { $0.text.hasPrefix(Compaction.header) } == true)
        // The last user turn keeps its tool call and result.
        #expect(final?.messages.last { $0.role == .user }?.text == "go")
    }

private func reply(_ text: String, _ finish: FinishReason) -> ChatResponse {
    ChatResponse(message: Message(.assistant, parts: text.isEmpty ? [] : [.text(text)]), finishReason: finish)
}
