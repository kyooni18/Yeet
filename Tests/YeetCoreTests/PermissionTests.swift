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
