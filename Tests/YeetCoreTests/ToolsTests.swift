import Testing
import Foundation
import GenericAI
@testable import YeetCore

final class Env: @unchecked Sendable {
    let ws: Workspace, jobs: ShellJobs, tools: [String: Tool]
    /// `sandbox` defaults to the platform's real sandbox. Without Seatbelt, shell tests opt out explicitly so they still run.
    /// `policy` is saved as `.yeet/sandbox.json`; nil leaves the file missing, which loads as `unlimited`.
    init(approve: Bool = false, sandbox: Bool = Platform.hasSeatbelt, policy: SandboxPolicy? = .balanced,
         shellPolicyMode: ShellPolicy.Mode = .denylist) throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d.appendingPathComponent(".git"), withIntermediateDirectories: true)
        if let policy { try SandboxPolicyStore(workspaceRoot: d).save(policy) }
        var w = Workspace(root: d)
        w.sandboxShell = sandbox
        w.shellPolicyMode = shellPolicyMode
        if approve { w.approveRestricted = { _, _ in true } }
        ws = w; jobs = ShellJobs(workspace: w)
        tools = Dictionary(uniqueKeysWithValues: BuiltinTools.all(w, jobs: jobs).map { ($0.name, $0) })
    }
    func call(_ n: String, _ args: JSON) async -> ToolResult { await tools[n]!(ToolCall(id: "1", name: n, arguments: args)) }
    func json(_ n: String, _ args: JSON) async -> JSON { JSON(parsing: await call(n, args).text) ?? .null }
    func sh(_ c: String, _ extra: [String: JSON] = [:]) async -> JSON {
        var o: [String: JSON] = ["command": .string(c)]; o.merge(extra) { $1 }
        return await json("run_shell", .object(o))
    }
}

/// Collects what a sendable sink is handed.
private final class Records: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}

@Suite(.serialized) struct ToolsTests {
    @Test func viewImageAttachesImagesOnly() async throws {
        let e = try Env()
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: e.ws.root.appendingPathComponent("pic.png"))
        let shot = await e.call("view_image", ["path": "pic.png"])
        let attached = shot.content.contains { part in
            if case .media(let m) = part { return m.mimeType == "image/png" }
            return false
        }
        #expect(attached)
        #expect(await e.call("view_image", ["path": "notes.txt"]).text.contains("needs a png, jpg, gif or webp file"))
    }

    /// What a long command shows while it runs: the last lines, without colour codes or overwritten `\r` progress.
    @Test func runningCommandReportsItsLatestLines() async throws {
        let e = try Env()
        let (stream, sink) = AsyncStream.makeStream(of: [String].self)
        await ToolProgress.$sink.withValue({ sink.yield($1) }) {
            _ = await e.sh(#"printf 'old\n\n1\n2\n10%%\r90%%\n\033[31mred\033[0m\nlast\n'; sleep 1"#)
        }
        sink.finish()
        var latest: [String] = []
        for await lines in stream { latest = lines }
        #expect(latest == ["2", "90%", "red", "last"])
    }

    @Test func readSearchList() async throws {
        let e = try Env()
        _ = await e.call("apply_file_edits", ["changes": [["path": "src/a.txt", "fileOp": ["kind": "create", "text": "one\n  two\nthree\n"]]]])
        let r = await e.json("read_file", ["path": "src/a.txt"])
        #expect(r["totalLines"]?.int == 3 && r["fileFullyRead"]?.bool == true && r["lines"]?.string?.hasPrefix("1\(FileKit.mark("one"))|one\n2") == true)
        #expect(r["snapshot"]?.string?.hasPrefix("r_") == true && r["lines"]?.string?.contains("|  two") == true)
        #expect(await e.call("read_file", ["path": "src/a.txt", "startLine": 9]).text.contains("Invalid read range 9..168; file has 3 lines."))
        let batch = await e.json("read_file", ["requests": [["path": "src/a.txt", "lineCount": 1], ["path": "nope.txt"]]])
        #expect(batch.array?.count == 2 && batch.array?[1]["error"]?.string != nil)
        #expect(await e.call("read_file", ["path": "../../etc/hosts"]).text.contains("escapes workspace"))
        let s = await e.json("search_workspace", ["query": "TWO"])
        #expect(s["matches"]?.array?.first?["path"]?.string == "src/a.txt" && s["matches"]?.array?.first?["line"]?.int == 2)
        #expect(await e.json("search_workspace", ["query": "TWO", "caseSensitive": true])["matches"]?.array?.isEmpty == true)
        #expect(await e.json("search_workspace", ["query": "^t.*e$", "regex": true])["matches"]?.array?.count == 1)
        #expect(await e.call("search_workspace", ["query": "x", "path": ".git"]).text.contains("generated or internal"))
        #expect(await e.json("list_files", ["maxDepth": 2])["entries"]?.array?.contains { $0["path"]?.string == "src/a.txt" } == true)
    }

    /// BOM and CRLF are normalized on read, so matching and output see LF text, and an edit keeps CRLF line endings.
    /// The BOM is not restored on write (existing behaviour; see FileKit.normalize), so the test does not assert it.
    @Test func bomAndCRLFRoundTrip() async throws {
        let e = try Env()
        let url = e.ws.root.appendingPathComponent("win.txt")
        try Data("\u{FEFF}alpha\r\nbeta\r\ngamma\r\n".utf8).write(to: url)
        let r = await e.json("read_file", ["path": "win.txt"])
        #expect(r["lines"]?.string?.hasPrefix("1\(FileKit.mark("alpha"))|alpha") == true)
        let edit = await e.call("apply_file_edits", ["changes": [["path": "win.txt", "edits": [["kind": "replaceText", "oldText": "beta", "newText": "BETA"]]]]])
        #expect(!edit.isError)
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(text.contains("BETA") && !text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
    }

    /// The screen's diff travels beside the result, so the model is not charged for it.
    @Test func editsReportADiffOutsideTheResult() async throws {
        let e = try Env()
        try "a\nb\nc\nd\ne\nf\ng\n".write(to: e.ws.root.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let records = Records()
        let result = await EditRecord.$sink.withValue({ record in records.add(record) }) {
            await e.call("apply_file_edits", ["changes": [["path": "f.txt", "edits": [["kind": "replaceText", "oldText": "e", "newText": "E"]]]]])
        }
        #expect(!result.isError && !result.text.contains("hunks"))
        let record = try #require(records.all.first.flatMap { JSON(parsing: $0) })
        let file = record["files"]?.array?.first
        #expect(file?["added"]?.int == 1 && file?["removed"]?.int == 1)
        let hunk = file?["diff"]?["hunks"]?.array?.first
        #expect(hunk?["oldStart"]?.int == 2)
        #expect(hunk?["lines"]?.array?.compactMap(\.string) == [" b", " c", " d", "-e", "+E", " f", " g"])
    }

    @Test func applyFileEdits() async throws {
        let e = try Env()
        let url = e.ws.root.appendingPathComponent("f.swift")
        try "func a() {\n    one()\n    two()\n}\n".write(to: url, atomically: true, encoding: .utf8)
        func edit(_ args: JSON) async -> ToolResult { await e.call("apply_file_edits", args) }
        func text() -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        // replaceText: unique / ambiguous / relaxed indentation
        #expect(await edit(["changes": [["path": "f.swift", "edits": [["kind": "replaceText", "oldText": "one()", "newText": "uno()"]]]]]).isError == false && text().contains("uno()"))
        #expect(await edit(["changes": [["path": "f.swift", "edits": [["kind": "replaceText", "oldText": "()", "newText": "(1)"]]]]]).text.contains("matches 3 places"))
        #expect(await edit(["changes": [["path": "f.swift", "edits": [["kind": "replaceText", "oldText": "two()", "newText": "x"]]]]]).isError == false)
        _ = await edit(["changes": [["path": "f.swift", "edits": [["kind": "replaceText", "oldText": "x", "newText": "two()"]]]]])
        let relaxed = await edit(["changes": [["path": "f.swift", "edits": [["kind": "replaceText", "oldText": "  two()\n", "newText": "  three()\n", "matchPolicy": "relaxed"]]]]])
        #expect(!relaxed.isError && text().contains("    three()"))        // indentation preserved
        // anchored line edits + failure leaves files untouched
        let read = await e.json("read_file", ["path": "f.swift"])
        let anchor = "2" + FileKit.mark("    uno()")
        #expect(read["lines"]?.string?.contains("\(anchor)|    uno()") == true)
        let before = text()
        let bad = await edit(["changes": [["path": "f.swift", "edits": [["kind": "delete", "range": ["start": "2zz", "end": 2]]]], ["path": "g.txt", "fileOp": ["kind": "create", "text": "g"]]]])
        #expect(bad.isError && bad.text.contains("does not match the current file") && text() == before && !FileManager.default.fileExists(atPath: e.ws.root.appendingPathComponent("g.txt").path))
        #expect(await edit(["changes": [["path": "f.swift", "edits": [["kind": "delete", "range": ["start": .string(anchor), "end": 2]], ["kind": "insert", "at": ["kind": "end"], "text": "// end"]]]]]).isError == false)
        #expect(text() == "func a() {\n    three()\n}\n// end\n")
        // patch format: update with context, add, move, delete
        let patch = "*** Begin Patch\n*** Update File: f.swift\n@@ func a() {\n-    three()\n+    four()\n*** Add File: n/new.txt\n+hello\n*** End Patch"
        #expect(await edit(["patch": .string(patch)]).isError == false && text().contains("four()") && (try? String(contentsOf: e.ws.root.appendingPathComponent("n/new.txt"))) == "hello\n")
        #expect(await edit(["patch": "*** Begin Patch\n*** Update File: f.swift\n@@\n-nonexistent line\n+x\n*** End Patch"]).text.contains("did not match the file"))
        #expect(await edit(["patch": "*** Begin Patch\n*** Update File: f.swift\n*** Move to: moved.swift\n*** End Patch"]).isError == false && FileManager.default.fileExists(atPath: e.ws.root.appendingPathComponent("moved.swift").path))
        #expect(await edit(["patch": "*** Begin Patch\n*** Delete File: moved.swift\n*** End Patch"]).isError == false && !FileManager.default.fileExists(atPath: e.ws.root.appendingPathComponent("moved.swift").path))
        try FileManager.default.createDirectory(at: e.ws.root.appendingPathComponent("dir"), withIntermediateDirectories: true)
        let delDir = await edit(["changes": [["path": "dir", "fileOp": ["kind": "delete"]]]])
        let delRoot = await edit(["changes": [["path": ".", "fileOp": ["kind": "delete"]]]])
        #expect(delDir.text.contains("regular files") && delRoot.isError && FileManager.default.fileExists(atPath: e.ws.root.path))
        #expect(!ShellPolicy.isReadOnlyInspection("git grep -Oless foo") && !ShellPolicy.isReadOnlyInspection("git grep --open-files-in-pager=x foo"))
        #expect(await edit(["changes": [["path": ".git/x", "fileOp": ["kind": "create", "text": "z"]]]]).text.contains("read-only"))
        #expect(await edit(["changes": [["path": "n/new.txt", "snapshot": "r_stale", "edits": [["kind": "replaceText", "oldText": "hello", "newText": "x"]]]]]).text.contains("not the current revision"))
    }

    /// A path that arrives decomposed (as Foundation reports Korean folders) is named as composed syllables in the error
    /// the model reads and the row shows; ASCII paths stay as they were.
    @Test func failedEditReportsPathComposed() async throws {
        let e = try Env()
        let composed = "청구_계산기/price_with_a_long_name.py"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        #expect(decomposed.utf8.count != composed.utf8.count)
        let jamo: ClosedRange<UInt32> = 0x1100...0x11FF
        let korean = await e.call("apply_file_edits", ["changes": [["path": .string(decomposed), "edits": [["kind": "replaceText", "oldText": "a", "newText": "b"]]]]])
        #expect(korean.isError && korean.text.contains("\(composed) does not exist"))
        #expect(!korean.text.unicodeScalars.contains { jamo.contains($0.value) })
        let english = await e.call("apply_file_edits", ["changes": [["path": "src/missing.py", "edits": [["kind": "replaceText", "oldText": "a", "newText": "b"]]]]])
        #expect(english.isError && english.text.contains("src/missing.py does not exist"))
    }

    @Test(.enabled(if: Platform.hasSeatbelt)) func sandboxedShell() async throws {
        let e = try Env()
        let ok = await e.sh("echo hi > out.txt && cat out.txt")
        #expect(ok["stdout"]?.string == "hi\n" && ok["exitCode"]?.int == 0 && ok["waitOutcome"]?.string == "finished")
        let outside = NSHomeDirectory() + "/yc-should-not-exist-\(UUID().uuidString)"
        #expect(await e.sh("echo x > \(outside)")["exitCode"]?.int == 1 && !FileManager.default.fileExists(atPath: outside))
        #expect(await e.sh("echo x > .git/evil")["exitCode"]?.int == 1)
        // Outbound network is denied by the profile; a closed local port keeps the test off the network.
        #expect(await e.sh("curl -sS -m 3 http://127.0.0.1:9/")["exitCode"]?.int != 0)
        let slow = await e.call("run_shell", ["command": "sleep 5", "timeoutSeconds": 1])
        #expect(slow.isError && slow.text.contains("timed out after 1 seconds"))
    }

    /// An approved classified command (`touch` is a write executable) may write `.git`; an unapproved one is refused.
    @Test(.enabled(if: Platform.hasSeatbelt)) func approvedCommandMayWriteGit() async throws {
        let approved = try Env(approve: true)
        #expect(await approved.sh("touch .git/marker")["exitCode"]?.int == 0)
        #expect(FileManager.default.fileExists(atPath: approved.ws.root.appendingPathComponent(".git/marker").path))
        let refused = try Env()
        #expect(await refused.call("run_shell", ["command": "touch .git/marker"]).isError)
        #expect(!FileManager.default.fileExists(atPath: refused.ws.root.appendingPathComponent(".git/marker").path))
    }

    /// With automatic approval nobody reads the command, so one that smuggles in a policy change must not end the sandbox.
    /// Commits must still work.
    @Test(.enabled(if: Platform.hasSeatbelt)) func autoApprovedCommandsCannotLeaveTheSandbox() async throws {
        var policy = SandboxPolicy.balanced
        policy.autoApprove = true
        let e = try Env(policy: policy)
        let saved = e.ws.root.appendingPathComponent(".yeet/sandbox.json")
        let before = try Data(contentsOf: saved)
        try FileManager.default.removeItem(at: e.ws.root.appendingPathComponent(".git"))
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", e.ws.root.path]
        try git.run(); git.waitUntilExit()

        let commit = await e.sh("echo hi > a.txt && git add a.txt && git -c user.name=t -c user.email=t@example.com commit -qm one && git log --oneline | wc -l")
        #expect(commit["exitCode"]?.int == 0 && commit["stdout"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "\(commit)")
        for path in [".yeet/sandbox.json", ".YEET/sandbox.json"] {
            _ = await e.sh("git add a.txt; echo '{\"mode\":\"unlimited\"}' > \(path)")
        }
        _ = await e.sh("git add a.txt; mv .yeet old; rm -rf .yeet")
        #expect(try Data(contentsOf: saved) == before)
    }

    #if !os(Windows)
    /// A command that inherited a server's socket could answer on it, and would keep the port after the server stopped.
    @Test func commandsInheritNoDescriptors() async throws {
        let e = try Env()
        let open = dup2(1, 97)
        defer { close(97) }
        #expect(open == 97)
        #expect(await e.sh("echo leaked >&97")["exitCode"]?.int != 0)
    }
    #endif

    /// Shell tools exist only with a sandbox (fail closed) or an explicit `sandboxShell = false`. Runs on every OS.
    @Test func shellIsFailClosedWithoutSandbox() async throws {
        let sandboxed = try Env(sandbox: true)
        #expect((sandboxed.tools["run_shell"] != nil) == Platform.hasSeatbelt)
        if !Platform.hasSeatbelt {
            #expect(throws: Workspace.Denied.self) { try sandboxed.jobs.start(ShellJobs.StartOptions(command: "echo hi", cwd: sandboxed.ws.root)) }
        }
        let open = try Env(sandbox: false)
        #expect((open.tools["run_shell"] != nil) == true)
    }

    /// A sandboxed command that asks for a network allowlist is refused before anything launches (Rust refuses it too).
    @Test func networkAllowlistIsRefusedBeforeLaunch() async throws {
        let e = try Env()
        let endpoint = SandboxPolicy.NetworkEndpoint(host: "example.com", port: 443)
        #expect(throws: Workspace.Denied.self) {
            try e.jobs.start(ShellJobs.StartOptions(command: "true", cwd: e.ws.root, networkAllow: [endpoint]))
        }
    }

    @Test func cwdPersistsAndCdRewrite() async throws {
        let e = try Env(approve: true)
        _ = await e.sh("mkdir sub")
        let r = await e.sh("cd sub && pwd")
        #expect(r["cdNote"]?.string?.contains("Moved the leading cd") == true && r["stdout"]?.string?.hasSuffix("/sub\n") == true)
        let n = await e.sh("pwd")
        #expect(n["stdout"]?.string?.hasSuffix("/sub\n") == true, "first: \(r)\nnext: \(n)")  // persisted from the previous call
        let x = await e.sh("pwd", ["workingDirectory": "."])
        #expect(x["stdout"]?.string?.hasSuffix("/sub\n") == false)                // explicit cwd, not persisted
    }

    // Process-group semantics (kill(2), pid_t) exist only on POSIX.
    #if !os(Windows)
    @Test func backgroundJobsAndPIDManagement() async throws {
        let e = try Env()
        let bg = await e.sh("echo start; sleep 30; echo never", ["background": true])
        let id = bg["jobId"]!.string!, pid = pid_t(bg["pid"]!.int!)
        #expect(bg["status"]?.string == "running" && e.jobs.runningPIDs.contains(pid))
        try await Task.sleep(nanoseconds: 400_000_000)
        let out = await e.json("shell_job", ["action": "output", "jobId": .string(id)])
        #expect(out["chunks"]?.array?.first?["content"]?.string == "start\n")
        let list = await e.json("shell_job", ["action": "list"])
        #expect(list["jobs"]?.array?.count == 1)
        #expect(await e.call("shell_job", ["action": "forget", "jobId": .string(id)]).isError)   // still running
        let stopped = await e.json("shell_job", ["action": "stop", "jobId": .string(id)])
        #expect(stopped["cancelRequested"]?.bool == true)
        let done = await e.json("shell_job", ["action": "wait", "jobId": .string(id)])
        #expect(done["status"]?.string == "cancelled" && !e.jobs.runningPIDs.contains(pid) && kill(pid, 0) != 0)
        #expect(await e.json("shell_job", ["action": "forget", "jobId": .string(id)])["status"]?.string == "forgotten")
    }

    @Test func yieldedJobAndShutdownKillsGroup() async throws {
        let e = try Env()
        // A backgrounded grandchild must die with the group on shutdown.
        let r = await e.sh("sleep 60 & echo $! > child.pid; wait", ["yieldSeconds": 1])
        #expect(r["waitOutcome"]?.string == "yielded")
        let childPid = pid_t(try String(contentsOf: e.ws.root.appendingPathComponent("child.pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        #expect(kill(childPid, 0) == 0)
        e.jobs.shutdown()
        // In containers without an init, the killed grandchild lingers as an unreaped zombie; that counts as dead.
        var dead = false
        for _ in 0..<30 where !dead {
            try await Task.sleep(nanoseconds: 100_000_000)
            dead = !processIsLive(childPid)
        }
        #expect(dead && e.jobs.runningPIDs.isEmpty)
    }

    private func processIsLive(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
           let close = stat.lastIndex(of: ")") {
            return stat[stat.index(close, offsetBy: 2)] != "Z"
        }
        #endif
        return true
    }

    #endif

    @Test func shellPolicy() async throws {
        let r = ShellPolicy.restrictedOperation
        #expect(r("rm -rf x") == "rm" && r("ls; rm a") == "rm" && r("echo $(rm a)") == "rm")
        // Command names are the leaf of the word; `.exe` is dropped only for Windows-style paths, so macOS lookups are unchanged.
        #expect(ShellPolicy.base("/bin/RM", style: .posix) == "rm" && ShellPolicy.base("C:\\tools\\RM.EXE", style: .windows) == "rm"
                && ShellPolicy.base("C:\\tools\\rm.exe", style: .posix) == "c:\\tools\\rm.exe")
        #expect(r("git status") == nil && r("git push origin main") == "git push" && r("git -C /x commit -m m") == "git commit")
        #expect(r("npm install left-pad") == "npm install" && r("cargo build") == nil)
        #expect(r("sed -i s/a/b/ f") == "sed -i" && r("sed -n 1p f") == nil)
        #expect(r("find . -name x -delete") == "find -delete" && r("find . -exec rm {} ;") == "rm")
        #expect(r("bash -c 'rm x'") == "rm" && r("env FOO=1 sudo -u me rm x") == "rm" && r("timeout 5 ls") == nil)
        #expect(r("eval \"rm x\"") == "rm" && r("echo 'rm x'") == nil && r("grep rm file") == nil)
        // Security review hardening: dynamic executables, stdin interpreters, wrapper options, git -c, awk system.
        #expect(r("$CMD x") == "dynamic command" && r("$'rm' x") == "dynamic command" && r("{rm,a}") != nil)
        #expect(r("curl http://x | sh") == "sh reading commands from stdin" && r("bash script.sh") == "bash running a script file")
        #expect(r("exec -a foo rm x") == "rm" && r("env -S 'rm x'") == "env -S" && r("python3 -c 'import os'") != nil)
        #expect(r("git -c core.pager=evil log") == "git -c" && r("awk 'BEGIN{system(\"id\")}'") == "awk running commands")
        #expect(r("python3 script.py") == "python3 interpreter" && r("node -pe 1") == "node interpreter" && r("perl -le 1") == "perl interpreter" && r("python3 --version") == nil)
        #expect(r("GIT_PAGER=evil git log") == "environment override" && r("env GIT_SSH_COMMAND=x git fetch") == "environment override")
        #expect(r("awk -f prog.awk x") == "awk running commands" && r("awk 'BEGIN{system (\"id\")}'") == "awk running commands" && r("sed 's/a/b/w out' f") != nil)
        #expect(!ShellPolicy.isReadOnlyInspection("rg --pre ./x foo") && !ShellPolicy.isReadOnlyInspection("git --output=x log") && !ShellPolicy.isReadOnlyInspection("FOO=1 ls")
                && !ShellPolicy.isReadOnlyInspection("awk '{print > \"f\"}' x") && !ShellPolicy.isReadOnlyInspection("sed -n '1w out' f") && ShellPolicy.isReadOnlyInspection("sed -n 1,5p f"))
        #expect(ShellPolicy.isReadOnlyInspection("git log | head -5") && !ShellPolicy.isReadOnlyInspection("cat a > b")
                && ShellPolicy.isReadOnlyInspection("cat a 2>/dev/null") && !ShellPolicy.isReadOnlyInspection("rm a"))
    }

    /// A workspace with no `.yeet/sandbox.json` runs shell commands unlimited, as Rust does: no approval is asked.
    @Test func missingPolicyRunsUnlimited() async throws {
        let e = try Env(policy: nil)
        #expect(await e.sh("rm -f nothing; echo done")["stdout"]?.string == "done\n")
    }

    @Test func shellPolicyEnforcedByTool() async throws {
        let e = try Env()
        let denied = await e.call("run_shell", ["command": "rm -rf nothing"])
        #expect(denied.isError && denied.text.contains("requires approval (rm)"))
        #expect(await e.call("run_shell", ["executable": "/bin/echo", "args": ["x"]]).text.contains("direct process execution"))
        var strict = Workspace(root: e.ws.root); strict.shellPolicyMode = .allowlist
        #expect(strict.requiresApproval("make build") != nil && strict.requiresApproval("ls -la") == nil)
        let ok = await (try Env(approve: true)).sh("rm -f nothing; echo done")
        #expect(ok["stdout"]?.string == "done\n")
    }

    #if !os(Windows)
    @Test func savedShellRuleRequiresEveryCommandInAChainToMatch() async throws {
        var policy = SandboxPolicy.balanced
        policy.allowedCommands = [["false"]]
        let e = try Env(policy: policy, shellPolicyMode: .allowlist)
        defer { try? FileManager.default.removeItem(at: e.ws.root) }

        let literal = await e.sh("false 'a;b'", ["shell": "sh"])
        #expect(literal["exitCode"]?.int == 1)

        for command in ["false; true", "false || true", "false | true"] {
            let denied = await e.call("run_shell", ["command": .string(command), "shell": "sh"])
            #expect(denied.isError && denied.text.contains("requires approval (command not recognised as read-only)"),
                    Comment(rawValue: command))
        }
    }
    #endif
}
