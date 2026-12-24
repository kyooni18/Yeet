import Foundation
import GenericAI
import YeetCore
import YeetGateway
import YeetService

extension YeetHost {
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
            RemoteBackground.stop(pid)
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
        #if canImport(Darwin)
        setvbuf(stdout, nil, _IOLBF, 0)
        #endif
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
        // A public origin means a tunnel or proxy in front: loopback alone no longer says who is asking.
        let localOrigin = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(publicOrigin?.host ?? "")
        if !(loopback && localOrigin) && !auth.required { throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "Set an access key (--set-key) or enroll a passkey before binding beyond loopback or using a public --origin"]) }
        let server = RemoteServer(gateway: gateway, auth: auth, webDirectory: RemoteServer.installedWebUI())
        print("Yeet Remote listening on http://\(bind)" + (publicOrigin.map { " (origin \($0.absoluteString))" } ?? ""))
        fflush(nil) // Linux keeps stdout fully buffered into the background log.
        try await server.run(host: host, port: port)
    }
}

#if !os(Windows)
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

    static func stop(_ pid: pid_t) { kill(pid, SIGTERM) }

    static func start(_ config: URL, arguments: [String]) throws {
        if let pid = runningPID(config) { throw MCPError("Yeet Remote is already running (pid \(pid)); stop it with `yeet remote stop`") }
        try FileManager.default.createDirectory(at: logFile(config).deletingLastPathComponent(), withIntermediateDirectories: true)
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let argv = [executable, "remote"] + arguments
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        let setsid = Int16(POSIX_SPAWN_SETSID)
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
        // Default signal handling and an empty mask, whatever the launching shell ignored, so `yeet remote stop` works.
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
#endif
