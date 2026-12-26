import Foundation
import NIOPosix
import YeetCore
import YeetGateway
import YeetService
#if os(Windows)
import WinSDK
#endif

extension YeetHost {
    /// `yeet mcpserver [--background] [--bind host:port] [--origin https://host] [--set-key [key]] [--workspace path]
    /// [--restrict-workspace]`, and `status`, `stop`, `clients`, `revoke`.
    public static func mcpServer(_ arguments: [String]) async throws {
        let configDirectory = Self.configDirectory
        let background = BackgroundService.mcpServer
        switch arguments.first {
        case "status": return background.printStatus(configDirectory)
        case "stop": return background.stopRunning(configDirectory)
        case "clients": return try printClients(MCPAuthStore(configDirectory: configDirectory))
        case "revoke":
            guard arguments.count == 2 else { throw MCPError("name a client from `yeet mcpserver clients`, or all") }
            guard try MCPAuthStore(configDirectory: configDirectory).revoke(grant: arguments[1]) > 0 || arguments[1] == "all" else {
                throw MCPError("no connected client has the id \(arguments[1])")
            }
            return print(arguments[1] == "all" ? "Disconnected every client." : "Disconnected \(arguments[1]).")
        default: break
        }

        let options = try MCPServerOptions(arguments)
        let workspace = try MCPTools.resolveWorkspacePath(base: URL(fileURLWithPath: FileManager.default.currentDirectoryPath), options.workspace ?? ".")
        let store = try MCPAuthStore(configDirectory: configDirectory)
        // Changing the key signs every client out, so it waits until the server is sure to start. It never reaches the log or `ps`.
        func prepareKey() throws {
            guard try options.setKey || !store.hasKey else { return }
            let replaced = try store.hasKey
            let key = try store.setKey(options.key)
            print(options.key == nil ? "Access key: \(key)\nIt is shown only now. Clients send it as a bearer token, or you type it to approve one."
                                     : replaced ? "Access key changed; every connected client was signed out." : "Access key set.")
        }
        if let pid = background.runningPID(configDirectory), options.background || options.onlySetsKey {
            guard options.onlySetsKey else {
                throw MCPError("\(background.name) is already running (pid \(pid)); stop it with `yeet mcpserver stop`")
            }
            try prepareKey()
            return print("The server in the background (pid \(pid)) uses it from now on.")
        }
        if options.background {
            try await MCPHTTPServer.checkAddress(host: options.host, port: options.port, group: MultiThreadedEventLoopGroup.singleton)
            try prepareKey()
            return try background.start(configDirectory, arguments: options.childArguments(workspace: workspace))
        }

        #if canImport(Darwin)
        setvbuf(stdout, nil, _IOLBF, 0)
        #endif
        let tools = try MCPTools(defaultWorkspace: workspace, restrictWorkspace: options.restrictWorkspace)
        let access: @Sendable () -> MCPConsentPage.Access = { Self.access(tools) }
        let server = MCPHTTPServer(service: MCPService(tools: tools), store: store,
                                   oauth: MCPOAuth(store: store, publicOrigin: options.origin, port: options.port, access: access))
        let channel = try await server.start(host: options.host, port: options.port, group: MultiThreadedEventLoopGroup.singleton)
        try prepareKey()
        MCPShutdown.install { tools.shutdown() }
        print("Yeet MCP server listening on \(options.origin ?? "http://\(options.host.contains(":") ? "[\(options.host)]" : options.host):\(options.port)")\(MCPOAuth.endpoint)")
        for reach in access().reaches { print("  \(reach.title): \(reach.detail)") }
        if !MCPRedirect.isLoopback(options.host) {
            print("  Warning: \(options.host) is reachable from other computers over plain http, which shows the access key to the network. Prefer the default --bind with an https tunnel and --origin.")
        }
        fflush(nil)
        try await channel.closeFuture.get()
    }

    private static func printClients(_ store: MCPAuthStore) throws {
        let grants = try store.state().grants.sorted { $0.value.createdAt < $1.value.createdAt }
        if grants.isEmpty { return print("No client is connected with OAuth.") }
        for (id, grant) in grants {
            let day = Date(timeIntervalSince1970: grant.refreshedAt).formatted(.iso8601.year().month().day())
            print("\(id)  \(grant.clientName) (\(grant.redirectHost)), last signed in \(day)")
        }
    }

    /// What a client gets, told as it is. Commands are confined only by a sandboxed policy, and only when no other workspace can be named.
    static func access(_ tools: MCPTools) -> MCPConsentPage.Access {
        let place = (tools.defaultWorkspace.path as NSString).abbreviatingWithTildeInPath
        var reaches = [(title: "Read and change files", detail: tools.restrictWorkspace ? "Only in \(place)" : "Anywhere your account can, starting in \(place)")]
        if tools.names.contains("run_shell") {
            reaches.append((title: "Run commands", detail: tools.isConfined ? "Within the sandbox policy of that folder" : "As you, without a sandbox"))
        }
        reaches.append((title: "Use the web", detail: "Search and read pages from this computer"))
        return .init(reaches: reaches)
    }
}

struct MCPServerOptions: Equatable {
    var host = "127.0.0.1", port = 7332
    var origin: String?
    var workspace: String?
    var restrictWorkspace = false, background = false, setKey = false
    var key: String?

    /// `--set-key`, perhaps with `--background`, and nothing about how to serve.
    var onlySetsKey: Bool {
        var others = self
        (others.setKey, others.key, others.background) = (false, nil, false)
        return setKey && (try? others == MCPServerOptions([])) == true
    }

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        func value(_ name: String) throws -> String {
            guard let value = rest.first, !value.hasPrefix("--") else { throw MCPError("\(name) needs a value") }
            rest.removeFirst()
            return value
        }
        while let argument = rest.popFirst() {
            switch argument {
            case "--background": background = true
            case "--restrict-workspace": restrictWorkspace = true
            case "--workspace": workspace = try value(argument)
            case "--set-key":
                setKey = true
                if let next = rest.first, !next.hasPrefix("--") { key = rest.removeFirst() }
            case "--bind":
                let bind = try value(argument)
                guard let colon = bind.lastIndex(of: ":"), let number = Int(bind[bind.index(after: colon)...]), (1 ... 65535).contains(number),
                      colon > bind.startIndex else { throw MCPError("--bind needs host:port, for example 127.0.0.1:7332") }
                host = bind[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                port = number
            case "--origin": origin = try Self.origin(value(argument))
            default: throw MCPError("unknown argument \(argument); see yeet --help")
            }
        }
    }

    /// The origin as browsers write it, because clients compare it exactly.
    static func origin(_ text: String) throws -> String {
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              ["", "/"].contains(parts.path), parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else {
            throw MCPError("--origin needs a bare origin such as https://yeet.example.com")
        }
        guard scheme == "https" || scheme == "http" && MCPRedirect.isLoopback(host) else { throw MCPError("--origin must use https") }
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        return parts.string ?? text
    }

    /// The arguments for the background process: everything but `--background` and the key.
    func childArguments(workspace: URL) -> [String] {
        ["--bind", "\(host.contains(":") ? "[\(host)]" : host):\(port)", "--workspace", workspace.path]
            + (origin.map { ["--origin", $0] } ?? []) + (restrictWorkspace ? ["--restrict-workspace"] : [])
    }
}

/// Ends the shell jobs clients started when the server is told to stop. The signals are handled, not ignored: ignored ones
/// would stay ignored in every command the server runs.
enum MCPShutdown {
    #if os(Windows)
    static func install(_ body: @escaping @Sendable () -> Void) {}
    #else
    nonisolated(unsafe) private static var writeEnd: Int32 = -1

    static func install(_ body: @escaping @Sendable () -> Void) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        writeEnd = ends[1]
        let readEnd = ends[0]
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while read(readEnd, &byte, 1) < 0, errno == EINTR {}
            body()
            exit(0)
        }
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number) { _ in
                var byte: UInt8 = 1
                _ = write(MCPShutdown.writeEnd, &byte, 1)
            }
        }
    }
    #endif
}
