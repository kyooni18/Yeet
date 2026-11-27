import Testing
import Foundation
import GenericAI
@testable import YeetCore

/// Scripted provider: first turn calls `echo`, second answers.
struct Scripted: Provider {
    func stream(_ r: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { c in
            let sawResult = r.messages.contains { !$0.toolResults.isEmpty }
            let msg: Message = sawResult ? .assistant("done") : Message(.assistant, parts: [.toolCall(ToolCall(id: "1", name: "echo", arguments: ["x": "hi"]))])
            c.yield(.done(ChatResponse(message: msg, finishReason: sawResult ? .stop : .toolCalls)))
            c.finish()
        }
    }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

@Suite struct HarnessTests {
    @Test func toolLoopAndGate() async throws {
        let h = Harness(settings: .init())
        h.register(Scripted(), as: "mock")
        h.tools = [Tool("echo", "echo", parameters: .object(["x": .string()])) { (a: JSON) in a["x"]?.string ?? "" }]
        let (text, r) = try await h.complete("go", model: "mock/m")
        #expect(text == "done" && r.turns == 2 && !r.hitTurnLimit)
        h.toolGate = { _ in .deny("no") }
        let (_, r2) = try await h.complete("go", model: "mock/m")
        #expect(r2.messages.contains { $0.toolResults.contains { $0.isError } })
    }

    @Test func settingsDirectoryAndKeys() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try #"{"version":1,"defaultModel":"x/y","maxTurns":3,"providers":{"local":{"baseUrl":"http://localhost:1/v1"}}}"#.write(to: d.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try #"{"version":1,"providers":{"gemini":{"type":"api-key","value":"file-key"}}}"#.write(to: d.appendingPathComponent("credentials.json"), atomically: true, encoding: .utf8)
        let h = Harness(settingsDirectory: d, apiKeys: ["gemini": "hand-key"])
        #expect(h.settings.defaultModel == "x/y" && h.settings.maxTurns == 3)
        _ = try h.resolve("local/m")            // custom provider from file, no key required
        _ = try h.resolve("gemini/g")           // hand key wins over file key
        #expect(throws: Harness.HarnessError.self) { try h.resolve("nope/m") }
    }
}

@Suite struct LiveTests {
    /// Opt-in: `YEETCORE_LIVE=1 swift test` uses keys in ~/.yeet (one tiny call).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YEETCORE_LIVE"] != nil))
    func liveToolLoop() async throws {
        let h = Harness(settings: .init(), settingsDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".yeet"))
        h.update { $0.maxTokens = 200 }
        h.tools = [Tool("get_weather", "Get weather", parameters: .object(["city": .string()])) { (_: JSON) in "sunny" }]
        let (text, r) = try await h.complete("Call get_weather for Paris, then reply in 3 words.", model: "claude-api/claude-haiku-5-5", system: "Be terse.")
        print("LIVE turns=\(r.turns) text=\(text) usage=\(r.usage)")
        #expect(r.turns >= 2)
    }
}
