import Foundation
import GenericAI

#if os(Windows)
/// Windows has no `pid_t`; jobs keep the same shape and are refused before any process starts.
public typealias pid_t = Int32
#endif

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
        while all.contains(where: \.running), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        for j in all where j.running { forceKill(group: j.pid) }
    }

    // MARK: Start

    struct StartOptions { var command: String; var direct: (String, [String])?; var shell = "auto"; var loadConfig = false; var login = false
                          var cwd: URL; var timeout: Int = 0; var allowWrite = true; var trackCwd = true
                          /// false runs unsandboxed (the policy's `unlimited` mode, or a command an allowed prefix covers).
                          var sandboxed = true; var read: SandboxPolicy.WorkspaceRead = .all; var environment: [String: String] = [:]
                          /// How much of `.git` and `.yeet` a sandboxed command may write.
                          var metadata = MetadataAccess.protected
                          var networkAllow: Set<SandboxPolicy.NetworkEndpoint> = [] }

    func start(_ o: StartOptions) throws -> Job {
        // Seatbelt cannot enforce a network allowlist yet, so a sandboxed command that asks for one is refused, as in Rust.
        if o.sandboxed && !o.networkAllow.isEmpty {
            throw Workspace.Denied(description: "This sandbox backend cannot safely enforce the requested network allowlist yet.")
        }
        guard ws.shellRunnable else {
            throw Workspace.Denied(description: "Shell commands need a sandbox, and none is available on this platform (Seatbelt is macOS-only). Setting sandboxShell to false in config.json runs unsandboxed; this gives no isolation.")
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
        if ws.sandboxShell && o.sandboxed {
            args = ["-p", BuiltinTools.seatbelt(ws, scratch: scratch, allowWrite: o.allowWrite, read: o.read,
                                                metadata: o.metadata), exe] + args; exe = "/usr/bin/sandbox-exec"
            env = BuiltinTools.sandboxEnv(ws, scratch: scratch, cwd: o.cwd).merging(env) { $1 }
        } else { env = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        // The policy's environment is the user's explicit choice, so it wins over the defaults.
        env.merge(o.environment) { _, policy in policy }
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
            let suffix = e.hasSuffix(Platform.executableSuffix) ? "" : Platform.executableSuffix   // "" on POSIX
            #if os(Windows)
            if let found = URL(fileURLWithPath: e).path.contains(":") ? e : HostCommand.find(e) { return (found, a) }
            throw Workspace.Denied(description: "\(e) was not found on PATH")
            #endif
            let path = e.hasPrefix("/") ? e : (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
                .split(separator: Character(Platform.pathListSeparator))
                .map { "\($0)/\(e)\(suffix)" }.first { Platform.isExecutable($0) } ?? "/usr/bin/env"
            return path == "/usr/bin/env" ? (path, [e] + a) : (path, a)
        }
        let want = o.shell == "auto" ? Self.autoShell : o.shell
        #if os(Windows)
        return try Self.windowsLaunch(want, o, cwdFile: cwdFile)
        #endif
        var script = o.command
        if let f = cwdFile {
            script += "\n__yeet_status=$?\nprintf '%s' \"$(pwd -P)\" > '\(f.path.replacingOccurrences(of: "'", with: "'\\''"))'\nexit $__yeet_status"
        }
        switch want {
        case "bash": return ("/bin/bash", (o.loadConfig ? [] : ["--noprofile", "--norc"]) + (o.login ? ["-l"] : []) + ["-c", script])
        case "zsh": return ("/bin/zsh", (o.loadConfig ? [] : ["-f"]) + (o.login ? ["-l"] : []) + ["-c", script])
        case "sh": if o.login && !o.loadConfig { throw Workspace.Denied(description: "A login sh may load user profiles; set loadConfig=true explicitly") }
            return ("/bin/sh", (o.login ? ["-l"] : []) + ["-c", script])
        default: throw Workspace.Denied(description: "Requested shell '\(o.shell)' is unavailable")
        }
    }

    /// `auto` is bash. On Windows that is Git for Windows' bash when it is on PATH (never WSL's `System32\bash.exe`,
    /// which runs inside Linux with different paths), and PowerShell otherwise.
    public static var autoShell: String {
        #if os(Windows)
        return gitBash == nil ? "powershell" : "bash"
        #else
        return "bash"
        #endif
    }

    #if os(Windows)
    static var gitBash: String? {
        guard let bash = HostCommand.find("bash.exe"), !bash.lowercased().contains("\\windows\\system32\\") else {
            // Git for Windows' default location, for installs that only put git.exe (cmd\) on PATH.
            let fallback = (ProcessInfo.processInfo.environment["ProgramFiles"] ?? "C:\\Program Files") + "\\Git\\bin\\bash.exe"
            return Platform.isExecutable(fallback) ? fallback : nil
        }
        return bash
    }

    static func windowsLaunch(_ shell: String, _ o: StartOptions, cwdFile: URL?) throws -> (String, [String]) {
        // The native form (C:\\...): Foundation's `URL.path` is not a path bash or PowerShell can always open.
        let cwdPath = cwdFile?.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? cwdFile?.path
        switch shell {
        case "bash", "sh":
            guard let bash = gitBash else {
                throw Workspace.Denied(description: "bash is unavailable: install Git for Windows, or use shell \"powershell\"")
            }
            var script = o.command
            if let f = cwdPath {
                // `pwd -W` prints the Windows form (C:/...) that the next job's working directory needs.
                script += "\n__yeet_status=$?\nprintf '%s' \"$(pwd -W)\" > '\(f.replacingOccurrences(of: "'", with: "'\\''"))'\nexit $__yeet_status"
            }
            return (bash, (o.loadConfig ? [] : ["--noprofile", "--norc"]) + (o.login ? ["-l"] : []) + ["-c", script])
        case "powershell":
            guard let exe = HostCommand.find("pwsh.exe") ?? HostCommand.find("powershell.exe") else {
                throw Workspace.Denied(description: "PowerShell was not found on PATH")
            }
            var script = o.command
            if let f = cwdPath {
                let target = f.replacingOccurrences(of: "'", with: "''")
                script += "\n$__yeetStatus = if ($?) { if ($LASTEXITCODE) { $LASTEXITCODE } else { 0 } } else { if ($LASTEXITCODE) { $LASTEXITCODE } else { 1 } }"
                    + "\n[IO.File]::WriteAllText('\(target)', (Get-Location).ProviderPath)\nexit $__yeetStatus"
            }
            return (exe, ["-NoLogo", "-NonInteractive"] + (o.loadConfig ? [] : ["-NoProfile"]) + ["-Command", script])
        default:
            throw Workspace.Denied(description: "Requested shell '\(shell)' is unavailable on Windows; use bash or powershell")
        }
    }
    #endif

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
        var reporter = ProgressReporter(job)
        while job.running {
            reporter.report()
            if Task.isCancelled { stop(job); return false }
            if Date() >= end { return false }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return true
    }

    // MARK: Progress

    /// Reports a job's start and latest output lines to the call's progress sink, about five times a second and only when
    /// they changed.
    struct ProgressReporter {
        private let job: Job
        private var next = Date.distantPast
        private var stored = -1
        private var lines: [String]?

        init(_ job: Job) { self.job = job }

        mutating func report() {
            guard let sink = ToolProgress.sink, Date() >= next else { return }
            next = Date().addingTimeInterval(0.2)
            let (count, tail) = job.lock.withLock { (job.log.count, Data(job.log.suffix(8192))) }
            guard count != stored else { return }
            stored = count
            let latest = ToolProgress.tail(tail, clipped: count > tail.count)
            guard latest != lines else { return }
            lines = latest
            sink(job.started, latest)
        }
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
        let inside = ws.isAccessible(c)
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
