import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite(.serialized) struct ToolsTests {
    func make() throws -> (Workspace, [String: Tool]) {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let ws = Workspace(root: d)
        return (ws, Dictionary(uniqueKeysWithValues: BuiltinTools.all(ws).map { ($0.name, $0) }))
    }
    func call(_ t: Tool, _ args: JSON) async -> ToolResult { await t(ToolCall(id: "1", name: t.name, arguments: args)) }

    @Test func fileToolsAndPathSafety() async throws {
        let (_, t) = try make()
        #expect(await call(t["write_file"]!, ["path": "a/b.txt", "content": "one two one"]).isError == false)
        #expect(await call(t["edit_file"]!, ["path": "a/b.txt", "old_string": "one", "new_string": "1"]).isError)   // 2 matches
        let e2 = await call(t["edit_file"]!, ["path": "a/b.txt", "old_string": "two", "new_string": "2"]); #expect(e2.isError == false)
        #expect(await call(t["read_file"]!, ["path": "a/b.txt"]).text == "one 2 one")
        #expect(await call(t["write_file"]!, ["path": ".git/x", "content": "z"]).isError)
        #expect(await call(t["read_file"]!, ["path": "../../etc/hosts"]).text.contains("escapes workspace"))
        #expect(await call(t["grep"]!, ["pattern": "one"]).text.contains("a/b.txt:1:one 2 one"))
        #expect(await call(t["list_dir"]!, ["depth": 2]).text.contains("a/b.txt"))
    }

    @Test func sandboxedShell() async throws {
        let (ws, t) = try make()
        let ok = await call(t["shell"]!, ["command": "echo hi > out.txt && cat out.txt"]).text
        #expect(ok.contains("hi") && ok.contains("[exit 0]"))
        let outside = NSHomeDirectory() + "/yc-should-not-exist-\(UUID().uuidString)"
        #expect(await call(t["shell"]!, ["command": .string("echo x > \(outside)")]).text.contains("[exit 1]"))
        #expect(!FileManager.default.fileExists(atPath: outside))
        let gr = await call(t["shell"]!, ["command": "echo x > .git/evil"]); let g = gr.text; #expect(g.contains("[exit 1]"))
        #expect(await call(t["shell"]!, ["command": "curl -sS -m 3 https://example.com"]).text.contains("[exit 0]") == false)
        let slow = await call(t["shell"]!, ["command": "sleep 5", "timeout_seconds": 1]).text
        #expect(slow.contains("timed out"))
        _ = ws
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
        #expect(ShellPolicy.isReadOnlyInspection("git log | head -5") && !ShellPolicy.isReadOnlyInspection("cat a > b")
                && ShellPolicy.isReadOnlyInspection("cat a 2>/dev/null") && !ShellPolicy.isReadOnlyInspection("rm a"))
        let (ws, t) = try make()
        let denied = await call(t["shell"]!, ["command": "rm -rf nothing"])
        #expect(denied.isError && denied.text.contains("requires approval (rm)"))
        var ws2 = ws; ws2.approveRestricted = { _, _ in true }
        let ok = await call(BuiltinTools.shell(ws2), ["command": "rm -f nothing; echo done"])
        #expect(ok.text.contains("done") && ok.text.contains("[exit 0]"))
    }
}
