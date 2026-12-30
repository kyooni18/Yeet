import Foundation
import GenericAI
import YeetCore

/// The semantic gateway (Rust `RemoteHub` + `serve_socket`): connections speak the Remote protocol, and each one attaches
/// to the client runtime for its `(workspace, client_id)`. Transport-neutral: the native host feeds it over stdio, the
/// Remote server over WebSockets.
public actor Gateway {
    public let configDirectory: URL
    private var runtimes: [String: ClientRuntime] = [:]
    private var connections: [Int: Connection] = [:]
    /// An idle client runtime with no socket is dropped after this long, unless it is still streaming.
    static let idleEviction: TimeInterval = 15 * 60

    private struct Connection {
        let send: @Sendable (String?) -> Void
        let access: RemoteAccess
        var runtime: ClientRuntime?
    }

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    /// Opens a connection. `send` gets each server message as JSON text, and nil once when the connection ends.
    public func open(_ id: Int, access: RemoteAccess = .owner, send: @escaping @Sendable (String?) -> Void) {
        connections[id] = Connection(send: send, access: access)
    }

    public func close(_ id: Int) async {
        guard let connection = connections.removeValue(forKey: id) else { return }
        await connection.runtime?.detach(id)
        connection.send(nil)
        await evictIdle()
    }

    /// Handles one client message.
    public func receive(_ id: Int, text: String) async {
        guard let connection = connections[id] else { return }
        guard JSON.nesting(text) <= 64, let message = JSON(parsing: text), let type = message["type"]?.string else {
            if connection.runtime == nil {
                return fail(id, RemoteProtocol.error("hello_required", "the first message must be hello", fatal: true))
            }
            return reply(id, RemoteProtocol.error("malformed_message", "the message is not a JSON object with a type", fatal: false))
        }
        guard let runtime = connection.runtime else {
            guard type == "hello" else {
                return fail(id, RemoteProtocol.error("hello_required", "the first message must be hello", fatal: true))
            }
            await hello(id, message)
            return
        }
        let requestID = message["request_id"]?.string
        switch type {
        case "hello":
            reply(id, RemoteProtocol.error("already_initialized", "hello was already received", fatal: false, requestID: requestID))
        case "ping":
            reply(id, ["type": "pong", "version": .int(RemoteProtocol.version), "nonce": message["nonce"] ?? .null])
        case "command":
            guard let command = message["command"], let name = command["type"]?.string else {
                return reply(id, RemoteProtocol.error("malformed_message", "command is missing", fatal: false, requestID: requestID))
            }
            if name == "shutdown" {
                return reply(id, RemoteProtocol.error("command_forbidden", "shutdown is not allowed over Remote", fatal: false,
                                                      requestID: requestID))
            }
            do {
                reply(id, RemoteProtocol.ack(requestID))
                try await runtime.handle(command, requestID: requestID)
            } catch {
                reply(id, RemoteProtocol.error("backend_command_failed", String(describing: error), fatal: false, requestID: requestID))
            }
        default:
            do {
                if let answer = try await runtime.handleRequest(type, message, requestID: requestID) { reply(id, answer) }
            } catch {
                reply(id, RemoteProtocol.error("backend_command_failed", String(describing: error), fatal: false, requestID: requestID))
            }
        }
    }

    private func hello(_ id: Int, _ message: JSON) async {
        let minimum = message["min_version"]?.int ?? RemoteProtocol.version
        let maximum = message["max_version"]?.int ?? RemoteProtocol.version
        guard minimum <= RemoteProtocol.maxVersion, maximum >= RemoteProtocol.minVersion else {
            return fail(id, RemoteProtocol.error("protocol_mismatch", "supported versions are 1...1", fatal: true))
        }
        let clientID = message["client_id"]?.string ?? UUID().uuidString.lowercased()
        guard RemoteProtocol.isValidClientID(clientID) else {
            return fail(id, RemoteProtocol.error("invalid_client_id", "client_id must be 1-128 letters, digits, . _ or -", fatal: true))
        }
        guard let access = connections[id]?.access else { return }
        let requested = message["workspace"]?.string?.trimmingCharacters(in: .whitespaces)
        let wanted = requested?.isEmpty == false ? requested : access.workspaces.first
        guard let workspace = Self.resolveWorkspace(wanted) else {
            return fail(id, RemoteProtocol.error("workspace_invalid", "the workspace is not a directory", fatal: true))
        }
        guard access.allows(path: workspace.path) else {
            return fail(id, RemoteProtocol.error("workspace_forbidden", "this access key cannot open \(workspace.path)", fatal: true))
        }
        // A runtime holds one key's view of the state, so keys never share one.
        let key = workspace.path + "\u{0}" + clientID + "\u{0}" + (access.keyID ?? "")
        let runtime: ClientRuntime
        if let existing = runtimes[key] {
            runtime = existing
        } else {
            runtime = await ClientRuntime(clientID: clientID, workspace: workspace, configDirectory: configDirectory, access: access)
            runtimes[key] = runtime
        }
        guard let send = connections[id]?.send else { return }
        connections[id]?.runtime = runtime
        await runtime.attach(id, lastSequence: message["last_sequence"]?.exactUInt,
                             lastRevision: message["last_revision"]?.exactUInt,
                             sessionID: message["session_id"]?.string, send: { send($0) })
    }

    /// A workspace path from `hello`: home when omitted; `~` and relative paths resolve against home.
    static func resolveWorkspace(_ value: String?) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let url: URL
        switch value?.trimmingCharacters(in: .whitespaces) {
        case nil, "": url = home
        case let path?:
            let expanded = (path as NSString).expandingTildeInPath
            url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : home.appendingPathComponent(expanded)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url.resolvingSymlinksInPath()
    }

    private func reply(_ id: Int, _ message: JSON) {
        connections[id]?.send(message.wireText)
    }

    /// Sends a fatal error and ends the connection.
    private func fail(_ id: Int, _ message: JSON) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.send(message.wireText)
        connection.send(nil)
    }

    private func evictIdle() async {
        for (key, runtime) in runtimes {
            let subscribed = await runtime.hasSubscribers
            let streaming = await runtime.isStreaming
            let lastSeen = await runtime.lastSeen
            let idle = !subscribed && !streaming && Date().timeIntervalSince(lastSeen) > Self.idleEviction
            if idle { runtimes[key] = nil }
        }
    }
}
