import Foundation
import GenericAI
import YeetCore

/// `yeet doctor`, `run`, `agent` and `usage`, as in `src/cli.rs`. Model calls go through the native Swift harness instead
/// of the old Node bridge. `run` and `agent` stream to stdout themselves and return no lines.
extension CLICommands {
    static let runUsage = "Usage: yeet run [--model provider/model] [--image path] prompt"
    static let agentUsage =
        "Usage: yeet agent [--model provider/model] [--reasoning LEVEL] [--benchmark] [--json] [--timeout-seconds N] prompt"

    func doctor() throws -> [String] {
        try FileManager.default.createDirectory(at: config.directory, withIntermediateDirectories: true)
        let custom = ((try? config.providerConfigurations()) ?? []).map(\.id)
        var lines = [
            "yeet \(Self.version)",
            "runtime: \(Bundle.main.executableURL?.path ?? CommandLine.arguments.first ?? "yeet") (native Swift harness)",
            "config: \(config.directory.path)",
            "providers: \((Self.authProviders + custom).joined(separator: ", "))",
        ]
        #if os(Linux)
        lines.append("sandbox: \(FileManager.default.fileExists(atPath: "/sys/kernel/security/landlock") ? "landlock" : "unavailable (Landlock is not exposed by this kernel/container; sandboxed shell fails closed)")")
        #endif
        return lines
    }

    func usage(_ args: [String]) throws -> [String] {
        guard args.count <= 1 else { throw CLIError("Usage: yeet usage [codex|claude|gemini|provider]") }
        let providers = args.first.map { name in
            [["codex": "codex-cli", "google": "gemini"][name] ?? name]
        } ?? ["openai", "codex-cli", "claude-api", "claude", "gemini"]
        // The Swift harness does not read provider quota windows, so every provider reports them as unavailable.
        return providers.flatMap { provider -> [String] in
            let (signedIn, method) = authStatus(provider)
            return ["\(provider) · \(signedIn ? method : "none")", "  usage unavailable"]
        }
    }

    private static func readStandardInputPrompt() -> String {
        String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    func runModel(_ args: [String]) async throws -> [String] {
        var overrideModel: String?
        var words: [String] = []
        var imagePaths: [String] = []
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--model":
                guard index + 1 < args.count else {
                    throw CLIError("Usage: yeet run [--model provider/model] [--image path] [prompt]")
                }
                overrideModel = try ConfigStore.validateModelID(args[index + 1])
                index += 2
            case "--image":
                guard index + 1 < args.count else { throw CLIError("--image requires a path") }
                imagePaths.append(args[index + 1])
                index += 2
            default:
                words.append(args[index])
                index += 1
            }
        }
        guard let model = try overrideModel ?? config.model() else {
            throw CLIError("No model is configured. Run: yeet model set provider/model")
        }
        let prompt = words.isEmpty ? Self.readStandardInputPrompt() : words.joined(separator: " ")
        guard !prompt.isEmpty else { throw CLIError(Self.runUsage) }
        let images = try imagePaths.map(Self.image)
        let harness = Harness(settingsDirectory: config.directory)
        let message = Message(.user, parts: [.text(prompt)] + images.map { .media($0) })
        do {
            for try await event in await harness.run([message], model: model) {
                switch event {
                case .text(let chunk): Self.write(chunk)
                case .toolCall(let call): Self.write("\n[tool] \(call.name)\n")
                default: break
                }
            }
        } catch {
            throw CLIError(String(describing: error))
        }
        Self.write("\n")
        return []
    }

    private static func image(_ path: String) throws -> Media {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else { throw CLIError("could not read image \(path)") }
        let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
        guard let type = types[url.pathExtension.lowercased()] else {
            throw CLIError("unsupported image type: \(path) (use png, jpeg, gif or webp)")
        }
        return Media(.data(data), mimeType: type, filename: url.lastPathComponent)
    }

    /// Collects a run's streamed reply: the text since the last tool, or the last text before one.
    private final class AgentReply: @unchecked Sendable {
        private let lock = NSLock()
        private var current = ""
        private var last = ""
        private var outcome: RunOutcome?

        func update(_ update: RunUpdate) {
            lock.withLock {
                switch update {
                case .text(let chunk): current += chunk
                case .discardText: current = ""
                case .transcript:
                    if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { last = current }
                    current = ""
                case .settled(let value): outcome = value
                case .assistantStarted: break
                }
            }
        }

        var settled: RunOutcome? { lock.withLock { outcome } }
        var response: String {
            lock.withLock { current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? last : current }
        }
    }

    func runAgent(_ args: [String]) async throws -> [String] {
        var model: String?
        var reasoning: String?
        var benchmark = false
        var json = false
        var timeout = ProcessInfo.processInfo.environment["YEET_AGENT_TIMEOUT_SECONDS"].flatMap(UInt64.init) ?? 3600
        var words: [String] = []
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--model":
                guard index + 1 < args.count else { throw CLIError("--model requires provider/model") }
                model = try ConfigStore.validateModelID(args[index + 1])
                index += 2
            case "--reasoning":
                guard index + 1 < args.count else { throw CLIError("--reasoning requires a level") }
                reasoning = args[index + 1]
                index += 2
            case "--benchmark": benchmark = true; index += 1
            case "--json": json = true; index += 1
            case "--timeout-seconds":
                guard index + 1 < args.count else { throw CLIError("--timeout-seconds requires an integer") }
                guard let value = UInt64(args[index + 1]) else {
                    throw CLIError("invalid --timeout-seconds value: \(args[index + 1])")
                }
                timeout = value
                index += 2
            case "--":
                words += args[(index + 1)...]
                index = args.count
            case let option where option.hasPrefix("--"):
                throw CLIError("Unknown yeet agent option: \(option)")
            default:
                words.append(args[index])
                index += 1
            }
        }
        let prompt = words.isEmpty ? Self.readStandardInputPrompt() : words.joined(separator: " ")
        guard !prompt.isEmpty else { throw CLIError(Self.agentUsage) }

        let harness = await HarnessSetup.make(configDirectory: config.directory, workspace: workspace, interactive: false)
        harness.permissions.isAnswerable = true
        await harness.update { settings in
            if let model { settings.defaultModel = model }
            if let reasoning { settings.reasoning = reasoning }
        }
        let runner = SessionRunner(harness: harness, store: SessionStore(configDirectory: config.directory), workspace: workspace)
        let reply = AgentReply()
        let sessionID: String
        do {
            sessionID = try await runner.start(prompt) { reply.update($0) }
        } catch {
            throw CLIError("Headless agent failed to start: \(error)")
        }

        let started = Date()
        var answered: String?
        while reply.settled == nil {
            if let pending = harness.permissions.pending, pending.id != answered {
                answered = pending.id
                if benchmark {
                    harness.permissions.resolve(pending.id, .once)
                } else if isatty(STDIN_FILENO) == 0 {
                    runner.cancel()
                    throw CLIError("Headless agent is waiting for a permission and stdin is not a terminal. Run `yeet sandbox auto-approve on` or use --benchmark for an isolated benchmark container.")
                } else {
                    FileHandle.standardError.write(Data(
                        "yeet: permission requested: \(pending.operation): \(pending.target)\n\(pending.reason)\nAllow? [y/N] ".utf8))
                    let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                    harness.permissions.resolve(pending.id, ["y", "yes"].contains(answer) ? .once : .deny)
                }
            }
            if timeout > 0, Date().timeIntervalSince(started) >= Double(timeout) {
                runner.cancel()
                throw CLIError("Headless agent timed out after \(timeout) seconds")
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let response = reply.response
        var error: String?
        if case .failed(let message)? = reply.settled?.status { error = message }
        if json {
            let settings = await harness.settings
            let usage = await harness.usage
            let object: JSONValue = .object([
                JSONMember("response", .string(response)),
                JSONMember("model", settings.defaultModel.map(JSONValue.string) ?? .null),
                JSONMember("reasoning", settings.reasoning.map(JSONValue.string) ?? .null),
                JSONMember("sessionId", .string(sessionID)),
                JSONMember("tokenUsage", .object([
                    JSONMember("inputTokens", .integer(Int64(usage.inputTokens))),
                    JSONMember("outputTokens", .integer(Int64(usage.outputTokens))),
                    JSONMember("cachedInputTokens", .integer(Int64(usage.cachedInputTokens))),
                ])),
                JSONMember("creditUsage", .null),
                JSONMember("error", error.map(JSONValue.string) ?? .null),
            ])
            Self.write(String(decoding: object.compactData(), as: UTF8.self) + "\n")
        } else if !response.isEmpty {
            Self.write(response + "\n")
        }
        if let error, !error.trimmingCharacters(in: .whitespaces).isEmpty { throw CLIError(error) }
        return []
    }
}
