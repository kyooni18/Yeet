import Foundation
import GenericAI
import YeetCore
import YeetGateway
import YeetService

/// The `yeet remote` and `yeet gateway` commands.
///
/// `yeet gateway` serves the gateway over stdin/stdout for the native app. Each line is one JSON request:
///   {"op":"open","conn":1}                    opens a connection
///   {"op":"send","conn":1,"text":"..."}       one Remote protocol client message
///   {"op":"close","conn":1}
///   {"op":"info","id":7}                      answers {"id":7,"event":"info","info":{...}}
///   {"op":"attachment","id":8,"media_type":"image/png","name":"a.png","data":"<base64>"}
///                                             answers {"id":8,"event":"attachment","attachment":{...}} or "error"
///   {"op":"remove_attachment","id":9,"attachment":"<id>"}  answers {"id":9,"event":"removed","removed":true}
/// It writes {"conn":1,"event":"message","text":"..."} for each server message and {"conn":1,"event":"closed"} once a
/// connection ends. Messages of one connection are handled in order; connections run independently.
public enum YeetHost {
    public static var configDirectory: URL {
        ProcessInfo.processInfo.environment["YEET_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? ConfigStore().directory
    }

    /// `yeet remote [--bind host:port] [--origin https://host] [--set-key [key]] [--enroll]`.
    public static func remote(_ arguments: [String]) async throws {
        let configDirectory = Self.configDirectory
        let gateway = Gateway(configDirectory: configDirectory)
        // A long-running host runs the scheduled tasks too; the scheduler's lease keeps them in one process.
        let scheduler = TaskScheduler(configDirectory: configDirectory)
        scheduler.start()
        setvbuf(stdout, nil, _IOLBF, 0)
        var bind = "127.0.0.1:7331", origin: String?, setKey = false, key: String?, enroll = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            let value = index + 1 < arguments.count && !arguments[index + 1].hasPrefix("--") ? arguments[index + 1] : nil
            switch argument {
            case "--bind": bind = value ?? bind; index += 1
            case "--origin": origin = value; index += 1
            case "--set-key": setKey = true; key = value; if value != nil { index += 1 }
            case "--enroll": enroll = true
            default: FileHandle.standardError.write(Data("unknown argument \(argument)\n".utf8)); exit(2)
            }
            index += 1
        }
        let parts = bind.split(separator: ":")
        guard parts.count >= 2, let port = Int(parts.last!) else { throw CocoaError(.formatting) }
        let host = parts.dropLast().joined(separator: ":")
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        let publicOrigin = origin.flatMap(URL.init(string:)) ?? (loopback ? URL(string: "http://localhost:\(port)") : nil)
        let auth = try RemoteAuth(configDirectory: configDirectory, publicOrigin: publicOrigin)
        if setKey { print("Remote access key: \(try auth.setAccessKey(key))") }
        if enroll { print("Passkey enrollment link (10 minutes): \(try auth.issueEnrollment())") }
        if !loopback && !auth.required { throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "Set an access key (--set-key) or enroll a passkey before binding beyond loopback"]) }
        let server = RemoteServer(gateway: gateway, auth: auth, webDirectory: RemoteServer.installedWebUI())
        print("Yeet Remote listening on http://\(bind)" + (publicOrigin.map { " (origin \($0.absoluteString))" } ?? ""))
        try await server.run(host: host, port: port)
    }

    @MainActor
    public static func stdio() async throws {
        let output = OutputLine()
        let gateway = Gateway(configDirectory: configDirectory)
        let scheduler = TaskScheduler(configDirectory: configDirectory)
        scheduler.start()
        var queues: [Int: AsyncStream<String>.Continuation] = [:]
        func open(_ conn: Int) async {
            guard queues[conn] == nil else { return }
            let (stream, continuation) = AsyncStream<String>.makeStream()
            queues[conn] = continuation
            await gateway.open(conn) { text in
                if let text {
                    output.write(["conn": .int(conn), "event": "message", "text": .string(text)])
                } else {
                    output.write(["conn": .int(conn), "event": "closed"])
                }
            }
            Task {
                for await text in stream { await gateway.receive(conn, text: text) }
                await gateway.close(conn)
            }
        }
    for await line in stdinLines() {
        guard let request = JSON(parsing: line), let op = request["op"]?.string else { continue }
        let conn = request["conn"]?.double.map { Int($0) } ?? 0
        switch op {
        case "open":
            await open(conn)
        case "send":
            if queues[conn] == nil { await open(conn) }
            queues[conn]?.yield(request["text"]?.string ?? "")
        case "close":
            queues.removeValue(forKey: conn)?.finish()
        case "info":
            output.write(["id": request["id"] ?? .null, "event": "info", "info": RemoteProtocol.info])
        case "attachment":
            do {
                guard let data = request["data"]?.string.flatMap({ Data(base64Encoded: $0) }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let stored = try AttachmentStore.shared.store(
                    mediaType: request["media_type"]?.string ?? "application/octet-stream", bytes: data, name: request["name"]?.string)
                output.write(["id": request["id"] ?? .null, "event": "attachment", "attachment": stored])
            } catch {
                output.write(["id": request["id"] ?? .null, "event": "error", "message": .string(String(describing: error))])
            }
        case "remove_attachment":
            let removed = AttachmentStore.shared.remove(request["attachment"]?.string ?? "")
            output.write(["id": request["id"] ?? .null, "event": "removed", "removed": .bool(removed)])
        default:
            continue
        }
    }
    for queue in queues.values { queue.finish() }
        _ = scheduler
    }
}

final class OutputLine: @unchecked Sendable {
    private let lock = NSLock()
    func write(_ value: JSON) {
        let line = value.wireText + "\n"
        lock.withLock { FileHandle.standardOutput.write(Data(line.utf8)) }
    }
}

/// Standard input as lines, read on a thread of its own. Not `FileHandle.bytes`: its readers share one serial queue with
/// blocking reads, so another reader (an MCP server's output) could stall it.
func stdinLines() -> AsyncStream<String> {
    AsyncStream { continuation in
        let thread = Thread {
            while let line = readLine(strippingNewline: true) { continuation.yield(line) }
            continuation.finish()
        }
        thread.start()
    }
}
