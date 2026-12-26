import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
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

/// Answers Anthropic requests with a paused turn first and a finished one after that.
private final class PausingAnthropic: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var bodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var sent = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { sent.append(contentsOf: buffer[..<n]) }
        }
        Self.bodies.append(sent)
        let (text, reason) = Self.bodies.count == 1 ? ("Searching", "pause_turn") : ("Found it", "end_turn")
        let events = [
            #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"m","content":[],"stop_reason":null,"usage":{"input_tokens":5,"output_tokens":1}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)","stop_sequence":null},"usage":{"output_tokens":3}}"#,
            #"{"type":"message_stop"}"#,
        ]
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                   headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(events.map { "data: \($0)\n\n" }.joined().utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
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

    /// From Anthropic's wire format to the end of the run: GenericAI has to pass the pause on for the turn to continue.
    @Test func anthropicPauseContinuesTheTurn() async throws {
        PausingAnthropic.bodies = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PausingAnthropic.self]
        let h = Harness(settings: .init())
        await h.register(HTTPProvider(name: "mock", baseURL: URL(string: "https://anthropic.invalid/v1")!, format: .anthropic(),
                                      auth: .header("x-api-key", "test"), session: URLSession(configuration: config)), as: "mock")
        let (text, r) = try await h.complete("go", model: "mock/m")
        #expect(text == "Found it" && r.turns == 2 && r.finishReason == .stop)
        #expect(PausingAnthropic.bodies.count == 2)
        #expect(PausingAnthropic.bodies.last.map { String(decoding: $0, as: UTF8.self).contains("Searching") } == true)
    }

    @Test func fullContextIsCompactedOnceThenFails() async throws {
        let history: [Message] = [.user("old"), .assistant(String(repeating: "x", count: 400)), .user("go")]
        let full = reply("half", .other("model_context_window_exceeded"))
        let (h, script, _) = await harness([full, reply("done", .stop)])
        await h.update { $0.keepRecentTokens = 10 }
        var final: Harness.Result?
        for try await e in await h.run(history, model: "mock/m") { if case .finished(let r) = e { final = r } }
        #expect(final?.messages.last?.text == "done")
        let firstHistoryMessage = await script.requests.last?.messages.first { $0.role != .system }
        #expect(firstHistoryMessage?.text.hasPrefix(Compaction.header) == true)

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
