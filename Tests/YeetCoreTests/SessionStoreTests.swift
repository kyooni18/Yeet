import Foundation
import Testing
@testable import YeetCore

@Suite(.enabled(if: !Platform.isWindows))
struct SessionStoreTests {
    @Test func roundTripDetectsTamperedComponent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root)
        try await store.save(Self.session(id: "alpha"))
        let loaded = try await store.load("alpha")
        #expect(loaded == Self.session(id: "alpha"))

        // The view is a hard link to the committed object, so rewriting it changes the bytes the reader verifies.
        let view = store.directory.appendingPathComponent("alpha/conversation.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: view.path)
        try Data("[]".utf8).write(to: view)
        await Self.expectStoreError(.objectChecksumMismatch("conversation.json")) {
            _ = try await store.load("alpha")
        }
    }

    @Test func eventsReadInSequenceAndSkipTornLines() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root)
        try await store.save(Self.session(id: "beta"))

        let first = try await store.appendEvent(
            sessionId: "beta", runId: "run-1", event: .object([JSONMember("type", .string("agent.started"))]))
        let second = try await store.appendEvent(
            sessionId: "beta", runId: nil, event: .object([JSONMember("type", .string("debate.round"))]))
        #expect(first == 1)
        #expect(second == 2)

        // An interrupted append leaves a partial record with no newline. Readers skip it, and the next append starts
        // on its own line.
        let log = store.directory.appendingPathComponent("beta/tasks/events.jsonl")
        let existing = try Data(contentsOf: log)
        try (existing + Data("{\"seq\":".utf8)).write(to: log)
        let beforeRepair = try await store.readEvents(sessionId: "beta")
        #expect(beforeRepair.count == 2)

        let third = try await store.appendEvent(
            sessionId: "beta", runId: nil, event: .object([JSONMember("type", .string("agent.done"))]))
        #expect(third == 3)
        let events = try await store.readEvents(sessionId: "beta")
        #expect(events.compactMap { $0["seq"] } == [.integer(1), .integer(2), .integer(3)])
        #expect(events.compactMap { $0["type"] } == [.string("agent.started"), .string("debate.round"), .string("agent.done")])
    }

    @Test func renameValidatesTitleAndMoveRecordsWorkspaceOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let store = SessionStore(configDirectory: root.appendingPathComponent("config"))
        try await store.save(Self.session(id: "gamma"))

        await Self.expectStoreError(.sessionNameEmpty) {
            try await store.rename("gamma", title: "   ")
        }
        await Self.expectStoreError(.sessionNameMultiline) {
            try await store.rename("gamma", title: "a\nb")
        }
        try await store.rename("gamma", title: "  Renamed  ")

        try await store.moveToWorkspace("gamma", to: workspace)
        let moved = try await store.load("gamma")
        let canonical = try SessionFiles.canonicalPath(workspace)
        #expect(moved.title == "Renamed")
        #expect(moved.workspaceRoot == canonical)
        #expect(moved.workspaceId != nil)
        await Self.expectStoreError(.alreadyInWorkspace) {
            try await store.moveToWorkspace("gamma", to: workspace)
        }
    }

    /// A workspace keeps its sessions when its folder moves. While the folder is away, its sessions are not listed under
    /// the new location. Opening the folder from its new place brings them back under the same identity.
    @Test func catalogFollowsMovedWorkspaceByIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        let current = root.appendingPathComponent("current", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        let store = SessionStore(configDirectory: root.appendingPathComponent("config"))
        try await store.save(Self.session(id: "epsilon"))
        try await store.moveToWorkspace("epsilon", to: project)

        let projectPath = try SessionFiles.canonicalPath(project)
        let before = try await store.listWorkspaceCatalog(current: current)
        let found = try #require(before.workspaces.first(where: { $0.path == projectPath }))
        #expect(found.sessionCount == 1)

        try FileManager.default.moveItem(at: project, to: moved)
        let away = try await store.listWorkspaceCatalog(current: current)
        #expect(!away.workspaces.contains(where: { $0.id == found.id }))
        #expect(try await store.load("epsilon").title == "Original")

        let movedPath = try SessionFiles.canonicalPath(moved)
        let returned = try await store.listWorkspaceCatalog(current: moved)
        let reopened = try #require(returned.workspaces.first(where: { $0.id == found.id }))
        #expect(reopened.isCurrent)
        #expect(reopened.path == movedPath)
        #expect(try await store.list(workspace: moved).map(\.id) == ["epsilon"])
    }

    private static func session(id: String) -> StoredSession {
        let stamp = SessionTimestamp(unixSeconds: 1_700_000_000, nanoseconds: 0)
        return StoredSession(
            id: id,
            title: "Original",
            createdAt: stamp,
            updatedAt: stamp,
            workspaceRoot: "/workspace/yeet",
            model: "test-model",
            conversation: [.object([JSONMember("role", .string("user")), JSONMember("content", .string("hello"))])]
        )
    }

    private static func expectStoreError(_ expected: SessionStoreError, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("expected \(expected) but the operation succeeded")
        } catch {
            #expect((error as? SessionStoreError) == expected)
        }
    }
}
