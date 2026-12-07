import Foundation
import YeetCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The HTTP half of `yeet mcpserver`, supplied by the Remote module (SwiftNIO + Argon2). Nil in a build without Remote.
public protocol MCPHTTPBackend: Sendable {
    /// An Argon2id PHC string for an access key.
    func hashKey(_ key: String) -> String
    func verifyKey(_ key: String, hash: String) -> Bool
    /// Binds `options` and serves `/mcp` until SIGTERM/SIGINT. `ready` is called with the bound address once listening.
    func serve(options: MCPHTTPOptions, server: YeetMCPServer, auth: MCPAuthStore, ready: @escaping @Sendable (String) -> Void) async throws
}

public struct MCPHTTPOptions: Sendable {
    public var bindHost: String
    public var port: Int
    public var publicURL: URL
}

extension CLICommands {
    /// Set by the `yeet` executable when Remote is built in.
    nonisolated(unsafe) public static var mcpHTTPBackend: (any MCPHTTPBackend)?
}

/// Per-port daemon state under `<config>/mcpserver/` (Rust `DaemonPaths`). The Swift daemon has no control socket: it
/// writes `daemon-PORT.status.json` while it runs, `stop` signals its PID, and attachments are edited in
/// `external-PORT.json`, which the running daemon reloads when the file changes.
struct MCPDaemon {
    static let defaultPort = 7332
    static let defaultBind = "127.0.0.1"
    static let startRetries = 80
    static let startDelay: useconds_t = 50_000

    let config: ConfigStore

    var directory: URL { config.directory.appendingPathComponent("mcpserver", isDirectory: true) }
    func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    func logPath(_ port: Int) -> URL { directory.appendingPathComponent("daemon-\(port).log") }
    func configPath(_ port: Int) -> URL { directory.appendingPathComponent("daemon-\(port).json") }
    func statusPath(_ port: Int) -> URL { directory.appendingPathComponent("daemon-\(port).status.json") }
    func externalPath(_ port: Int) -> URL { directory.appendingPathComponent("external-\(port).json") }

    static let help = #"""
    Yeet MCP server

    Usage:
      yeet mcpserver start [--port PORT] [--bind HOST] [--workspace PATH] [--restrict-workspace|--no-restrict-workspace] [--public-url URL] [--auth key|oauth|none]
      yeet mcpserver run [--port PORT] [--bind HOST] [--workspace PATH] [--restrict-workspace|--no-restrict-workspace] [--public-url URL] [--auth key|oauth|none]
      yeet mcpserver restart [--port PORT] [same options as start]
      yeet mcpserver status [--port PORT]
      yeet mcpserver stop [--port PORT]
      yeet mcpserver list
      yeet mcpserver config [--port PORT]
      yeet mcpserver attach [--port PORT] stdio NAME COMMAND [ARGS...]
      yeet mcpserver attach [--port PORT] http NAME URL [--header Name=Value]...
      yeet mcpserver detach [--port PORT] NAME
      yeet mcpserver attachments [--port PORT]
      yeet mcpserver import [--port PORT] FILE
      yeet mcpserver external [--port PORT]
      yeet mcpserver auth status [--port PORT]
      yeet mcpserver auth mode key|oauth|none [--port PORT]
      yeet mcpserver auth key generate|set|clear [--port PORT]
      yeet mcpserver auth oauth enable|disable|status [--port PORT]
      yeet mcpserver stdio [WORKSPACE|--workspace PATH] [--restrict-workspace]
      yeet mcpserver stdio-config [WORKSPACE|--workspace PATH] [--restrict-workspace]

    Defaults:
      bind: 127.0.0.1
      port: 7332
      auth: key (a key is generated automatically on first start)

    HTTP MCP is served at /mcp. `start` self-daemonizes for ordinary terminal use. For
    service managers such as systemd, use `run` as ExecStart so the service manager owns
    the Yeet PID directly; `start` also detects a systemd service environment and stays
    in the foreground rather than creating a redundant daemon child. OAuth can be enabled
    alongside the existing primary auth mode and implements protected-resource and
    authorization-server discovery, authorization-code + PKCE, CIMD, and legacy dynamic
    client registration. The legacy `--auth oauth` mode remains supported. For reverse
    proxies or non-loopback binds, set --public-url to the externally reachable MCP URL
    (for example https://host.example/mcp). Multiple daemon instances can run on different
    ports; daemon config and authentication are isolated per port.
    """#

    // MARK: Config

    struct Config: Equatable {
        var bindHost: String
        var port: Int
        var defaultWorkspace: String
        var restrictWorkspace: Bool
        var publicURL: String?

        var json: JSONValue {
            obj(("version", .integer(1)), ("bindHost", .string(bindHost)), ("port", .integer(Int64(port))),
                ("defaultWorkspace", .string(defaultWorkspace)), ("restrictWorkspace", .bool(restrictWorkspace)),
                ("publicUrl", publicURL.map(JSONValue.string) ?? .null))
        }
    }

    struct Overrides {
        var port: Int?
        var bindHost: String?
        var workspace: String?
        var restrictWorkspace: Bool?
        var publicURL: String?
        var authMode: MCPAuthStore.Mode?
        var hasRuntimeOverrides: Bool { bindHost != nil || workspace != nil || restrictWorkspace != nil || publicURL != nil || authMode != nil }
    }

    func defaultConfig(_ port: Int) throws -> Config {
        Config(bindHost: Self.defaultBind, port: port, defaultWorkspace: try Self.currentWorkspace().path, restrictWorkspace: false, publicURL: nil)
    }

    func loadConfig(_ port: Int) throws -> Config? {
        try ensureDirectory()
        guard let data = try? Data(contentsOf: configPath(port)) else { return nil }
        let value: JSONValue
        do { value = try JSONValue(parsing: data) }
        catch { throw CLIError("decode MCP daemon config \(configPath(port).path): \(error)") }
        guard value["version"] == .integer(1), value["port"] == .integer(Int64(port)),
              let bind = value["bindHost"]?.stringValue, let workspace = value["defaultWorkspace"]?.stringValue else {
            throw CLIError("invalid MCP daemon config for port \(port)")
        }
        return Config(bindHost: bind, port: port, defaultWorkspace: workspace,
                      restrictWorkspace: value["restrictWorkspace"] == .bool(true), publicURL: value["publicUrl"]?.stringValue)
    }

    func saveConfig(_ config: Config) throws {
        try ensureDirectory()
        var data = config.json.prettyData()
        data.append(0x0A)
        try Self.writePrivate(data, to: configPath(config.port))
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CLIError("write \(url.path)")
        }
        if rename(temporary.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: temporary)
            throw CLIError("replace \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    static func parseOverrides(_ args: [String]) throws -> Overrides {
        var result = Overrides()
        var index = 0
        func value(_ message: String) throws -> String {
            index += 1
            guard index < args.count else { throw CLIError(message) }
            return args[index]
        }
        while index < args.count {
            switch args[index] {
            case "--port": index += 1; result.port = try parsePortValue(index < args.count ? args[index] : nil)
            case "--bind":
                let host = try value("--bind requires a host").trimmingCharacters(in: .whitespaces)
                if host.isEmpty { throw CLIError("--bind host cannot be empty") }
                result.bindHost = host
            case "--workspace": result.workspace = try value("--workspace requires a path")
            case "--restrict-workspace", "--no-restrict-workspace":
                if result.restrictWorkspace != nil { throw CLIError("workspace restriction was specified more than once") }
                result.restrictWorkspace = args[index] == "--restrict-workspace"
            case "--public-url": result.publicURL = try value("--public-url requires a URL")
            case "--auth": result.authMode = try MCPAuthStore.Mode.parse(try value("--auth requires key, oauth, or none"))
            case let other: throw CLIError("unknown mcpserver option: \(other)")
            }
            index += 1
        }
        return result
    }

    static func parsePortOnly(_ args: [String]) throws -> Int {
        if args.isEmpty { return defaultPort }
        guard args.count == 2, args[0] == "--port" else { throw CLIError("expected optional --port PORT") }
        return try parsePortValue(args[1])
    }

    static func parsePortValue(_ value: String?) throws -> Int {
        guard let value else { throw CLIError("--port requires a value") }
        guard let port = UInt16(value) else { throw CLIError("invalid port: \(value)") }
        if port == 0 { throw CLIError("daemon port must be between 1 and 65535") }
        return Int(port)
    }

    static func splitLeadingPort(_ args: [String]) throws -> (Int, [String]) {
        guard args.first == "--port" else { return (defaultPort, args) }
        guard args.count >= 2 else { throw CLIError("--port requires a value") }
        return (try parsePortValue(args[1]), Array(args.dropFirst(2)))
    }

    func applyOverrides(_ config: inout Config, _ overrides: Overrides) throws {
        if let port = overrides.port { config.port = port }
        if let bind = overrides.bindHost { config.bindHost = bind }
        if let workspace = overrides.workspace {
            config.defaultWorkspace = try mapError { try YeetMCPServer.resolveWorkspacePath(base: try Self.currentWorkspace(), workspace).path }
        } else {
            guard let real = realpath(config.defaultWorkspace, nil) else {
                throw CLIError("resolve workspace \(config.defaultWorkspace): \(String(cString: strerror(errno)))")
            }
            config.defaultWorkspace = String(cString: real)
            free(real)
        }
        if let restrict = overrides.restrictWorkspace { config.restrictWorkspace = restrict }
        if let raw = overrides.publicURL {
            guard let url = URL(string: raw), url.scheme != nil else { throw CLIError("invalid --public-url") }
            guard ["http", "https"].contains(url.scheme!) else { throw CLIError("--public-url must use http or https") }
            config.publicURL = url.absoluteString
        }
    }

    // MARK: Security

    static func isLoopback(_ host: String) -> Bool {
        if ["localhost", "127.0.0.1", "::1"].contains(host) { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return UInt32(bigEndian: v4.s_addr) >> 24 == 127 }
        return false
    }

    func prepareAuth(_ config: Config, requested: MCPAuthStore.Mode?) throws -> String? {
        let store = try MCPAuthStore(directory: directory, port: config.port)
        var status = try store.status()
        let target = requested ?? status.mode
        var generated: String?
        if target != .none, !status.keyEnabled {
            generated = try store.generateKey()
            status = try store.status()
        }
        if status.mode != target { try store.setMode(target) }
        return generated
    }

    func validateSecurity(_ config: Config) throws {
        let auth = try MCPAuthStore(directory: directory, port: config.port).status()
        if auth.mode == .none, !Self.isLoopback(config.bindHost) {
            throw CLIError("unauthenticated MCP daemons may only bind to localhost/loopback")
        }
        if auth.oauthEnabled { try validateOAuthTransport(config) }
        if auth.mode != .none, !auth.keyEnabled { throw CLIError("MCP authentication requires an access key") }
        if auth.oauthEnabled, !auth.keyEnabled { throw CLIError("OAuth requires an MCP access key for authorization approval") }
    }

    func validateOAuthTransport(_ config: Config) throws {
        if !Self.isLoopback(config.bindHost), config.publicURL == nil {
            throw CLIError("OAuth on a non-loopback bind requires --public-url https://host.example/mcp")
        }
        if let raw = config.publicURL, let url = URL(string: raw), url.scheme != "https", !Self.isLoopback(url.host ?? "") {
            throw CLIError("OAuth public URLs must use HTTPS except for localhost/loopback testing")
        }
    }

    // MARK: Status

    struct Status {
        var address: String
        var port: Int
        var publicURL: String
        var defaultWorkspace: String
        var restrictWorkspace: Bool
        var authMode: String
        var keyEnabled: Bool
        var oauthEnabled: Bool
        var log: String
        var pid: Int32
        var binarySHA256: String?

        var json: JSONValue {
            obj(("address", .string(address)), ("port", .integer(Int64(port))), ("publicUrl", .string(publicURL)),
                ("defaultWorkspace", .string(defaultWorkspace)), ("restrictWorkspace", .bool(restrictWorkspace)),
                ("authMode", .string(authMode)), ("keyEnabled", .bool(keyEnabled)), ("oauthEnabled", .bool(oauthEnabled)),
                ("log", .string(log)), ("pid", .integer(Int64(pid))), ("binarySha256", binarySHA256.map(JSONValue.string) ?? .null),
                ("ownedChildren", .array([])))
        }

        init(address: String, port: Int, publicURL: String, defaultWorkspace: String, restrictWorkspace: Bool, authMode: String,
             keyEnabled: Bool, oauthEnabled: Bool, log: String, pid: Int32, binarySHA256: String?) {
            self.address = address; self.port = port; self.publicURL = publicURL; self.defaultWorkspace = defaultWorkspace
            self.restrictWorkspace = restrictWorkspace; self.authMode = authMode; self.keyEnabled = keyEnabled
            self.oauthEnabled = oauthEnabled; self.log = log; self.pid = pid; self.binarySHA256 = binarySHA256
        }

        init?(_ value: JSONValue) {
            guard let address = value["address"]?.stringValue, case .integer(let port)? = value["port"],
                  case .integer(let pid)? = value["pid"] else { return nil }
            self.init(address: address, port: Int(port), publicURL: value["publicUrl"]?.stringValue ?? "",
                      defaultWorkspace: value["defaultWorkspace"]?.stringValue ?? "", restrictWorkspace: value["restrictWorkspace"] == .bool(true),
                      authMode: value["authMode"]?.stringValue ?? "none", keyEnabled: value["keyEnabled"] == .bool(true),
                      oauthEnabled: value["oauthEnabled"] == .bool(true), log: value["log"]?.stringValue ?? "", pid: Int32(pid),
                      binarySHA256: value["binarySha256"]?.stringValue)
        }

        func formatted(alreadyRunning: Bool) -> String {
            var text = """
            Yeet MCP daemon\(alreadyRunning ? " already running" : "")
            URL: \(publicURL)
            Bind: \(address)
            Port: \(port)
            Workspace: \(defaultWorkspace)
            Workspace restriction: \(restrictWorkspace ? "enabled" : "disabled")
            Auth: \(authMode)
            OAuth: \(oauthEnabled ? "enabled" : "disabled")
            Owned children: none
            Log: \(log)
            PID: \(pid)
            """
            if let hash = binarySHA256 { text += "\nBuild: \(hash.prefix(12))" }
            return text
        }
    }

    /// The running daemon's status, or nil when none is running (a stale status file is removed).
    func status(_ port: Int) -> Status? {
        guard let data = try? Data(contentsOf: statusPath(port)), let value = try? JSONValue(parsing: data),
              let status = Status(value) else { return nil }
        if kill(status.pid, 0) != 0 && errno == ESRCH {
            try? FileManager.default.removeItem(at: statusPath(port))
            return nil
        }
        return status
    }

    static func executablePath() -> String {
        Bundle.main.executableURL?.resolvingSymlinksInPath().path
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }

    static func binarySHA256() -> String? {
        guard let data = FileManager.default.contents(atPath: executablePath()) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func currentWorkspace() throws -> URL {
        let path = FileManager.default.currentDirectoryPath
        guard let real = realpath(path, nil) else { throw CLIError("resolve current workspace \(path): \(String(cString: strerror(errno)))") }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    /// Stops the daemon on `port`. False when none was running.
    func stop(_ port: Int) throws -> Bool {
        guard let status = status(port) else { return false }
        kill(status.pid, SIGTERM)
        for _ in 0..<Self.startRetries {
            if kill(status.pid, 0) != 0 {
                try? FileManager.default.removeItem(at: statusPath(port))
                return true
            }
            usleep(Self.startDelay)
        }
        throw CLIError("Yeet MCP daemon on port \(port) did not stop; see \(logPath(port).path)")
    }

    // MARK: Lifecycle

    func start(_ args: [String]) throws -> String {
        let overrides = try Self.parseOverrides(args)
        let port = overrides.port ?? Self.defaultPort
        if let status = status(port) {
            if status.binarySHA256 != nil, status.binarySHA256 == Self.binarySHA256() {
                if overrides.hasRuntimeOverrides {
                    throw CLIError("Yeet MCP daemon is already running on port \(port); use `yeet mcpserver restart --port \(port) ...` to change its configuration")
                }
                return status.formatted(alreadyRunning: true)
            }
            FileHandle.standardError.write(Data("yeet mcpserver: running daemon on port \(port) uses an older executable; restarting it before continuing\n".utf8))
            _ = try stop(port)
        }
        guard CLICommands.mcpHTTPBackend != nil else { throw CLIError("the HTTP MCP daemon needs Yeet Remote, which this build leaves out") }
        var config = try loadConfig(port) ?? defaultConfig(port)
        try applyOverrides(&config, overrides)
        let generated = try prepareAuth(config, requested: overrides.authMode)
        try validateSecurity(config)
        try saveConfig(config)
        try Self.ensureBindAvailable(config.bindHost, config.port)
        try? FileManager.default.removeItem(at: statusPath(port))

        let log = logPath(port)
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.executablePath())
        process.arguments = ["mcpserver", "__daemon", "--port", String(port)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        do { try process.run() } catch { throw CLIError("start Yeet MCP daemon: \(error)") }
        for _ in 0..<Self.startRetries {
            if let status = status(port) { return Self.launch(status, generated, alreadyRunning: false) }
            if !process.isRunning {
                throw CLIError("Yeet MCP daemon exited during startup (exit status: \(process.terminationStatus)); see \(log.path)")
            }
            usleep(Self.startDelay)
        }
        throw CLIError("Yeet MCP daemon did not become ready; see \(log.path)")
    }

    static func launch(_ status: Status, _ key: String?, alreadyRunning: Bool) -> String {
        var text = status.formatted(alreadyRunning: alreadyRunning)
        if let key { text += "\nGenerated access/authorization key (store it now; only its Argon2 hash is kept):\n\(key)" }
        return text
    }

    static func ensureBindAvailable(_ host: String, _ port: Int) throws {
        var hints = addrinfo(ai_flags: AI_PASSIVE, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else {
            throw CLIError("cannot start Yeet MCP daemon because \(host):\(port) is already in use")
        }
        defer { freeaddrinfo(info) }
        let fd = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        if bind(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) != 0 {
            throw CLIError("cannot start Yeet MCP daemon because \(host):\(port) is already in use")
        }
    }

    /// Runs the daemon in this process until it is signalled.
    func runDaemon(port: Int) async throws {
        guard let backend = CLICommands.mcpHTTPBackend else {
            throw CLIError("the HTTP MCP daemon needs Yeet Remote, which this build leaves out")
        }
        guard let config = try loadConfig(port) else { throw CLIError("MCP daemon config for port \(port) does not exist") }
        if let existing = status(port), existing.pid != getpid() {
            throw CLIError("another Yeet MCP daemon is already active on port \(port)")
        }
        try validateSecurity(config)
        let auth = try MCPAuthStore(directory: directory, port: port)
        let authStatus = try auth.status()
        let registry = try MCPAttachmentRegistry(file: externalPath(port))
        let server = YeetMCPServer(defaultWorkspace: URL(fileURLWithPath: config.defaultWorkspace), restrictWorkspace: config.restrictWorkspace,
                                   configDirectory: self.config.directory, attachments: registry)
        let hostPart = config.bindHost.contains(":") ? "[\(config.bindHost)]" : config.bindHost
        let publicURL = config.publicURL.flatMap(URL.init(string:)) ?? URL(string: "http://\(hostPart):\(port)/mcp")!
        let statusFile = statusPath(port)
        let logFile = logPath(port).path
        let sha = Self.binarySHA256()
        defer { try? FileManager.default.removeItem(at: statusFile) }
        try await backend.serve(options: MCPHTTPOptions(bindHost: config.bindHost, port: port, publicURL: publicURL), server: server, auth: auth) { address in
            let status = Status(address: address, port: port, publicURL: publicURL.absoluteString, defaultWorkspace: config.defaultWorkspace,
                                restrictWorkspace: config.restrictWorkspace, authMode: authStatus.mode.rawValue, keyEnabled: authStatus.keyEnabled,
                                oauthEnabled: authStatus.oauthEnabled, log: logFile, pid: getpid(), binarySHA256: sha)
            var data = status.json.prettyData()
            data.append(0x0A)
            try? Self.writePrivate(data, to: statusFile)
        }
    }
}

func mapError<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch let error as CLIError { throw error } catch { throw CLIError("\(error)") }
}

// MARK: Auth store

/// `<config>/mcpserver/auth-PORT.json` (`{"version":1,"mode":"key","key_hash":"$argon2id$..."}`) and the additive OAuth
/// marker `oauth-PORT.enabled` (Rust `AuthStore`).
public struct MCPAuthStore: Sendable {
    public enum Mode: String, Sendable {
        case none, key, oauth
        static func parse(_ value: String) throws -> Mode {
            guard let mode = Mode(rawValue: value) else { throw CLIError("auth mode must be one of: none, key, oauth") }
            return mode
        }
    }

    public struct Status: Sendable {
        public var mode: Mode
        public var keyEnabled: Bool
        public var oauthEnabled: Bool
    }

    let file: URL
    let oauthMarker: URL

    init(directory: URL, port: Int) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent("auth-\(port).json")
        oauthMarker = directory.appendingPathComponent("oauth-\(port).enabled")
    }

    func load() throws -> (mode: Mode, keyHash: String?) {
        guard let data = try? Data(contentsOf: file) else { return (.key, nil) }
        let value: JSONValue
        do { value = try JSONValue(parsing: data) } catch { throw CLIError("decode MCP auth file \(file.path): \(error)") }
        if let version = value["version"], version != .integer(1) { throw CLIError("unsupported MCP auth version: \(version)") }
        let mode = try value["mode"]?.stringValue.map(Mode.parse) ?? .key
        return (mode, value["key_hash"]?.stringValue)
    }

    func save(mode: Mode, keyHash: String?) throws {
        var data = obj(("version", .integer(1)), ("mode", .string(mode.rawValue)), ("key_hash", keyHash.map(JSONValue.string) ?? .null)).prettyData()
        data.append(0x0A)
        try MCPDaemon.writePrivate(data, to: file)
    }

    public func status() throws -> Status {
        let document = try load()
        return Status(mode: document.mode, keyEnabled: document.keyHash != nil,
                      oauthEnabled: document.mode == .oauth || FileManager.default.fileExists(atPath: oauthMarker.path))
    }

    func setMode(_ mode: Mode) throws {
        let document = try load()
        if mode != .none, document.keyHash == nil {
            throw CLIError("MCP auth mode \(mode == .key ? "Key" : "Oauth") requires an access key; generate or set one first")
        }
        try save(mode: mode, keyHash: document.keyHash)
    }

    func setOAuthEnabled(_ enabled: Bool) throws {
        let document = try load()
        if enabled, document.keyHash == nil { throw CLIError("OAuth requires an MCP access key; generate or set one first") }
        if !enabled, document.mode == .oauth {
            throw CLIError("OAuth is the primary legacy auth mode; switch primary auth mode before disabling the additive OAuth path")
        }
        if enabled { try MCPDaemon.writePrivate(Data("enabled\n".utf8), to: oauthMarker) }
        else { try? FileManager.default.removeItem(at: oauthMarker) }
    }

    func generateKey() throws -> String {
        let key = "yeet_mcp_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try setKey(key)
        return key
    }

    func setKey(_ raw: String) throws {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.count < 16 { throw CLIError("MCP access key must be at least 16 characters") }
        guard let backend = CLICommands.mcpHTTPBackend else { throw CLIError("hashing MCP access keys needs Yeet Remote, which this build leaves out") }
        let document = try load()
        try save(mode: document.mode, keyHash: backend.hashKey(key))
    }

    func clearKey() throws {
        try save(mode: .none, keyHash: nil)
        try? FileManager.default.removeItem(at: oauthMarker)
    }

    public func verifyKey(_ key: String) -> Bool {
        guard let hash = try? load().keyHash, let backend = CLICommands.mcpHTTPBackend else { return false }
        return backend.verifyKey(key, hash: hash)
    }
}

// MARK: Attachments

/// External MCP servers attached to one daemon port, persisted in `external-PORT.json` as
/// `{"version":1,"servers":{NAME:{name,transport,command,args,env,cwd,url,headers}}}`. The generation changes whenever
/// the file does, so a running daemon picks up `attach`/`detach` from the CLI.
public final class MCPAttachmentRegistry: @unchecked Sendable {
    let file: URL

    init(file: URL) throws {
        self.file = file
        _ = try load()
    }

    func load() throws -> [MCPServerConfiguration] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let value: JSONValue
        do { value = try JSONValue(parsing: data) } catch { throw CLIError("decode external MCP registry \(file.path): \(error)") }
        if value["version"] != .integer(1) { throw CLIError("unsupported external MCP registry version in \(file.path)") }
        guard case .object(let members)? = value["servers"] else { return [] }
        return try members.map { try Self.decode(name: $0.key, $0.value) }.sorted { $0.name < $1.name }
    }

    func snapshot() -> (generation: UInt64, servers: [MCPServerConfiguration]) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let generation = UInt64(max(0, modified * 1000)) &+ size
        return (generation, (try? load()) ?? [])
    }

    func save(_ servers: [MCPServerConfiguration]) throws {
        let members = servers.sorted { $0.name < $1.name }.map { JSONMember($0.name, Self.encode($0)) }
        var data = obj(("version", .integer(1)), ("servers", .object(members))).prettyData()
        data.append(0x0A)
        try MCPDaemon.writePrivate(data, to: file)
    }

    /// Adds or replaces servers. Returns how many changed and the total.
    func attach(_ incoming: [MCPServerConfiguration]) throws -> (changed: Int, total: Int) {
        var current = try load()
        var changed = 0
        for server in incoming {
            try Self.validate(server)
            if let index = current.firstIndex(where: { $0.name == server.name }) {
                if current[index] != server { current[index] = server; changed += 1 }
            } else { current.append(server); changed += 1 }
        }
        if changed > 0 { try save(current) }
        return (changed, current.count)
    }

    func detach(_ name: String) throws -> Bool {
        let current = try load()
        guard current.contains(where: { $0.name == name }) else { return false }
        try save(current.filter { $0.name != name })
        return true
    }

    static func validName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first.isASCII, CharacterSet.alphanumerics.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    static func validate(_ server: MCPServerConfiguration) throws {
        if !validName(server.name) {
            throw CLIError("MCP server name must use letters, digits, dot, underscore, or dash: \(server.name)")
        }
        switch server.transport {
        case .stdio(let command, _, _, _):
            if command.trimmingCharacters(in: .whitespaces).isEmpty { throw CLIError("MCP stdio command is required") }
        case .http(let url, _):
            if !["http", "https"].contains(url.scheme ?? "") { throw CLIError("MCP HTTP URL must use http or https") }
        }
    }

    static func encode(_ server: MCPServerConfiguration) -> JSONValue {
        func map(_ values: [String: String]) -> JSONValue { .object(values.keys.sorted().map { JSONMember($0, .string(values[$0]!)) }) }
        switch server.transport {
        case .stdio(let command, let arguments, let environment, let directory):
            var value = obj(("name", .string(server.name)), ("transport", .string("stdio")), ("command", .string(command)),
                            ("args", .array(arguments.map(JSONValue.string))))
            if !environment.isEmpty { value.set("env", map(environment)) }
            if let directory { value.set("cwd", .string(directory)) }
            return value
        case .http(let url, let headers):
            var value = obj(("name", .string(server.name)), ("transport", .string("http")), ("url", .string(url.absoluteString)))
            if !headers.isEmpty { value.set("headers", map(headers)) }
            return value
        }
    }

    static func decode(name: String, _ value: JSONValue, transport declared: String? = nil) throws -> MCPServerConfiguration {
        func strings(_ key: String) -> [String: String] {
            guard case .object(let members)? = value[key] else { return [:] }
            return Dictionary(members.compactMap { m in m.value.stringValue.map { (m.key, $0) } }, uniquingKeysWith: { _, b in b })
        }
        let transport = declared ?? value["transport"]?.stringValue ?? ""
        let server: MCPServerConfiguration
        switch transport {
        case "stdio":
            let arguments: [String]
            if case .array(let items)? = value["args"] { arguments = items.compactMap(\.stringValue) } else { arguments = [] }
            server = MCPServerConfiguration(name: name, transport: .stdio(command: value["command"]?.stringValue ?? "", arguments: arguments,
                                                                          environment: strings("env"), directory: value["cwd"]?.stringValue))
        case "http":
            guard let raw = value["url"]?.stringValue else { throw CLIError("MCP HTTP URL is required") }
            guard let url = URL(string: raw), url.scheme != nil else { throw CLIError("invalid MCP HTTP URL") }
            server = MCPServerConfiguration(name: name, transport: .http(url: url, headers: strings("headers")))
        default: throw CLIError("unsupported MCP transport: \(transport)")
        }
        try validate(server)
        return server
    }

    /// A standard `{"mcpServers": {...}}` file (Claude Desktop / Cursor style).
    static func importStandard(_ path: String) throws -> [MCPServerConfiguration] {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw CLIError("read MCP config \(path): \(String(cString: strerror(ENOENT)))")
        }
        do {
            let value = try JSONValue(parsing: data)
            guard case .object(let members)? = value["mcpServers"] else { throw CLIError("missing field `mcpServers`") }
            return try members.sorted { $0.key < $1.key }.map { member in
                let declared = member.value["type"]?.stringValue ?? member.value["transport"]?.stringValue
                let transport: String
                switch declared?.lowercased() {
                case "stdio"?: transport = "stdio"
                case "http"?, "streamable-http"?, "streamablehttp"?: transport = "http"
                case let other?: throw CLIError("unsupported MCP transport for \(member.key): \(other)")
                case nil:
                    if member.value["command"] != nil { transport = "stdio" }
                    else if member.value["url"] != nil { transport = "http" }
                    else { throw CLIError("MCP server \(member.key) requires type/transport, command, or url") }
                }
                return try decode(name: member.key, member.value, transport: transport)
            }
        } catch let error as CLIError {
            throw CLIError("parse MCP config \(path): \(error.message)")
        } catch {
            throw CLIError("parse MCP config \(path): \(error)")
        }
    }
}
