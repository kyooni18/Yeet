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
        switch arguments.first {
        case "status":
            if let pid = RemoteBackground.runningPID(configDirectory) { print("Yeet Remote is running (pid \(pid)).") }
            else { print("Yeet Remote is not running in the background.") }
            return
        case "stop":
            guard let pid = RemoteBackground.runningPID(configDirectory) else {
                print("Yeet Remote is not running in the background.")
                return
            }
            kill(pid, SIGTERM)
            try? FileManager.default.removeItem(at: RemoteBackground.pidFile(configDirectory))
            print("Stopped Yeet Remote (pid \(pid)).")
            return
        default:
            break
        }
        if arguments.contains("--background") {
            try RemoteBackground.start(configDirectory, arguments: arguments.filter { $0 != "--background" })
            return
        }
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
            case "--background": break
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

/// `yeet remote --background`: one detached Remote process, its pid in `<config>/remote/remote.pid` and its output in
/// `<config>/remote/remote.log`.
enum RemoteBackground {
    static func pidFile(_ config: URL) -> URL { config.appendingPathComponent("remote/remote.pid") }
    static func logFile(_ config: URL) -> URL { config.appendingPathComponent("remote/remote.log") }

    /// The pid of the background Remote when that process is alive.
    static func runningPID(_ config: URL) -> pid_t? {
        guard let text = try? String(contentsOf: pidFile(config), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0, kill(pid, 0) == 0 else { return nil }
        return pid
    }

    static func start(_ config: URL, arguments: [String]) throws {
        if let pid = runningPID(config) { throw MCPError("Yeet Remote is already running (pid \(pid)); stop it with `yeet remote stop`") }
        try FileManager.default.createDirectory(at: logFile(config).deletingLastPathComponent(), withIntermediateDirectories: true)
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let argv = [executable, "remote"] + arguments
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logFile(config).path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own: closing the terminal does not hang it up.
        // Default signal handling and an empty mask, whatever the launching shell ignored, so `yeet remote stop` works.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var pid: pid_t = 0
        let cArguments = argv.map { strdup($0) } + [nil]
        defer { cArguments.forEach { free($0) } }
        let status = posix_spawn(&pid, executable, &actions, &attributes, cArguments, environ)
        guard status == 0 else { throw MCPError("could not start Yeet Remote: \(String(cString: strerror(status)))") }
        try "\(pid)\n".write(to: pidFile(config), atomically: true, encoding: .utf8)
        // A server that fails at once (a taken port, a refused bind) shows its error here instead of only in the log.
        Thread.sleep(forTimeInterval: 1)
        var exitStatus: Int32 = 0
        if waitpid(pid, &exitStatus, WNOHANG) == pid {
            try? FileManager.default.removeItem(at: pidFile(config))
            let log = (try? String(contentsOf: logFile(config), encoding: .utf8)) ?? ""
            throw MCPError("Yeet Remote exited at start:\n" + log.split(separator: "\n").suffix(5).joined(separator: "\n"))
        }
        print("Yeet Remote is running in the background (pid \(pid)). Log: \(logFile(config).path)")
        let log = (try? String(contentsOf: logFile(config), encoding: .utf8)) ?? ""
        if let line = log.split(separator: "\n").last(where: { $0.contains("listening") || $0.contains("access key") || $0.contains("enrollment") }) {
            print(line)
        }
    }
}

/// `yeet kill [--dry-run]`: stops every other `yeet` process (TUIs, detached replies, Remote, gateways) with SIGTERM, then
/// SIGKILL for any still running after two seconds.
public enum YeetKill {
    public static func run(_ arguments: [String]) -> [String] {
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
    }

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
}
