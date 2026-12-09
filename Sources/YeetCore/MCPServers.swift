#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GenericAI

/// External MCP servers from `<config>/mcp.json`, as the Rust runtime keeps them:
/// `{"version": 1, "servers": {"name": {"name", "transport": "stdio"|"http", "command", "args", "env", "cwd" | "url", "headers"}}}`.
public struct MCPServerConfiguration: Sendable, Equatable {
    public enum Transport: Sendable, Equatable {
        case stdio(command: String, arguments: [String], environment: [String: String], directory: String?)
        case http(url: URL, headers: [String: String])
    }

    public var name: String
    public var transport: Transport

    public init(name: String, transport: Transport) {
        self.name = name
        self.transport = transport
    }

    /// Server names use letters, digits, dot, underscore or dash.
    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    var json: JSON {
        switch transport {
        case .stdio(let command, let arguments, let environment, let directory):
            var value: JSON = ["name": .string(name), "transport": "stdio", "command": .string(command),
                               "args": .array(arguments.map { .string($0) })]
            if !environment.isEmpty { value["env"] = .object(environment.mapValues { .string($0) }) }
            if let directory { value["cwd"] = .string(directory) }
            return value
        case .http(let url, let headers):
            var value: JSON = ["name": .string(name), "transport": "http", "url": .string(url.absoluteString)]
            if !headers.isEmpty { value["headers"] = .object(headers.mapValues { .string($0) }) }
            return value
        }
    }

    init?(name: String, json: JSON) {
        self.name = json["name"]?.string ?? name
        func strings(_ key: String) -> [String: String] {
            guard case .object(let object)? = json[key] else { return [:] }
            return object.compactMapValues(\.string)
        }
        switch json["transport"]?.string {
        case "stdio":
            guard let command = json["command"]?.string, !command.isEmpty else { return nil }
            transport = .stdio(command: command, arguments: json["args"]?.array?.compactMap(\.string) ?? [],
                               environment: strings("env"), directory: json["cwd"]?.string)
        case "http":
            guard let url = json["url"]?.string.flatMap(URL.init(string:)) else { return nil }
            transport = .http(url: url, headers: strings("headers"))
        default:
            return nil
        }
    }
}

public struct MCPConfigStore: Sendable {
    public let file: URL

    public init(configDirectory: URL) {
        file = configDirectory.appendingPathComponent("mcp.json")
    }

    public func load() -> [MCPServerConfiguration] {
        guard let data = try? Data(contentsOf: file), let json = JSON(parsing: String(decoding: data, as: UTF8.self)),
              case .object(let servers)? = json["servers"] else { return [] }
        return servers.keys.sorted().compactMap { MCPServerConfiguration(name: $0, json: servers[$0]!) }
    }

    public func save(_ servers: [MCPServerConfiguration]) throws {
        let value: JSON = ["version": 1, "servers": .object(Dictionary(servers.map { ($0.name, $0.json) }, uniquingKeysWith: { _, b in b }))]
        let temporary = file.appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: temporary.path, contents: Data((value.jsonString + "\n").utf8),
                                       attributes: [.posixPermissions: 0o600])
        try replaceFile(file, with: temporary)
    }

    public func set(_ server: MCPServerConfiguration) throws {
        guard MCPServerConfiguration.validName(server.name) else {
            throw MCPError("MCP server name must use letters, digits, dot, underscore, or dash: \(server.name)")
        }
        try save(load().filter { $0.name != server.name } + [server])
    }

    @discardableResult
    public func remove(_ name: String) throws -> Bool {
        let servers = load()
        guard servers.contains(where: { $0.name == name }) else { return false }
        try save(servers.filter { $0.name != name })
        return true
    }
}

/// Connected MCP servers and the tools they offer the model, named as Rust names them: `mcp_<server>_<tool>`, lowercased with
/// runs of other characters as one `_`, and a hash suffix when two names would collide.
public actor MCPConnections {
    public struct Status: Sendable {
        public var name: String
        public var connected: Bool
        public var toolCount: Int
        public var error: String?
    }

    public private(set) var statuses: [Status] = []
    private var clients: [String: MCPClient] = [:]
    /// Tool name → (server, the server's tool name).
    public private(set) var toolServers: [String: (server: String, tool: String)] = [:]
    static let connectTimeout: Duration = .seconds(20)

    public init() {}

    /// Connects every configured server (each with a timeout) and returns their tools.
    public func connect(_ servers: [MCPServerConfiguration]) async -> [Tool] {
        await closeAll()
        var tools: [Tool] = []
        let results = await withTaskGroup(of: (MCPServerConfiguration, Result<(MCPClient, [Tool]), Error>).self) { group in
            for server in servers {
                group.addTask { (server, await Self.open(server)) }
            }
            var all: [(MCPServerConfiguration, Result<(MCPClient, [Tool]), Error>)] = []
            for await result in group { all.append(result) }
            return all.sorted { $0.0.name < $1.0.name }
        }
        var occupied = Set<String>()
        for (server, result) in results {
            switch result {
            case .success(let (client, serverTools)):
                clients[server.name] = client
                for var tool in serverTools {
                    let original = tool.name
                    let name = Self.toolName(server: server.name, tool: original, occupied: occupied)
                    occupied.insert(name)
                    toolServers[name] = (server.name, original)
                    tool.name = name
                    tool.description = "[MCP \(server.name)] " + tool.description
                    tools.append(tool)
                }
                statuses.append(Status(name: server.name, connected: true, toolCount: serverTools.count))
            case .failure(let error):
                statuses.append(Status(name: server.name, connected: false, toolCount: 0, error: (error as? MCPError)?.description ?? error.localizedDescription))
            }
        }
        return tools
    }

    public func closeAll() async {
        for client in clients.values { await client.shutdown() }
        clients = [:]
        toolServers = [:]
        statuses = []
    }

    static func open(_ server: MCPServerConfiguration) async -> Result<(MCPClient, [Tool]), Error> {
        do {
            let client = try await client(for: server)
            do {
                return .success((client, try await client.tools()))
            } catch {
                await client.shutdown()
                throw error
            }
        } catch {
            return .failure(error)
        }
    }

    /// Starts or connects one server and completes its handshake, within the connect timeout.
    public static func client(for server: MCPServerConfiguration) async throws -> MCPClient {
        BrokenPipe.ignore()
        return try await withThrowingTaskGroup(of: MCPClient.self) { group in
            group.addTask {
                switch server.transport {
                case .stdio(let command, let arguments, let environment, let directory):
                    #if os(Windows)
                    let bridge = try MCPStdioBridge(command: command, arguments: arguments, environment: environment,
                                                    directory: directory)
                    do {
                        // The connect timeout cancels this task; the server must not outlive it.
                        let client = try await withTaskCancellationHandler {
                            try await MCPClient.http(bridge.url)
                        } onCancel: { bridge.stop() }
                        MCPStdioBridge.register(bridge, for: client)
                        return client
                    } catch {
                        bridge.stop()
                        throw error
                    }
                    #else
                    if let directory {
                        // The server starts in its configured directory.
                        return try await MCPClient.stdio("sh", ["-c", "cd \"$0\" && exec \"$@\"", directory, command] + arguments,
                                                         environment: environment)
                    }
                    return try await MCPClient.stdio(command, arguments, environment: environment)
                    #endif
                case .http(let url, let headers):
                    return try await MCPClient.http(url, headers: headers)
                }
            }
            group.addTask {
                try await Task.sleep(for: connectTimeout)
                throw MCPError("MCP server \(server.name) did not answer within 20 seconds")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    static func sanitize(_ value: String) -> String {
        var result = String(value.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        while result.contains("__") { result = result.replacingOccurrences(of: "__", with: "_") }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    static func toolName(server: String, tool: String, occupied: Set<String>) -> String {
        let parts = [sanitize(server), sanitize(tool)].filter { !$0.isEmpty }
        let base = "mcp_" + (parts.isEmpty ? "tool" : parts.joined(separator: "_"))
        guard occupied.contains(base) else { return base }
        let digest = SHA256.hash(data: Data("\(server)\u{0}\(tool)".utf8)).map { String(format: "%02x", $0) }.joined()
        for length in [8, 12, 16, 24, 32] where !occupied.contains("\(base)_\(digest.prefix(length))") {
            return "\(base)_\(digest.prefix(length))"
        }
        return "\(base)_\(digest)"
    }
}

extension Harness {
    /// Connects the MCP servers in `<config>/mcp.json` and offers their tools, replacing the MCP tools offered before. A
    /// server that fails to connect is skipped and its error kept in `mcp.statuses`.
    public func useMCPServers(configDirectory: URL) async {
        let servers = await MCPAuth(configDirectory: configDirectory).authorize(MCPConfigStore(configDirectory: configDirectory).load())
        let built = await mcp.connect(servers)
        tools = tools.filter { !$0.name.hasPrefix("mcp_") } + built
        mcpToolServers = await mcp.toolServers.mapValues(\.server)
    }
}

public struct MCPError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
