import Testing
import Foundation
@testable import YeetCore

@Suite struct PermissionTests {
    @Test func headlessRunRefusesAtOnce() async {
        let broker = PermissionBroker()
        let granted = await broker.request(kind: "file", target: "/x", operation: "outside-context file read", reason: "r")
        #expect(!granted)
    }

    @Test func sessionGrantAnswersLaterRequestsOfTheSameOperation() async {
        let broker = PermissionBroker()
        broker.isAnswerable = true
        let first = Task { await broker.request(kind: "file", target: "/a", operation: "outside-context file read", reason: "r") }
        while broker.pending == nil { try? await Task.sleep(for: .milliseconds(1)) }
        broker.resolve(broker.pending!.id, .session)
        #expect(await first.value)
        let second = await broker.request(kind: "file", target: "/b", operation: "outside-context file read", reason: "r")
        #expect(second && broker.pending == nil)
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
