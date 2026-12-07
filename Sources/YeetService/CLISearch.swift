import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI
import YeetCore

/// `yeet search ...`, as `run_cli` in `src/web_search.rs`. Exa runs in-process, so `install native` only records the
/// marker; SearXNG and Agent-Reach are still managed installs under `<config>/search`.
extension CLICommands {
    static let searchUsage =
        "Usage: yeet search [backend [builtin|mcp [SERVER]]|install [all|searxng|agent-reach]|status|test|path|remove [all|searxng|agent-reach]]"
    static let searxngDefaultURL = "http://127.0.0.1:8888"

    private struct SearchPaths {
        let root: URL
        var source: URL { root.appendingPathComponent("searxng-src") }
        var venv: URL { root.appendingPathComponent("venv") }
        var settings: URL { root.appendingPathComponent("settings.yml") }
        var log: URL { root.appendingPathComponent("searxng.log") }
        var agentReachVenv: URL { root.appendingPathComponent("agent-reach-venv") }
        var agentReachNode: URL { root.appendingPathComponent("agent-reach-node") }
        var agentReachConfig: URL { root.appendingPathComponent("agent-reach-mcporter.json") }
        var nativeMarker: URL { root.appendingPathComponent("native-exa.enabled") }
        static func python(_ venv: URL) -> URL {
            #if os(Windows)
            venv.appendingPathComponent("Scripts/python.exe")
            #else
            venv.appendingPathComponent("bin/python")
            #endif
        }
        var searxngInstalled: Bool {
            let fm = FileManager.default
            return fm.fileExists(atPath: Self.python(venv).path)
                && fm.fileExists(atPath: source.appendingPathComponent("searx/webapp.py").path)
                && fm.fileExists(atPath: settings.path)
        }
        var agentReachInstalled: Bool { FileManager.default.fileExists(atPath: Self.python(agentReachVenv).path) }
    }

    private var searchPaths: SearchPaths { SearchPaths(root: config.directory.appendingPathComponent("search", isDirectory: true)) }

    func search(_ args: [String]) async throws -> [String] {
        do {
            return try await searchCommand(args)
        } catch let error as ProjectSettingsError {
            throw CLIError(String(describing: error))
        }
    }

    private func searchCommand(_ args: [String]) async throws -> [String] {
        let store = try ProjectSettingsStore(workspaceRoot: workspace)
        switch args.first ?? "status" {
        case "backend":
            let web = try store.load().web
            guard args.count > 1 else {
                return [web.backend.serialName + (web.backend == .mcp ? " \(web.server)" : "")]
            }
            guard args.count <= 3 else { throw CLIError("Usage: yeet search backend [builtin|mcp [SERVER]]") }
            try store.saveWebBackend(try ServiceBackend.parse(args[1]), server: args.count > 2 ? args[2] : nil)
            let saved = try store.load().web
            return ["web backend=\(saved.backend.serialName)" + (saved.backend == .mcp ? " server=\(saved.server)" : "")]
        case "install":
            guard try store.load().web.backend != .mcp else {
                throw CLIError("yeet search install is only available with backend=builtin")
            }
            return [try installSearch(args.count > 1 ? args[1] : "all")]
        case "status":
            return String(decoding: await searchStatus(try store.load().web).prettyData(), as: UTF8.self)
                .components(separatedBy: "\n")
        case "test":
            return [try await testSearch(try store.load().web)]
        case "path":
            return [searchPaths.root.path]
        case "remove", "uninstall":
            guard try store.load().web.backend != .mcp else {
                throw CLIError("yeet search remove is only available with backend=builtin")
            }
            return [try await removeSearch(args.count > 1 ? args[1] : "all")]
        default:
            throw CLIError(Self.searchUsage)
        }
    }

    private func searxngURL(_ web: WebBackendSettings) -> String {
        [web.searxngURL, ProcessInfo.processInfo.environment["YEET_SEARXNG_URL"]]
            .compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? Self.searxngDefaultURL
    }

    private static func probe(_ base: String) async -> Bool {
        guard let url = URL(string: base.hasSuffix("/") ? "\(base)config" : "\(base)/config") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = "GET"
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private static func health(installed: Bool?, connectivity: String, error: String?) -> JSONValue {
        .object([
            JSONMember("installed", installed.map(JSONValue.bool) ?? .null),
            JSONMember("connectivity", .string(connectivity)),
            JSONMember("error", error.map(JSONValue.string) ?? .null),
        ])
    }

    private func searchStatus(_ web: WebBackendSettings) async -> JSONValue {
        let paths = searchPaths
        let url = searxngURL(web)
        let running = await Self.probe(url)
        let agentInstalled = paths.agentReachInstalled
        let searxInstalled = paths.searxngInstalled
        var mcp: JSONValue = .null
        if web.backend == .mcp {
            let error = await mcpSearchProblem(web.server)
            mcp = Self.health(installed: nil, connectivity: error == nil ? "connected" : "unavailable", error: error)
        }
        let selected: String? = switch web.backend {
        case .mcp: "mcp"
        case .builtin: "exa"
        case .agentReach: "agent-reach"
        case .searxng: "searxng"
        }
        let fallback: JSONValue = web.backend != .builtin ? .bool(false) : (running || searxInstalled ? .null : .bool(false))
        return .object([
            JSONMember("backend", .string(web.backend.serialName)),
            JSONMember("server", .string(web.server)),
            JSONMember("selectedProvider", selected.map(JSONValue.string) ?? .null),
            JSONMember("fallbackAvailable", fallback),
            // Exa is built into the Swift harness, so native search is always installed.
            JSONMember("native", Self.health(installed: true, connectivity: "unknown", error: nil)),
            JSONMember("agentReach", Self.health(installed: agentInstalled, connectivity: "unknown",
                                                 error: agentInstalled ? nil : "Install Agent-Reach or configure another search provider.")),
            JSONMember("searxng", Self.health(
                installed: searxInstalled, connectivity: running ? "connected" : "unavailable",
                error: running ? nil : searxInstalled ? "SearXNG is installed but not running; it will start on demand."
                    : "No SearXNG instance responded; install it or configure an endpoint.")),
            JSONMember("searxngUrl", .string(url)),
            JSONMember("mcp", mcp),
            JSONMember("path", .string(paths.root.path)),
        ])
    }

    /// Nil when the MCP server is reachable and offers both `web_search` and `web_read`.
    private func mcpSearchProblem(_ name: String) async -> String? {
        do {
            let tools = try await withSearchServer(name) { client in try await client.request("tools/list") }
            let names = Set((tools["tools"]?.array ?? []).compactMap { $0["name"]?.string })
            let missing = ["web_read", "web_search"].filter { !names.contains($0) }
            return missing.isEmpty ? nil : "MCP server is missing required tools: \(missing.joined(separator: ", "))"
        } catch {
            return String(describing: error)
        }
    }

    private func withSearchServer<T>(_ name: String, _ body: (MCPClient) async throws -> T) async throws -> T {
        guard let server = MCPConfigStore(configDirectory: config.directory).load().first(where: { $0.name == name }) else {
            throw CLIError("Unknown MCP server: \(name)")
        }
        let client = try await MCPConnections.client(server)
        do {
            let value = try await body(client)
            await client.close()
            return value
        } catch {
            await client.close()
            throw error
        }
    }

    private func testSearch(_ web: WebBackendSettings) async throws -> String {
        let query = "Yeet web search connection test"
        if web.backend == .mcp {
            if let problem = await mcpSearchProblem(web.server), problem.hasPrefix("MCP server is missing") {
                throw CLIError(problem.replacingOccurrences(of: "MCP server is missing required tools:", with: "MCP server \(web.server) is missing"))
            }
            let value = try await withSearchServer(web.server) { client in
                try await client.request("tools/call", ["name": "web_search", "arguments": ["query": .string(query), "maxResults": 1]])
            }
            if value["isError"]?.bool == true { throw CLIError("MCP search test failed: \(value.jsonString)") }
            if (value["content"]?.array ?? []).isEmpty, value["structuredContent"] == nil {
                throw CLIError("MCP search test returned no content")
            }
            return "MCP server \(web.server) answered the search test."
        }
        let request = WebSearchRequest(maxResults: 1)
        let searx = URL(string: searxngURL(web)).map { SearXNGSearch(baseURL: $0) }
        do {
            switch web.backend {
            case .searxng:
                guard let searx else { throw CLIError("Invalid SearXNG URL: \(searxngURL(web))") }
                _ = try await searx.search(query, request)
                return "Search test succeeded using searxng."
            default:
                do {
                    _ = try await ExaSearch().search(query, request)
                    return "Search test succeeded using exa."
                } catch let exa {
                    guard web.backend == .builtin, let searx else { throw exa }
                    _ = try await searx.search(query, request)
                    return "Search test succeeded using searxng (fallback: \(exa))."
                }
            }
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError(String(describing: error))
        }
    }

    private func installSearch(_ target: String) throws -> String {
        let paths = searchPaths
        let fm = FileManager.default
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let environment = ProcessInfo.processInfo.environment
        let python = environment["YEET_PYTHON"] ?? "python3"
        switch target {
        case "all", "native":
            try Data("1\n".utf8).write(to: paths.nativeMarker)
            return "Native Exa web search enabled. No additional dependencies are required; run `yeet search test` to check connectivity."
        case "searxng", "searx":
            if fm.fileExists(atPath: paths.source.appendingPathComponent(".git").path) {
                try Self.searchTool(["git", "-C", paths.source.path, "pull", "--ff-only"], "update SearXNG source")
            } else {
                if fm.fileExists(atPath: paths.source.path) { try fm.removeItem(at: paths.source) }
                try Self.searchTool(["git", "clone", "--depth", "1", "https://github.com/searxng/searxng.git", paths.source.path],
                                    "clone SearXNG")
            }
            let venvPython = SearchPaths.python(paths.venv).path
            if !fm.fileExists(atPath: venvPython) {
                try Self.searchTool([python, "-m", "venv", paths.venv.path], "create SearXNG virtual environment")
            }
            try Self.searchTool([venvPython, "-m", "pip", "install", "--upgrade", "pip", "setuptools", "wheel", "pyyaml",
                                 "msgspec", "typing-extensions", "pybind11"], "prepare SearXNG Python environment")
            try Self.searchTool([venvPython, "-m", "pip", "install", "--use-pep517", "--no-build-isolation", "-e", paths.source.path],
                                "install SearXNG")
            let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try Data("""
            use_default_settings: true

            general:
              debug: false
              instance_name: "Yeet Search"

            search:
              safe_search: 0
              formats:
                - html
                - json

            server:
              secret_key: "\(secret)"
              bind_address: "127.0.0.1"
              port: 8888
              limiter: false
              public_instance: false
              image_proxy: false

            """.utf8).write(to: paths.settings)
            return "SearXNG installed at \(paths.root.path). Web search is attached by default in new projects and starts lazily on the first search."
        case "agent-reach", "agent_reach", "exa":
            let venvPython = SearchPaths.python(paths.agentReachVenv).path
            if !fm.fileExists(atPath: venvPython) {
                try Self.searchTool([python, "-m", "venv", paths.agentReachVenv.path], "create Agent-Reach virtual environment")
            }
            try Self.searchTool([venvPython, "-m", "pip", "install", "--upgrade", "pip"], "prepare Agent-Reach Python environment")
            try Self.searchTool([venvPython, "-m", "pip", "install", "--upgrade",
                                 "https://github.com/Panniantong/agent-reach/archive/main.zip"], "install Agent-Reach")
            try fm.createDirectory(at: paths.agentReachNode, withIntermediateDirectories: true)
            try Self.searchTool([environment["YEET_NPM"] ?? "npm", "install", "--prefix", paths.agentReachNode.path, "mcporter"],
                                "install Agent-Reach mcporter backend")
            let mcporter: JSONValue = .object([JSONMember("mcpServers", .object([
                JSONMember("exa", .object([JSONMember("baseUrl", .string(ExaSearch.endpoint.absoluteString))])),
            ]))])
            try mcporter.prettyData().write(to: paths.agentReachConfig)
            return "Agent-Reach + Exa installed at \(paths.agentReachVenv.path). web_search now prefers Agent-Reach automatically and falls back to SearXNG."
        default:
            throw CLIError("unknown search install target '\(target)'")
        }
    }

    private func removeSearch(_ target: String) async throws -> String {
        let paths = searchPaths
        let fm = FileManager.default
        func ensureSearxngStopped() async throws {
            if ProcessInfo.processInfo.environment["YEET_SEARXNG_URL"] == nil, await Self.probe(Self.searxngDefaultURL) {
                throw CLIError("A SearXNG instance is still running at \(Self.searxngDefaultURL). Close the Yeet process that owns it before removing the managed installation.")
            }
        }
        func remove(_ urls: [URL]) throws {
            for url in urls where fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        switch target {
        case "all":
            try await ensureSearxngStopped()
            try remove([paths.root])
            return "Removed managed web search files from \(paths.root.path)."
        case "searxng", "searx":
            try await ensureSearxngStopped()
            try remove([paths.source, paths.venv, paths.settings, paths.log])
            return "Removed managed SearXNG backend."
        case "native":
            try remove([paths.nativeMarker])
            return "Disabled native Exa web search."
        case "agent-reach", "agent_reach", "exa":
            try remove([paths.agentReachVenv, paths.agentReachNode, paths.agentReachConfig])
            return "Removed managed Agent-Reach backend."
        default:
            throw CLIError("unknown search remove target '\(target)'")
        }
    }

    /// Runs one installer step with Rust's 180-second limit.
    private static func searchTool(_ command: [String], _ purpose: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        do { try process.run() } catch { throw CLIError("\(purpose): \(error.localizedDescription)") }
        let deadline = Date().addingTimeInterval(180)
        while process.isRunning {
            if Date() >= deadline {
                process.terminate()
                process.waitUntilExit()
                throw CLIError("\(purpose) timed out after 180 seconds; check your network connection and try again")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard process.terminationStatus == 0 else {
            throw CLIError("\(purpose) failed with exit status: \(process.terminationStatus)")
        }
    }
}
