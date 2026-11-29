import Foundation
import GenericAI
import YeetCore
import YeetGateway

// The gateway over stdin/stdout for the native app's host. Each line is one JSON request:
//   {"op":"open","conn":1}                    opens a connection
//   {"op":"send","conn":1,"text":"..."}       one Remote protocol client message
//   {"op":"close","conn":1}
//   {"op":"info","id":7}                      answers {"id":7,"event":"info","info":{...}}
//   {"op":"attachment","id":8,"media_type":"image/png","name":"a.png","data":"<base64>"}
//                                             answers {"id":8,"event":"attachment","attachment":{...}} or "error"
//   {"op":"remove_attachment","id":9,"attachment":"<id>"}  answers {"id":9,"event":"removed","removed":true}
// It writes {"conn":1,"event":"message","text":"..."} for each server message and {"conn":1,"event":"closed"} once a
// connection ends. Messages of one connection are handled in order; connections run independently.

let output = OutputLine()
let configDirectory = ProcessInfo.processInfo.environment["YEET_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
    ?? ConfigStore().directory
let gateway = Gateway(configDirectory: configDirectory)
var queues: [Int: AsyncStream<String>.Continuation] = [:]

final class OutputLine: @unchecked Sendable {
    private let lock = NSLock()
    func write(_ value: JSON) {
        let line = value.wireText + "\n"
        lock.withLock { FileHandle.standardOutput.write(Data(line.utf8)) }
    }
}

@MainActor func open(_ conn: Int) async {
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

for try await line in FileHandle.standardInput.bytes.lines {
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
try? await Task.sleep(for: .milliseconds(200))
