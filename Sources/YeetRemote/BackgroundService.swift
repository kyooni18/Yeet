import Foundation
import YeetCore

/// A server that `yeet <command> --background` runs detached: `yeet remote` or `yeet mcpserver`.
struct BackgroundService: Sendable {
    let command: String
    let name: String

    static let remote = BackgroundService(command: "remote", name: "Yeet Remote")
    static let mcpServer = BackgroundService(command: "mcpserver", name: "Yeet MCP server")

    func directory(_ config: URL) -> URL { config.appendingPathComponent(command) }
    func pidFile(_ config: URL) -> URL { directory(config).appendingPathComponent("\(command).pid") }
    func logFile(_ config: URL) -> URL { directory(config).appendingPathComponent("\(command).log") }

    /// `yeet <command> status`.
    func printStatus(_ config: URL) {
        if let pid = runningPID(config) { print("\(name) is running (pid \(pid)).") }
        else { print("\(name) is not running in the background.") }
    }

    /// `yeet <command> stop`.
    func stopRunning(_ config: URL) {
        guard let pid = runningPID(config) else {
            print("\(name) is not running in the background.")
            return
        }
        stop(pid)
        // It ends its shell jobs first; saying "stopped" before that would make an immediate restart fail.
        let deadline = Date().addingTimeInterval(5)
        while runningPID(config) == pid {
            guard Date() < deadline else { return print("\(name) (pid \(pid)) was told to stop but is still running.") }
            Thread.sleep(forTimeInterval: 0.05)
        }
        try? FileManager.default.removeItem(at: pidFile(config))
        print("Stopped \(name) (pid \(pid)).")
    }
}

#if !os(Windows)
/// `--background`: one detached process, its pid and its output in `<config>/<command>/`.
extension BackgroundService {
    /// The pid of the background process when that process is alive. After a crash or a restart of the computer another
    /// program can have its pid, so the file also says when the process started. Files from before that hold only the pid.
    func runningPID(_ config: URL) -> pid_t? {
        guard let text = try? String(contentsOf: pidFile(config), encoding: .utf8) else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard let pid = words.first.flatMap({ pid_t($0) }), pid > 0, kill(pid, 0) == 0,
              words.count < 2 || Self.startTime(pid) == String(words[1]) else { return nil }
        return pid
    }

    /// When a process started, in the system's own terms: only good for comparing.
    static func startTime(_ pid: pid_t) -> String? {
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
        #else
        // Field 22; the name in field 2 may itself hold spaces and parentheses.
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let name = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: name)...].split(separator: " ")
        return fields.count > 19 ? String(fields[19]) : nil
        #endif
    }

    func stop(_ pid: pid_t) { kill(pid, SIGTERM) }

    func start(_ config: URL, arguments: [String]) throws {
        if let pid = runningPID(config) { throw MCPError("\(name) is already running (pid \(pid)); stop it with `yeet \(command) stop`") }
        try FileManager.default.createDirectory(at: logFile(config).deletingLastPathComponent(), withIntermediateDirectories: true)
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let argv = [executable, command] + arguments
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        // The launching shell's other open files stay with it.
        let setsid = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        #else
        // glibc declares these as structs, and does not export POSIX_SPAWN_SETSID to Swift.
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        let setsid: Int16 = 0x80
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logFile(config).path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own: closing the terminal does not hang it up.
        // Default signal handling and an empty mask, whatever the launching shell ignored, so `stop` works.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, setsid | Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var pid: pid_t = 0
        let cArguments = argv.map { strdup($0) } + [nil]
        defer { cArguments.forEach { free($0) } }
        let status = posix_spawn(&pid, executable, &actions, &attributes, cArguments, environ)
        guard status == 0 else { throw MCPError("could not start \(name): \(String(cString: strerror(status)))") }
        try "\(pid) \(Self.startTime(pid) ?? "")\n".write(to: pidFile(config), atomically: true, encoding: .utf8)
        // A server that fails at once (a taken port, a refused bind) shows its error here instead of only in the log.
        Thread.sleep(forTimeInterval: 1)
        var exitStatus: Int32 = 0
        if waitpid(pid, &exitStatus, WNOHANG) == pid {
            try? FileManager.default.removeItem(at: pidFile(config))
            let log = (try? String(contentsOf: logFile(config), encoding: .utf8)) ?? ""
            throw MCPError("\(name) exited at start:\n" + log.split(separator: "\n").suffix(5).joined(separator: "\n"))
        }
        print("\(name) is running in the background (pid \(pid)). Log: \(logFile(config).path)")
        let log = (try? String(contentsOf: logFile(config), encoding: .utf8)) ?? ""
        if let line = log.split(separator: "\n").last(where: { $0.contains("listening") || $0.contains("access key") || $0.contains("enrollment") }) {
            print(line)
        }
    }
}
#endif
