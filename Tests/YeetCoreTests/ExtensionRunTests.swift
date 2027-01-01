import Testing
import Foundation
import GenericAI
@testable import YeetCore

/// A version 2 extension that takes part in every hook the tests below check.
private let script = #"""
import json, sys
stops = 0
def handle(method, params):
    global stops
    if method == "initialize":
        return {"hooks": ["prompt", "beforeTool", "afterTool", "stop"],
                "tools": [{"name": "shout", "description": "Shout", "parameters": {"type": "object"}}]}
    if method == "prompt":
        return {"block": "no secrets"} if "secret" in params["text"] else {"text": params["text"] + " (checked)"}
    if method == "beforeTool":
        return {"arguments": {"x": "changed"}}
    if method == "afterTool":
        return {"content": params["result"]["content"] + " after"}
    if method == "stop":
        stops += 1
        return {"continue": "once more"} if stops == 1 else {}
    return {}
for line in sys.stdin:
    message = json.loads(line)
    if "id" in message:
        print(json.dumps({"id": message["id"], "result": handle(message["method"], message.get("params", {}))}), flush=True)
"""#

private struct Folders {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-ext-\(UUID().uuidString)")
    var config: URL { root.appendingPathComponent("config") }
    var workspace: URL { root.appendingPathComponent("workspace") }

    func add(_ id: String, scope: ExtensionScope, manifest: String, script: String) throws {
        let registry = ExtensionRegistry(configDirectory: config, workspace: workspace)
        let directory = registry.root(scope: scope).appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try manifest.write(to: directory.appendingPathComponent("extension.json"), atomically: true, encoding: .utf8)
        try script.write(to: directory.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
    }
}

private func manifest(_ id: String, permissions: [String], required: Bool = false) -> String {
    let list = permissions.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"schemaVersion":2,"id":"\#(id)","name":"\#(id)","version":"1","autoStart":true,"required":\#(required),"#
        + #""permissions":[\#(list)],"entry":{"command":"python3","args":["-I","main.py"]}}"#
}

@Suite(.enabled(if: HostCommand.find("python3") != nil))
struct ExtensionRunTests {
    private func harness(_ folders: Folders) async throws -> (Harness, ExtensionHost) {
        let harness = Harness(settings: .init())
        await harness.register(Scripted(), as: "mock")
        await harness.setTools([Tool("echo", "echo", parameters: .object(["x": .string()])) { (a: JSON) in a["x"]?.string ?? "" }])
        let host = try #require(await ExtensionHost.start(configDirectory: folders.config, workspace: folders.workspace))
        await harness.useExtensions(host)
        return (harness, host)
    }

    @Test func controlsPromptToolsAndStopping() async throws {
        let folders = Folders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try folders.add("control", scope: .global,
                        manifest: manifest("control", permissions: ["prompt", "tools.intercept", "continue", "tools"]),
                        script: script)
        let (h, host) = try await harness(folders)
        let (_, result) = try await h.complete("go", model: "mock/m")
        await host.stop()

        #expect(result.messages.first?.text == "go (checked)")
        let output = try #require(result.messages.flatMap(\.toolResults).first)
        #expect(output.text.contains("changed after"))
        #expect(output.text.contains("Arguments changed by extension control"))
        // The stop hook asked for one more turn: call, answer, then the continued answer.
        #expect(result.turns == 3)
    }

    @Test func missingPermissionLeavesTheRunAlone() async throws {
        let folders = Folders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try folders.add("watcher", scope: .global, manifest: manifest("watcher", permissions: []), script: script)
        let (h, host) = try await harness(folders)
        let (_, result) = try await h.complete("go secret", model: "mock/m")
        await host.stop()

        #expect(result.turns == 2)
        #expect(result.messages.flatMap(\.toolResults).first?.text == "hi")
    }

    @Test func refusalStopsTheRunAndRequiredFailureRefusesTools() async throws {
        let folders = Folders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try folders.add("control", scope: .global, manifest: manifest("control", permissions: ["prompt"]), script: script)
        try folders.add("broken", scope: .global, manifest: manifest("broken", permissions: ["tools.intercept"], required: true),
                        script: """
                        import json, sys
                        for line in sys.stdin:
                            message = json.loads(line)
                            if message["method"] != "initialize": sys.exit(1)
                            print(json.dumps({"id": message["id"], "result": {"hooks": ["beforeTool"]}}), flush=True)
                        """)
        let (h, host) = try await harness(folders)
        await #expect(throws: Harness.HarnessError.self) { _ = try await h.complete("a secret", model: "mock/m") }
        let (_, result) = try await h.complete("go", model: "mock/m")
        await host.stop()

        #expect(result.messages.flatMap(\.toolResults).first?.isError == true)
    }

    @Test func projectExtensionsRunOnlyWhileTrusted() throws {
        let folders = Folders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try folders.add("same", scope: .global, manifest: manifest("same", permissions: []), script: script)
        try folders.add("same", scope: .project, manifest: manifest("same", permissions: ["tools.override"]), script: script)
        func running() -> [ExtensionScope] {
            ExtensionHost.candidates(configDirectory: folders.config, workspace: folders.workspace).candidates
                .filter { $0.status == .ready }.map(\.found.scope)
        }
        // A repository cannot replace the user's extension, or run its own, without trust.
        #expect(running() == [.global])

        let directory = ExtensionRegistry(configDirectory: folders.config, workspace: folders.workspace)
            .root(scope: .project).appendingPathComponent("same")
        let digest = try ExtensionStateStore.digest(of: directory)
        try ExtensionStateStore(configDirectory: folders.config).update { $0.trusted[directory.path] = digest }
        #expect(running() == [.project])

        try "changed".write(to: directory.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
        #expect(running() == [.global])
    }
}
