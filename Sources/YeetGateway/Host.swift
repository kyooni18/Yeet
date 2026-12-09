import Foundation
import GenericAI
import YeetCore
import YeetService

/// The `yeet gateway` and `yeet kill` commands; `yeet remote` extends this in YeetRemote.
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

/// `yeet kill [--dry-run]`: stops every other `yeet` process (TUIs, detached replies, Remote, gateways) with SIGTERM, then
/// SIGKILL for any still running after two seconds.
public enum YeetKill {
    public static func run(_ arguments: [String]) -> [String] {
        #if os(Windows)
        // taskkill /F ends them at once (no SIGTERM for console programs). No /T: this process may be a descendant of
        // a target, such as a shell job of a running TUI.
        let me = pid_t(ProcessInfo.processInfo.processIdentifier)
        let targets = processes().filter { $0.pid != me }
        guard !targets.isEmpty else { return ["No other yeet processes are running."] }
        var lines = targets.map { "\($0.pid)  \($0.command)" }
        if arguments.contains("--dry-run") { return ["Would stop:"] + lines }
        let task = HostCommand.process("taskkill.exe", ["/F"] + targets.flatMap { ["/PID", String($0.pid)] })
        task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
        try? task.run(); task.waitUntilExit()
        let alive = Set(processes().map(\.pid))
        let stopped = targets.filter { !alive.contains($0.pid) }.count
        lines.insert("Stopped \(stopped) of \(targets.count) yeet process\(targets.count == 1 ? "" : "es"):", at: 0)
        return lines
        #else
        let me = getpid()
        let targets = processes().filter { $0.pid != me }
        guard !targets.isEmpty else { return ["No other yeet processes are running."] }
        var lines = targets.map { "\($0.pid)  \($0.command)" }
        if arguments.contains("--dry-run") { return ["Would stop:"] + lines }
        for target in targets { kill(target.pid, SIGTERM) }
        for _ in 0..<20 where targets.contains(where: { kill($0.pid, 0) == 0 }) { Thread.sleep(forTimeInterval: 0.1) }
        let stubborn = targets.filter { kill($0.pid, 0) == 0 }
        for target in stubborn { kill(target.pid, SIGKILL) }
        lines.insert("Stopped \(targets.count) yeet process\(targets.count == 1 ? "" : "es")\(stubborn.isEmpty ? "" : " (\(stubborn.count) forced)"):", at: 0)
        return lines
        #endif
    }

    /// Parses `tasklist /FO CSV /NH` rows (`"yeet.exe","1234","Console","1","12,345 K"`), skipping other lines such as
    /// the `INFO: No tasks...` notice.
    static func parseTasklist(_ text: String) -> [(pid: pid_t, command: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let row = line.trimmingCharacters(in: .whitespaces)
            guard row.count >= 2, row.hasPrefix("\""), row.hasSuffix("\"") else { return nil }
            let fields = row.dropFirst().dropLast().components(separatedBy: "\",\"")
            guard fields.count >= 2, fields[0].lowercased() == "yeet.exe", let pid = pid_t(fields[1]) else { return nil }
            return (pid, fields[0])
        }
    }

    #if os(Windows)
    static func processes() -> [(pid: pid_t, command: String)] {
        let process = HostCommand.process("tasklist.exe", ["/FO", "CSV", "/NH", "/FI", "IMAGENAME eq yeet.exe"])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parseTasklist(String(decoding: data, as: UTF8.self))
    }
    #else
    /// Processes whose executable is named `yeet`.
    static func processes() -> [(pid: pid_t, command: String)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ucomm=,args="]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count >= 2, let pid = pid_t(fields[0]), fields[1] == "yeet" else { return nil }
            return (pid, fields.count > 2 ? fields[2].trimmingCharacters(in: .whitespaces) : String(fields[1]))
        }
    }
    #endif
}
