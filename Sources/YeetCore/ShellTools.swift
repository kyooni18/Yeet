import Foundation
import GenericAI

extension BuiltinTools {
    /// Schemas are Yeet's (spec Ch03 §15) minus the root `oneOf` (rejected by Anthropic; validated in code instead).
    static func rawSchema(_ json: String) -> Schema { .raw(JSON(parsing: json)!) }

    static let runShellDescription = "Run one command: `command` (shell syntax) or `executable` with literal `args` (no shell parsing). Both run under the same sandbox and approval rules. The shell starts clean and non-interactive; loadConfig and login opt in. Only the working directory persists between calls, not variables or functions; commands already start in the current directory (see shellCwd), so never prefix `cd <dir> &&` (write `ls`, not `cd /repo && ls`; a leading cd is rewritten and flagged in cdNote); workingDirectory sets the directory for this call. yieldSeconds (default 120) ends the foreground wait and leaves the process running under its jobId; timeoutSeconds is a hard deadline. Output of finished and running commands is retained under jobId: page it with shell_job action=output, or wait with action=wait. Check the capture fields before treating an excerpt as complete. Commands run without pagers or prompts (PAGER=cat, GIT_EDITOR=true, GIT_TERMINAL_PROMPT=0)."
    static let shellJobDescription = "Check, wait for, list, stop, or forget run_shell jobs, running or retained after completion. action=output pages decoded text by byte offset (format=events returns raw base64 events); continue from nextOffset while hasMore, and check captureComplete. Unix PTY jobs accept input (text), resize (rows, cols) and interrupt (Ctrl-C). An accepted stop does not prove the process exited."

    static func result(_ d: [String: Any]) -> JSON {
        (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])).flatMap { JSON(parsing: String(decoding: $0, as: UTF8.self)) } ?? .string("{}")
    }

    /// `cd <dir> && rest` → (dir, rest) per spec Ch03 §14.0.1; nil if not a plain leading cd.
    static func splitLeadingCd(_ cmd: String) -> (String, String)? {
        let c = Array(cmd)
        guard c.count > 3, c[0] == "c", c[1] == "d", c[2].isWhitespace else { return nil }
        var i = 2
        func skipWS() { while i < c.count, c[i].isWhitespace { i += 1 } }
        skipWS()
        if i + 2 < c.count, c[i] == "-", c[i + 1] == "-", c[i + 2].isWhitespace { i += 2; skipWS() }
        var target = "", single = false
        if i < c.count, c[i] == "'" || c[i] == "\"" {
            let q = c[i]; single = q == "'"
            guard let e = c[(i + 1)...].firstIndex(of: q) else { return nil }
            target = String(c[(i + 1)..<e]); i = e + 1
        } else {
            while i < c.count, !c[i].isWhitespace, !";&|<>()".contains(c[i]) { target.append(c[i]); i += 1 }
        }
        guard !target.isEmpty else { return nil }
        var lit = target
        if !single { for h in ["${HOME}", "$HOME", "~"] where lit == h || lit.hasPrefix(h + "/") { lit = String(lit.dropFirst(h.count)); break } }
        if lit.contains(where: { "$`\\*?~[{\n".contains($0) }) { return nil }
        while i < c.count, c[i] == " " || c[i] == "\t" { i += 1 }
        if i + 1 < c.count, c[i] == "&", c[i + 1] == "&" { i += 2 }
        else if i < c.count, c[i] == ";" || c[i] == "\n" { i += 1 } else { return nil }
        let rest = String(c[i...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : (target, rest)
    }

    public static func runShell(_ ws: Workspace, _ jobs: ShellJobs) -> Tool {
        let schema = """
        {"type":"object","properties":{"command":{"type":"string","minLength":1},"executable":{"type":"string","minLength":1},"args":{"type":"array","items":{"type":"string"}},"shell":{"type":"string","enum":["auto","bash","zsh","sh","powershell"]},"loadConfig":{"type":"boolean"},"login":{"type":"boolean"},"purpose":{"type":"string"},"workingDirectory":{"type":"string"},"timeoutSeconds":{"type":"integer","minimum":1,"maximum":86400},"yieldSeconds":{"type":"integer","minimum":1,"maximum":86400},"background":{"type":"boolean"},"pty":{"type":"boolean"}},"additionalProperties":false}
        """
        return Tool("run_shell", runShellDescription, parameters: rawSchema(schema)) { (a: JSON) in
            func err(_ m: String) -> Workspace.Denied { Workspace.Denied(description: m) }
            if a["pty"]?.bool == true { throw err("pty is not supported by this engine") }
            var direct: (String, [String])?
            var command = (a["command"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let ex = a["executable"]?.string {
                if a["command"] != nil { throw err("Provide either command or executable, not both") }
                if a["shell"] != nil || a["loadConfig"] != nil || a["login"] != nil { throw err("Shell options cannot be used with direct execution") }
                guard !ex.isEmpty, !ex.contains("\0") else { throw err("executable must be a non-empty string without NUL") }
                let args = (a["args"]?.array ?? []).compactMap(\.string)
                direct = (ex, args)
                let jsonArgs = String(data: (try? JSONSerialization.data(withJSONObject: [ex, args])) ?? Data(), encoding: .utf8) ?? ""
                command = "direct process: " + jsonArgs
            } else {
                if a["args"] != nil { throw err("args requires executable") }
                guard !command.isEmpty, !command.contains("\0") else { throw err("command must be a non-empty string without NUL") }
            }
            let requestedShell = a["shell"]?.string ?? "auto"
            guard ["auto", "bash", "zsh", "sh", "powershell"].contains(requestedShell) else { throw err("shell must be auto, bash, zsh, sh, or powershell") }
            // Resolved now, so the approval classifier below knows whether the command is POSIX shell syntax.
            let shell = requestedShell == "auto" ? ShellJobs.autoShell : requestedShell
            // The saved policy is read now, so an edit to `.yeet/sandbox.json` applies to this command. `unlimited` runs
            // unsandboxed without asking, and so does a command an allowed prefix covers (both as in Yeet). Other restricted
            // commands ask, unless the policy auto-approves.
            let policy = try ws.shellPolicy()
            let byRule = direct == nil && policy.mode == .sandboxed && ShellPolicy.allowedByRule(command, policy.allowedCommands)
            let unrestricted = policy.mode == .unlimited || byRule
            // Approval gate (direct execution is always "restricted", as in Yeet).
            // The classifier parses POSIX shell syntax only, so every PowerShell command is treated as restricted.
            let op: String? = direct != nil ? "direct process execution"
                : shell == "powershell" ? "PowerShell command" : ws.requiresApproval(command)
            if ws.enforceShellPolicy, let op, !unrestricted, !policy.autoApprove {
                let approved: Bool
                if let approve = ws.approveRestricted { approved = await approve(command, op) }
                else { approved = await ws.permissions?.request(kind: "shell", target: command, operation: op, reason: "The model wants to run a command that needs approval.") ?? false }
                guard approved else { throw err("Command requires approval (\(op)) and was not run.") }
            }
            // An approved classified command (such as `git commit`) keeps write access to `.git` and `.yeet`; direct execution
            // and everything else stays protected. When only the policy approved it, nobody saw the command, so it must not
            // reach the policy itself: one line appended to a `git status` would otherwise switch the sandbox off.
            let metadata: MetadataAccess = direct != nil || op == nil ? .protected
                : ws.enforceShellPolicy && policy.autoApprove ? .git : .open
            // The policy's wall time caps every command; a requested timeout can only shorten it.
            let wall = Int(policy.limits.wallTimeSeconds)
            let requested = a["timeoutSeconds"]?.int ?? 0
            let timeout = requested > 0 ? min(requested, wall) : wall
            // Working directory + leading-cd rewrite.
            var cwd: URL
            if let wd = a["workingDirectory"]?.string { cwd = try await ws.resolveAccess(wd, reason: "The model wants to run a command in \(wd), which is outside the workspace.") }
            else { cwd = jobs.shellCwd ?? ws.base }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDir), isDir.boolValue else { throw err("Invalid shell working directory: \(cwd.path)") }
            var cdNote: String?
            if direct == nil, let (target, rest) = splitLeadingCd(command) {
                let home = NSHomeDirectory()
                let path = target == "~" || target.hasPrefix("~/") ? home + target.dropFirst() : target.hasPrefix("/") ? target : cwd.appendingPathComponent(target).path
                if let dir = try? await ws.resolveAccess(path, reason: "The model wants to change directory to \(path), which is outside the workspace."), FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                    command = rest
                    if dir.path == Workspace.canonical(cwd).path { cdNote = "Removed a redundant leading cd: commands already start in shellCwd." }
                    else { cdNote = "Moved the leading cd to the working directory (\(dir.path)). Do not prefix cd; set workingDirectory instead, or rely on the directory persisting between calls."; cwd = dir }
                }
            }
            let background = a["background"]?.bool == true
            let explicitCwd = a["workingDirectory"] != nil
            let savedCwd = jobs.shellCwd
            try ToolInstructions.current?.require([cwd], in: ws.root)
            let job = try jobs.start(.init(command: command, direct: direct, shell: shell, loadConfig: a["loadConfig"]?.bool ?? false,
                                           login: a["login"]?.bool ?? false, cwd: cwd, timeout: timeout,
                                           allowWrite: ws.allowWrites, trackCwd: !background, sandboxed: !unrestricted,
                                           read: policy.workspaceRead, environment: policy.environment,
                                           metadata: metadata, networkAllow: policy.networkAllow))
            var base: [String: Any] = ["jobId": job.id, "command": command, "workingDirectory": cwd.path]
            if let cdNote { base["cdNote"] = cdNote }
            if background {
                base.merge(["status": "running", "state": "running", "pid": Int(job.pid), "hint": "Use shell_job action=wait to suspend until completion without model polling. Set reportEverySeconds only when periodic monitoring is useful; use check only for an immediate snapshot."]) { $1 }
                return result(base)
            }
            let finished = await jobs.wait(job, seconds: Double(a["yieldSeconds"]?.int ?? 120))
            if Task.isCancelled { throw err("cancelled; shell jobId: \(job.id). The stop was requested; check the job to confirm cleanup and read retained output.") }
            if !finished {
                base.merge(["status": "running", "state": "running", "waitOutcome": "yielded", "pid": Int(job.pid), "shellCwd": (jobs.shellCwd ?? ws.root).path, "outputHandedOff": true,
                            "elapsedMilliseconds": Int(Date().timeIntervalSince(job.started) * 1000),
                            "hint": "The command exceeded its foreground window and keeps running in the background. Use shell_job action=wait with this jobId to collect the result."]) { $1 }
                return result(base)
            }
            try await Task.sleep(nanoseconds: 10_000_000)       // let the reaper publish the cwd report
            let note = jobs.applyCwd(job)
            if explicitCwd { jobs.setCwd(savedCwd) }
            var d = jobs.snapshot(job)
            if job.lock.withLock({ job.timedOut }) {
                throw err("Shell command timed out after \(timeout) seconds. Partial output (tails; stdout \(d["stdoutBytes"] ?? 0) bytes, stderr \(d["stderrBytes"] ?? 0) bytes):\nSTDOUT:\n\(d["stdout"] ?? "")\nSTDERR:\n\(d["stderr"] ?? "")\nFor long-running work, start in the background and wait on the returned job handle.\nShell jobId: \(job.id). Read retained output with shell_job action=output, jobId=\(job.id), offset=0.")
            }
            if let ex = d["exitCode"] as? Int, ex == 1, (d["stdout"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (d["stderr"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ShellPolicy.isSearchCommand(command) { d["noMatches"] = true }
            d["waitOutcome"] = "finished"; d["workingDirectory"] = cwd.path; d["shellCwd"] = (jobs.shellCwd ?? ws.base).path
            if let note { d["cwdNote"] = note }
            if let cdNote { d["cdNote"] = cdNote }
            return result(d)
        }
    }

    public static func shellJob(_ jobs: ShellJobs) -> Tool {
        let schema = """
        {"type":"object","properties":{"action":{"type":"string","enum":["check","wait","list","stop","forget","output","input","resize","interrupt"]},"jobId":{"type":"string","minLength":1},"reportEverySeconds":{"type":"integer","minimum":1,"maximum":86400},"offset":{"type":"integer","minimum":0},"maxBytes":{"type":"integer","minimum":1,"maximum":8192},"format":{"type":"string","enum":["text","events"],"default":"text","description":"output returns decoded text by default; events preserves raw base64 bytes for terminal clients."},"waitMilliseconds":{"type":"integer","minimum":0,"maximum":30000},"data":{"type":"string"},"rows":{"type":"integer","minimum":1,"maximum":65535},"cols":{"type":"integer","minimum":1,"maximum":65535}},"required":["action"],"additionalProperties":false}
        """
        return Tool("shell_job", shellJobDescription, parameters: rawSchema(schema)) { (a: JSON) in
            func err(_ m: String) -> Workspace.Denied { Workspace.Denied(description: m) }
            jobs.prune()
            guard let action = a["action"]?.string else { throw err("action is required") }
            if action == "list" {
                let all = jobs.lock.withLock { jobs.jobs.values.sorted { $0.id < $1.id } }
                return result(["jobs": all.map { jobs.snapshot($0, includeOutput: false) }])
            }
            guard ["check", "wait", "stop", "forget", "output", "input", "resize", "interrupt"].contains(action) else {
                throw err("shell_job action must be check, wait, list, stop, forget, output, input, resize, or interrupt")
            }
            guard let id = a["jobId"]?.string else { throw err("jobId is required") }
            let job = try jobs.job(id)
            switch action {
            case "input", "resize", "interrupt": throw err("PTY operations are not supported on this platform")
            case "output":
                let offset = a["offset"]?.int ?? 0, maxBytes = a["maxBytes"]?.int ?? 8192, waitMs = a["waitMilliseconds"]?.int ?? 0
                guard (1...8192).contains(maxBytes) else { throw err("maxBytes must be between 1 and 8192") }
                guard waitMs <= 30000 else { throw err("waitMilliseconds must be at most 30000") }
                guard offset >= 0, waitMs >= 0 else { throw err("offset must be a non-negative integer") }
                let end = Date().addingTimeInterval(Double(waitMs) / 1000)
                while job.running, job.lock.withLock({ job.log.count }) <= offset, Date() < end, !Task.isCancelled { try? await Task.sleep(nanoseconds: 25_000_000) }
                var p = try jobs.page(job, offset: offset, maxBytes: maxBytes)
                p["jobId"] = id; p["format"] = a["format"]?.string ?? "text"; p["captureTruncated"] = p["truncated"]; p["responseTruncated"] = false
                return result(p)
            case "forget":
                if job.running { throw err("Stop the job and wait for completion before forgetting it") }
                jobs.lock.withLock { jobs.jobs[id] = nil }
                return result(["jobId": id, "status": "forgotten"])
            case "stop":
                jobs.stop(job); try? await Task.sleep(nanoseconds: 50_000_000)
                return result(jobs.snapshot(job))
            case "wait":
                let every = a["reportEverySeconds"]?.int
                if let e = every, !(1...86400).contains(e) { throw err("reportEverySeconds must be between 1 and 86400") }
                let started = Date()
                var next = every.map { Date().addingTimeInterval(Double($0)) }
                var reporter = ShellJobs.ProgressReporter(job)
                while job.running {
                    reporter.report()
                    if Task.isCancelled { throw err("Shell job wait cancelled; the detached job is still running") }
                    if let n = next, Date() >= n {
                        var d = jobs.snapshot(job)
                        d["wakeReason"] = "interval"; d["waitOutcome"] = "interval"; d["waitedMilliseconds"] = Int(Date().timeIntervalSince(started) * 1000)
                        d["hint"] = "The job is still running. Call shell_job action=wait with the same jobId and reportEverySeconds to keep the fixed monitoring cadence, or omit reportEverySeconds to sleep until termination."
                        return result(d)
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if let e = every, let n = next, Date() >= n { next = n.addingTimeInterval(Double(e)) ; if job.running { continue } }
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
                var d = jobs.snapshot(job)
                if let note = jobs.applyCwd(job) { d["cwdNote"] = note }
                d["shellCwd"] = (jobs.shellCwd ?? job.cwdStart).path
                d["wakeReason"] = "terminal"; d["waitOutcome"] = "finished"; d["waitedMilliseconds"] = Int(Date().timeIntervalSince(started) * 1000)
                return result(d)
            default:   // check
                var d = jobs.snapshot(job)
                if !job.running, let note = jobs.applyCwd(job) { d["cwdNote"] = note; d["shellCwd"] = (jobs.shellCwd ?? job.cwdStart).path }
                return result(d)
            }
        }
    }
}
