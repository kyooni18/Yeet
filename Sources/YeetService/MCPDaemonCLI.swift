import Foundation
import YeetCore

extension CLICommands {
    var mcpDaemon: MCPDaemon { MCPDaemon(config: config) }

    func mcpServerStart(_ args: [String]) throws -> [String] {
        [try mcpDaemon.start(args)]
    }

    /// Foreground daemon for service managers.
    func mcpServerRun(_ args: [String]) async throws -> [String] {
        let daemon = mcpDaemon
        let overrides = try MCPDaemon.parseOverrides(args)
        let port = overrides.port ?? MCPDaemon.defaultPort
        if daemon.status(port) != nil { throw CLIError("another Yeet MCP daemon is already active on port \(port)") }
        var config = try daemon.loadConfig(port) ?? daemon.defaultConfig(port)
        try daemon.applyOverrides(&config, overrides)
        if let key = try daemon.prepareAuth(config, requested: overrides.authMode) {
            FileHandle.standardError.write(Data("Generated access/authorization key (store it now; only its Argon2 hash is kept):\n\(key)\n".utf8))
        }
        try daemon.validateSecurity(config)
        try daemon.saveConfig(config)
        try await daemon.runDaemon(port: port)
        return []
    }

    func mcpServerRestart(_ args: [String]) throws -> [String] {
        let overrides = try MCPDaemon.parseOverrides(args)
        _ = try mcpDaemon.stop(overrides.port ?? MCPDaemon.defaultPort)
        return [try mcpDaemon.start(args)]
    }

    func mcpServerStatus(_ args: [String]) throws -> [String] {
        let port = try MCPDaemon.parsePortOnly(args)
        guard let status = mcpDaemon.status(port) else { return ["Yeet MCP daemon is not running on port \(port)"] }
        return [status.formatted(alreadyRunning: false)]
    }

    func mcpServerStop(_ args: [String]) throws -> [String] {
        let port = try MCPDaemon.parsePortOnly(args)
        return [try mcpDaemon.stop(port) ? "Stopped Yeet MCP daemon on port \(port)" : "Yeet MCP daemon is not running on port \(port)"]
    }

    func mcpServerList(_ args: [String]) throws -> [String] {
        guard args.isEmpty else { throw CLIError("usage: yeet mcpserver list") }
        let daemon = mcpDaemon
        let names = (try? FileManager.default.contentsOfDirectory(atPath: daemon.directory.path)) ?? []
        let ports = names.compactMap { name -> Int? in
            guard name.hasPrefix("daemon-"), name.hasSuffix(".json"), !name.hasSuffix(".status.json") else { return nil }
            return Int(name.dropFirst(7).dropLast(5))
        }.sorted()
        if ports.isEmpty { return ["No configured MCP daemons"] }
        return try ports.map { port in
            if let status = daemon.status(port) {
                return "\(port)\trunning\t\(status.address)\t\(status.authMode)"
            }
            let host = try daemon.loadConfig(port)?.bindHost ?? MCPDaemon.defaultBind
            return "\(port)\tstopped\t\(host):\(port)"
        }
    }

    func mcpServerConfig(_ args: [String]) throws -> [String] {
        let port = try MCPDaemon.parsePortOnly(args)
        let daemon = mcpDaemon
        let config = try daemon.loadConfig(port) ?? daemon.defaultConfig(port)
        let auth = try MCPAuthStore(directory: daemon.directory, port: port).status()
        let value = obj(("bind", .string(config.bindHost)), ("port", .integer(Int64(port))), ("workspace", .string(config.defaultWorkspace)),
                        ("restrictWorkspace", .bool(config.restrictWorkspace)), ("publicUrl", config.publicURL.map(JSONValue.string) ?? .null),
                        ("auth", obj(("mode", .string(auth.mode.rawValue)), ("keyEnabled", .bool(auth.keyEnabled)), ("oauthEnabled", .bool(auth.oauthEnabled)))),
                        ("running", .bool(daemon.status(port) != nil)), ("log", .string(daemon.logPath(port).path)))
        return [String(decoding: value.prettyData(), as: UTF8.self)]
    }

    private func registry(_ port: Int) throws -> MCPAttachmentRegistry {
        try mcpDaemon.ensureDirectory()
        return try MCPAttachmentRegistry(file: mcpDaemon.externalPath(port))
    }

    func mcpServerAttach(_ args: [String]) throws -> [String] {
        let usage = "usage: yeet mcpserver attach [--port PORT] stdio NAME COMMAND [ARGS...] | http NAME URL [--header Name=Value]..."
        let (port, rest) = try MCPDaemon.splitLeadingPort(args)
        guard rest.count >= 3 else { throw CLIError(usage) }
        let name = rest[1]
        let server: MCPServerConfiguration
        switch rest[0] {
        case "stdio":
            server = MCPServerConfiguration(name: name, transport: .stdio(command: rest[2], arguments: Array(rest.dropFirst(3)), environment: [:], directory: nil))
        case "http":
            guard let url = URL(string: rest[2]), url.scheme != nil else { throw CLIError("invalid MCP HTTP URL") }
            var headers: [String: String] = [:]
            var index = 3
            while index < rest.count {
                guard rest[index] == "--header", index + 1 < rest.count,
                      let eq = rest[index + 1].firstIndex(of: "=") else { throw CLIError(usage) }
                headers[String(rest[index + 1][..<eq])] = String(rest[index + 1][rest[index + 1].index(after: eq)...])
                index += 2
            }
            server = MCPServerConfiguration(name: name, transport: .http(url: url, headers: headers))
        default: throw CLIError(usage)
        }
        let result = try registry(port).attach([server])
        return [result.changed > 0 ? "Attached MCP server \(name) to Yeet daemon on port \(port)" : "MCP server \(name) is already attached on port \(port)"]
    }

    func mcpServerDetach(_ args: [String]) throws -> [String] {
        let (port, rest) = try MCPDaemon.splitLeadingPort(args)
        guard rest.count == 1 else { throw CLIError("usage: yeet mcpserver detach [--port PORT] NAME") }
        return [try registry(port).detach(rest[0]) ? "Detached MCP server \(rest[0]) from Yeet daemon on port \(port)" : "MCP server \(rest[0]) is not attached on port \(port)"]
    }

    func mcpServerAttachments(_ args: [String]) throws -> [String] {
        let port = try MCPDaemon.parsePortOnly(args)
        let servers = try registry(port).load()
        let value = obj(("port", .integer(Int64(port))), ("servers", .array(servers.map(MCPAttachmentRegistry.encode))))
        return [String(decoding: value.prettyData(), as: UTF8.self)]
    }

    func mcpServerImport(_ args: [String]) throws -> [String] {
        let (port, rest) = try MCPDaemon.splitLeadingPort(args)
        guard rest.count == 1 else { throw CLIError("usage: yeet mcpserver import [--port PORT] FILE") }
        let servers = try MCPAttachmentRegistry.importStandard(rest[0])
        let result = try registry(port).attach(servers)
        return ["Imported \(servers.count) external MCP server(s) for Yeet daemon port \(port); \(result.changed) changed, \(result.total) configured"]
    }

    func mcpServerAuth(_ args: [String]) throws -> [String] {
        let usage = "usage: yeet mcpserver auth status|mode|key|oauth ... [--port PORT]"
        var words = args
        var port = MCPDaemon.defaultPort
        if let index = words.firstIndex(of: "--port") {
            port = try MCPDaemon.parsePortValue(index + 1 < words.count ? words[index + 1] : nil)
            words.removeSubrange(index..<min(index + 2, words.count))
        }
        let store = try MCPAuthStore(directory: mcpDaemon.directory, port: port)
        func describe() throws -> String {
            let s = try store.status()
            return "Port: \(port)\nMode: \(s.mode.rawValue)\nAccess key: \(s.keyEnabled ? "enabled" : "disabled")\nOAuth: \(s.oauthEnabled ? "enabled" : "disabled")"
        }
        switch (words.first, words.count) {
        case ("status"?, 1), (nil, 0): return [try describe()]
        case ("mode"?, 2):
            try store.setMode(try MCPAuthStore.Mode.parse(words[1]))
            return ["MCP auth mode for port \(port) set to \(words[1])"]
        case ("key"?, 2):
            switch words[1] {
            case "generate":
                let key = try store.generateKey()
                return ["Generated access/authorization key for port \(port) (store it now; only its Argon2 hash is kept):\n\(key)"]
            case "set":
                guard let line = readLine(strippingNewline: true) else { throw CLIError("read MCP access key from stdin") }
                try store.setKey(line)
                return ["MCP access key for port \(port) updated"]
            case "clear":
                try store.clearKey()
                return ["MCP access key for port \(port) cleared; auth mode is now none"]
            default: throw CLIError(usage)
            }
        case ("oauth"?, 2):
            switch words[1] {
            case "enable": try store.setOAuthEnabled(true); return ["OAuth enabled for MCP daemon port \(port)"]
            case "disable": try store.setOAuthEnabled(false); return ["OAuth disabled for MCP daemon port \(port)"]
            case "status": return ["OAuth: \(try store.status().oauthEnabled ? "enabled" : "disabled")"]
            default: throw CLIError(usage)
            }
        default: throw CLIError(usage)
        }
    }
}
