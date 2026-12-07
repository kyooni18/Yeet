import Foundation
import YeetCore

/// A failure `yeet` prints as `<prefix>: <message>`. Rust prints a handled failure as `yeet: <message>`, but an unknown
/// subcommand as `Error: <message>`, because it is returned to `main` rather than handled in `cli::run`.
public struct CLIError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public let prefix: String

    init(_ message: String, prefix: String = "yeet") {
        self.message = message
        self.prefix = prefix
    }

    public var description: String { "\(prefix): \(message)" }
}

/// The subcommands of `src/cli.rs` that work on config, files and sessions: `theme`, `model`, `provider`, `skill` (list only),
/// `extension`, `cache` and `memory`.
/// Each returns the lines `yeet` prints, so the executable and the tests share one path. Other subcommands depend on
/// modules that are not ported yet, so they are refused by name rather than guessed at.
public struct CLICommands {
    /// The crate version from Yeet's Cargo.toml, printed by `help` and `version`.
    public static let version = "0.2.6"

    /// Subcommands `src/cli.rs` dispatches that are not ported yet. They are refused by name, not as unknown.
    private static let unportedCommands: Set<String> = [
        "mcpserver", "search", "sandbox",
    ]

    public let config: ConfigStore
    /// The directory `yeet` was started in. Project extensions, `.yeet` settings and sessions are read from here.
    public let workspace: URL

    public init(
        config: ConfigStore,
        workspace: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) {
        self.config = config
        self.workspace = workspace.resolvingSymlinksInPath()
    }

    /// `yeet mcp list|add-stdio|add-http|remove|tools`, on `<config>/mcp.json`. OAuth login is not ported.
    func mcp(_ arguments: [String]) async throws -> [String] {
        let store = MCPConfigStore(configDirectory: config.directory)
        let rest = Array(arguments.dropFirst())
        switch arguments.first ?? "list" {
        case "list":
            let servers = store.load()
            guard !servers.isEmpty else { return ["No MCP servers are configured."] }
            return servers.map { server in
                switch server.transport {
                case .stdio(let command, let args, _, _): "\(server.name)  stdio  \(([command] + args).joined(separator: " "))"
                case .http(let url, _): "\(server.name)  http  \(url.absoluteString)"
                }
            }
        case "add-stdio":
            guard rest.count >= 2 else { throw CLIError("Usage: yeet mcp add-stdio name command [args...]") }
            try store.set(MCPServerConfiguration(name: rest[0], transport: .stdio(
                command: rest[1], arguments: Array(rest.dropFirst(2)), environment: [:], directory: nil)))
            return ["Added MCP server \(rest[0])."]
        case "add-http":
            guard rest.count >= 2, let url = URL(string: rest[1]), ["http", "https"].contains(url.scheme ?? "") else {
                throw CLIError("Usage: yeet mcp add-http name url [--header Name=Value]...")
            }
            var headers: [String: String] = [:]
            var index = 2
            while index < rest.count {
                guard rest[index] == "--header", index + 1 < rest.count, let eq = rest[index + 1].firstIndex(of: "=") else {
                    throw CLIError("Usage: yeet mcp add-http name url [--header Name=Value]...")
                }
                headers[String(rest[index + 1][..<eq])] = String(rest[index + 1][rest[index + 1].index(after: eq)...])
                index += 2
            }
            try store.set(MCPServerConfiguration(name: rest[0], transport: .http(url: url, headers: headers)))
            return ["Added MCP server \(rest[0])."]
        case "remove":
            guard let name = rest.first else { throw CLIError("Usage: yeet mcp remove name") }
            return try store.remove(name) ? ["Removed MCP server \(name)."] : ["No MCP server named \(name)."]
        case "tools":
            let servers = store.load().filter { rest.first == nil || $0.name == rest.first }
            guard !servers.isEmpty else { return ["No MCP servers are configured."] }
            let connections = MCPConnections()
            let tools = await connections.connect(servers)
            var lines: [String] = []
            for status in await connections.statuses {
                lines.append(status.connected ? "\(status.name): \(status.toolCount) tools" : "\(status.name): \(status.error ?? "not connected")")
            }
            lines += tools.map { "  \($0.name)  \($0.description)" }
            await connections.closeAll()
            return lines
        case "login", "logout":
            throw CLIError("'mcp \(arguments[0])' is not ported to the Swift harness yet")
        case let other:
            throw CLIError("Unknown mcp command: \(other)")
        }
    }

    /// The providers `yeet auth status` lists, in Rust's order.
    static let authProviders = ["openai", "codex-cli", "anthropic", "claude", "claude-api", "gemini", "gemini-web",
                                "openrouter", "mistral", "antigravity"]
    static let authEnvKeys = ["openai": "OPENAI_API_KEY", "anthropic": "ANTHROPIC_API_KEY", "claude-api": "ANTHROPIC_API_KEY",
                              "gemini": "GEMINI_API_KEY", "openrouter": "OPENROUTER_API_KEY", "mistral": "MISTRAL_API_KEY"]

    private var credentialsURL: URL { config.directory.appendingPathComponent("credentials.json") }

    private func readCredentials() -> [String: Any] {
        guard let data = try? Data(contentsOf: credentialsURL),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["version": 1, "providers": [String: Any]()]
        }
        return o
    }

    private func writeCredentials(_ o: [String: Any]) throws {
        try FileManager.default.createDirectory(at: config.directory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: credentialsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credentialsURL.path)
    }

    /// Every listed provider with `(authenticated, method)`, for `auth status` and the TUI's Authentication dialog.
    public func authStatuses() -> [(provider: String, authenticated: Bool, method: String)] {
        Self.authProviders.map { let (ok, m) = authStatus($0); return ($0, ok, m) }
    }

    /// Saves `key` as the provider's api-key record in credentials.json.
    public func saveAPIKey(_ key: String, for p: String) throws {
        var o = readCredentials()
        var providers = (o["providers"] as? [String: Any]) ?? [:]
        providers[p] = ["type": "api-key", "value": key, "source": "manual", "createdAt": ISO8601DateFormatter().string(from: Date())]
        o["providers"] = providers
        if o["version"] == nil { o["version"] = 1 }
        try writeCredentials(o)
    }

    /// Signs a provider out: the ChatGPT sign-in for codex-cli/openai, and its credentials.json record.
    public func logout(_ raw: String) throws {
        let p = ["codex", "openai-oauth"].contains(raw) ? CodexCLI.providerID : raw
        if p == CodexCLI.providerID || raw == "openai" { try? CodexLogin.logout(directory: CodexCLI.directory) }
        var o = readCredentials()
        var providers = (o["providers"] as? [String: Any]) ?? [:]
        if providers.removeValue(forKey: p) != nil {
            o["providers"] = providers
            if p == "gemini-web" { o.removeValue(forKey: "oauthClients") }
            try writeCredentials(o)
        }
    }

    /// `(authenticated, method)` for one provider, as the TS bridge's `status`.
    private func authStatus(_ p: String) -> (Bool, String) {
        let env = ProcessInfo.processInfo.environment
        if p == CodexCLI.providerID { return (CodexCLI.isSignedIn, CodexCLI.isSignedIn ? "browser" : "none") }
        if let record = (readCredentials()["providers"] as? [String: Any])?[p] as? [String: Any] {
            return (true, record["source"] as? String == "browser" ? "browser" : "api-key")
        }
        if p == "claude", env["CLAUDE_CODE_OAUTH_TOKEN"] != nil { return (true, "browser") }
        if let k = Self.authEnvKeys[p], let v = env[k], !v.isEmpty { return (true, "environment") }
        return (false, "none")
    }

    /// `yeet auth status|set-key|login|logout [provider]`, as the Rust CLI.
    func auth(_ arguments: [String]) async throws -> [String] {
        let rest = Array(arguments.dropFirst())
        func canonical(_ p: String) -> String { ["codex", "openai-oauth"].contains(p) ? CodexCLI.providerID : p }
        func line(_ p: String) -> String {
            let (ok, method) = authStatus(p)
            return "\(p): \(ok ? "authenticated" : "not authenticated") via \(method)"
        }
        switch arguments.first ?? "status" {
        case "status":
            if let p = rest.first { return [line(canonical(p))] }
            return Self.authProviders.map(line)
        case "set-key":
            guard let raw = rest.first else { throw CLIError("Usage: printf key | yeet auth set-key provider") }
            let p = canonical(raw)
            let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw CLIError("Usage: printf key | yeet auth set-key provider") }
            try saveAPIKey(key, for: p)
            return ["\(p): authenticated"]
        case "login":
            var noBrowser = false, provider: String?
            for word in rest {
                if word == "--no-browser" { noBrowser = true }
                else if word.hasPrefix("-") || provider != nil {
                    throw CLIError("Unknown login option: \(word). Usage: yeet auth login provider [--no-browser]")
                } else { provider = word }
            }
            guard let raw = provider else { throw CLIError("Usage: yeet auth login provider [--no-browser]") }
            let env = ProcessInfo.processInfo.environment
            if env["SSH_CONNECTION"] != nil || env["SSH_TTY"] != nil { noBrowser = true }
            let p = raw == "openai" ? CodexCLI.providerID : canonical(raw)
            switch p {
            case CodexCLI.providerID: break
            case "claude":
                if noBrowser {
                    throw CLIError("Headless Claude login is managed by Claude Code. Run `claude auth login` on this host or set CLAUDE_CODE_OAUTH_TOKEN.")
                }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                task.arguments = ["claude", "auth", "login"]
                try task.run(); task.waitUntilExit()
                guard task.terminationStatus == 0 else { throw CLIError("claude auth login failed") }
                return ["claude: authenticated via browser"]
            case "claude-api":
                return [line(p)]
            default:
                throw CLIError("Browser authentication is not available for provider \(p) in this build; use `printf key | yeet auth set-key \(p)`")
            }
            try await CodexLogin.login(directory: CodexCLI.directory, openBrowser: !noBrowser) { url in
                guard noBrowser else { return }
                let port = url.query.flatMap { URLComponents(string: "?" + $0)?.queryItems?.first { $0.name == "redirect_uri" }?.value }
                    .flatMap { URL(string: $0)?.port }
                var text = "Open this sign-in URL in a browser on your local machine:\n\n\(url.absoluteString)\n\n"
                if let port {
                    text += """
                    The callback listener is on this host at 127.0.0.1:\(port).
                    For SSH, run this in a LOCAL terminal before signing in (replace USER@HOST):

                    ssh -N -L \(port):127.0.0.1:\(port) USER@HOST

                    Or, without a tunnel: after signing in, copy the full localhost redirect URL
                    from your browser's address bar (even if the page fails to load), then run
                    curl --noproxy '*' 'PASTE_FULL_REDIRECT_URL_HERE' in a second SSH shell.
                    Keep the URL private. Leave this login running until it completes.

                    """
                } else {
                    text += "Leave this login running; it will finish after you approve in the browser.\n"
                }
                FileHandle.standardError.write(Data(text.utf8))
            }
            return ["\(raw): authenticated via browser"]
        case "logout":
            guard let raw = rest.first else { throw CLIError("Usage: yeet auth logout provider") }
            try logout(raw)
            return ["\(raw): logged out"]
        case let other:
            throw CLIError("Usage: yeet auth [status|set-key|login|logout] ... (unknown: \(other))")
        }
    }

    /// `yeet install|uninstall [targets]` and `yeet install status`, as Rust's install.rs. Only `binary` and `remote` are
    /// ported; the others name the command that replaces them.
    func install(_ arguments: [String], uninstall: Bool) throws -> [String] {
        let env = ProcessInfo.processInfo.environment
        let prefix = URL(fileURLWithPath: env["YEET_PREFIX"] ?? env["PREFIX"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local").path)
        let target = prefix.appendingPathComponent("bin/yeet")
        let fm = FileManager.default
        if arguments.first == "status" {
            return ["prefix=\(prefix.path)", "binary=\(fm.fileExists(atPath: target.path) ? "installed" : "missing")",
                    "runtime=not-needed", computerUseStatus()]
        }
        if arguments.isEmpty || ["help", "--help", "-h"].contains(arguments[0]) {
            return ["Usage: yeet \(uninstall ? "uninstall" : "install") [binary|runtime|web|mcp|remote|computer-use|all]..."]
        }
        var targets: [String] = []
        for word in arguments {
            switch word {
            case "all": targets += uninstall ? ["computer-use", "mcp", "web", "runtime", "binary"]
                                             : ["binary", "runtime", "web", "mcp", "computer-use"]
            case "binary", "runtime", "web", "web-search", "search", "mcp", "remote", "computer-use": targets.append(word)
            default:
                throw CLIError("unknown component '\(word)'; expected binary, runtime, web, mcp, remote, computer-use, or all")
            }
        }
        var lines: [String] = []
        for t in targets {
            switch t {
            case "binary":
                if uninstall {
                    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target); lines.append("Removed Yeet binary from \(target.path)") }
                    else { lines.append("Yeet binary is not installed at \(target.path)") }
                    continue
                }
                let source = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() ?? source
                if exe.path == target.resolvingSymlinksInPath().path {
                    lines.append("Yeet binary already installed at \(target.path)"); continue
                }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let staging = target.deletingLastPathComponent().appendingPathComponent(".yeet.install-\(getpid())")
                try? fm.removeItem(at: staging)
                try fm.copyItem(at: exe, to: staging)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
                if rename(staging.path, target.path) != 0 {
                    try? fm.removeItem(at: staging)
                    throw CLIError("could not install \(target.path): \(String(cString: strerror(errno)))")
                }
                lines.append("Installed Yeet binary to \(target.path)")
            case "runtime":
                lines.append("The Swift harness needs no separate runtime")
            case "remote":
                lines.append("Yeet Remote ships in the yeet binary; run `yeet remote` to start it")
            case "computer-use":
                lines.append(uninstall ? try uninstallComputerUse() : try installComputerUse())
            case "web", "web-search", "search", "mcp":
                lines.append("'\(t)' is not ported to the Swift harness yet; skipped")
            default: break
            }
        }
        return lines
    }

    /// Runs one subcommand. `arguments` are the words after the program name, as `cli::run` receives them.
    public func run(_ arguments: [String]) async throws -> [String] {
        let rest = Array(arguments.dropFirst())
        switch arguments.first ?? "help" {
        case "-h", "--help", "help":
            return ["yeet \(Self.version)", ""] + CLIHelp.text.components(separatedBy: "\n")
        case "-v", "--version", "version":
            return [Self.version]
        case "theme": return try theme(rest)
        case "model": return try model(rest)
        case "provider", "providers", "endpoint", "endpoints":
            if rest.first == "models" { return try await providerModels(Array(rest.dropFirst())) }
            return try provider(rest)
        case "skill", "skills": return try skill(rest)
        case "extension", "extensions":
            return try ExtensionCLI(config: config, workspace: workspace).run(rest)
        case "cache":
            return try await cache(rest)
        case "memory", "memories":
            return try await memory(rest)
        case "mcp":
            return try await mcp(rest)
        case "install": return try install(rest, uninstall: false)
        case "uninstall": return try install(rest, uninstall: true)
        case "auth":
            return try await auth(rest)
        case "doctor": return try doctor()
        case "update": return try await update(rest)
        case "run": return try await runModel(rest)
        case "agent": return try await runAgent(rest)
        case "usage": return try await usage(rest)
        case let command where Self.unportedCommands.contains(command):
            throw CLIError("'\(command)' is not ported to the Swift harness yet")
        case let command:
            throw CLIError("Unknown command: \(command)", prefix: "Error")
        }
    }

    /// `yeet cache [latest|SESSION_ID]`: the prompt-cache report of one session of this workspace. The tasks log is
    /// summarized first, and the debates log is used only when the tasks log holds no attempts, as `cache_report.rs` does.
    private func cache(_ args: [String]) async throws -> [String] {
        guard args.count <= 1 else { throw CLIError("Usage: yeet cache [latest|SESSION_ID]") }
        let store = SessionStore(configDirectory: config.directory)
        let sessions = try await store.list(workspace: workspace)
        let requested = args.first ?? "latest"
        let match = requested == "latest" ? sessions.first : sessions.first(where: { $0.id == requested })
        guard let session = match else {
            throw CLIError("No matching Yeet session for this workspace")
        }

        var report = CacheTelemetry.summarizeAgentEvents(
            try await store.readEventLog(sessionId: session.id, stream: .tasks))
        if Self.attemptCount(report) == 0 {
            let debate = CacheTelemetry.summarizeDebateEvents(
                try await store.readEventLog(sessionId: session.id, stream: .debates))
            if Self.attemptCount(debate) > 0 {
                report = debate
            }
        }
        report = Self.withSessionFields(report, session)
        return String(decoding: report.prettyData(), as: UTF8.self).components(separatedBy: "\n")
    }

    /// `yeet memory`: prints the usage for no arguments, `help` or `--help`. `reconcile` retries the eligible committed runs
    /// of this workspace's sessions into the memory store and prints how many were captured. It never backfills history from
    /// before whole-session capture was enabled. The other `memory` subcommands are not ported yet.
    private func memory(_ args: [String]) async throws -> [String] {
        if args.isEmpty || args == ["help"] || args == ["--help"] {
            return MemoryHelp.text.components(separatedBy: "\n")
        }
        guard args == ["reconcile"] else {
            throw CLIError("Usage: yeet memory reconcile (other memory subcommands are not ported yet)")
        }
        let sessions = SessionStore(configDirectory: config.directory)
        let store = try MemoryStore(directory: config.directory.appendingPathComponent("memory", isDirectory: true))
        let captured = try await store.reconcileWorkspace(sessions: sessions, workspace: workspace)
        let report = JSONValue.object([
            JSONMember("captured", .integer(Int64(captured))),
            JSONMember("historicalBackfill", .bool(false)),
        ])
        return String(decoding: report.prettyData(), as: UTF8.self).components(separatedBy: "\n")
    }

    /// The `attempts` count of a cache report, or zero when the report has none.
    private static func attemptCount(_ report: JSONValue) -> UInt64 {
        switch report["attempts"] {
        case .unsignedInteger(let value)?: return value
        case .integer(let value)?: return UInt64(max(0, value))
        default: return 0
        }
    }

    /// Adds `sessionId`, `title` and `model` after the report's own members, replacing a member of the same name in place.
    private static func withSessionFields(_ report: JSONValue, _ session: SessionSummary) -> JSONValue {
        guard case .object(var members) = report else { return report }
        let fields = [
            JSONMember("sessionId", .string(session.id)),
            JSONMember("title", .string(session.title)),
            JSONMember("model", .string(session.model)),
        ]
        for field in fields {
            if let index = members.firstIndex(where: { $0.key == field.key }) {
                members[index] = field
            } else {
                members.append(field)
            }
        }
        return .object(members)
    }

    /// `yeet provider models [id]`: asks providers for their models now and merges them into `model-catalog.json`, as
    /// the model picker does. A custom endpoint's `context_length` reaches the agent's context budget this way, without
    /// opening the TUI or the web UI.
    private func providerModels(_ args: [String]) async throws -> [String] {
        guard args.count <= 1 else { throw CLIError("Usage: yeet provider models [id]") }
        let harness = Harness(settingsDirectory: config.directory)
        let discovered = await harness.discoverModels().filter { args.isEmpty || $0.provider == args[0] }
        guard !discovered.isEmpty else {
            return [args.first.map { "No models from \($0). Is the endpoint running?" } ?? "No models discovered."]
        }
        var merged = Dictionary(((try? config.modelCatalogCache()) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for model in discovered where model.contextLength != nil || merged[model.id] == nil { merged[model.id] = model }
        try config.setModelCatalogCache(merged.values.sorted { $0.id < $1.id })
        return discovered.sorted { $0.id < $1.id }.map { "\($0.id)\t\($0.contextLength.map(String.init) ?? "-")" }
    }

    /// `yeet provider [list|add|set|remove|delete]`: the custom OpenAI-compatible endpoints saved in `config.json`. The
    /// output and usage text are those of `provider()` in `src/cli.rs`.
    private func provider(_ args: [String]) throws -> [String] {
        switch args.first ?? "list" {
        case "list":
            let providers = try config.providerConfigurations()
            if providers.isEmpty {
                return ["No custom API endpoints are configured."]
            }
            return providers.map { entry in
                "\(entry.id)\t\(entry.baseUrl)\(entry.requireApiKey == true ? "\trequires-api-key" : "")"
            }
        case "add", "set":
            guard args.count >= 3 else {
                throw CLIError("Usage: yeet provider add id base-url [--require-api-key] [--header Name=Value]")
            }
            var requireApiKey = false
            var headers: [String: String] = [:]
            var index = 3
            while index < args.count {
                switch args[index] {
                case "--require-api-key":
                    requireApiKey = true
                    index += 1
                case "--header":
                    guard index + 1 < args.count,
                          let separator = args[index + 1].firstIndex(of: "=")
                    else {
                        throw CLIError("--header requires Name=Value")
                    }
                    let pair = args[index + 1]
                    headers[String(pair[..<separator])] = String(pair[pair.index(after: separator)...])
                    index += 2
                case let other:
                    throw CLIError("Unknown provider option: \(other)")
                }
            }
            let saved: ProviderConfiguration
            do {
                saved = try config.setProviderConfiguration(ProviderConfiguration(
                    id: args[1],
                    baseUrl: args[2],
                    headers: headers.isEmpty ? nil : headers,
                    requireApiKey: requireApiKey
                ))
            } catch let error as ConfigError {
                throw Self.harnessError(error)
            }
            return ["\(saved.id)\t\(saved.baseUrl)"]
        case "remove", "delete":
            guard args.count == 2 else { throw CLIError("Usage: yeet provider remove id") }
            let removed: Bool
            do {
                removed = try config.removeProviderConfiguration(id: args[1])
            } catch let error as ConfigError {
                throw Self.harnessError(error)
            }
            return [removed ? "removed" : "not found"]
        default:
            throw CLIError("Usage: yeet provider [list|add id base-url|remove id|models [id]]")
        }
    }

    /// Rust prints a failure from the provider harness with an `Error:` prefix after `yeet:`, unlike its own usage errors.
    private static func harnessError(_ error: ConfigError) -> CLIError {
        CLIError("Error: \(error.description)")
    }

    /// `yeet skill [list]`: the skills visible from this workspace, one `name<TAB>description` line each. The subcommands that
    /// read or change skill files still run in the sidecar, so they are refused by name.
    private func skill(_ args: [String]) throws -> [String] {
        let sub = args.first ?? "list"
        switch sub {
        case "list":
            let registry = SkillRegistry.fromEnvironment(configDirectory: config.directory, projectRoot: workspace)
            do {
                return try registry.list().map { "\($0.name)\t\($0.description)" }
            } catch let error as SkillError {
                throw CLIError("Error: \(error.description)")
            }
        case "show", "read", "validate", "install", "remove", "uninstall":
            throw CLIError("'skill \(sub)' is not ported to the Swift harness yet")
        default:
            throw CLIError("Usage: yeet skill [list|show|read|validate|install|remove] ...")
        }
    }

    private func theme(_ args: [String]) throws -> [String] {
        switch args.first ?? "get" {
        case "get":
            let settings = try config.themeSettings()
            return [
                "appearance: \(settings.appearance ?? "auto")",
                "dark: \(settings.dark ?? "yeet")",
                "light: \(settings.light ?? "adwaita")",
            ]
        case "list":
            return ThemeResources.catalog.map { "\($0.appearance)\t\($0.id)\t\($0.label)" }
        case "set":
            // `set NAME` applies to both modes. `set MODE NAME` applies to one mode.
            guard args.count == 2 || args.count == 3 else { throw CLIError(Self.themeSetUsage) }
            let mode = args.count == 2 ? "both" : args[1]
            let value = args.count == 2 ? args[1] : args[2]
            if mode != "both" && (value == "dark" || value == "light") {
                throw CLIError(Self.themeSetUsage)
            }
            try config.setTheme(mode: mode, value: value)
            return ["\(mode): \(value)"]
        case "appearance":
            let appearance = args.dropFirst().first ?? "auto"
            try config.setAppearance(appearance)
            return [appearance]
        default:
            throw CLIError(
                "Usage: yeet theme [get|list|set [dark|light|both] NAME_OR_PATH|appearance [auto|dark|light]]"
            )
        }
    }

    private static let themeSetUsage = "Usage: yeet theme set [dark|light|both] NAME_OR_PATH"

    private func model(_ args: [String]) throws -> [String] {
        switch args.first ?? "get" {
        case "get":
            let current = try config.model()
            return [current ?? "<not set>"]
        case "set":
            guard args.count > 1 else { throw CLIError("Usage: yeet model set provider/model") }
            return [try config.setModel(args[1])]
        case "context":
            return try modelContext(Array(args.dropFirst()))
        default:
            throw CLIError("Usage: yeet model [get|set provider/model|context ...]")
        }
    }

    private func modelContext(_ args: [String]) throws -> [String] {
        switch args.first ?? "get" {
        case "get":
            let model = try targetModel(args.dropFirst().first)
            if let length = try config.contextLengthOverride(model: model) {
                return ["\(model)\t\(length)\tmanual"]
            }
            if let length = try config.contextLength(model: model) {
                return ["\(model)\t\(length)\tauto"]
            }
            return ["\(model)\tunknown\tauto"]
        case "set":
            let model: String
            let value: String
            if args.count >= 3 {
                model = try ConfigStore.validateModelID(args[1])
                value = args[2]
            } else if args.count == 2 {
                model = try targetModel(nil)
                value = args[1]
            } else {
                throw CLIError("Usage: yeet model context set [provider/model] length")
            }
            let length = try ConfigStore.parseContextLength(value)
            try config.setContextLengthOverride(model: model, length: length)
            return ["\(model)\t\(length)\tmanual"]
        case "auto", "reset":
            let model = try targetModel(args.dropFirst().first)
            try config.setContextLengthOverride(model: model, length: nil)
            return ["\(model)\tauto"]
        default:
            throw CLIError(
                "Usage: yeet model context [get [provider/model]|set [provider/model] length|auto [provider/model]]"
            )
        }
    }

    /// The model named on the command line, or the configured one when none is named.
    private func targetModel(_ value: String?) throws -> String {
        if let value {
            return try ConfigStore.validateModelID(value)
        }
        guard let model = try config.model() else {
            throw CLIError("No model is configured")
        }
        return model
    }
}
