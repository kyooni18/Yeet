import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI
import YeetCore

/// `yeet doctor`, `update`, `run`, `agent` and `usage`, ported from `src/cli.rs` and `src/update.rs`. Providers run in-process
/// through `Harness` instead of the old Node bridge.
extension CLICommands {
    // MARK: doctor

    func doctor() throws -> [String] {
        try config.ensure()
        let custom = ((try? config.providerConfigurations()) ?? []).map(\.id)
        return [
            "yeet \(Self.version)",
            "runtime: in-process (Swift)",
            "config: \(config.directory.path)",
            "providers: \((Self.authProviders + custom).joined(separator: ", "))",
        ]
    }

    // MARK: update

    func update(_ args: [String]) async throws -> [String] {
        let checkOnly: Bool
        switch args {
        case []: checkOnly = false
        case ["check"], ["--check"]: checkOnly = true
        default: throw CLIError("Usage: yeet update [check]")
        }
        let env = ProcessInfo.processInfo.environment
        var repository = "kyooni18/Yeet"
        if let value = env["YEET_UPDATE_REPOSITORY"] ?? env["YEET_REPO"] {
            let trimmed = value.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard trimmed.split(separator: "/").count == 2 else {
                throw CLIError("YEET_UPDATE_REPOSITORY must be owner/repository")
            }
            repository = trimmed
        }
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Yeet self-updater", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let token = env["GITHUB_TOKEN"]?.trimmingCharacters(in: .whitespaces), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) } catch {
            throw CLIError("GET \(url.absoluteString) failed: \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw CLIError("GET \(url.absoluteString) failed: HTTP \(status)") }
        guard let tag = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["tag_name"] as? String else {
            throw CLIError("parse latest Yeet release metadata")
        }
        guard let latest = SemVer(tag) else { throw CLIError("invalid Yeet release tag \"\(tag)\"") }
        let current = SemVer(Self.version)!
        if latest <= current { return ["Yeet \(current) is up to date (latest: \(latest))."] }
        if checkOnly { return ["Yeet \(latest) is available (current: \(current))."] }

        // install.sh at the release tag downloads, verifies and installs the release bundle for this OS/arch.
        let prefix = env["YEET_PREFIX"] ?? env["PREFIX"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local").path
        #if os(Windows)
        let script = "irm 'https://raw.githubusercontent.com/\(repository)/\(tag)/install.ps1' | iex"
        let task = HostCommand.process("powershell.exe", ["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script])
        #else
        let script = "curl -fsSL 'https://raw.githubusercontent.com/\(repository)/\(tag)/install.sh' | sh"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        #endif
        var childEnv = env
        childEnv["YEET_VERSION"] = tag
        childEnv["YEET_REPO"] = repository
        childEnv["YEET_PREFIX"] = prefix
        childEnv["PREFIX"] = prefix
        task.environment = childEnv
        do { try task.run() } catch { throw CLIError("run Yeet release installer: \(error)") }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CLIError("Yeet release installer failed") }
        return ["Updated Yeet to \(latest)."]
    }

    // MARK: run

    func runModel(_ args: [String]) async throws -> [String] {
        let usage = "Usage: yeet run [--model provider/model] [--image path] [prompt]"
        var overrideModel: String?, prompt: [String] = [], imagePaths: [String] = []
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--model":
                guard index + 1 < args.count else { throw CLIError(usage) }
                overrideModel = try ConfigStore.validateModelID(args[index + 1]); index += 2
            case "--image":
                guard index + 1 < args.count else { throw CLIError("--image requires a path") }
                imagePaths.append(args[index + 1]); index += 2
            default:
                prompt.append(args[index]); index += 1
            }
        }
        guard let model = try overrideModel ?? config.model() else {
            throw CLIError("No model is configured. Run: yeet model set provider/model")
        }
        let text = prompt.isEmpty ? Self.readStdinPrompt() : prompt.joined(separator: " ")
        guard !text.isEmpty else { throw CLIError("Usage: yeet run [--model provider/model] [--image path] prompt") }
        let images = try imagePaths.map { path -> Media in
            do { return try Media(contentsOf: URL(fileURLWithPath: path)) } catch {
                throw CLIError("read image \(path): \(error.localizedDescription)")
            }
        }
        let harness = Harness(settingsDirectory: config.directory)
        let message = Message(.user, parts: [.text(text)] + images.map { .media($0) })
        do {
            for try await event in await harness.run([message], model: model) {
                switch event {
                case .text(let chunk): Self.writeStdout(chunk)
                case .toolCall(let call): Self.writeStdout("\n[tool] \(call.name)\n")
                case .cutOff(let cut, continuing: false): FileHandle.standardError.write(Data("\n\(cut).\n".utf8))
                default: break
                }
            }
        } catch {
            Self.writeStdout("\n")
            throw CLIError("\(error)")
        }
        return [""]
    }

    // MARK: agent

    func runAgent(_ args: [String]) async throws -> [String] {
        var model: String?, reasoning: String?, benchmark = false, json = false, streaming = false
        var timeout = ProcessInfo.processInfo.environment["YEET_AGENT_TIMEOUT_SECONDS"].flatMap { UInt64($0) } ?? 3600
        var parts: [String] = []
        var index = 0
        loop: while index < args.count {
            switch args[index] {
            case "--model":
                guard index + 1 < args.count else { throw CLIError("--model requires provider/model") }
                model = try ConfigStore.validateModelID(args[index + 1]); index += 2
            case "--reasoning":
                guard index + 1 < args.count else { throw CLIError("--reasoning requires a level") }
                reasoning = args[index + 1]; index += 2
            case "--benchmark": benchmark = true; index += 1
            case "--json": json = true; index += 1
            case "--stream-json": json = true; streaming = true; index += 1
            case "--timeout-seconds":
                guard index + 1 < args.count else { throw CLIError("--timeout-seconds requires an integer") }
                guard let value = UInt64(args[index + 1]) else {
                    throw CLIError("invalid --timeout-seconds value: \(args[index + 1])")
                }
                timeout = value; index += 2
            case "--":
                parts += args[(index + 1)...]; break loop
            case let option where option.hasPrefix("--"):
                throw CLIError("Unknown yeet agent option: \(option)")
            default:
                parts.append(args[index]); index += 1
            }
        }
        let prompt = parts.isEmpty ? Self.readStdinPrompt() : parts.joined(separator: " ")
        guard !prompt.isEmpty else {
            throw CLIError("Usage: yeet agent [--model provider/model] [--reasoning LEVEL] [--benchmark] [--json|--stream-json] [--timeout-seconds N] prompt")
        }

        if benchmark {
            // An isolated benchmark container runs unrestricted and never stops for a permission.
            try SandboxPolicyStore(workspaceRoot: workspace).save(.unlimited)
        }
        let harness = await HarnessSetup.make(configDirectory: config.directory, workspace: workspace, interactive: false)
        if let model { await harness.update { $0.defaultModel = model } }
        if let reasoning { await harness.update { $0.reasoning = reasoning } }
        // A headless run shows what extensions say; it takes one prompt, so it does not take theirs.
        await harness.extensionHost?.setActionHandler { action in
            let text: String? = switch action {
            case .notice(let text, _): text
            case .submit(_, let id): "Extension \(id): submit is not available in a headless run."
            case .cancel: nil
            }
            if let text { FileHandle.standardError.write(Data("\(text)\n".utf8)) }
        }
        // Permission requests are answered here from the terminal; a benchmark run refuses them at once.
        harness.permissions.isAnswerable = !benchmark
        let store = SessionStore(configDirectory: config.directory)
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        let outcome = AgentOutcome()
        let events = streaming ? AgentEventWriter() : nil
        let interrupt = InterruptSignals()
        defer { interrupt.restore() }
        let sessionID = try await runner.start(prompt, goalMode: benchmark ? false : nil) { update in
            switch update {
            case .transcript(let conversation): events?.write(conversation)
            case .settled(let result): outcome.set(result)
            default: break
            }
        }

        let started = Date()
        var answered: String?
        var failure: String?
        var seen = Usage.zero
        while outcome.get() == nil {
            if let events {
                let usage = await harness.usage
                if usage != seen { seen = usage; events.write(usage: Self.tokens(usage)) }
            }
            if interrupt.signalNumber != nil {
                runner.cancel()
                break
            }
            if let pending = harness.permissions.pending, pending.id != answered {
                guard isatty(STDIN_FILENO) == 1 else {
                    runner.cancel()
                    failure = "Headless agent is waiting for a permission and stdin is not a terminal. Run `yeet sandbox auto-approve on` or use --benchmark for an isolated benchmark container."
                    break
                }
                let granted = await Self.askPermission(subject: "\(pending.operation): \(pending.target)", reason: pending.reason,
                                                       interrupt: interrupt)
                harness.permissions.resolve(pending.id, granted ? .once : .deny)
                answered = pending.id
            }
            if timeout > 0, Date().timeIntervalSince(started) >= Double(timeout) {
                runner.cancel()
                failure = "Headless agent timed out after \(timeout) seconds"
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if let number = interrupt.signalNumber {
            // The run saves its partial reply as it settles. Commands it left in the background stop with it.
            for _ in 0..<500 where outcome.get() == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            await harness.shutdownShellJobs()
            FileHandle.standardError.write(Data("yeet: interrupted\n".utf8))
            exit(128 + number)
        }
        if let failure {
            for _ in 0..<500 where outcome.get() == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            await harness.shutdownShellJobs()
            throw CLIError(failure)
        }

        let session = try? await store.load(sessionID)
        // The last reply is saved when the run settles, after its last snapshot.
        if let session { events?.write(session.conversation) }
        let response = session?.conversation.reversed().lazy.compactMap { entry -> String? in
            guard entry["kind"]?["type"] == .string("assistant"),
                  case .string(let content)? = entry["kind"]?["content"],
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return content
        }.first ?? ""
        var error: String?
        if case .failed(let message)? = outcome.get()?.status { error = message }

        if let cutOff = outcome.get()?.cutOff { FileHandle.standardError.write(Data("\(cutOff)\n".utf8)) }

        var lines: [String] = []
        if json {
            let usage = await harness.usage
            let reasoningLevel = await harness.settings.reasoning
            let object: JSONValue = .object((streaming ? [JSONMember("type", .string("result"))] : []) + [
                JSONMember("response", .string(response)),
                JSONMember("model", session.map { .string($0.model) } ?? .null),
                JSONMember("reasoning", reasoningLevel.map { .string($0) } ?? .null),
                JSONMember("sessionId", .string(sessionID)),
                JSONMember("tokenUsage", Self.tokens(usage)),
                JSONMember("creditUsage", await harness.estimatedCostUSD.map { .double($0) } ?? .null),
                JSONMember("error", error.map { .string($0) } ?? .null),
            ])
            lines.append(String(decoding: object.compactData(), as: UTF8.self))
        } else if !response.isEmpty {
            lines.append(response)
        }
        if let error, !error.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.forEach { print($0) }
            throw CLIError(error)
        }
        return lines
    }

    private static func tokens(_ usage: Usage) -> JSONValue {
        .object([
            JSONMember("inputTokens", .integer(Int64(usage.inputTokens))),
            JSONMember("outputTokens", .integer(Int64(usage.outputTokens))),
            JSONMember("cachedInputTokens", .integer(Int64(usage.cachedInputTokens))),
            JSONMember("cacheWriteTokens", .integer(Int64(usage.cacheWriteTokens))),
            JSONMember("reasoningTokens", .integer(Int64(usage.reasoningTokens))),
        ])
    }

    private static func askPermission(subject: String, reason: String, interrupt: InterruptSignals) async -> Bool {
        var text = "yeet: permission requested: \(subject)\n"
        if !reason.isEmpty { text += "  \(reason)\n" }
        text += "Allow? [y/N] "
        FileHandle.standardError.write(Data(text.utf8))
        #if !os(Windows)
        // Ctrl-C must end the wait too, so read only once a line is there.
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while poll(&input, 1, 0) == 0 {
            if interrupt.signalNumber != nil { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #endif
        let answer = await Task.detached { readLine() ?? "" }.value
        return ["y", "yes"].contains(answer.trimmingCharacters(in: .whitespaces).lowercased())
    }

    // MARK: usage

    func usage(_ args: [String]) async throws -> [String] {
        guard args.count <= 1 else { throw CLIError("Usage: yeet usage [codex|claude|gemini|provider]") }
        let providers = args.first.map { [["codex": "codex-cli", "google": "gemini"][$0] ?? $0] }
            ?? ["openai", "codex-cli", "claude-api", "claude", "gemini"]
        var lines: [String] = []
        for provider in providers {
            let usage = await ProviderUsage.fetch(provider, configDirectory: config.directory)
            lines.append("\(usage.provider) · \(usage.source)\(usage.plan.map { " · plan \($0)" } ?? "")")
            if usage.windows.isEmpty {
                lines.append("  \(usage.message ?? "usage unavailable")")
                continue
            }
            for w in usage.windows {
                lines.append("  \(w.label): \(w.remainingPercent)% left · \(w.usedPercent)% used\(w.resetsAt.map { " · resets \($0)" } ?? "")")
            }
        }
        return lines
    }

    // MARK: helpers

    static func readStdinPrompt() -> String {
        String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func writeStdout(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }
}

/// The settled outcome of an agent run, set from the runner's callback.
private final class AgentOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var value: RunOutcome?
    func set(_ outcome: RunOutcome) { lock.withLock { value = outcome } }
    func get() -> RunOutcome? { lock.withLock { value } }
}

/// `major.minor.patch`, with an optional leading `v`; pre-release suffixes are ignored.
struct SemVer: Comparable, CustomStringConvertible {
    let parts: [Int]
    init?(_ text: String) {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("v") { value.removeFirst() }
        let core = value.split(separator: "-").first.map(String.init) ?? value
        let numbers = core.split(separator: ".").map { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 != nil }) else { return nil }
        parts = numbers.map { $0! }
    }
    static func < (a: SemVer, b: SemVer) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
    var description: String { parts.map(String.init).joined(separator: ".") }
}
