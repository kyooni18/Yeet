import Foundation
import GenericAI
import Testing
@testable import YeetCore

/// Plays replies in order, repeating the last one, and keeps the requests it was sent. Compaction requests get a summary.
private actor Script {
    let replies: [ChatResponse]
    private(set) var requests: [ChatRequest] = []
    init(_ replies: [ChatResponse]) { self.replies = replies }

    func next(_ request: ChatRequest) -> ChatResponse {
        if request.messages.first?.text.hasPrefix("Compress") == true {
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

private actor Calls {
    private(set) var arguments: [JSON] = []
    func add(_ a: JSON) { arguments.append(a) }
}

private func reply(_ text: String, call: JSON? = nil, _ finish: FinishReason) -> ChatResponse {
    var parts: [Part] = text.isEmpty ? [] : [.text(text)]
    if let call { parts.append(.toolCall(ToolCall(id: "1", name: "edit", arguments: call))) }
    return ChatResponse(message: Message(.assistant, parts: parts), finishReason: finish)
}

@Suite struct CutOffReplyTests {
    private func harness(_ replies: [ChatResponse]) async -> (Harness, Script, Calls) {
        let h = Harness(settings: .init()), script = Script(replies), calls = Calls()
        await h.register(Playing(script: script), as: "mock")
        await h.setTools([Tool("edit") { (a: JSON) in await calls.add(a); return "edited" }])
        return (h, script, calls)
    }

    @Test(arguments: [FinishReason.other("pause_turn"), .other("model_context_window_exceeded"), .other("server_timeout"),
                      .contentFilter])
    func toolCallsOfACutReplyNeverRun(_ finish: FinishReason) async throws {
        let (h, _, calls) = await harness([reply("Editing", call: ["path": "a"], finish), reply("done", .stop)])
        let result = try? await h.complete("go", model: "mock/m").result
        #expect(await calls.arguments.isEmpty)
        // A call without a result makes providers refuse the next request.
        #expect(result?.messages.contains { !$0.toolCalls.isEmpty } != true)
    }

    /// A call cut before its first argument arrives as `{}`, and one written as text lacks its closing tag.
    @Test func lengthCutRunsOnlyCompleteCalls() async throws {
        let (h, _, calls) = await harness([reply("", call: [:], .length), reply("done", .stop)])
        #expect(try await h.complete("go", model: "mock/m").text == "done")
        #expect(await calls.arguments.isEmpty)

        let text = "<function=edit><parameter=path>a</parameter><parameter=content>half"
        let (h2, _, calls2) = await harness([reply(text, .length), reply("done", .stop)])
        #expect(try await h2.complete("go", model: "mock/m").text == "done")
        #expect(await calls2.arguments.isEmpty)

        let (h3, _, calls3) = await harness([reply("", call: ["path": "a"], .length), reply("done", .stop)])
        #expect(try await h3.complete("go", model: "mock/m").text == "done")
        #expect(await calls3.arguments == [["path": "a"]])
    }

    @Test func pausedTurnContinuesWithinALimit() async throws {
        let (h, script, _) = await harness([reply("one", .other("pause_turn")), reply("two", .stop)])
        let (text, r) = try await h.complete("go", model: "mock/m")
        #expect(text == "two" && r.turns == 2 && r.finishReason == .stop)
        #expect(await script.requests.last?.messages.contains { $0.text == "one" } == true)

        let (h2, script2, _) = await harness([reply("again", .other("pause_turn"))])
        let stuck = try await h2.complete("go", model: "mock/m").result
        let count = await script2.requests.count
        #expect(count > 1 && count < 10 && stuck.finishReason == .other("pause_turn"))
    }

    @Test func fullContextIsCompactedOnceThenFails() async throws {
        let history: [Message] = [.user("old"), .assistant(String(repeating: "x", count: 400)), .user("go")]
        let full = reply("half", .other("model_context_window_exceeded"))
        let (h, script, _) = await harness([full, reply("done", .stop)])
        await h.update { $0.keepRecentTokens = 10 }
        var final: Harness.Result?
        for try await e in await h.run(history, model: "mock/m") { if case .finished(let r) = e { final = r } }
        #expect(final?.messages.last?.text == "done")
        #expect(await script.requests.last?.messages.first?.text.hasPrefix(Compaction.header) == true)

        // Nothing to compact: the run fails instead of passing half an answer off as a whole one.
        let (h2, _, _) = await harness([full])
        await #expect(throws: Harness.HarnessError.self) { try await h2.complete("go", model: "mock/m") }
    }

    @Test func serverTimeoutIsRetriedOnceAndSkipsTheStopHook() async throws {
        let (h, _, _) = await harness([reply("", .other("server_timeout")), reply("done", .stop)])
        #expect(try await h.complete("go", model: "mock/m").text == "done")

        let (h2, script, _) = await harness([reply("half", .other("server_timeout"))])
        await h2.setHooks(try HookEngine.parse(Data(#"{"hooks":{"Stop":[{"command":"echo keep going"}]}}"#.utf8)))
        let r = try await h2.complete("go", model: "mock/m").result
        #expect(r.turns == 2 && r.finishReason == .other("server_timeout"))
        #expect(await !script.requests.contains { $0.messages.contains { $0.text.contains("keep going") } })
    }
}
