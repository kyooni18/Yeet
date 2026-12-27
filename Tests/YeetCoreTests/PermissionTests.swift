import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite struct PermissionTests {
    @Test func headlessRunRefusesAtOnce() async {
        let broker = PermissionBroker()
        let granted = await broker.request(kind: "file", target: "/x", operation: "outside-context file read", reason: "r")
        #expect(!granted)
    }

    @Test(arguments: [PermissionDecision.once, .session])
    func approvalsRespectTheirScope(decision: PermissionDecision) async {
        let broker = PermissionBroker()
        broker.isAnswerable = true
        broker.setChangeHandler { [weak broker] in
            if let request = broker?.pending {
                broker?.resolve(request.id, decision)
            }
        }
        #expect(await broker.request(kind: "file", target: "/a", operation: "outside-context file read", reason: "r"))
        broker.isAnswerable = false

        let repeated = await broker.request(kind: "file", target: "/a", operation: "outside-context file read", reason: "r")
        let otherTarget = await broker.request(kind: "file", target: "/b", operation: "outside-context file read", reason: "r")
        #expect(repeated == (decision == .session))
        #expect(otherTarget == (decision == .session))
        #expect(await !broker.request(kind: "file", target: "/a", operation: "outside-context file write", reason: "r"))
        #expect(await !broker.request(kind: "shell", target: "/a", operation: "outside-context file read", reason: "r"))
        #expect(broker.pending == nil)
    }

    @Test func normalizedMCPNamesDispatchToDistinctTools() async {
        let first = MCPConnections.toolName(server: "demo", tool: "Read-File", occupied: [])
        let second = MCPConnections.toolName(server: "demo", tool: "read_file", occupied: [first])
        let toolbox = Toolbox(
            Tool("read_file") { _ in "built-in" },
            Tool(first) { _ in "first MCP tool" },
            Tool(second) { _ in "second MCP tool" }
        )
        for (name, expected) in [("read_file", "built-in"), (first, "first MCP tool"), (second, "second MCP tool")] {
            let result = await toolbox.run(ToolCall(id: UUID().uuidString, name: name))
            #expect(!result.isError && result.text == expected)
        }
    }

    @Test func outsideRootIsRefusedWithoutAnInterface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ws = Workspace(root: root)
        await #expect(throws: Workspace.Denied.self) { try await ws.resolveAccess("/etc/hosts") }
    }
}

    /// A real symlink inside the workspace that points outside must be resolved and refused,
    /// so symlinks cannot be used to climb out of the workspace.
    @Test func symlinkPointingOutsideWorkspaceIsRefused() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret\n".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        let ws = Workspace(root: root)
        #expect(throws: Workspace.Denied.self) { try ws.resolve("link") }
    }

    /// A symlink to a directory outside the workspace must not let a model reach files beneath it.
    @Test func symlinkedDirectoryOutsideWorkspaceIsRefused() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret\n".write(to: outside.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        let ws = Workspace(root: root)
        #expect(throws: Workspace.Denied.self) { try ws.resolve("link/note.txt") }
    }

    /// A symlink to a file inside the workspace still works: only escapes are refused.
    @Test func symlinkInsideWorkspaceIsAllowed() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "inside\n".write(to: root.appendingPathComponent("real.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("real.txt"))
        let ws = Workspace(root: root)
        let url = try ws.resolve("link")
        #expect(url.path == ws.root.appendingPathComponent("real.txt").path)
    }
