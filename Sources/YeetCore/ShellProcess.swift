import Foundation

// Process management for shell jobs. Each POSIX job runs in its own process group, so stop, timeout and shutdown
// signal the whole tree. On Windows the tree is ended with `taskkill /T`.
#if !os(Windows)
extension ShellJobs {
    func spawn(_ job: Job, _ exe: String, _ args: [String], _ env: [String: String], _ cwd: URL) throws {
        var o = [Int32](repeating: 0, count: 2), e = [Int32](repeating: 0, count: 2)
        guard pipe(&o) == 0, pipe(&e) == 0 else { throw Workspace.Denied(description: "pipe() failed") }
        #if canImport(Darwin)
        var fa: posix_spawn_file_actions_t? = nil, attr: posix_spawnattr_t? = nil
        #else
        // glibc and musl declare these as structs, not optional pointers.
        var fa = posix_spawn_file_actions_t(), attr = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&fa); posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, o[1], 1); posix_spawn_file_actions_adddup2(&fa, e[1], 2)
        for fd in [o[0], o[1], e[0], e[1]] { posix_spawn_file_actions_addclose(&fa, fd) }
        posix_spawn_file_actions_addchdir_np(&fa, cwd.path)
        // Swift worker threads can block SIGTERM. Give the shell an unblocked mask so it can receive a stop.
        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        posix_spawnattr_setsigmask(&attr, &signalMask)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
        // A server's sockets must not reach the command: it could answer on them, and would hold the port after a stop.
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attr, Int16(flags | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        Self.closeDescriptorsOnExec()
        posix_spawnattr_setflags(&attr, Int16(flags))
        #endif
        posix_spawnattr_setpgroup(&attr, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var spawned: pid_t = 0
        let rc = posix_spawn(&spawned, exe, &fa, &attr, argv, envp)
        close(o[1]); close(e[1])
        guard rc == 0 else { close(o[0]); close(e[0]); throw Workspace.Denied(description: "Failed to start \(exe): \(String(cString: strerror(rc)))") }
        let pid = spawned                       // immutable copy: the closures below run concurrently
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

    #if !canImport(Darwin)
    /// Marks every descriptor past standard error close-on-exec, as spawn has no flag for it here.
    private static func closeDescriptorsOnExec() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? [] {
            guard let fd = Int32(name), fd > 2 else { continue }
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | Int32(FD_CLOEXEC)) }
        }
    }
    #endif

    /// SIGTERM the group; optionally escalate to SIGKILL after 3 s.
    func kill(group pid: pid_t, escalate: Bool) {
        killpg(pid, SIGTERM)
        guard escalate else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { killpg(pid, SIGKILL) }
    }

    /// SIGKILL the group immediately (used by `shutdown` after its grace period).
    func forceKill(group pid: pid_t) { killpg(pid, SIGKILL) }
}
#else
extension ShellJobs {
    /// Windows: Foundation's `Process`, with the whole tree stopped through `taskkill /T` (there are no process groups).
    func spawn(_ job: Job, _ exe: String, _ args: [String], _ env: [String: String], _ cwd: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = args
        process.environment = env
        process.currentDirectoryURL = cwd
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out; process.standardError = err
        do { try process.run() } catch {
            throw Workspace.Denied(description: "Failed to start \(exe): \(error.localizedDescription)")
        }
        job.pid = process.processIdentifier
        let readers = DispatchGroup()
        for (pipe, name) in [(out, "stdout"), (err, "stderr")] {
            readers.enter()
            Thread.detachNewThread {
                let handle = pipe.fileHandleForReading
                // `read(upToCount:)` waits here for the whole count or the end, which hides a running command's output.
                while case let chunk = handle.availableData, !chunk.isEmpty { job.append(name, chunk) }
                readers.leave()
            }
        }
        Thread.detachNewThread { [weak self] in
            process.waitUntilExit()
            let pid = process.processIdentifier
            // Descendants that still hold the pipes would block the readers; end the tree first, as POSIX does with killpg.
            Self.taskkill(pid)
            readers.wait()
            let f = try? String(contentsOf: job.scratch.appendingPathComponent("cwd"), encoding: .utf8)
            // `exit` marks the job finished, so set it only once cwdEnd is known: taskkill takes long enough that a
            // waiter would otherwise apply the cwd before it is read and keep the old directory.
            job.lock.withLock {
                if let f, !f.isEmpty { job.cwdEnd = URL(fileURLWithPath: f.trimmingCharacters(in: .whitespacesAndNewlines)) }
                job.exit = process.terminationStatus; job.signaled = process.terminationReason == .uncaughtSignal
            }
            try? FileManager.default.removeItem(at: job.scratch)
            job.lock.withLock { job.finished = Date() }
            self?.prune()
        }
    }

    /// Windows has no SIGTERM: a stop ends the tree at once, so `escalate` changes nothing.
    func kill(group pid: pid_t, escalate: Bool) { Self.taskkill(pid) }
    func forceKill(group pid: pid_t) { Self.taskkill(pid) }

    static func taskkill(_ pid: pid_t) {
        guard pid > 0 else { return }
        let task = HostCommand.process("taskkill.exe", ["/T", "/F", "/PID", String(pid)])
        task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
        try? task.run(); task.waitUntilExit()
    }
}
#endif
