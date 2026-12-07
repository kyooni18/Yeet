import Foundation
import GenericAI
import YeetCore

/// `yeet mcp ...`, as `mcp()` in `src/cli.rs`, on `<config>/mcp.json`. Requests go to the servers natively rather than
/// through the old TypeScript bridge.
extension CLICommands {
    static let mcpUsage =
        "Usage: yeet mcp [list|login|logout|add-stdio|add-http|remove|tools|call|resources|resource|prompts|prompt] ..."

    func mcp(_ args: [String]) async throws -> [String] {
        do {
            return try await mcpCommand(args)
        } catch let error as MCPError {
            throw CLIError(error.description)
        }
    }

    private func mcpCommand(_ args: [String]) async throws -> [String] {
        let store = MCPConfigStore(configDirectory: config.directory)
        let sub = args.first ?? "list"
        switch sub {
        case "list":
            return store.load().map { server in
                if case .http = server.transport { return "\(server.name)\thttp\tidle" }
                return "\(server.name)\tstdio\tidle"
            }
        case "login", "logout":
            guard args.count > 1 else { throw CLIError("Usage: yeet mcp \(sub) name") }
            let name = args[1]
            var options = MCPAuth.Options()
            var index = 2
            while index < args.count {
                switch args[index] {
                case "--token" where sub == "login", "--token-stdin" where sub == "login":
                    guard options.token == nil else { throw CLIError("Specify only one token input option") }
                    if args[index] == "--token" {
                        FileHandle.standardError.write(Data("MCP bearer token: ".utf8))
                        options.token = Self.readSecretLine()
                    } else {
                        let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                        options.token = String(text.reversed().drop(while: { $0 == "\n" || $0 == "\r" }).reversed())
                    }
                case "--client-id" where sub == "login", "--scope" where sub == "login":
                    let key = args[index] == "--client-id" ? "clientId" : "scope"
                    index += 1
                    guard index < args.count else { throw CLIError("Missing value for \(key)") }
                    if key == "clientId" { options.clientID = args[index] } else { options.scope = args[index] }
                case "--no-browser" where sub == "login":
                    options.openBrowser = false
                case let other:
                    throw CLIError("Unknown MCP \(sub) option: \(other)")
                }
                index += 1
            }
            if sub == "logout" {
                try MCPAuth.logout(name, store: store)
                return ["Logged out of \(name)"]
            }
            try await MCPAuth.login(name, store: store, options: options) { url in
                FileHandle.standardError.write(Data("Open this URL to sign in:\n\(url.absoluteString)\n".utf8))
            }
            return ["Logged in to \(name)"]
        case "add-stdio":
            guard args.count >= 3 else { throw CLIError("Usage: yeet mcp add-stdio name command [args...]") }
            try store.set(MCPServerConfiguration(name: args[1], transport: .stdio(
                command: args[2], arguments: Array(args.dropFirst(3)), environment: [:], directory: nil)))
            return [args[1]]
        case "add-http":
            let usage = "Usage: yeet mcp add-http name url [--header Name=Value]..."
            guard args.count >= 3 else { throw CLIError(usage) }
            guard let url = URL(string: args[2]), ["http", "https"].contains(url.scheme ?? "") else {
                throw CLIError("MCP server URL must be http or https: \(args[2])")
            }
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
            try store.set(MCPServerConfiguration(name: args[1], transport: .http(url: url, headers: headers)))
            return [args[1]]
        case "remove":
            guard args.count > 1 else { throw CLIError("Usage: yeet mcp remove name") }
            return [try store.remove(args[1]) ? "removed" : "not found"]
        case "tools":
            return try await eachServer(store, args.count > 1 ? args[1] : nil) { server, client in
                let result = try await client.request("tools/list")
                return (result["tools"]?.array ?? []).map {
                    "\(server)/\($0["name"]?.string ?? "")\t\($0["description"]?.string ?? "")"
                }
            }
        case "call":
            guard args.count > 1 else { throw CLIError("Usage: yeet mcp call server/tool [json-arguments]") }
            guard let slash = args[1].firstIndex(of: "/") else { throw CLIError("MCP tool must be server/tool") }
            let server = String(args[1][..<slash]), tool = String(args[1][args[1].index(after: slash)...])
            let arguments = try Self.jsonObject(args.count > 2 ? args[2] : "{}")
            return try await withClient(store, server) { client in
                Self.pretty(try await client.request("tools/call", ["name": .string(tool), "arguments": arguments]))
            }
        case "resources":
            return try await eachServer(store, args.count > 1 ? args[1] : nil) { server, client in
                let result = try await client.request("resources/list")
                return (result["resources"]?.array ?? []).map {
                    "\(server)\t\($0["uri"]?.string ?? "")\t\($0["name"]?.string ?? "")"
                }
            }
        case "resource":
            guard args.count >= 3 else { throw CLIError("Usage: yeet mcp resource server uri") }
            return try await withClient(store, args[1]) { client in
                Self.pretty(try await client.request("resources/read", ["uri": .string(args[2])]))
            }
        case "prompts":
            return try await eachServer(store, args.count > 1 ? args[1] : nil) { server, client in
                let result = try await client.request("prompts/list")
                return (result["prompts"]?.array ?? []).map {
                    "\(server)/\($0["name"]?.string ?? "")\t\($0["description"]?.string ?? "")"
                }
            }
        case "prompt":
            guard args.count >= 3 else { throw CLIError("Usage: yeet mcp prompt server name [json-string-arguments]") }
            let arguments = try Self.jsonObject(args.count > 3 ? args[3] : "{}")
            return try await withClient(store, args[1]) { client in
                Self.pretty(try await client.request("prompts/get", ["name": .string(args[2]), "arguments": arguments]))
            }
        default:
            throw CLIError(Self.mcpUsage)
        }
    }

    private func withClient(_ store: MCPConfigStore, _ name: String,
                            _ body: (MCPClient) async throws -> [String]) async throws -> [String] {
        guard let server = store.load().first(where: { $0.name == name }) else { throw CLIError("Unknown MCP server: \(name)") }
        let client = try await MCPConnections.client(server)
        do {
            let lines = try await body(client)
            await client.close()
            return lines
        } catch {
            await client.close()
            throw error
        }
    }

    /// Runs `body` on the named server, or on every configured server when none is named.
    private func eachServer(_ store: MCPConfigStore, _ name: String?,
                            _ body: (String, MCPClient) async throws -> [String]) async throws -> [String] {
        let names = name.map { [$0] } ?? store.load().map(\.name)
        var lines: [String] = []
        for server in names {
            lines += try await withClient(store, server) { try await body(server, $0) }
        }
        return lines
    }

    static func jsonObject(_ text: String) throws -> JSON {
        guard let value = JSON(parsing: text), case .object = value else {
            throw CLIError("expected a JSON object: \(text)")
        }
        return value
    }

    static func pretty(_ value: JSON) -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(value)) ?? Data(value.jsonString.utf8)
        return String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
    }

    /// One line from the terminal with echo off, for a pasted token.
    static func readSecretLine() -> String {
        #if os(Windows)
        return readLine() ?? ""
        #else
        var old = termios()
        let isTTY = tcgetattr(STDIN_FILENO, &old) == 0
        if isTTY {
            var quiet = old
            quiet.c_lflag &= ~tcflag_t(ECHO)
            tcsetattr(STDIN_FILENO, TCSANOW, &quiet)
        }
        let line = readLine() ?? ""
        if isTTY {
            tcsetattr(STDIN_FILENO, TCSANOW, &old)
            FileHandle.standardError.write(Data("\n".utf8))
        }
        return line
        #endif
    }
}
