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

/// Writes a tool call as plain text until the reissue note arrives, then answers.
struct MarkupThenAnswer: Provider {
    func stream(_ r: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { c in
            let reissued = r.messages.contains { $0.text.contains("plain text") }
            let text = reissued ? "done" : "<invoke_tool name=\"echo\"><parameter name=\"x\">hi</parameter></invoke_tool>"
            c.yield(.done(ChatResponse(message: .assistant(text), finishReason: .stop)))
            c.finish()
        }
    }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

/// Answers "first" until a Stop hook note arrives, then answers "done".
struct NoteThenAnswer: Provider {
    func stream(_ r: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { c in
            let noted = r.messages.contains { $0.text.contains("keep going") }
            c.yield(.done(ChatResponse(message: .assistant(noted ? "done" : "first"), finishReason: .stop)))
            c.finish()
        }
    }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

/// Sends a call whose arguments are not a JSON object until the reissue note arrives, then answers.
struct MalformedThenAnswer: Provider {
    func stream(_ r: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { c in
            let reissued = r.messages.contains { $0.text.contains("malformed") }
            let msg: Message = reissued ? .assistant("done")
                : Message(.assistant, parts: [.toolCall(ToolCall(id: "1", name: "echo", arguments: .string("{\"x\":")))])
            c.yield(.done(ChatResponse(message: msg, finishReason: reissued ? .stop : .toolCalls)))
            c.finish()
        }
    }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

private actor InstructionProbe: Provider {
    private(set) var requests: [ChatRequest] = []

    nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { stream in
            Task {
                await record(request)
                stream.yield(.done(ChatResponse(message: .assistant("done"), finishReason: .stop)))
                stream.finish()
            }
        }
    }

    private func record(_ request: ChatRequest) { requests.append(request) }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

@Suite struct HarnessTests {
    @Test func agentInstructionsAreStableRequestOnlyAndReloadOnNextTurn() async throws {
        let fs = FileManager.default
        let workspace = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = workspace.appendingPathComponent("config")
        let cwd = workspace.appendingPathComponent("subfolder")
        try fs.createDirectory(at: config, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: workspace) }
        try fs.createDirectory(at: cwd, withIntermediateDirectories: true)
        try #"{"systemPrompt":"Configured marker."}"#.write(to: config.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try "Global marker.".write(to: config.appendingPathComponent("AGENT.md"), atomically: true, encoding: .utf8)
        try "  Project marker. 한국어  \n".write(to: workspace.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "Fallback marker.".write(to: workspace.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        try String(repeating: "oversized ", count: 7000).write(to: workspace.appendingPathComponent("YEET.md"), atomically: true, encoding: .utf8)

        let h = Harness(settingsDirectory: config)
        let probe = InstructionProbe()
        await h.register(probe, as: "mock")
        await h.update { $0.workspaceRoot = workspace }
        await h.setSessionEnvironment(workingDirectory: cwd.path, contextRoots: [config.path])
        let first = try await h.complete("first", model: "mock/m")
        #expect(first.result.messages.map(\.role) == [.user, .assistant])
        let replay = [.system("Old system marker.")] + first.result.messages + [.user("second")]
        for try await _ in await h.run(replay, model: "mock/m") {}

        let requests = await probe.requests
        let system = try #require(requests.first?.messages.first)
        #expect(system.role == .system)
        for marker in ["You are Yeet's agent.", "Global marker.", "Project marker. 한국어", "Configured marker.",
                       "Workspace: \(workspace.path)", "session cwd: \(Workspace.canonical(cwd).path)",
                       "context roots: \(Workspace.canonical(config).path)", "OS:", "Date:"] {
            #expect(system.text.components(separatedBy: marker).count == 2)
        }
        #expect(!system.text.contains("Fallback marker."))
        #expect(!system.text.contains("oversized"))
        #expect(requests.last?.messages.filter { $0.role == .system }.map { Array($0.text.utf8) } == [Array(system.text.utf8)])

        try fs.removeItem(at: workspace.appendingPathComponent("AGENTS.md"))
        _ = try await h.complete("third", model: "mock/m", system: "Per-call marker.")
        let refreshed = try #require(await probe.requests.last?.messages.first?.text)
        #expect(refreshed.contains("Fallback marker.") && !refreshed.contains("Project marker."))
        #expect(refreshed.contains("Per-call marker.") && !refreshed.contains("Configured marker."))
    }

    @Test func malformedArgumentsAreReissuedOnceAndTextCallsRecovered() async throws {
        let h = Harness(settings: .init())
        await h.register(MalformedThenAnswer(), as: "mock")
        let (text, r) = try await h.complete("go", model: "mock/m")
        #expect(text == "done" && r.turns == 2)
        #expect(!r.messages.contains { !$0.toolCalls.isEmpty })
        let recovered = Harness.recoverTextToolCalls("<tool_call>{\"name\":\"echo\",\"arguments\":{\"x\":\"hi\"}}</tool_call>")
        #expect(recovered.first?.name == "echo" && recovered.first?.arguments["x"]?.string == "hi")
    }

    @Test func stopHookOutputKeepsTheTurnGoingOnce() async throws {
        let h = Harness(settings: .init())
        await h.setHooks(try HookEngine.parse(Data(#"{"hooks":{"Stop":[{"command":"echo keep going","timeoutSecs":60}]}}"#.utf8)))
        await h.register(NoteThenAnswer(), as: "mock")
        let (text, r) = try await h.complete("go", model: "mock/m")
        // The second answer ends the turn: the unchanged hook output is not repeated. The note is request-only.
        #expect(text == "done" && r.turns == 2)
        #expect(!r.messages.contains { $0.text.contains("keep going") })
    }

    @Test func markupReplyIsReissuedNotKept() async throws {
        #expect(Harness.hasUnexecutedToolMarkup("<invoke_tool name=\"Bash\"></invoke_tool>"))
        #expect(!Harness.hasUnexecutedToolMarkup("Use this shape:\n```\n<invoke_tool>\n```\nDone."))
        let h = Harness(settings: .init())
        await h.register(MarkupThenAnswer(), as: "mock")
        let (text, r) = try await h.complete("go", model: "mock/m")
        #expect(text == "done" && r.turns == 2)
        #expect(!r.messages.contains { $0.text.contains("<invoke_tool") })
    }

    @Test func toolLoopAndGate() async throws {
        let h = Harness(settings: .init())
        await h.register(Scripted(), as: "mock")
        await h.setTools([Tool("echo", "echo", parameters: .object(["x": .string()])) { (a: JSON) in a["x"]?.string ?? "" }])
        let (text, r) = try await h.complete("go", model: "mock/m")
        #expect(text == "done" && r.turns == 2)
        await h.setToolGate { _ in .deny("no") }
        let (_, r2) = try await h.complete("go", model: "mock/m")
        #expect(r2.messages.contains { $0.toolResults.contains { $0.isError } })
    }

    @Test func settingsDirectoryAndKeys() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try #"{"version":1,"model":"x/y","reasoningLevel":"high","providers":{"local":{"baseUrl":"http://localhost:1/v1"}}}"#.write(to: d.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try #"{"version":1,"providers":{"gemini":{"type":"api-key","value":"file-key"}}}"#.write(to: d.appendingPathComponent("credentials.json"), atomically: true, encoding: .utf8)
        let h = Harness(settingsDirectory: d, apiKeys: ["gemini": "hand-key"])
        let s = await h.settings
        #expect(s.defaultModel == "x/y" && s.reasoning == "high")
        _ = try await h.resolve("local/m")            // custom provider from file, no key required
        _ = try await h.resolve("gemini/g")           // hand key wins over file key
        await #expect(throws: Harness.HarnessError.self) { try await h.resolve("nope/m") }
    }

    @Test func malformedConfigIsReported() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try "{ not json".write(to: d.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let h = Harness(settingsDirectory: d)
        let failed = await h.settingsError
        #expect(failed != nil)
        try #"{"model":"x/y"}"#.write(to: d.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try await h.reload()
        let recovered = await h.settingsError
        let s = await h.settings
        #expect(recovered == nil && s.defaultModel == "x/y")
    }

    /// A model whose provider resolves is offered, and one whose provider is removed or has no key is not.
    @Test func canResolveFollowsTheConfiguredKeys() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let h = Harness(settingsDirectory: d, apiKeys: ["openai": "k"])
        #expect(await h.canResolve("openai/gpt"))
        #expect(await h.canResolve("deleted/m") == false)
        #expect(await h.canResolve("not-a-model") == false)
    }

    @Test func availableModelsDropsProvidersThatDoNotResolve() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let h = Harness(settingsDirectory: d, apiKeys: ["openai": "k"])
        let catalog = [
            ModelCatalogItem(id: "openai/gpt", provider: "openai", model: "gpt", contextLength: nil),
            ModelCatalogItem(id: "deleted/m", provider: "deleted", model: "m", contextLength: 8192),
        ]
        #expect(await h.availableModels(catalog).map(\.id) == ["openai/gpt"])
    }

    /// `anthropic` is an alias of `claude-api`, so the picker lists only `claude-api`, even with an `anthropic` key and a stale cache.
    @Test func availableModelsHidesTheAnthropicAlias() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let h = Harness(settingsDirectory: d, apiKeys: ["anthropic": "k", "claude-api": "k"])
        let catalog = [
            ModelCatalogItem(id: "anthropic/claude-haiku-5-5", provider: "anthropic", model: "claude-haiku-5-5", contextLength: nil),
            ModelCatalogItem(id: "claude-api/claude-haiku-5-5", provider: "claude-api", model: "claude-haiku-5-5", contextLength: nil),
        ]
        #expect(await h.availableModels(catalog).map(\.id) == ["claude-api/claude-haiku-5-5"])
        #expect(await h.canResolve("anthropic/claude-haiku-5-5"))
    }
}

@Suite struct LiveTests {
    /// Opt-in: `YEETCORE_LIVE=1 swift test` uses keys in ~/.yeet (one tiny call).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YEETCORE_LIVE"] != nil))
    func liveToolLoop() async throws {
        let h = Harness(settings: .init(), settingsDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".yeet"))
        await h.update { $0.maxTokens = 200 }
        await h.setTools([Tool("get_weather", "Get weather", parameters: .object(["city": .string()])) { (_: JSON) in "sunny" }])
        let (text, r) = try await h.complete("Call get_weather for Paris, then reply in 3 words.", model: "claude-api/claude-haiku-5-5", system: "Be terse.")
        let total = await h.usage.totalTokens
        #expect(total == r.usage.totalTokens)
        print("LIVE turns=\(r.turns) text=\(text) usage=\(r.usage) total=\(total)")
        #expect(r.turns >= 2)
    }
}

@Suite struct EngineTests {
    @Test func reasoningPolicy() {
        func eff(_ p: String, _ m: String, _ l: String?) -> (String?, Int?) {
            var r = ChatRequest(model: m, messages: [.user("x")]); ReasoningPolicy.apply(&r, provider: p, model: m, level: l)
            return (r.reasoning?.rawValue, r.reasoningBudget)
        }
        #expect(eff("openai", "gpt-5.5", "max").0 == "high" && eff("openai", "gpt-5.6", "max").0 == "max")
        #expect(eff("claude-api", "claude-sonnet-5-5", nil).0 == "high")
        #expect(eff("claude-api", "claude-sonnet-4-5", "medium").1 == 8_192)
        #expect(eff("claude-api", "claude-opus-4-6", "xhigh").0 == "high")
        #expect(eff("claude-api", "claude-opus-4-7", "xhigh").0 == "xhigh")
        #expect(eff("gemini", "gemini-2.5-flash", "low").1 == 1_024 && eff("gemini", "gemini-3-pro-preview", "medium").0 == "high")
        #expect(eff("local", "m", nil).0 == nil && eff("local", "m", "low").0 == "low")
    }

    @Test func cacheKeyAndCost() {
        #expect(Harness.cacheKeyHash(model: "gpt-5.6", family: "s1").count == 8 + 48)
        let p = Pricing(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)
        let u = Usage(inputTokens: 1000, outputTokens: 100, cachedInputTokens: 600, cacheWriteTokens: 100)
        let expected = 0.0029550 // (300×3 + 600×0.3 + 100×3.75 + 100×15) / 1e6
        #expect(abs(p.cost(u) - expected) < 1e-12)
    }

    @Test func compactionAndUsage() async throws {
        let h = Harness(settings: .init())
        await h.register(Summarizer(), as: "mock")
        await h.update { $0.compactAtTokens = 200; $0.keepRecentTokens = 100; $0.pricing["mock/m"] = Pricing(input: 1, output: 1) }
        var history: [Message] = []
        for i in 0..<6 { history += [.user("question \(i) " + String(repeating: "x", count: 300)), .assistant("answer \(i)")] }
        history.append(.user("latest"))
        var compacted = false
        var result: Harness.Result?
        let stream = await h.run(history, model: "mock/m")
        for try await e in stream {
            if case .compacted(let b, let a) = e { compacted = a < b }
            if case .finished(let r) = e { result = r }
        }
        #expect(compacted && result!.messages.first!.text.hasPrefix(Compaction.header))
        let usage = await h.usage
        let byModel = await h.usageByModel
        let cost = await h.estimatedCostUSD
        #expect(usage.requests == 2 && byModel["mock/m"]!.outputTokens == 2 && cost! > 0)
    }
}

struct Summarizer: Provider {
    func stream(_ r: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { c in
            let isSummary = r.messages.first?.text.hasPrefix("Compress") == true
            c.yield(.done(ChatResponse(message: .assistant(isSummary ? "SUMMARY" : "ok"), finishReason: .stop,
                                       usage: Usage(inputTokens: 10, outputTokens: 1, requests: 1))))
            c.finish()
        }
    }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

@Suite struct LiveToolsTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YEETCORE_LIVE"] != nil))
    func liveBuiltinTools() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yc-live-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let h = Harness(settings: .init(), settingsDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".yeet"))
        await h.update { $0.maxTokens = 400 }
        await h.useBuiltinTools(Workspace(root: dir))
        let (text, r) = try await h.complete("Write hello.txt containing 'hi' (apply_file_edits with fileOp create), then run `wc -c hello.txt` with run_shell and report the count.",
                                             model: "claude-api/claude-haiku-5-5", system: "Be terse.")
        print("LIVETOOLS turns=\(r.turns) text=\(text) file=\((try? String(contentsOf: dir.appendingPathComponent("hello.txt"))) ?? "nil")")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("hello.txt").path))
    }
}
