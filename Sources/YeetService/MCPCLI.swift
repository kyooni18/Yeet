import Foundation
#if os(Windows)
import WinSDK
#endif
import GenericAI
import YeetCore

extension CLICommands {
    static let mcpUsage = "Usage: yeet mcp [list|login|logout|add-stdio|add-http|remove|tools|call|resources|resource|prompts|prompt] ..."

    /// `yeet mcp ...` on `<config>/mcp.json`, as `mcp` in `src/cli.rs`.
    func mcp(_ args: [String]) async throws -> [String] {
        let store = MCPConfigStore(configDirectory: config.directory)
        let auth = MCPAuth(configDirectory: config.directory)
        let sub = args.first ?? "list"
        do {
            switch sub {
            case "list":
                return store.load().map { server in
                    if case .stdio = server.transport { return "\(server.name)\tstdio\tidle" }
                    return "\(server.name)\thttp\tidle"
                }
            case "login", "logout":
                return try await mcpLogin(sub, args, store: store, auth: auth)
            case "add-stdio":
                guard args.count >= 3 else { throw CLIError("Usage: yeet mcp add-stdio name command [args...]") }
                try store.set(MCPServerConfiguration(name: args[1], transport: .stdio(
                    command: args[2], arguments: Array(args.dropFirst(3)), environment: [:], directory: nil)))
                return [args[1]]
            case "add-http":
                let usage = "Usage: yeet mcp add-http name url [--header Name=Value]..."
                guard args.count >= 3 else { throw CLIError(usage) }
                var headers: [String: String] = [:]
                var index = 3
                while index < args.count {
                    guard args[index] == "--header", index + 1 < args.count else { throw CLIError(usage) }
                    guard let eq = args[index + 1].firstIndex(of: "=") else { throw CLIError("MCP header must use Name=Value") }
                    let name = args[index + 1][..<eq].trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { throw CLIError("MCP header name cannot be empty") }
                    headers[name] = String(args[index + 1][args[index + 1].index(after: eq)...])
                    index += 2
                }
                guard let url = URL(string: args[2]), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                    throw CLIError("Error: MCP HTTP server requires an http or https url")
                }
                try store.set(MCPServerConfiguration(name: args[1], transport: .http(url: url, headers: headers)))
                return [args[1]]
            case "remove":
                guard args.count >= 2 else { throw CLIError("Usage: yeet mcp remove name") }
                let removed = try store.remove(args[1])
                try auth.save(args[1], credential: nil)
                return [removed ? "removed" : "not found"]
            case "tools":
                var lines: [(String, String)] = []
                for server in try targetServers(store, args.count > 1 ? args[1] : nil) {
                    try await withClient(server, auth) { client in
                        for tool in try await Self.paged(client, "tools/list", "tools") {
                            guard let name = tool["name"]?.string else { continue }
                            lines.append(("\(server.name)/\(name)", tool["description"]?.string ?? ""))
                        }
                    }
                }
                return lines.sorted { $0.0 < $1.0 }.map { "\($0.0)\t\($0.1)" }
            case "call":
                guard args.count >= 2 else { throw CLIError("Usage: yeet mcp call server/tool [json-arguments]") }
                guard let slash = args[1].firstIndex(of: "/") else { throw CLIError("MCP tool must be server/tool") }
                let serverName = String(args[1][..<slash]), toolName = String(args[1][args[1].index(after: slash)...])
                let arguments = try Self.jsonObject(args.count > 2 ? args[2] : "{}")
                let server = try targetServers(store, serverName)[0]
                return [try await withClient(server, auth) { client in
                    let tools = try await Self.paged(client, "tools/list", "tools")
                    guard tools.contains(where: { $0["name"]?.string == toolName }) else {
                        throw MCPError("Unknown MCP tool \(serverName)/\(toolName)")
                    }
                    let result = try await client.request("tools/call", ["name": .string(toolName), "arguments": arguments])
                    var output: JSON = ["content": .array(result["content"]?.array ?? [])]
                    for key in ["structuredContent", "feedback"] { if let value = result[key] { output[key] = value } }
                    if let isError = result["isError"], case .bool = isError { output["isError"] = isError }
                    if let meta = result["_meta"], case .object = meta { output["_meta"] = meta }
                    return Self.pretty(output)
                }]
            case "resources":
                var lines: [String] = []
                for server in try targetServers(store, args.count > 1 ? args[1] : nil) {
                    try await withClient(server, auth) { client in
                        for resource in try await Self.paged(client, "resources/list", "resources") {
                            guard let uri = resource["uri"]?.string, !uri.isEmpty,
                                  let name = resource["name"]?.string, !name.isEmpty else { continue }
                            lines.append("\(server.name)\t\(uri)\t\(name)")
                        }
                    }
                }
                return lines
            case "resource":
                guard args.count >= 3 else { throw CLIError("Usage: yeet mcp resource server uri") }
                return [try await withClient(try targetServers(store, args[1])[0], auth) { client in
                    let result = try await client.request("resources/read", ["uri": .string(args[2])])
                    var output: JSON = ["contents": .array(result["contents"]?.array ?? [])]
                    if let meta = result["_meta"], case .object = meta { output["_meta"] = meta }
                    return Self.pretty(output)
                }]
            case "prompts":
                var lines: [String] = []
                for server in try targetServers(store, args.count > 1 ? args[1] : nil) {
                    try await withClient(server, auth) { client in
                        for prompt in try await Self.paged(client, "prompts/list", "prompts") {
                            guard let name = prompt["name"]?.string, !name.isEmpty else { continue }
                            lines.append("\(server.name)/\(name)\t\(prompt["description"]?.string ?? "")")
                        }
                    }
                }
                return lines
            case "prompt":
                guard args.count >= 3 else { throw CLIError("Usage: yeet mcp prompt server name [json-string-arguments]") }
                let arguments = try Self.jsonObject(args.count > 3 ? args[3] : "{}")
                guard case .object(let object) = arguments, object.values.allSatisfy({ $0.string != nil }) else {
                    throw CLIError("Error: MCP prompt arguments must be strings")
                }
                return [try await withClient(try targetServers(store, args[1])[0], auth) { client in
                    let result = try await client.request("prompts/get", ["name": .string(args[2]), "arguments": arguments])
                    var output: JSON = ["messages": .array(result["messages"]?.array ?? [])]
                    if let description = result["description"]?.string, !description.isEmpty { output["description"] = .string(description) }
                    if let meta = result["_meta"], case .object = meta { output["_meta"] = meta }
                    return Self.pretty(output)
                }]
            default:
                throw CLIError(Self.mcpUsage)
            }
        } catch let error as MCPError {
            throw CLIError("Error: \(error.description)")
        } catch let error as GenericAIError {
            throw CLIError("Error: \(error)")
        }
    }

    private func mcpLogin(_ sub: String, _ args: [String], store: MCPConfigStore, auth: MCPAuth) async throws -> [String] {
        guard args.count >= 2 else { throw CLIError("Usage: yeet mcp \(sub) name") }
        let name = args[1]
        var token: String?, clientID: String?, scope: String?, noBrowser = false
        var index = 2
        while index < args.count {
            switch args[index] {
            case "--token", "--token-stdin" where sub == "login":
                guard token == nil else { throw CLIError("Specify only one token input option") }
                if args[index] == "--token" {
                    guard let raw = readSecret("MCP bearer token: ") else { throw CLIError("Could not read the token") }
                    token = raw
                } else {
                    var text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                    while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
                    token = text
                }
            case "--client-id", "--scope" where sub == "login":
                let key = args[index] == "--client-id" ? "clientId" : "scope"
                index += 1
                guard index < args.count else { throw CLIError("Missing value for \(key)") }
                if key == "clientId" { clientID = args[index] } else { scope = args[index] }
            case "--no-browser" where sub == "login":
                noBrowser = true
            case let other:
                throw CLIError("Unknown MCP \(sub) option: \(other)")
            }
            index += 1
        }
        guard let server = store.load().first(where: { $0.name == name }) else {
            throw MCPError("Unknown MCP server: \(name)")
        }
        guard case .http(let url, _) = server.transport else { throw MCPError("MCP login requires an HTTP server") }
        if sub == "logout" {
            try auth.save(name, credential: nil)
            return ["Logged out of \(name)"]
        }
        if let token {
            guard !token.trimmingCharacters(in: .whitespaces).isEmpty, !token.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw MCPError("Invalid bearer token")
            }
            try auth.save(name, credential: ["url": .string(url.absoluteString), "access_token": .string(token)])
            return ["Logged in to \(name)"]
        }
        let pending = try await auth.start(name, resource: url.absoluteString, clientID: clientID, scope: scope)
        FileHandle.standardError.write(Data("Open this URL to sign in:\n\(pending.url)\n".utf8))
        if !noBrowser {
            let opener = Process()
            #if os(macOS)
            opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            opener.arguments = [pending.url]
            #else
            opener.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            opener.arguments = ["xdg-open", pending.url]
            #endif
            do { try opener.run() } catch {
                FileHandle.standardError.write(Data("Could not open browser: \(error.localizedDescription). Open the URL manually.\n".utf8))
            }
        }
        try await pending.finish()
        return ["Logged in to \(name)"]
    }

    /// The named server, or every server sorted by name.
    private func targetServers(_ store: MCPConfigStore, _ name: String?) throws -> [MCPServerConfiguration] {
        let servers = store.load()
        guard let name else { return servers }
        guard let server = servers.first(where: { $0.name == name }) else { throw MCPError("Unknown MCP server: \(name)") }
        return [server]
    }

    private func withClient<T>(_ server: MCPServerConfiguration, _ auth: MCPAuth,
                               _ body: (MCPClient) async throws -> T) async throws -> T {
        let authorized = await auth.authorize([server])[0]
        let client = try await MCPConnections.client(for: authorized)
        do {
            let result = try await body(client)
            await client.shutdown()
            return result
        } catch {
            await client.shutdown()
            throw error
        }
    }

    /// Every item of a paged MCP list method.
    static func paged(_ client: MCPClient, _ method: String, _ key: String) async throws -> [JSON] {
        var items: [JSON] = []
        var cursor: String?
        repeat {
            let result = try await client.request(method, cursor.map { ["cursor": .string($0)] } ?? [:])
            items += result[key]?.array ?? []
            cursor = result["nextCursor"]?.string
        } while cursor != nil
        return items
    }

    static func jsonObject(_ text: String) throws -> JSON {
        guard let value = JSON(parsing: text), case .object = value else {
            throw CLIError("Error: invalid JSON object: \(text)")
        }
        return value
    }

    /// `serde_json::to_string_pretty`: two-space indent, `"key": value`, keys sorted.
    static func pretty(_ value: JSON, indent: String = "") -> String {
        let inner = indent + "  "
        switch value {
        case .object(let object):
            guard !object.isEmpty else { return "{}" }
            let items = object.keys.sorted().map { "\(inner)\(JSON.string($0).jsonString): \(pretty(object[$0]!, indent: inner))" }
            return "{\n" + items.joined(separator: ",\n") + "\n\(indent)}"
        case .array(let array):
            guard !array.isEmpty else { return "[]" }
            return "[\n" + array.map { inner + pretty($0, indent: inner) }.joined(separator: ",\n") + "\n\(indent)]"
        default:
            return value.jsonString
        }
    }
}

/// Reads a line from the terminal without echoing it: `getpass` on POSIX, console mode without echo on Windows.
private func readSecret(_ prompt: String) -> String? {
    #if os(Windows)
    FileHandle.standardError.write(Data(prompt.utf8))
    let input = GetStdHandle(STD_INPUT_HANDLE)
    var mode: DWORD = 0
    let isConsole = GetConsoleMode(input, &mode)
    if isConsole { SetConsoleMode(input, mode & ~DWORD(ENABLE_ECHO_INPUT)) }
    defer {
        if isConsole { SetConsoleMode(input, mode) }
        FileHandle.standardError.write(Data("\n".utf8))
    }
    return readLine(strippingNewline: true)
    #else
    guard let raw = getpass(prompt) else { return nil }
    return String(cString: raw)
    #endif
}
