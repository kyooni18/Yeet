import Foundation
import GenericAI

/// Background-capable shell jobs (ports Yeet `shell_jobs.rs` / `run_shell` / `shell_job`, spec Ch03 §14, Ch06 §2/§4).
/// Each job runs in its **own process group** (posix_spawn `POSIX_SPAWN_SETPGROUP`), so stop/timeout/shutdown signal
/// the whole tree, including backgrounded descendants. The registry reaps children, enforces limits, prunes finished
/// jobs and kills everything still running on `shutdown()` (also called when the owning `Harness` is deallocated).
public final class ShellJobs: @unchecked Sendable {
    public static let maxRunning = 32, maxCompleted = 64, retention: TimeInterval = 3600
    static let inlineLimit = 16_384, stdoutWindow = 12_288, stderrWindow = 4_096, logLimit = 16 << 20

    final class Job: @unchecked Sendable {
        let id = UUID().uuidString, command: String, started = Date(), cwdStart: URL, scratch: URL
        var pid: pid_t = 0
        let lock = NSLock()
        let out: Proc.State, err: Proc.State
        var log = Data(), spans: [(start: Int, end: Int, stream: String)] = [], logTruncated = false
        var exit: Int32?, signaled = false, finished: Date?, cancel = false, timedOut = false, timeout = 0
        var cwdEnd: URL?, cwdApplied = false
        init(command: String, cwdStart: URL, scratch: URL, capture: Int) {
            self.command = command; self.cwdStart = cwdStart; self.scratch = scratch
            out = Proc.State(capture); err = Proc.State(capture)
        }
        var running: Bool { lock.withLock { exit == nil } }
        func append(_ stream: String, _ d: Data) {
            (stream == "stdout" ? out : err).push(d)
            lock.withLock {
                let room = ShellJobs.logLimit - log.count
                if d.count > room { logTruncated = true }
                guard room > 0 else { return }
                let chunk = d.prefix(room)
                if let l = spans.last, l.stream == stream { spans[spans.count - 1].end += chunk.count }
                else { spans.append((log.count, log.count + chunk.count, stream)) }
                log.append(chunk)
            }
        }
    }

    private let ws: Workspace
    let lock = NSLock()
    var jobs: [String: Job] = [:]
    /// Working directory persisted between `run_shell` calls (nil ⇒ workspace root).
    public private(set) var shellCwd: URL?

    public init(workspace: Workspace) { ws = workspace }
    deinit { shutdown() }

    /// Process IDs of jobs currently running (their process-group ids are identical).
    public var runningPIDs: [pid_t] { lock.withLock { jobs.values.filter(\.running).map(\.pid) } }

    /// Kills every running job's process group (SIGTERM, then SIGKILL after 2 s) and forgets all jobs.
    public func shutdown() {
        let all = lock.withLock { let j = Array(jobs.values); jobs = [:]; return j }
        for j in all where j.running { j.lock.withLock { j.cancel = true }; kill(group: j.pid, escalate: false) }
        let deadline = Date().addingTimeInterval(2)
        while all.contains(where: \.running), Date() < deadline { usleep(20_000) }
        for j in all where j.running { killpg(j.pid, SIGKILL) }
    }

    // MARK: Start

    struct StartOptions { var command: String; var direct: (String, [String])?; var shell = "auto"; var loadConfig = false; var login = false
                          var cwd: URL; var timeout: Int = 0; var allowWrite = true; var trackCwd = true }

    func start(_ o: StartOptions) throws -> Job {
        guard ws.shellRunnable else {
            throw Workspace.Denied(description: "Shell commands need a sandbox, and none is available on this platform (Seatbelt is macOS-only). Set sandboxShell = false to run unsandboxed; this gives no isolation.")
        }
        prune()
        if lock.withLock({ jobs.values.filter(\.running).count }) >= Self.maxRunning {
            throw Workspace.Denied(description: "Running shell job limit reached (\(Self.maxRunning)); wait for a job to finish before starting more")
        }
        let scratch = Workspace.canonical(try { () -> URL in
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-scratch-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }())
        let job = Job(command: o.command, cwdStart: o.cwd, scratch: scratch, capture: ws.maxOutputBytes)
        var (exe, args) = try launch(o, cwdFile: o.trackCwd && o.direct == nil ? scratch.appendingPathComponent("cwd") : nil)
        var env = BuiltinTools.nonInteractiveEnv(pty: false)
        if ws.sandboxShell {
            args = ["-p", BuiltinTools.seatbelt(ws, scratch: scratch, allowWrite: o.allowWrite), exe] + args; exe = "/usr/bin/sandbox-exec"
            env = BuiltinTools.sandboxEnv(ws, scratch: scratch, cwd: o.cwd).merging(env) { $1 }
        } else { env = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        try spawn(job, exe, args, env, o.cwd)
        job.timeout = o.timeout
        lock.withLock { jobs[job.id] = job }
        if o.timeout > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(o.timeout)) { [weak self, weak job] in
                guard let job, job.running else { return }
                job.lock.withLock { job.timedOut = true }; self?.kill(group: job.pid, escalate: true)
            }
        }
        return job
    }

    /// Shell selection (spec Ch06 §2.6) plus the cwd-report wrapper.
    func launch(_ o: StartOptions, cwdFile: URL?) throws -> (String, [String]) {
        if let (e, a) = o.direct {
            let path = e.hasPrefix("/") ? e : (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
                .map { "\($0)/\(e)" }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/env"
            return path == "/usr/bin/env" ? (path, [e] + a) : (path, a)
        }
        var script = o.command
        if let f = cwdFile {
            script += "\n__yeet_status=$?\nprintf '%s' \"$(pwd -P)\" > '\(f.path.replacingOccurrences(of: "'", with: "'\\''"))'\nexit $__yeet_status"
        }
        let want = o.shell == "auto" ? "bash" : o.shell
        switch want {
        case "bash": return ("/bin/bash", (o.loadConfig ? [] : ["--noprofile", "--norc"]) + (o.login ? ["-l"] : []) + ["-c", script])
        case "zsh": return ("/bin/zsh", (o.loadConfig ? [] : ["-f"]) + (o.login ? ["-l"] : []) + ["-c", script])
        case "sh": if o.login && !o.loadConfig { throw Workspace.Denied(description: "A login sh may load user profiles; set loadConfig=true explicitly") }
            return ("/bin/sh", (o.login ? ["-l"] : []) + ["-c", script])
        default: throw Workspace.Denied(description: "Requested shell '\(o.shell)' is unavailable")
        }
    }

    func spawn(_ job: Job, _ exe: String, _ args: [String], _ env: [String: String], _ cwd: URL) throws {
        var o = [Int32](repeating: 0, count: 2), e = [Int32](repeating: 0, count: 2)
        guard pipe(&o) == 0, pipe(&e) == 0 else { throw Workspace.Denied(description: "pipe() failed") }
        var fa: posix_spawn_file_actions_t? = nil, attr: posix_spawnattr_t? = nil
        posix_spawn_file_actions_init(&fa); posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, o[1], 1); posix_spawn_file_actions_adddup2(&fa, e[1], 2)
        for fd in [o[0], o[1], e[0], e[1]] { posix_spawn_file_actions_addclose(&fa, fd) }
        posix_spawn_file_actions_addchdir_np(&fa, cwd.path)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)
        var argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, &fa, &attr, argv, envp)
        close(o[1]); close(e[1])
        guard rc == 0 else { close(o[0]); close(e[0]); throw Workspace.Denied(description: "Failed to start \(exe): \(String(cString: strerror(rc)))") }
        job.pid = pid
        let readers = DispatchGroup()
        for (fd, name) in [(o[0], "stdout"), (e[0], "stderr")] {
            readers.enter()
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 8192)
                while true {
                    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let r = poll(&p, 1, 100)
                    if r > 0 { let n = read(fd, &buf, buf.count); if n <= 0 { break }; job.append(name, Data(buf.prefix(n))) }
                    else if r == 0, !job.running { break }       // process gone; ignore descendants still holding the pipe
                    else if r < 0, errno != EINTR { break }
                }
                close(fd); readers.leave()
            }
        }
        Thread.detachNewThread { [weak self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            job.lock.withLock { job.exit = code; job.signaled = (status & 0x7f) != 0 }
            readers.wait()
            if let f = try? String(contentsOf: job.scratch.appendingPathComponent("cwd"), encoding: .utf8), !f.isEmpty {
                job.lock.withLock { job.cwdEnd = URL(fileURLWithPath: f) }
            }
            try? FileManager.default.removeItem(at: job.scratch)
            job.lock.withLock { job.finished = Date() }
            killpg(pid, SIGKILL)                                   // reap stragglers left in the group
            self?.prune()
        }
    }

    /// SIGTERM the group; optionally escalate to SIGKILL after 3 s.
    func kill(group pid: pid_t, escalate: Bool) {
        killpg(pid, SIGTERM)
        guard escalate else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { killpg(pid, SIGKILL) }
    }

    func stop(_ job: Job) { job.lock.withLock { job.cancel = true }; if job.running { kill(group: job.pid, escalate: true) } }

    func prune() {
        lock.withLock {
            let done = jobs.values.filter { !$0.running }.sorted { ($0.finished ?? .distantPast) < ($1.finished ?? .distantPast) }
            var drop = Set(done.dropLast(Self.maxCompleted).map(\.id))
            for j in done where Date().timeIntervalSince(j.finished ?? Date()) >= Self.retention { drop.insert(j.id) }
            for id in drop { jobs[id] = nil }
        }
    }

    func job(_ id: String) throws -> Job {
        prune()
        guard let j = lock.withLock({ jobs[id] }) else { throw Workspace.Denied(description: "Unknown shell job: \(id)") }
        return j
    }

    /// Polls until the job finishes or `seconds` elapse. Task cancellation stops the job (Yeet: cancel propagates).
    func wait(_ job: Job, seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while job.running {
            if Task.isCancelled { stop(job); return false }
            if Date() >= end { return false }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return true
    }

    // MARK: Snapshots

    static func window(_ s: String, _ max: Int) -> String {
        let u = Array(s.utf8)
        guard u.count > max else { return s }
        let headEnd = max / 4, tailStart = u.count - (max - max / 4)
        return String(decoding: u[..<headEnd], as: UTF8.self) + "... [\(tailStart - headEnd) bytes omitted] ...\n" + String(decoding: u[tailStart...], as: UTF8.self)
    }

    func snapshot(_ j: Job, includeOutput: Bool = true) -> [String: Any] {
        let (exit, signaled, cancel, timedOut, finished) = j.lock.withLock { (j.exit, j.signaled, j.cancel, j.timedOut, j.finished) }
        let (so, soTrunc) = j.out.text(), (se, seTrunc) = j.err.text()
        var d: [String: Any] = ["jobId": j.id, "command": j.command, "pid": Int(j.pid), "processGroup": Int(j.pid),
                                "cancelRequested": cancel, "retentionSeconds": 3600, "retainedCompletedLimit": 64, "outputAvailable": true]
        if let exit {
            d["status"] = cancel && signaled ? "cancelled" : "completed"; d["state"] = "exited"; d["exitCode"] = Int(exit)
            d["succeeded"] = exit == 0 && !timedOut
            d["durationMilliseconds"] = Int(((finished ?? Date()).timeIntervalSince(j.started)) * 1000)
            if timedOut { d["timedOut"] = true }
            if includeOutput {
                d["stdoutBytes"] = j.out.lock.withLock { j.out.total }; d["stderrBytes"] = j.err.lock.withLock { j.err.total }
                d["stdoutTruncated"] = soTrunc; d["stderrTruncated"] = seTrunc
                let windowed = so.utf8.count + se.utf8.count > Self.inlineLimit
                d["stdout"] = windowed ? Self.window(so, Self.stdoutWindow) : so
                d["stderr"] = windowed ? Self.window(se, Self.stderrWindow) : se
                if windowed { d["outputWindowed"] = true; d["responseTruncated"] = true
                    d["outputHint"] = "Read retained output with shell_job action=output, this jobId, and offset=0; follow nextOffset while hasMore." }
                else { d["responseTruncated"] = false }
            }
        } else {
            d["status"] = cancel ? "stopping" : "running"; d["state"] = "running"
            d["elapsedMilliseconds"] = Int(Date().timeIntervalSince(j.started) * 1000)
        }
        d["captureTruncated"] = soTrunc || seTrunc || j.lock.withLock { j.logTruncated }
        d["captureComplete"] = !(soTrunc || seTrunc || j.lock.withLock { j.logTruncated })
        return d
    }

    /// Persists the directory a finished job ended in (once), if it is still inside the workspace.
    func applyCwd(_ j: Job) -> String? {
        let (end, applied) = j.lock.withLock { (j.cwdEnd, j.cwdApplied) }
        guard !applied, let end else { return nil }
        j.lock.withLock { j.cwdApplied = true }
        let c = Workspace.canonical(end)
        let inside = PathRules.isInside(c.path, root: ws.root.path, style: PathRules.native)
        if inside { lock.withLock { shellCwd = c } }          // also covers a rewritten leading `cd` (cwdStart is already the target)
        if c.path == j.cwdStart.path { return nil }
        if inside { return c.path }
        return "\(c.path) is outside the session context; next command starts in \(j.cwdStart.path)"
    }

    func setCwd(_ u: URL?) { lock.withLock { shellCwd = u } }

    func page(_ j: Job, offset: Int, maxBytes: Int) throws -> [String: Any] {
        let (data, spans, total, finished) = j.lock.withLock { (j.log, j.spans, j.log.count, j.exit != nil) }
        guard offset <= total else { throw Workspace.Denied(description: "Shell output offset \(offset) is past \(total) stored bytes") }
        let end = min(total, offset + maxBytes)
        var chunks: [[String: Any]] = []
        for s in spans where s.end > offset && s.start < end {
            let a = max(s.start, offset), b = min(s.end, end)
            chunks.append(["stream": s.stream, "content": String(decoding: data[a..<b], as: UTF8.self)])
        }
        return ["chunks": chunks, "offset": offset, "nextOffset": end, "totalBytes": total, "hasMore": end < total || !finished,
                "finished": finished, "truncated": j.lock.withLock { j.logTruncated }]
    }
}
