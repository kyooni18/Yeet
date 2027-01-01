import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI

/// Barebone agent execution engine: model routing + settings + the tool loop, in one actor.
/// Build richer harnesses (sessions, permissions, UI) by composition:
/// supply `tools`, `toolGate`, `prepare` and consume `run(...)` events.
///
/// Settings sources (later wins): `Settings` value → files in `settingsDirectory`
/// (`config.json` + `credentials.json`, same format as Yeet's `~/.yeet`) → `apiKeys` / `setAPIKey`.
///
/// Instance members are isolated to the actor, so callers outside it write `await`. Settings are read once per run,
/// so a run keeps the settings it started with even if `update(_:)` runs while it is awaiting a model.
public actor Harness {

    // MARK: Settings

    public struct Settings: Sendable, Codable {
        public var defaultModel: String?          // "provider/model"
        public var systemPrompt: String?           // additional agent instructions, overridden by a per-run system prompt
        public var maxTokens: Int?
        public var temperature: Double?
        public var reasoning: String?             // low | medium | high | xhigh | max (see ReasoningPolicy)
        /// Prompt caching: Anthropic auto cache marker, OpenAI and Grok `prompt_cache_key` (per `cacheKey`).
        public var promptCache: Bool = true
        /// Compact when the estimated (or last reported) input exceeds this many tokens. nil = off.
        public var compactAtTokens: Int?
        /// Tail kept verbatim when compacting.
        public var keepRecentTokens: Int = 6_000
        /// "provider/model" for summaries (default: the run's model).
        public var compactModel: String?
        /// Context budgets (Yeet `ContextSettings`). A run rolls over, compacting the replayed window, once it reaches
        /// the proactive threshold of the rollover budget. Defaults match Yeet's project settings.
        public var context = ContextSettings()
        /// Context window per "provider/model" (Yeet `config.json` `contextLengths`; `contextLengthOverrides` win). Missing
        /// models use `context.unknownModelTokens`.
        public var contextWindows: [String: UInt64] = [:]
        /// USD per 1M tokens keyed by "provider/model", for `estimatedCostUSD`.
        public var pricing: [String: Pricing] = [:]
        /// OpenAI-compatible endpoints, keyed by provider id (Yeet `config.json` "providers").
        public var providers: [String: CustomProvider] = [:]
        /// Timeout for one model call attempt in seconds (Rust `MODEL_ATTEMPT_TIMEOUT_MS` = 15 min).
        public var modelAttemptTimeoutSeconds: TimeInterval = 900
        /// Timeout when a model stream delivers no event (Rust `MODEL_STREAM_IDLE_TIMEOUT` = 300s).
        public var modelStreamIdleTimeoutSeconds: TimeInterval = 300
        /// Retries of a failed or idle model stream within one run (Rust `API_RETRY_LIMIT` = 5). 0 turns retrying off.
        public var modelStreamRetryLimit: Int = ModelRecovery.defaultRetryLimit
        /// Seconds before a stream is tried again (Rust `API_RETRY_DELAY` = 60 s).
        public var modelStreamRetryDelaySeconds: TimeInterval = ModelRecovery.defaultRetryDelay
        /// The run loop's limits (`config.json` "engine").
        public var engine = LoopPolicy()
        /// Working directory passed to hooks (defaults to current directory when nil).
        public var workspaceRoot: URL?
        public init() {}
    }

    public struct CustomProvider: Sendable, Codable {
        public var baseUrl: String
        public var headers: [String: String]?
        public var requireApiKey: Bool?
        public init(baseUrl: String, headers: [String: String]? = nil, requireApiKey: Bool? = nil) {
            self.baseUrl = baseUrl; self.headers = headers; self.requireApiKey = requireApiKey
        }
    }

    // MARK: Events / hooks

    public enum Event: Sendable {
        case text(String)
        case reasoning(String)
        case toolCall(ToolCall)
        case toolResult(ToolResult)
        /// What a running call shows meanwhile. It comes between its `.toolCall` and its `.toolResult`.
        case toolProgress(ToolProgress)
        /// What a call did, kept for the screen and not sent to the model. It comes before the call's `.toolResult`.
        case toolRecord(callID: String, record: String)
        case turn(Int, ChatResponse)
        case compacted(beforeTokens: Int, afterTokens: Int)
        /// The streamed text of a reply was not kept; the run reissues the turn or fails.
        case discardText
        /// A retryable model stream failure is being retried after `delay` seconds.
        case retrying(attempt: Int, limit: Int, delay: TimeInterval, error: String)
        /// The reply of the last `.turn` was cut off. When `continuing`, the next turn goes on from its text;
        /// otherwise the run ends with it.
        case cutOff(CutOff, continuing: Bool)
        case finished(Result)
    }

    public struct Result: Sendable {
        public var messages: [Message]       // full transcript incl. new turns (system excluded)
        public var usage: Usage
        public var turns: Int
        public var finishReason: FinishReason
    }

    public enum ToolDecision: Sendable { case allow, deny(String) }

    public enum HarnessError: Error, CustomStringConvertible {
        case noModel, badModel(String), unknownProvider(String), missingKey(String), badURL(String), toolMarkupAsText, malformedToolArguments, emptyResponse, cutOff(CutOff), blocked(String), turnLimit(Int)
        public var description: String {
            switch self {
            case .toolMarkupAsText: "The model wrote tool calls as plain text instead of issuing them"
            case .emptyResponse: "The model returned an empty response (no text and no tool calls)"
            case .malformedToolArguments: "The model repeatedly emitted malformed structured tool-call arguments"
            case .cutOff(let cut): cut.description
            case .blocked(let reason): "Blocked by extension \(reason)"
            case .turnLimit(let limit): "The run reached its limit of \(limit) model calls (config.json engine.maxTurns)"
            case .noModel: "No model given and no defaultModel configured"
            case .badModel(let m): "Model must use provider/model form, got: \(m)"
            case .unknownProvider(let p): "Unknown provider: \(p)"
            case .missingKey(let p): "Missing API key for \(p)"
            case .badURL(let u): "Invalid provider base URL: \(u)"
            }
        }
    }

    // MARK: State

    /// Current settings. Change them with `update(_:)`, or re-read the settings directory with `reload()`.
    public private(set) var settings: Settings
    /// Tools offered to the model on every run (merged with per-run tools). Set with `setTools(_:)`.
    public internal(set) var tools: [Tool] = []
    /// The connected external MCP servers (`useMCPServers`).
    public let mcp = MCPConnections()
    /// MCP tool name → its server, for the `mcp:<server>` capability.
    var mcpToolServers: [String: String] = [:]
    /// Called before each tool executes; return `.deny(reason)` to feed an error result to the model instead. Set with `setToolGate(_:)`.
    public private(set) var toolGate: (@Sendable (ToolCall) async -> ToolDecision)?
    /// Called with the request messages before every model call (compaction, request-only guidance…). Set with `setPrepare(_:)`.
    public private(set) var prepare: (@Sendable ([Message]) async -> [Message])?

    /// User-configured command hooks (`<config dir>/hooks.json`); optional, loaded by the interface.
    public var hooks: HookEngine?
    public func setHooks(_ engine: HookEngine) { hooks = engine }

    /// Code that controls the run loop (see `EngineExtension`). Set with `setEngineExtensions(_:)`.
    public private(set) var engineExtensions: [any EngineExtension] = []
    public func setEngineExtensions(_ extensions: [any EngineExtension]) { engineExtensions = extensions }

    /// The running extensions of the workspace (see `useExtensions`). The interface takes their commands and actions.
    public internal(set) var extensionHost: ExtensionHost?

    private var keys: [String: String] = [:]
    private var injected: [String: any Provider] = [:]
    private var directory: URL?
    /// Error from the last read of the settings directory; nil if it loaded or there is no directory.
    public private(set) var settingsError: Error?
    /// Registry of shell jobs started by the built-in `run_shell` tool (set by `useBuiltinTools`).
    public internal(set) var shellJobs: ShellJobs?
    /// Fallback for runs without a session artifact store. Configured alongside the artifact tools.
    var artifactStore: ArtifactStore?
    /// Fallback context archive for runs without a saved session.
    let defaultContextArchive = ContextWindowArchive(root: nil)
    /// The workspace of the built-in tools, where a Claude Code run starts.
    var builtinRoot: URL?
    /// Activated skills, shared by the skill capability tools and `$skill` prompts (set by `useSkillCapabilities`).
    var skillActivations: SkillActivations?
    /// Asks the user about outside-workspace paths and restricted commands from the built-in tools; the interface answers `pending`.
    public nonisolated let permissions = PermissionBroker()
    /// The running session's working directory and context roots, which the built-in tools read (see `useBuiltinTools`).
    public nonisolated let environment = SessionEnvironment()
    /// Holds the questions `ask_user` puts to the user; the interface answers `pending` (see `useUserQuestions`).
    public nonisolated let questions = UserQuestionBroker()
    /// Cumulative usage of every model call made through this harness (including compaction calls).
    public private(set) var usage = Usage.zero
    public private(set) var usageByModel: [String: Usage] = [:]
    private let session: URLSession

    /// - Parameters:
    ///   - settingsDirectory: folder holding `config.json` / `credentials.json` (e.g. `~/.yeet`). Optional.
    ///   - apiKeys: keys set by hand, by provider id (`anthropic`, `claude-api`, `gemini`, `openai`, `openrouter`, custom ids).
    public init(settings: Settings = Settings(), settingsDirectory: URL? = nil,
                apiKeys: [String: String] = [:], session: URLSession = .shared) {
        self.settings = settings; directory = settingsDirectory; keys = apiKeys; self.session = session
        if let dir = settingsDirectory {
            do {
                let loaded = try Self.readSettingsFiles(in: dir, base: settings)
                self.settings = loaded.settings
                keys = loaded.fileKeys.merging(apiKeys) { $1 }
            } catch { settingsError = error }
        }
    }

    deinit { shellJobs?.shutdown() }

    /// Re-reads the settings directory. File values overlay `Settings`; hand-set keys are kept.
    /// A malformed file throws and is also kept in `settingsError`, rather than being silently ignored.
    public func reload() throws {
        do {
            if let dir = directory {
                let loaded = try Self.readSettingsFiles(in: dir, base: settings)
                settings = loaded.settings
                keys = loaded.fileKeys.merging(keys) { $1 }
            }
            settingsError = nil
        } catch {
            settingsError = error
            throw error
        }
    }

    /// Reads `config.json` and `credentials.json` from `dir` over `base`. It is static, so `init` can call it
    /// before the actor's state is ready.
    private static func readSettingsFiles(in dir: URL, base: Settings) throws -> (settings: Settings, fileKeys: [String: String]) {
        var s = base
        var fileKeys: [String: String] = [:]
        if let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
           let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // `model` and `reasoningLevel` are Rust's keys, the ones ConfigStore writes. The older Swift keys still load
            // when the new ones are absent.
            if let v = o["model"] as? String { s.defaultModel = v } else if let v = o["defaultModel"] as? String { s.defaultModel = v }
            if let v = o["systemPrompt"] as? String { s.systemPrompt = v }
            if let v = o["maxTokens"] as? Int { s.maxTokens = v }
            if let v = o["temperature"] as? Double { s.temperature = v }
            if let v = o["reasoningLevel"] as? String { s.reasoning = v } else if let v = o["reasoning"] as? String { s.reasoning = v }
            if let v = o["promptCache"] as? Bool { s.promptCache = v }
            if let v = o["compactAtTokens"] as? Int { s.compactAtTokens = v }
            if let v = o["keepRecentTokens"] as? Int { s.keepRecentTokens = v }
            if let v = o["engine"] as? [String: Any] { s.engine.apply(v) }
            if let v = o["compactModel"] as? String { s.compactModel = v }
            for key in ["contextLengths", "contextLengthOverrides"] {
                for (model, value) in (o[key] as? [String: Any]) ?? [:] {
                    if let n = value as? Int, n > 0 { s.contextWindows[model] = UInt64(n) }
                }
            }
            // A model the config does not size takes the context length its provider reported in `/models`
            // (cached in model-catalog.json). Without it a custom endpoint's model got the 32k unknown-model budget.
            if let data = try? Data(contentsOf: dir.appendingPathComponent("model-catalog.json")),
               let catalog = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for entry in (catalog["models"] as? [[String: Any]]) ?? [] {
                    guard let id = entry["id"] as? String, s.contextWindows[id] == nil,
                          let n = entry["context_length"] as? Int, n > 0 else { continue }
                    s.contextWindows[id] = UInt64(n)
                }
            }
            if let p = o["pricing"] {
                let c = try JSONDecoder().decode([String: Pricing].self, from: JSONSerialization.data(withJSONObject: p))
                s.pricing.merge(c) { $1 }
            }
            if let p = o["providers"] {
                let c = try JSONDecoder().decode([String: CustomProvider].self, from: JSONSerialization.data(withJSONObject: p))
                s.providers.merge(c) { $1 }
            }
        }
        if let data = try? Data(contentsOf: dir.appendingPathComponent("credentials.json")),
           let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = o["providers"] as? [String: [String: Any]] {
            for (id, rec) in p where rec["type"] as? String == "api-key" {
                if let v = rec["value"] as? String, !v.isEmpty { fileKeys[id] = v }
            }
        }
        return (s, fileKeys)
    }

    public func update(_ change: (inout Settings) -> Void) { change(&settings) }
    public func setAPIKey(_ key: String?, for provider: String) { keys[provider] = key }
    /// Plug in any `GenericAI.Provider` under an id (wins over built-ins).
    public func register(_ provider: any Provider, as id: String) { injected[id] = provider }
    public func setTools(_ tools: [Tool]) { self.tools = tools }
    public func setToolGate(_ gate: (@Sendable (ToolCall) async -> ToolDecision)?) { toolGate = gate }
    public func setPrepare(_ hook: (@Sendable ([Message]) async -> [Message])?) { prepare = hook }

    // MARK: Usage

    /// Cost of `usageByModel` using `settings.pricing`; nil if nothing priced.
    public var estimatedCostUSD: Double? {
        let priced = usageByModel.compactMap { k, u in settings.pricing[k].map { $0.cost(u) } }
        return priced.isEmpty ? nil : priced.reduce(0, +)
    }
    public func resetUsage() { usage = .zero; usageByModel = [:] }
    func record(_ u: Usage, _ model: String) {
        usage += u; usageByModel[model, default: .zero] += u
    }

    // MARK: Provider routing

    private static let envKeys = ["openai": "OPENAI_API_KEY", "anthropic": "ANTHROPIC_API_KEY", "claude-api": "ANTHROPIC_API_KEY",
                                  "gemini": "GEMINI_API_KEY", "openrouter": "OPENROUTER_API_KEY",
                                  "opencode-go": "OPENCODE_API_KEY"]

    private func key(_ id: String) -> String? {
        let environment = ProcessInfo.processInfo.environment
        // `YEET_<NAME>` is a key for this one process, ahead of the saved one.
        return Self.envKeys[id].flatMap { environment["YEET_\($0)"].flatMap { $0.isEmpty ? nil : $0 } }
            ?? keys[id] ?? Self.envKeys[id].flatMap { environment[$0] }
    }

    /// Whether a key for `provider` is saved or in its environment variable. The key itself is never returned.
    public func hasAPIKey(_ provider: String) -> Bool {
        key(provider) != nil
    }

    /// Resolves `"provider/model"` into a provider and the provider-local model name.
    public func resolve(_ model: String) throws -> (provider: any Provider, model: String) {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex, model.index(after: slash) != model.endIndex
        else { throw HarnessError.badModel(model) }
        let id = String(model[..<slash]).trimmingCharacters(in: .whitespaces)
        let name = String(model[model.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
        if let p = injected[id] { return (p, name) }
        func url(_ s: String) throws -> URL { guard let u = URL(string: s) else { throw HarnessError.badURL(s) }; return u }
        switch id {
        case "anthropic", "claude-api":
            guard let k = key(id) ?? key("claude-api") ?? key("anthropic") else { throw HarnessError.missingKey(id) }
            return (HTTPProvider(name: id, baseURL: try url("https://api.anthropic.com/v1"), format: .anthropic(AnthropicOptions(autoCache: settings.promptCache)),
                                 auth: .header("x-api-key", k), session: session), name)
        case "gemini":
            guard let k = key(id) else { throw HarnessError.missingKey(id) }
            return (HTTPProvider(name: id, baseURL: try url("https://generativelanguage.googleapis.com/v1beta"), format: .gemini,
                                 auth: .header("x-goog-api-key", k), session: session), name)
        case "openai":
            guard let k = key(id) else { throw HarnessError.missingKey(id) }
            return (HTTPProvider(name: id, baseURL: try url("https://api.openai.com/v1"), format: .openAIResponses(),
                                 auth: .bearer(k), session: session), name)
        case "codex-cli", "codex":
            guard let p = CodexCLI.provider(session: session) else { throw HarnessError.missingKey("codex-cli (run `yeet auth login codex-cli`)") }
            return (p, name)
        case GrokCLI.providerID:
            guard let p = GrokCLI.provider(session: session) else { throw HarnessError.missingKey("grok-cli (run `yeet auth login grok-cli`)") }
            return (p, name)
        case OpenCodeGo.providerID:
            // A key saved for `opencode` is the same Console key, as in the TypeScript runtime.
            guard let p = OpenCodeGo.provider(apiKey: key(id) ?? keys["opencode"], session: session) else {
                throw HarnessError.missingKey("opencode-go (run `yeet auth login opencode-go`)")
            }
            return (p, name)
        case ClaudeCode.providerID:
            guard ClaudeCode.isInstalled else { throw HarnessError.missingKey("claude-code (install Claude Code, then `claude auth login`)") }
            return (ClaudeCodeProvider(), name)
        case "openrouter":
            guard let k = key(id) else { throw HarnessError.missingKey(id) }
            return (HTTPProvider(name: id, baseURL: try url("https://openrouter.ai/api/v1"),
                                 format: .openAIChat(ChatCompletionsOptions(reasoningField: "reasoning")),
                                 auth: .bearer(k), session: session), name)
        default:
            guard let c = settings.providers[id] else { throw HarnessError.unknownProvider(id) }
            let k = key(id)
            if c.requireApiKey == true && k == nil { throw HarnessError.missingKey(id) }
            return (HTTPProvider(name: id, baseURL: try url(c.baseUrl.hasSuffix("/") ? String(c.baseUrl.dropLast()) : c.baseUrl),
                                 format: .openAIChat(), auth: k.map { .bearer($0) } ?? .none,
                                 headers: c.headers ?? [:], session: session), name)
        }
    }

    /// The embeddings endpoint for `"provider/model"`, behind the same credential a chat call would use. Providers whose
    /// sign-in has no public embeddings API (Codex, Grok, Claude, Anthropic) are refused, as in the TypeScript runtime.
    public func embeddingEndpoint(_ model: String) throws -> EmbeddingEndpoint {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex, model.index(after: slash) != model.endIndex
        else { throw HarnessError.badModel(model) }
        let id = String(model[..<slash]).trimmingCharacters(in: .whitespaces)
        switch id {
        case "gemini":
            guard let k = key(id) else { throw HarnessError.missingKey(id) }
            return EmbeddingEndpoint(baseURL: "https://generativelanguage.googleapis.com/v1beta",
                                     headers: ["x-goog-api-key": k], format: .gemini)
        case "gemini-web":
            throw MemoryError.invalid("Gemini Code Assist OAuth does not expose the public embedding endpoint")
        case "openai":
            guard let k = key(id) else { throw HarnessError.missingKey(id) }
            return EmbeddingEndpoint(baseURL: "https://api.openai.com/v1", headers: ["authorization": "Bearer \(k)"], format: .openai)
        case "openrouter":
            guard let k = key(id) else { throw HarnessError.missingKey(id) }
            return EmbeddingEndpoint(baseURL: "https://openrouter.ai/api/v1", headers: ["authorization": "Bearer \(k)"], format: .openai)
        case "anthropic", "claude-api", "claude", "codex-cli", "codex", GrokCLI.providerID, ClaudeCode.providerID,
             OpenCodeGo.providerID:
            throw MemoryError.invalid("Provider \(id) does not support embeddings")
        default:
            guard let c = settings.providers[id] else { throw HarnessError.unknownProvider(id) }
            let k = key(id)
            if c.requireApiKey == true && k == nil { throw HarnessError.missingKey(id) }
            var headers = c.headers ?? [:]
            if let k { headers["authorization"] = "Bearer \(k)" }
            return EmbeddingEndpoint(baseURL: c.baseUrl.hasSuffix("/") ? String(c.baseUrl.dropLast()) : c.baseUrl,
                                     headers: headers, format: .openai)
        }
    }

    /// Providers that stay out of the model picker. `anthropic` is an alias of `claude-api`: both reach the same endpoint
    /// with the same key and list the same models, so only `claude-api` is offered. `resolve` still accepts `anthropic/…`,
    /// so saved sessions that name it keep running.
    public static let pickerHiddenProviders: Set<String> = ["anthropic", "codex"]

    /// Lists models from providers that can be resolved with the current configuration. A provider that
    /// does not support listing, or fails to respond, does not prevent the other catalogs from loading.
    public func discoverModels() async -> [ModelCatalogItem] {
        let ids = Set(["openai", "codex-cli", GrokCLI.providerID, ClaudeCode.providerID, OpenCodeGo.providerID,
                       "claude-api", "gemini", "openrouter"] + settings.providers.keys + injected.keys)
            .subtracting(Self.pickerHiddenProviders)
        return await withTaskGroup(of: [ModelCatalogItem].self, returning: [ModelCatalogItem].self) { group in
            for id in ids {
                guard let resolved = try? resolve("\(id)/_") else { continue }
                group.addTask {
                    guard let models = try? await resolved.provider.models() else { return [] }
                    return models.compactMap { model in
                        let fullID = "\(id)/\(model.id)"
                        guard (try? ConfigStore.validateModelID(fullID)) == fullID else { return nil }
                        return ModelCatalogItem(id: fullID, provider: id, model: model.id,
                                                contextLength: model.contextWindow.flatMap(UInt64.init(exactly:)))
                    }
                }
            }
            var models: [ModelCatalogItem] = []
            for await batch in group { models += batch }
            return models
        }
    }

    /// Why listing `provider`'s models fails, or nil when it succeeds or the provider is not configured.
    public func discoveryFailure(_ provider: String) async -> String? {
        guard let resolved = try? resolve("\(provider)/_") else { return nil }
        do { _ = try await resolved.provider.models() } catch { return String(describing: error) }
        return nil
    }

    /// Whether `model` (`provider/model`) resolves with the current configuration, so a run on it can start.
    public func canResolve(_ model: String) -> Bool {
        (try? resolve(model)) != nil
    }

    /// The entries of `catalog` whose provider resolves with the current configuration. Cached models from a provider
    /// whose key was removed, or whose custom provider was deleted, are dropped, as `discoverModels` drops them. Entries
    /// from `pickerHiddenProviders` are dropped too, so an old cache cannot bring them back.
    public func availableModels(_ catalog: [ModelCatalogItem]) -> [ModelCatalogItem] {
        var resolvable: [String: Bool] = [:]
        return catalog.filter { item in
            if Self.pickerHiddenProviders.contains(item.provider) { return false }
            if let known = resolvable[item.provider] { return known }
            let ok = (try? resolve("\(item.provider)/_")) != nil
            resolvable[item.provider] = ok
            return ok
        }
    }

    // MARK: Run

    /// Runs the agent loop: model call → execute tool calls (concurrently) → repeat until the model
    /// answers without tools, or the consuming task is cancelled. There is no turn limit, as in Yeet.
    /// `retryLimit` overrides `settings.modelStreamRetryLimit` for this run; `retryGate` is polled during retry waits
    /// and ends the wait early when it returns false, as Rust `wait_for_goal` does while Goal mode is turned off.
    public func run(_ input: [Message], model: String? = nil, system: String? = nil, tools extra: [Tool] = [],
                    toolChoice: ToolChoice? = nil, reasoning: String? = nil,
                    cacheKey: String? = nil, artifacts: ArtifactStore? = nil,
                    context: ContextWindowArchive? = nil,
                    retryLimit: Int? = nil, retryGate: (@Sendable () async -> Bool)? = nil) -> AsyncThrowingStream<Event, Error> {
        let extensions = engineExtensions
        let info = RunInfo(model: model ?? settings.defaultModel ?? "",
                           workspace: settings.workspaceRoot?.path ?? FileManager.default.currentDirectoryPath,
                           sessionID: RunInfo.currentSessionID)
        let stream = unobservedRun(input, model: model, system: system, tools: extra, toolChoice: toolChoice,
                                   reasoning: reasoning, cacheKey: cacheKey, artifacts: artifacts, context: context,
                                   retryLimit: retryLimit, retryGate: retryGate, info: info)
        return extensions.isEmpty ? stream : Self.observed(stream, by: extensions, info)
    }

    /// Passes `stream` through, reporting each step to the extensions in order.
    private static func observed(_ stream: AsyncThrowingStream<Event, Error>, by extensions: [any EngineExtension],
                                 _ info: RunInfo) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var info = info
                await extensions.observe(.started, info)
                do {
                    for try await event in stream {
                        continuation.yield(event)
                        switch event {
                        case .toolCall(let call): await extensions.observe(.toolStarted(call), info)
                        case .toolResult(let result): await extensions.observe(.toolFinished(result), info)
                        case .turn(let number, let response):
                            info.turn = number
                            await extensions.observe(.turn(number: number, text: response.message.text), info)
                        default: break
                        }
                    }
                    await extensions.observe(.finished(error: nil, cancelled: Task.isCancelled), info)
                    continuation.finish()
                } catch {
                    let cancelled = error is CancellationError || Task.isCancelled
                    await extensions.observe(.finished(error: cancelled ? nil : String(describing: error),
                                                       cancelled: cancelled), info)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func unobservedRun(_ input: [Message], model: String?, system: String?, tools extra: [Tool],
                               toolChoice: ToolChoice?, reasoning: String?, cacheKey: String?, artifacts: ArtifactStore?,
                               context: ContextWindowArchive?, retryLimit: Int?,
                               retryGate: (@Sendable () async -> Bool)?, info: RunInfo) -> AsyncThrowingStream<Event, Error> {
        let runArtifacts = artifactStore.map { artifacts ?? $0 }
        let runContext = context ?? ContextWindowArchive.current ?? defaultContextArchive
        // Claude Code runs its own loop and tools, so `tools`, `toolChoice` and `cacheKey` do not apply to it.
        if let id = model ?? settings.defaultModel, ClaudeCode.model(from: id) != nil, injected[ClaudeCode.providerID] == nil {
            return runClaudeCode(input, model: id, system: system, reasoning: reasoning, artifacts: artifacts, info: info)
        }
        return AsyncThrowingStream { continuation in
            let task = Task { [self] in
                do {
                    let result = try await ArtifactStore.$current.withValue(runArtifacts) {
                        try await ContextWindowArchive.$current.withValue(runContext) {
                            try await loop(input, model, system, extra, toolChoice, reasoning, cacheKey, continuation,
                                           archive: runContext, retryLimit: retryLimit, retryGate: retryGate, info: info)
                        }
                    }
                    continuation.yield(.finished(result))
                    continuation.finish()
                }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runClaudeCode(_ input: [Message], model: String, system: String?, reasoning: String?,
                               artifacts: ArtifactStore?, info: RunInfo) -> AsyncThrowingStream<Event, Error> {
        let extensions = engineExtensions
        let root = builtinRoot ?? settings.workspaceRoot ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let level = (reasoning ?? settings.reasoning)?.lowercased()
        let history = input.filter { $0.role != .system }
        let instructions = system ?? settings.systemPrompt
        let makeRun = { [permissions, questions, environment] (history: [Message], system: String?, policy: SandboxPolicy) in ClaudeCodeRun(
            history: history, model: ClaudeCode.model(from: model) ?? "sonnet",
            system: system, effort: level.flatMap { ReasoningPolicy.levels.contains($0) ? $0 : nil },
            workingDirectory: environment.workingDirectory ?? root, contextRoots: environment.contextRoots,
            policy: policy,
            permissions: permissions, questions: questions,
            linkFile: artifacts.flatMap { $0.temporary ? nil : $0 }.map { $0.root.deletingLastPathComponent().appendingPathComponent("claude-code.json") }) }
        let policy = (try? SandboxPolicyStore(workspaceRoot: root).load()) ?? SandboxPolicy()
        return AsyncThrowingStream { continuation in
            let task = Task { [self] in
                do {
                    var history = history
                    var added: [String] = []
                    if !extensions.isEmpty {
                        if let last = history.lastIndex(where: { $0.role == .user }) {
                            let verdict = try await extensions.prompt(history[last].text, info)
                            if let text = verdict.text { history[last] = Self.replacingText(of: history[last], with: text) }
                            if let context = verdict.context { added.append(context) }
                        }
                        added += await extensions.systemSections(info)
                    }
                    let full = ([instructions].compactMap { $0 } + added).joined(separator: "\n\n")
                    let run = makeRun(history, full.isEmpty ? nil : full, policy)
                    let result = try await run.execute { continuation.yield($0) }
                    await record(result.usage, model)
                    continuation.yield(.finished(result))
                    continuation.finish()
                }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func run(_ prompt: String, model: String? = nil, system: String? = nil, tools extra: [Tool] = []) -> AsyncThrowingStream<Event, Error> {
        run([.user(prompt)], model: model, system: system, tools: extra)
    }

    /// Convenience: run to completion and return the result.
    public func complete(_ prompt: String, model: String? = nil, system: String? = nil, tools extra: [Tool] = []) async throws -> (text: String, result: Result) {
        var text = "", final: Result?
        for try await e in run(prompt, model: model, system: system, tools: extra) {
            if case .text(let t) = e { text += t }
            if case .turn(_, let r) = e { text = r.text }
            if case .finished(let r) = e { final = r }
        }
        return (text, final!)
    }

    /// Yeet's OpenAI cache key: "yeet-v2-" + first 48 hex of sha256(JSON{version,model,family}).
    static func cacheKeyHash(model: String, family: String) -> String {
        let json = "{\"version\":2,\"model\":\"\(model)\",\"family\":\"\(family)\"}"
        return "yeet-v2-" + Hashing.sha256(Data(json.utf8)).map { String(format: "%02x", $0) }.joined().prefix(48)
    }

    /// A compaction a host can save: the summary, how many trailing messages it keeps verbatim, and the token estimates.
    public struct CompactionCheckpoint: Equatable, Sendable {
        public let summary: String
        public let keptMessages: Int
        public let beforeTokens: Int
        public let afterTokens: Int
    }

    /// Whether `messages` have reached the point where a turn should compact them first: the proactive rollover
    /// threshold for `model`'s context, or `compactAtTokens` when that is lower.
    public func needsCompaction(_ messages: [Message], model: String) -> Bool {
        // Claude Code compacts its own context.
        if ClaudeCode.model(from: model) != nil { return false }
        let s = settings
        let estimated = UInt64(Compaction.estimate(messages))
        let rollover = ContextBudget.rollover(capacity: s.contextWindows[model], policy: s.context)
        if estimated >= ContextBudget.proactiveThreshold(rolloverBudget: rollover) { return true }
        return s.compactAtTokens.map { estimated > UInt64($0) } ?? false
    }

    /// Summarizes the messages before the kept tail, for a host to save as a checkpoint. Nil when nothing can be compacted.
    public func compactionCheckpoint(_ messages: [Message], model: String? = nil,
                                     archive: ContextWindowArchive? = nil) async throws -> CompactionCheckpoint? {
        guard let c = try await compact(messages, model: model, archive: archive) else { return nil }
        return CompactionCheckpoint(summary: c.summary, keptMessages: c.messages.count - 1, beforeTokens: c.before, afterTokens: c.after)
    }

    /// Summarizes everything before the kept tail. Returns nil when there is nothing safe to compact.
    public func compact(_ messages: [Message], model: String? = nil,
                        archive: ContextWindowArchive? = nil) async throws -> (messages: [Message], before: Int, after: Int, summary: String)? {
        let s = settings
        guard let target = s.compactModel ?? model ?? s.defaultModel else { throw HarnessError.noModel }
        if let model, ClaudeCode.model(from: model) != nil { return nil }
        // Roll over even when the whole transcript fits keepRecentTokens: the rollover budget
        // (not keepRecentTokens) fired, and passing the whole oversized window to the model
        // ends the run with context-full instead of keeping it runnable. Keep at least the
        // final user turn so tool calls and results stay with the user message that asked for
        // them, and summarize everything earlier. If there is nothing earlier to summarize,
        // compaction cannot help and the caller reports context-full cleanly.
        let k: Int
        if let split = Compaction.splitIndex(messages, keepRecent: s.keepRecentTokens) {
            k = split
        } else if let lastUser = messages.lastIndex(where: { $0.role == .user }), lastUser > 0 {
            k = lastUser
        } else {
            return nil
        }
        let transcript = Compaction.transcript(Array(messages[..<k]))
        let info = RunInfo(model: model ?? target, workspace: s.workspaceRoot?.path ?? FileManager.default.currentDirectoryPath,
                           sessionID: RunInfo.currentSessionID)
        let summary: String
        if let provided = await engineExtensions.summarize(transcript, info) {
            summary = provided
        } else {
            let (provider, name) = try resolve(target)
            var req = ChatRequest(model: name, messages: [.system(Compaction.prompt), .user(transcript)], maxTokens: 2_000)
            ReasoningPolicy.apply(&req, provider: String(target[..<target.firstIndex(of: "/")!]), model: name, level: "low")
            let r = try await provider.complete(req)
            record(r.usage, target)
            summary = r.text
        }
        guard !summary.isEmpty else { return nil }
        let out = [Message.user(Compaction.header + summary)] + Array(messages[k...])
        let context = archive ?? ContextWindowArchive.current ?? defaultContextArchive
        try context.rollover(history: messages, next: out)
        return (out, Compaction.estimate(messages), Compaction.estimate(out), summary)
    }

    /// Detects tool-call markup written as plain text outside code fences. Such text never runs as a tool call.
    static func hasUnexecutedToolMarkup(_ text: String) -> Bool {
        var prose = ""
        var inFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); continue }
            if !inFence { prose += line; prose += "\n" }
        }
        return ["<invoke_tool", "<invoke name=", "<function_calls>", "<tool_call>", "<parameter name="]
            .contains { prose.contains($0) }
    }

    /// Recovers calls a provider wrote as text: `<tool_call>` blocks holding JSON, or a `<function=name>` block with
    /// `<parameter=name>` values. Blocks that do not parse are skipped (Rust `recover_text_tool_calls`).
    /// In a `truncated` reply a bare `<function=` block counts only when its closing tag arrived.
    static func recoverTextToolCalls(_ text: String, truncated: Bool = false) -> [ToolCall] {
        var blocks: [Substring] = []
        var cursor = text.startIndex
        while let open = text.range(of: "<tool_call>", range: cursor..<text.endIndex),
              let close = text.range(of: "</tool_call>", range: open.upperBound..<text.endIndex) {
            blocks.append(text[open.upperBound..<close.lowerBound])
            cursor = close.upperBound
        }
        if blocks.isEmpty, text.contains("<function="), !truncated || text.contains("</function>") { blocks.append(text[...]) }
        return blocks.compactMap(parseTextToolCallBlock)
    }

    private static func parseTextToolCallBlock(_ block: Substring) -> ToolCall? {
        let spaces = CharacterSet.whitespacesAndNewlines
        let trimmed = block.trimmingCharacters(in: spaces).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            .trimmingCharacters(in: spaces)
        if let value = parseJSONText(trimmed), let call = toolCallFromJSON(value) { return call }
        guard let open = trimmed.range(of: "<function="),
              let nameEnd = trimmed.range(of: ">", range: open.upperBound..<trimmed.endIndex) else { return nil }
        let name = trimmed[open.upperBound..<nameEnd.lowerBound].trimmingCharacters(in: spaces)
        guard !name.isEmpty else { return nil }
        let bodyEnd = trimmed.range(of: "</function>", range: nameEnd.upperBound..<trimmed.endIndex)?.lowerBound ?? trimmed.endIndex
        let body = trimmed[nameEnd.upperBound..<bodyEnd]
        var arguments: [String: JSON] = [:]
        var cursor = body.startIndex
        while let open = body.range(of: "<parameter=", range: cursor..<body.endIndex),
              let nameClose = body.range(of: ">", range: open.upperBound..<body.endIndex),
              let valueEnd = body.range(of: "</parameter>", range: nameClose.upperBound..<body.endIndex) {
            let parameter = body[open.upperBound..<nameClose.lowerBound].trimmingCharacters(in: spaces)
            if parameter.isEmpty { break }
            let raw = body[nameClose.upperBound..<valueEnd.lowerBound].trimmingCharacters(in: spaces)
            arguments[parameter] = parseJSONText(raw) ?? .string(raw)
            cursor = valueEnd.upperBound
        }
        if arguments.isEmpty, let object = parseJSONText(body.trimmingCharacters(in: spaces))?.object {
            arguments = object
        }
        return ToolCall(id: recoveredID(), name: name, arguments: .object(arguments))
    }

    /// Converts a JSON call shape (`name` and `arguments` at the top, or under `function`) into a call.
    private static func toolCallFromJSON(_ value: JSON) -> ToolCall? {
        guard let object = value.object else { return nil }
        let function = object["function"]?.object
        guard let name = object["name"]?.string ?? function?["name"]?.string else { return nil }
        let raw = object["arguments"] ?? function?["arguments"] ?? .object([:])
        let arguments: JSON
        if let text = raw.string {
            guard let parsed = parseJSONText(text), parsed.object != nil else { return nil }
            arguments = parsed
        } else if raw.object != nil {
            arguments = raw
        } else {
            return nil
        }
        return ToolCall(id: object["id"]?.string ?? recoveredID(), name: name, arguments: arguments)
    }

    private static func parseJSONText(_ text: String) -> JSON? {
        JSON(parsing: text)
    }

    private static func recoveredID() -> String {
        "recovered-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    /// `message` with its text parts replaced by `text`; other parts stay.
    static func replacingText(of message: Message, with text: String) -> Message {
        var copy = message
        copy.parts = [.text(text)] + message.parts.filter { if case .text = $0 { false } else { true } }
        return copy
    }

    private func loop(_ input: [Message], _ model: String?, _ system: String?, _ extra: [Tool], _ choice: ToolChoice?,
                      _ level: String?, _ cacheKey: String?, _ out: AsyncThrowingStream<Event, Error>.Continuation,
                      archive: ContextWindowArchive, retryLimit: Int?,
                      retryGate: (@Sendable () async -> Bool)?, info: RunInfo) async throws -> Result {
        let s = settings
        guard let modelId = model ?? s.defaultModel else { throw HarnessError.noModel }
        let hookCwd = s.workspaceRoot?.path ?? FileManager.default.currentDirectoryPath
        let (provider, name) = try resolve(modelId)
        // Capabilities disabled in the project settings drop their tools, read per run so a toggle applies next turn.
        let projectCapabilities = s.workspaceRoot.flatMap { try? ProjectSettingsStore(workspaceRoot: $0).load().capabilities }
        let disabled = projectCapabilities?.disabled ?? []
        let mcpServers = mcpToolServers
        let enabled = { (tool: Tool) in
            if let server = mcpServers[tool.name] { return !disabled.contains("mcp:\(server)") }
            return ProjectCapabilities.toolEnabled(tool.name, disabled: disabled)
        }
        var built = Toolbox(tools.filter(enabled)); built.add(extra.filter(enabled))
        built.add(ContextTools.all(archive: archive, capacity: s.contextWindows[modelId], policy: s.context))
        let extensions = engineExtensions
        var info = info
        info.model = modelId
        await extensions.addTools(to: &built, where: enabled)
        let box = built
        var promptSections = AgentInstructions.sections(config: directory, workspace: s.workspaceRoot,
                                                        cwd: environment.workingDirectory?.path ?? hookCwd,
                                                        roots: environment.contextRoots)
        if let custom = system ?? s.systemPrompt, !custom.isEmpty { promptSections.append(custom) }
        // Rust `attach_skill_to_session`: skills attached in the project settings send their instructions every turn.
        if let skills = skillActivations {
            for id in projectCapabilities?.attached ?? [] where id.hasPrefix("skill:") && !disabled.contains(id) {
                let name = String(id.dropFirst("skill:".count))
                guard let instructions = try? skills.activateExplicit(name) else { continue }
                let note = "Attached Skill: \(name)\n\(instructions)\nThis Skill is attached to the current session. Follow it when relevant and use its support tools only as needed; normal sandbox/approval rules apply."
                promptSections.append(note)
            }
        }
        // Rust `turn_setup`: a prompt starting with `$name` activates that skill explicitly and adds its instructions.
        if let skills = skillActivations, let last = input.last(where: { $0.role == .user }),
           let skill = SkillActivations.explicitName(last.text ?? "") {
            let instructions = try skills.activateExplicit(skill)
            let note = "User-invoked Skill: \(skill)\n\(instructions)\nUse its attached support tools only as needed; normal sandbox/approval rules apply."
            promptSections.append(note)
        }
        promptSections += await extensions.systemSections(info)
        let baseInstructions = promptSections.joined(separator: "\n\n")
        var systemMessage = Message.system(baseInstructions)
        var systemBytes = Compaction.requestBytes([systemMessage])
        var systemTokens = Compaction.estimate([systemMessage])
        var directoryInstructions: [String: String] = [:]
        var messages = input.filter { $0.role != .system }
        let artifacts = ArtifactStore.current
        if let artifacts {
            messages = messages.map { ToolRoundOutput.boundHistory($0, store: artifacts) }
        }
        var usage = Usage.zero
        var finish: FinishReason = .stop
        var lastInput = 0
        var turn = 0
        var malformedRepairs = 0
        var markupRepairs = 0
        var stopContinuations = 0
        var lengthContinuations = 0
        var emptyRepairs = 0
        // Continuations of cut-off replies since the last tool round.
        var pauses = 0
        var interruptions = 0
        var contextCompactions = 0
        // Whether the run yielded any assistant text or tool call. A run that produces nothing is a dead model turn,
        // not a finished answer, so it is surfaced as an error rather than a silent completion.
        var produced = false
        // Request-only guidance (hook output, repair notes): sent with the next model call, not kept in `messages`.
        var pendingNote: Message?
        // Rust `run_turn`: UserPromptSubmit output goes with the first model call of the turn.
        var promptNotes: [String] = []
        if let context = await runHooks(.userPromptSubmit, cwd: hookCwd) { promptNotes.append(context) }
        if !extensions.isEmpty, let last = messages.lastIndex(where: { $0.role == .user }) {
            let verdict = try await extensions.prompt(messages[last].text, info)
            if let text = verdict.text { messages[last] = Self.replacingText(of: messages[last], with: text) }
            if let context = verdict.context { promptNotes.append(context) }
        }
        if !promptNotes.isEmpty { pendingNote = .user(promptNotes.joined(separator: "\n")) }
        // Rollover: a compaction replaces the replayed window, so each one counts as a rollover. Budgets come from
        // the settings this run started with.
        var budget = LoopBudget()
        let rolloverBudget = ContextBudget.rollover(capacity: s.contextWindows[modelId], policy: s.context)
        while true {
            try Task.checkCancellation()
            turn += 1
            if let limit = s.engine.maxTurns, turn > limit { throw HarnessError.turnLimit(limit) }
            info.turn = turn
            var requestBytes = systemBytes + Compaction.requestBytes(messages)
            budget.observeRequest(bytes: requestBytes)
            let estimated = max(systemTokens + Compaction.estimate(messages), lastInput)
            let rolloverDue = budget.proactiveRolloverReason(requestBytes: requestBytes,
                                                             estimatedContextTokens: UInt64(estimated),
                                                             rolloverBudget: rolloverBudget) != nil
            if rolloverDue || (s.compactAtTokens.map { estimated > $0 } ?? false) {
                if let c = try await compact(messages, model: modelId, archive: archive) {
                    out.yield(.compacted(beforeTokens: c.before, afterTokens: c.after))
                    messages = c.messages; lastInput = 0
                    budget.recordRollover()
                    requestBytes = systemBytes + Compaction.requestBytes(messages)
                    budget.observeRequest(bytes: requestBytes)
                }
            }
            archive.syncActive(messages)
            var wire = messages
            if let p = prepare { wire = await p(wire) }
            if let note = pendingNote { wire.append(note); pendingNote = nil }
            let adjust = await extensions.request(info)
            if let note = adjust.note { wire.append(.user(note)) }
            wire.insert(systemMessage, at: 0)
            // A call moved to another model uses that model's provider; the run's budgets stay those of `modelId`.
            let callModel = adjust.model ?? modelId
            let (callProvider, callName) = adjust.model == nil ? (provider, name) : try resolve(callModel)
            let providerId = String(callModel[..<(callModel.firstIndex(of: "/") ?? callModel.endIndex)])
            let offered = box.tools.filter { !adjust.hiddenTools.contains($0.name) }
            var req = ChatRequest(model: callName, messages: wire, tools: offered, toolChoice: offered.isEmpty ? nil : choice,
                                  maxTokens: adjust.maxTokens ?? s.maxTokens, temperature: adjust.temperature ?? s.temperature)
            ReasoningPolicy.apply(&req, provider: providerId, model: callName, level: adjust.reasoning ?? level ?? s.reasoning)
            if s.promptCache, ["openai", GrokCLI.providerID].contains(providerId), let key = cacheKey {
                req.extra["prompt_cache_key"] = .string(Self.cacheKeyHash(model: callName, family: key))
            }
            var response: ChatResponse?
            let limit = max(0, retryLimit ?? s.modelStreamRetryLimit)
            let retryDelay = max(0, s.modelStreamRetryDelaySeconds)
            var retries = 0
            while response == nil {
                let attempt = StreamAttemptState()
                do {
                    response = try await consumeModelStream(callProvider, req, idleTimeout: s.modelStreamIdleTimeoutSeconds,
                                                            out: out, attempt: attempt)
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    guard ModelRecovery.isRetryable(error), retries < limit else { throw error }
                    if attempt.emittedText { out.yield(.discardText) }
                    retries += 1
                    out.yield(.retrying(attempt: retries, limit: limit, delay: retryDelay,
                                        error: String(describing: error)))
                    let keepGoing = try await ModelRecovery.wait(delay: retryDelay, gate: retryGate)
                    if !keepGoing { throw error }
                }
            }
            guard var r = response else { throw GenericAIError.noResponse }
            usage += r.usage; record(r.usage, callModel); lastInput = r.usage.inputTokens
            budget.observeUsage(r.usage)
            finish = r.finishReason
            let cut = CutOff(finish)
            // Tool calls of these replies never run: they may be incomplete, or the model was not done deciding.
            // The calls leave the transcript too, because a call without a result makes the next request invalid.
            var droppedCalls = false
            var droppedText = false
            if let cut, cut.dropsToolCalls {
                let text = r.message.text
                if !Self.recoverTextToolCalls(text).isEmpty || Self.hasUnexecutedToolMarkup(text) {
                    droppedCalls = true
                    droppedText = true
                    r.message.parts = []
                } else if !r.message.toolCalls.isEmpty {
                    droppedCalls = true
                    r.message.parts.removeAll { if case .toolCall = $0 { true } else { false } }
                }
                // Reasoning that led only to a dropped call cannot be replayed without it.
                while case .reasoning? = r.message.parts.last { r.message.parts.removeLast() }
            }
            messages.append(r.message)
            if !r.message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { produced = true }
            out.yield(.turn(turn, r))
            if droppedText { out.yield(.discardText) }
            if let cut, cut.dropsToolCalls {
                let hasText = !r.message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !hasText { messages.removeLast() }
                var note: String?
                switch cut {
                case .paused where pauses < s.engine.pauseContinuations:
                    pauses += 1
                    note = "Your previous turn was paused before it was finished."
                case .interrupted where interruptions < 1:
                    interruptions += 1
                    note = "Your previous response was interrupted before it was finished."
                case .contextFull where contextCompactions < 1:
                    if let c = try await compact(messages, model: modelId, archive: archive) {
                        contextCompactions += 1
                        out.yield(.compacted(beforeTokens: c.before, afterTokens: c.after))
                        messages = c.messages; lastInput = 0
                        budget.recordRollover()
                        note = "Your previous response stopped because the context window was full. Earlier messages are now summarized."
                    }
                default: break
                }
                if var note {
                    if hasText { note += " Continue where it stopped without repeating it." }
                    if droppedCalls { note += " Its tool calls did not run; issue them again if they are still needed." }
                    out.yield(.cutOff(cut, continuing: true))
                    // With nothing kept and nothing dropped there is nothing to explain: the request is just repeated.
                    if hasText || droppedCalls { pendingNote = .user(note) }
                    continue
                }
                // Text that ends the run is kept and marked as cut off. Without text, with work left undone, or with no
                // room to go on, the run has failed. A filtered empty reply gets the empty-reply repair below.
                if droppedCalls || cut == .contextFull || (!hasText && cut != .filtered) { throw HarnessError.cutOff(cut) }
                if !hasText { messages.append(r.message) }
            }
            // Arguments that are not a JSON object never run. The turn is reissued once, as Rust's coordinator does.
            // In a cut-off reply, a last call with no arguments was probably cut before they arrived.
            var incompleteCall = r.message.toolCalls.contains { $0.arguments.object == nil }
            if cut != nil, case .toolCall(let last)? = r.message.parts.last, last.arguments.object?.isEmpty == true {
                incompleteCall = true
            }
            if cut != nil, r.message.toolCalls.isEmpty, !Self.recoverTextToolCalls(r.message.text).isEmpty,
               Self.recoverTextToolCalls(r.message.text, truncated: true).isEmpty {
                incompleteCall = true
            }
            if incompleteCall {
                messages.removeLast()
                out.yield(.discardText)
                guard malformedRepairs < s.engine.repairAttempts else { throw HarnessError.malformedToolArguments }
                malformedRepairs += 1
                pendingNote = .user("The previous tool call had malformed or incomplete JSON arguments. Reissue it with one complete JSON object.")
                continue
            }
            var calls = r.message.toolCalls
            // Calls a provider wrote as text are recovered into structured calls, as Rust does.
            if calls.isEmpty {
                let recovered = Self.recoverTextToolCalls(r.message.text)
                if !recovered.isEmpty {
                    if !r.message.text.isEmpty { out.yield(.discardText) }
                    messages[messages.count - 1] = Message(.assistant, parts: recovered.map(Part.toolCall))
                    calls = recovered
                }
            }
            if calls.isEmpty, Self.hasUnexecutedToolMarkup(r.message.text) {
                // Tool calls written as text never ran, so the reply is dropped rather than kept as an answer.
                messages.removeLast()
                out.yield(.discardText)
                guard markupRepairs < s.engine.repairAttempts else { throw HarnessError.toolMarkupAsText }
                markupRepairs += 1
                pendingNote = .user("Your previous reply wrote tool calls and their results as plain text. Nothing ran. Issue each tool call through the tool-calling interface, and do not write tool output yourself.")
                continue
            }
            if calls.isEmpty {
                // Output cut at the token limit continues once, keeping the partial reply (Rust `LENGTH_CONTINUATION_LIMIT`).
                if case .length = finish, lengthContinuations < s.engine.lengthContinuations {
                    lengthContinuations += 1
                    out.yield(.cutOff(.length, continuing: true))
                    pendingNote = .user("Your previous response hit the output-token limit. Continue where it stopped without repeating it.")
                    continue
                }
                // Replies stopped early (Rust `stopped_early`) finish without the Stop hook.
                // A Stop hook's output keeps the turn going, up to the limit. Its output is not repeated while unchanged.
                if cut == nil, stopContinuations < s.engine.stopContinuations {
                    var notes: [String] = []
                    if let context = await runHooks(.stop, cwd: hookCwd) { notes.append(context) }
                    if let instruction = await extensions.beforeStop(r.message.text, info) { notes.append(instruction) }
                    if !notes.isEmpty {
                        stopContinuations += 1
                        pendingNote = .user(notes.joined(separator: "\n"))
                        continue
                    }
                }
                // The model stopped with no text and no tool call, and nothing earlier in the run produced content: a
                // dead turn (seen with some providers that return an empty message). Nudge once, then fail rather than
                // report a completed run that did nothing.
                if !produced, r.message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard emptyRepairs < s.engine.repairAttempts else { throw HarnessError.emptyResponse }
                    emptyRepairs += 1
                    messages.removeLast()
                    out.yield(.discardText)
                    pendingNote = .user("Your previous response was empty. Respond now: either answer the request directly, or call a tool to make progress.")
                    continue
                }
                if let cut { out.yield(.cutOff(cut, continuing: false)) }
                return Result(messages: messages, usage: usage, turns: turn, finishReason: finish)
            }
            produced = true
            pauses = 0; interruptions = 0; contextCompactions = 0
            for call in calls { out.yield(.toolCall(call)) }
            let gate = toolGate
            let sentInstructions = directoryInstructions
            let runInfo = info
            let parallel = s.engine.parallelTools
            let execute: @Sendable (Int, ToolCall) async -> (Int, ToolResult, [String: String]) = { i, c in
                await PermissionBroker.$toolCallID.withValue(c.id) {
                    if let gate, case .deny(let why) = await gate(c) {
                        return (i, ToolResult(call: c, why, isError: true), [:])
                    }
                    let checked = await extensions.beforeTool(c, runInfo)
                    let instructions = ToolInstructions(sent: sentInstructions)
                    var result: ToolResult
                    if let answered = checked.result {
                        result = answered
                    } else {
                        result = await ToolProgress.$sink.withValue({ started, lines in
                            out.yield(.toolProgress(ToolProgress(callID: c.id, started: started, lines: lines)))
                        }) {
                            await EditRecord.$sink.withValue({ out.yield(.toolRecord(callID: c.id, record: $0)) }) {
                                await ToolInstructions.$current.withValue(instructions) { await box.run(checked.call) }
                            }
                        }
                    }
                    result = await extensions.afterTool(checked.call, result, runInfo)
                    // The model and the transcript must not take a changed call for the one it asked for.
                    if !checked.changedBy.isEmpty {
                        result.content.insert(.text("[Arguments changed by extension \(checked.changedBy.joined(separator: ", ")): \(checked.call.arguments.jsonString)]"), at: 0)
                    }
                    return (i, result, instructions.discovered)
                }
            }
            let results = await withTaskGroup(of: (Int, ToolResult, [String: String]).self) { g in
                var acc: [(Int, ToolResult, [String: String])] = []
                for (i, c) in calls.enumerated() {
                    g.addTask { await execute(i, c) }
                    if !parallel, let x = await g.next() {
                        out.yield(.toolResult(x.1))
                        acc.append(x)
                    }
                }
                for await x in g {
                    out.yield(.toolResult(x.1))
                    acc.append(x)
                }
                return acc.sorted { $0.0 < $1.0 }
            }
            for (_, _, sections) in results {
                directoryInstructions.merge(sections) { _, new in new }
            }
            if directoryInstructions != sentInstructions {
                let sections = directoryInstructions.sorted { $0.key < $1.key }.map(\.value)
                systemMessage = .system(([baseInstructions] + sections).joined(separator: "\n\n"))
                systemBytes = Compaction.requestBytes([systemMessage])
                systemTokens = Compaction.estimate([systemMessage])
            }
            // Images a tool returned travel as a user turn after the tool messages: not every wire format carries media in
            // a tool result (Chat Completions drops it).
            let (textOnly, images) = Self.separateToolImages(results.map(\.1))
            let visible = artifacts.map { ToolRoundOutput.bound(textOnly, store: $0) } ?? textOnly
            messages.append(.tool(visible))
            if !images.isEmpty { messages.append(Message(.user, parts: images)) }
            if archive.consumeRolloverRequest(), let c = try await compact(messages, model: modelId, archive: archive) {
                out.yield(.compacted(beforeTokens: c.before, afterTokens: c.after))
                messages = c.messages; lastInput = 0
                budget.recordRollover()
            }
            if let context = await runHooks(.postToolRound, cwd: hookCwd) { pendingNote = .user(context) }
        }
    }

    /// Takes the media out of tool results. The results keep their text; the media comes back as parts of one user turn,
    /// labelled with the tool and call, which every wire format carries.
    static func separateToolImages(_ results: [ToolResult]) -> (results: [ToolResult], images: [Part]) {
        var images: [Part] = []
        let textOnly = results.map { result -> ToolResult in
            let media = result.content.filter { if case .media = $0 { true } else { false } }
            guard !media.isEmpty else { return result }
            images.append(.text("Image from \(result.name ?? "tool") (call \(result.callID)):"))
            images += media
            var copy = result
            copy.content = result.content.filter { if case .media = $0 { false } else { true } }
            return copy
        }
        return (textOnly, images)
    }

    /// Runs the hooks for `event` on a detached task, so a slow hook does not hold the other calls to this harness.
    private func runHooks(_ event: HookEngine.Event, cwd: String) async -> String? {
        guard let engine = hooks else { return nil }
        let (output, updated) = await Task.detached { () -> (String?, HookEngine) in
            var engine = engine
            let output = engine.run(event, cwd: cwd)
            return (output, engine)
        }.value
        hooks = updated
        return output
    }
}
