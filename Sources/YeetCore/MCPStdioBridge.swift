import Foundation
import GenericAI

extension MCPClient {
    /// Closes the client. On Windows this also ends the stdio server behind it (see `MCPStdioBridge`).
    public func shutdown() async {
        await close()
        #if os(Windows)
        MCPStdioBridge.stop(for: self)
        #endif
    }
}

#if os(Windows)
import WinSDK

/// GenericAI's `MCPClient.stdio` is POSIX-only and its transport is not public, so on Windows a stdio server is reached
/// through `MCPClient.http`: this bridge runs the server with `Process` and pipes, and serves its JSON-RPC on
/// `127.0.0.1` under a random path. Each POST carries one message; a request's answer is the server's line with the same
/// id. Answers stream (headers first, a space every 15 seconds) so a long tool call outlasts URLSession's idle timeout.
final class MCPStdioBridge: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let listener: WinsockListener
    private let token = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var waiting: [String: SOCKET] = [:]
    private var stopped = false

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [ObjectIdentifier: MCPStdioBridge] = [:]

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port)/\(token)")! }

    init(command: String, arguments: [String], environment: [String: String], directory: String?) throws {
        guard let listener = WinsockListener.open(port: 0) else { throw MCPError("Could not open the local MCP bridge") }
        self.listener = listener
        let environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        // npm and npx are `.cmd` shims, so the name is resolved with PATHEXT.
        let resolved = HostCommand.find(command, environment: environment) ?? command
        process.executableURL = URL(fileURLWithPath: resolved)
        process.arguments = arguments
        process.environment = environment
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            listener.close()
            throw MCPError("Could not start MCP server \(command): \(error.localizedDescription)")
        }
        Thread.detachNewThread { [self] in readServer(output.fileHandleForReading) }
        Thread.detachNewThread { [self] in serve() }
        Thread.detachNewThread { [self] in keepAlive() }
    }

    static func register(_ bridge: MCPStdioBridge, for client: MCPClient) {
        registryLock.withLock { registry[ObjectIdentifier(client)] = bridge }
    }

    static func stop(for client: MCPClient) {
        registryLock.withLock { registry.removeValue(forKey: ObjectIdentifier(client)) }?.stop()
    }

    func stop() {
        let clients = lock.withLock { () -> [SOCKET]? in
            if stopped { return nil }
            stopped = true
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        guard let clients else { return }
        listener.close()
        clients.forEach(WinsockListener.closeClient)
        try? input.fileHandleForWriting.close()
        // npx starts node as a child: end the whole tree.
        if process.isRunning {
            let task = HostCommand.process("taskkill.exe", ["/T", "/F", "/PID", String(process.processIdentifier)])
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try? task.run()
            task.waitUntilExit()
        }
    }

    /// A JSON-RPC id as a dictionary key; numbers compare by value whatever their spelling (`1` or `1.0`).
    static func key(_ id: Any?) -> String? {
        if let string = id as? String { return "s:" + string }
        if let number = id as? NSNumber { return "n:\(number.doubleValue)" }
        return nil
    }

    private func readServer(_ handle: FileHandle) {
        var buffer = Data()
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                answer(Data(line))
            }
        }
        // The server exited: pending requests fail as the stdio transport's do.
        stop()
    }

    private func answer(_ line: Data) {
        // Requests and notifications from the server have a method; only answers to our requests are passed on.
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], message["method"] == nil,
              let key = Self.key(message["id"]) else { return }
        guard let client = lock.withLock({ waiting.removeValue(forKey: key) }) else { return }
        lock.withLock { _ = WinsockListener.send(client, line) }
        WinsockListener.closeClient(client)
    }

    private func keepAlive() {
        while !lock.withLock({ stopped }) {
            Thread.sleep(forTimeInterval: 15)
            lock.withLock { for client in waiting.values { WinsockListener.send(client, Data(" ".utf8)) } }
        }
    }

    private func serve() {
        while true {
            switch listener.accept(waitingAtMost: 1) {
            case .closed: return
            case .timedOut: continue
            case .client(let client): Thread.detachNewThread { [self] in handle(client) }
            }
        }
    }

    private func handle(_ client: SOCKET) {
        guard let request = WinsockListener.receive(client), let line = WinsockListener.target(of: request.head),
              line.method == "POST", line.target == "/" + token else {
            return WinsockListener.reply(client, status: "404 Not Found", body: "Not found")
        }
        let message = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
        guard let message else { return WinsockListener.reply(client, status: "400 Bad Request", body: "Invalid JSON") }
        // Encoded JSON escapes newlines inside strings, so raw ones are only whitespace between tokens.
        var outgoing = request.body
        outgoing.removeAll { $0 == 0x0A || $0 == 0x0D }
        outgoing.append(0x0A)
        if message["method"] != nil, let key = Self.key(message["id"]) {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            let accepted = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                waiting[key] = client
                return WinsockListener.send(client, Data(head.utf8))
            }
            guard accepted else { return WinsockListener.closeClient(client) }
            do { try input.fileHandleForWriting.write(contentsOf: outgoing) } catch {
                if let client = lock.withLock({ waiting.removeValue(forKey: key) }) { WinsockListener.closeClient(client) }
            }
        } else {
            do {
                try input.fileHandleForWriting.write(contentsOf: outgoing)
                WinsockListener.reply(client, status: "202 Accepted", body: "")
            } catch {
                WinsockListener.reply(client, status: "502 Bad Gateway", body: "MCP server exited")
            }
        }
    }
}
#endif
