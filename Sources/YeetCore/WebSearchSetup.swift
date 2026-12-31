import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI

/// Port of Rust `web_search` setup/install/status: the managed search directory `<config>/search`,
/// provider health, connection tests, and the native/SearXNG/Agent-Reach installers.
public struct WebSearchPaths: Sendable {
    public let root: URL
    public init(configDirectory: URL) { root = configDirectory.appendingPathComponent("search") }

    var source: URL { root.appendingPathComponent("searxng-src") }
    var venv: URL { root.appendingPathComponent("venv") }
    var settings: URL { root.appendingPathComponent("settings.yml") }
    var log: URL { root.appendingPathComponent("searxng.log") }
    var agentReachVenv: URL { root.appendingPathComponent("agent-reach-venv") }
    var agentReachNode: URL { root.appendingPathComponent("agent-reach-node") }
    var agentReachMcporterConfig: URL { root.appendingPathComponent("agent-reach-mcporter.json") }
    var nativeMarker: URL { root.appendingPathComponent("native-exa.enabled") }
    var python: URL { venv.appendingPathComponent("bin/python") }
    var agentReachPython: URL { agentReachVenv.appendingPathComponent("bin/python") }
    var agentReachCLI: URL { agentReachVenv.appendingPathComponent("bin/agent-reach") }
    var managedMcporter: URL { agentReachNode.appendingPathComponent("node_modules/.bin/mcporter") }

    static func isFile(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && !dir.boolValue
    }
    public var searxngInstalled: Bool {
        Self.isFile(python) && Self.isFile(source.appendingPathComponent("searx/webapp.py")) && Self.isFile(settings)
    }
    public var agentReachInstalled: Bool {
        Self.isFile(agentReachPython) && Self.isFile(agentReachCLI) && Self.isFile(managedMcporter)
            && Self.isFile(agentReachMcporterConfig)
    }
    public var nativeInstalled: Bool { Self.isFile(nativeMarker) }
}

public enum WebSearchSetup {
    public static let defaultSearxngURL = "http://127.0.0.1:8888"
    static let agentReachURL = "https://github.com/Panniantong/agent-reach/archive/main.zip"
    static let exaMCPURL = "https://mcp.exa.ai/mcp"

    /// The search order for one backend setting. The bundled engines and a configured server are SearXNG; Exa is first
    /// unless SearXNG was asked for.
    public static func backend(_ setting: ServiceBackend?, searxngURL: URL?,
                               bundled: BundledSearXNG?) -> any WebSearchBackend {
        var searxng: [any WebSearchBackend] = []
        if let bundled { searxng.append(bundled) }
        if let searxngURL { searxng.append(SearXNGSearch(baseURL: searxngURL)) }
        let order: [any WebSearchBackend]
        switch setting {
        case .searxng: order = searxng.isEmpty ? [ExaSearch()] : searxng.reversed()
        case .agentReach: order = [ExaSearch()]
        default: order = [ExaSearch()] + searxng
        }
        return order.count == 1 ? order[0] : ChainedSearch(order)
    }

    // MARK: status

    public static func status(settings: WebBackendSettings, configDirectory: URL) async -> JSONValue {
        let paths = WebSearchPaths(configDirectory: configDirectory)
        let env = ProcessInfo.processInfo.environment
        let url = [settings.searxngURL, env["YEET_SEARXNG_URL"]]
            .compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? defaultSearxngURL
        let running = await probe(url)
        let agentInstalled = paths.agentReachInstalled || agentReachOnPath()
        let searxInstalled = paths.searxngInstalled
        let nativeInstalled = paths.nativeInstalled
        var mcp = JSONValue.null
        if settings.backend == .mcp {
            var failure: String?
            do {
                let (client, tools) = try await connect(settings.server, configDirectory: configDirectory)
                await client.shutdown()
                let missing = missingWebTools(tools.map(\.name))
                if !missing.isEmpty { failure = "MCP server is missing required tools: \(missing.joined(separator: ", "))" }
            } catch { failure = describe(error) }
            mcp = health(installed: nil, connectivity: failure == nil ? "connected" : "unavailable", error: failure)
        }
        let bundled = BundledSearXNG.locate() != nil
        let selected: String? = switch settings.backend {
        case .mcp: "mcp"
        case .builtin where nativeInstalled: "exa"
        case .agentReach: "agent-reach"
        case .builtin where agentInstalled: "agent-reach"
        case .searxng: "searxng"
        default: running || searxInstalled ? "searxng" : nil
        }
        let fallback: Bool? = settings.backend != .builtin ? false : (bundled ? true : running ? nil : false)
        return .object([
            JSONMember("backend", .string(settings.backend.serialName)),
            JSONMember("server", .string(settings.server)),
            JSONMember("selectedProvider", selected.map(JSONValue.string) ?? .null),
            JSONMember("fallbackAvailable", fallback.map(JSONValue.bool) ?? .null),
            JSONMember("native", health(installed: nativeInstalled, connectivity: "unknown",
                                        error: nativeInstalled ? nil : "Run yeet install web to enable native search.")),
            JSONMember("agentReach", health(installed: agentInstalled, connectivity: "unknown",
                                            error: agentInstalled ? nil : "Install Agent-Reach or configure another search provider.")),
            JSONMember("searxng", health(
                installed: searxInstalled, connectivity: running ? "connected" : "unavailable",
                error: running ? nil : searxInstalled ? "SearXNG is installed but not running."
                    : "No SearXNG instance responded; install it or configure an endpoint.")),
            JSONMember("bundledSearxng", health(installed: bundled, connectivity: "unknown",
                                                error: bundled ? nil : "This build has no bundled SearXNG folder.")),
            JSONMember("searxngUrl", .string(url)),
            JSONMember("mcp", mcp),
            JSONMember("path", .string(paths.root.path)),
        ])
    }

    static func health(installed: Bool?, connectivity: String, error: String?) -> JSONValue {
        .object([
            JSONMember("installed", installed.map(JSONValue.bool) ?? .null),
            JSONMember("connectivity", .string(connectivity)),
            JSONMember("error", error.map(JSONValue.string) ?? .null),
        ])
    }

    public static func missingWebTools(_ names: [String]) -> [String] {
        ["web_search", "web_read"].filter { !names.contains($0) }
    }

    /// A SearXNG instance answers `/config` with an `engines` array.
    static func probe(_ base: String) async -> Bool {
        var trimmed = base
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed + "/config") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let code = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(code),
              let value = try? JSONValue(parsing: data), case .array = value["engines"] else { return false }
        return true
    }

    static func agentReachOnPath() -> Bool { commandAvailable("mcporter") && commandAvailable("agent-reach") }

    static func connect(_ server: String, configDirectory: URL) async throws -> (MCPClient, [Tool]) {
        guard let config = MCPConfigStore(configDirectory: configDirectory).load().first(where: { $0.name == server }) else {
            throw WebError("MCP server '\(server)' is not configured")
        }
        return try await MCPConnections.open(config).get()
    }

    static func describe(_ error: Error) -> String {
        (error as? CustomStringConvertible)?.description ?? error.localizedDescription
    }

    // MARK: test

    /// Runs a real search with the configured provider. Nothing is installed.
    public static func test(settings: WebBackendSettings, configDirectory: URL) async throws -> String {
        let query = "Yeet web search connection test"
        if settings.backend == .mcp {
            let (client, tools) = try await connect(settings.server, configDirectory: configDirectory)
            defer { Task { await client.shutdown() } }
            let missing = missingWebTools(tools.map(\.name))
            if !missing.isEmpty {
                throw WebError("MCP server \(settings.server) is missing \(missing.joined(separator: ", "))")
            }
            let parts: [Part]
            do { parts = try await client.callTool("web_search", ["query": .string(query), "maxResults": 1]) }
            catch { throw WebError("MCP search test failed: \(describe(error))") }
            if parts.isEmpty { throw WebError("MCP search test returned no content") }
            return "MCP server \(settings.server) answered the search test."
        }
        let request = WebSearchRequest(maxResults: 1)
        let searxURL = URL(string: settings.searxngURL
            ?? ProcessInfo.processInfo.environment["YEET_SEARXNG_URL"] ?? defaultSearxngURL)
        var attempts: [(String, any WebSearchBackend)] = []
        let bundled = BundledSearXNG.locate().map { ("bundled searxng", $0 as any WebSearchBackend) }
        let server = searxURL.map { ("searxng", SearXNGSearch(baseURL: $0) as any WebSearchBackend) }
        switch settings.backend {
        case .searxng: attempts = [server, bundled].compactMap { $0 }
        case .agentReach: attempts = [("exa", ExaSearch())]
        default: attempts = [("exa", ExaSearch())] + [bundled, server].compactMap { $0 }
        }
        var failures: [String] = []
        for (name, backend) in attempts {
            do {
                _ = try await backend.search(query, request)
                let fallback = failures.isEmpty ? "" : " (fallback: \(failures.joined(separator: "; ")))"
                return "Search test succeeded using \(name)\(fallback)."
            } catch {
                failures.append("\(name): \(describe(error))")
            }
        }
        throw WebError("web search failed: \(failures.joined(separator: "; "))")
    }

    // MARK: install / remove

    public static func install(_ target: String, configDirectory: URL) throws -> String {
        let paths = WebSearchPaths(configDirectory: configDirectory)
        switch target {
        case "all", "native":
            try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
            try Data("1\n".utf8).write(to: paths.nativeMarker)
            return "Native Exa web search enabled. No additional dependencies are required; run `yeet search test` to check connectivity."
        case "searxng", "searx": return try installSearxng(paths)
        case "agent-reach", "agent_reach", "exa": return try installAgentReach(paths)
        default: throw WebError("unknown search install target '\(target)'")
        }
    }

    static func installSearxng(_ paths: WebSearchPaths) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
        if fm.fileExists(atPath: paths.source.appendingPathComponent(".git").path) {
            try run(["git", "-C", paths.source.path, "pull", "--ff-only"], "update SearXNG source")
        } else {
            if fm.fileExists(atPath: paths.source.path) { try fm.removeItem(at: paths.source) }
            try run(["git", "clone", "--depth", "1", "https://github.com/searxng/searxng.git", paths.source.path], "clone SearXNG")
        }
        if !WebSearchPaths.isFile(paths.python) {
            try run([systemPython, "-m", "venv", paths.venv.path], "create SearXNG virtual environment")
        }
        try run([paths.python.path, "-m", "pip", "install", "--upgrade", "pip", "setuptools", "wheel", "pyyaml", "msgspec",
                 "typing-extensions", "pybind11"], "prepare SearXNG Python environment")
        try run([paths.python.path, "-m", "pip", "install", "--use-pep517", "--no-build-isolation", "-e", paths.source.path],
                "install SearXNG")
        let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let settings = "use_default_settings: true\n\ngeneral:\n  debug: false\n  instance_name: \"Yeet Search\"\n\nsearch:\n  safe_search: 0\n  formats:\n    - html\n    - json\n\nserver:\n  secret_key: \"\(secret)\"\n  bind_address: \"127.0.0.1\"\n  port: 8888\n  limiter: false\n  public_instance: false\n  image_proxy: false\n"
        try Data(settings.utf8).write(to: paths.settings)
        return "SearXNG installed at \(paths.root.path). Web search is attached by default in new projects and starts lazily on the first search."
    }

    static func installAgentReach(_ paths: WebSearchPaths) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
        if !WebSearchPaths.isFile(paths.agentReachPython) {
            try run([systemPython, "-m", "venv", paths.agentReachVenv.path], "create Agent-Reach virtual environment")
        }
        let python = paths.agentReachPython.path
        try run([python, "-m", "pip", "install", "--upgrade", "pip"], "prepare Agent-Reach Python environment")
        try run([python, "-m", "pip", "install", "--upgrade", agentReachURL], "install Agent-Reach")
        try fm.createDirectory(at: paths.agentReachNode, withIntermediateDirectories: true)
        let npm = ProcessInfo.processInfo.environment["YEET_NPM"] ?? "npm"
        try run([npm, "install", "--prefix", paths.agentReachNode.path, "mcporter"], "install Agent-Reach mcporter backend")
        let config = JSONValue.object([JSONMember("mcpServers", .object([
            JSONMember("exa", .object([JSONMember("baseUrl", .string(exaMCPURL))])),
        ]))])
        try config.prettyData().write(to: paths.agentReachMcporterConfig)
        return "Agent-Reach + Exa installed at \(paths.agentReachVenv.path). web_search now prefers Agent-Reach automatically and falls back to SearXNG."
    }

    public static func remove(_ target: String, configDirectory: URL) async throws -> String {
        let paths = WebSearchPaths(configDirectory: configDirectory)
        let fm = FileManager.default
        func delete(_ urls: [URL]) throws {
            for url in urls where fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        switch target {
        case "all":
            try await ensureSearxngStopped()
            try delete([paths.root])
            return "Removed managed web search files from \(paths.root.path)."
        case "searxng", "searx":
            try await ensureSearxngStopped()
            try delete([paths.source, paths.venv, paths.settings, paths.log])
            return "Removed managed SearXNG backend."
        case "native":
            try delete([paths.nativeMarker])
            return "Disabled native Exa web search."
        case "agent-reach", "agent_reach", "exa":
            try delete([paths.agentReachVenv, paths.agentReachNode, paths.agentReachMcporterConfig])
            return "Removed managed Agent-Reach backend."
        default: throw WebError("unknown search remove target '\(target)'")
        }
    }

    static func ensureSearxngStopped() async throws {
        if ProcessInfo.processInfo.environment["YEET_SEARXNG_URL"] == nil, await probe(defaultSearxngURL) {
            throw WebError("A SearXNG instance is still running at \(defaultSearxngURL). Close the Yeet process that owns it before removing the managed installation.")
        }
    }

    static var systemPython: String { ProcessInfo.processInfo.environment["YEET_PYTHON"] ?? "python3" }

    /// Runs an installer step with a 180 second deadline, as Rust `run` does.
    static func run(_ command: [String], _ purpose: String) throws {
        let process = HostCommand.process(command[0], Array(command.dropFirst()))
        do { try process.run() } catch { throw WebError("\(purpose): \(describe(error))") }
        let deadline = Date().addingTimeInterval(180)
        while process.isRunning {
            if Date() >= deadline {
                process.terminate()
                process.waitUntilExit()
                throw WebError("\(purpose) timed out after 180 seconds; check your network connection and try again")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.terminationStatus == 127 { throw WebError("\(purpose): \(command[0]) was not found") }
        if process.terminationStatus != 0 { throw WebError("\(purpose) failed with exit status: \(process.terminationStatus)") }
    }

    static func commandAvailable(_ name: String) -> Bool {
        if name.contains("/") { return WebSearchPaths.isFile(URL(fileURLWithPath: name)) }
        return HostCommand.find(name) != nil
    }
}
