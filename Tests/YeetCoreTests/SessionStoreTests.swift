import Foundation
import Testing
@testable import YeetCore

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
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: view.path)
        #endif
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

    /// A run claims its session across processes. A second claim is refused while the first holds it, and releasing the
    /// first lets the next run claim it.
    @Test func runClaimRefusesASecondRunUntilReleased() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config"))
        try await store.prepare()

        let first = try await store.claimRun("delta")
        await Self.expectStoreError(.sessionRunning("delta")) {
            _ = try await store.claimRun("delta")
        }
        // Another session is not held by this claim.
        _ = try await store.claimRun("epsilon")

        first.release()
        _ = try await store.claimRun("delta")
    }

    /// The probe that the picker and the session tab use sees a claim held by a run, and it takes no claim of its own, so a
    /// run can start the moment the claim is released.
    @Test func runProbeSeesAClaimWithoutTakingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config"))
        try await store.prepare()

        #expect(await store.isRunInProgress("delta") == false)
        let claim = try await store.claimRun("delta")
        #expect(await store.isRunInProgress("delta"))
        claim.release()
        #expect(await store.isRunInProgress("delta") == false)
        _ = try await store.claimRun("delta")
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

    /// An export is a tar of the session that is read back before it is published. The active session is never deleted,
    /// and a deletion that is allowed leaves no session behind.
    @Test func exportArchivesSessionAndRefusesToDeleteActive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config"))
        try await store.save(Self.session(id: "delta"))

        let archive = root.appendingPathComponent("out/delta.tar")
        let kept = try await store.exportSession("delta", to: archive, deleteSource: false)
        #expect(!kept.sourceDeleted)
        let bytes = try Data(contentsOf: archive)
        #expect(kept.sha256 == SessionFiles.digest(bytes))
        #expect(try SessionArchive.entryNames(in: bytes).contains("delta/conversation.json"))

        await Self.expectStoreError(.activeSessionDeletion("delta")) {
            _ = try await store.exportSession(
                "delta", to: root.appendingPathComponent("out/other.tar"), deleteSource: true, activeSessionId: "delta")
        }
        let removed = try await store.exportSession(
            "delta", to: root.appendingPathComponent("out/moved.tar"), deleteSource: true)
        #expect(removed.sourceDeleted)
        await Self.expectStoreError(.sessionNotFound("delta")) {
            _ = try await store.load("delta")
        }
    }

    /// A listing keeps a session's record until its manifest changes. A rename, a new turn, a deletion and a run claim
    /// each show on the next listing, so the kept records never stand in for changed sessions.
    @Test func listingFollowsRenamesCountsDeletesAndRunClaims() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root.appendingPathComponent("config"))
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        for id in ["first", "second"] {
            var session = Self.session(id: id)
            session.workspaceRoot = workspace.path
            session.workspaceId = try SessionWorkspace.ensureId(at: workspace)
            try await store.save(session)
        }
        #expect(try await store.list(workspace: workspace).map(\.id).sorted() == ["first", "second"])

        try await store.rename("first", title: "Renamed")
        var grown = try await store.load("first")
        grown.conversation.append(.object([JSONMember("role", .string("assistant")), JSONMember("content", .string("done"))]))
        try await store.save(grown)
        let listed = try await store.list(workspace: workspace)
        let first = try #require(listed.first { $0.id == "first" })
        #expect(first.title == "Renamed")
        #expect(first.messageCount == 2)

        // A run held while the listing runs is marked, and a held session survives deletion of another.
        let claim = try await store.claimRun("second")
        #expect(await store.runningSessionIDs(["first", "second"]) == ["second"])
        _ = try await store.exportSession("first", to: root.appendingPathComponent("out/first.tar"), deleteSource: true)
        let after = try await store.list(workspace: workspace)
        #expect(after.map(\.id) == ["second"])
        claim.release()
    }

    /// A restart marks the runs still recorded as running as interrupted, and their activity with them. A second
    /// reconcile finds nothing left to change, so it saves nothing and reports nothing.
    @Test func orphanedRunsAreInterruptedOnceAndSavedOnlyWhenChanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root)
        var orphaned = Self.session(id: "zeta")
        orphaned.runs = [.object([
            JSONMember("id", .string("run-1")),
            JSONMember("status", .string("running")),
            JSONMember("startedAt", .string("2023-11-14T22:13:20Z")),
        ])]
        orphaned.conversation.append(.object([JSONMember("kind", .object([
            JSONMember("type", .string("activity")),
            JSONMember("activity", .object([
                JSONMember("phase", .string("running")),
                JSONMember("title", .string("Working")),
                JSONMember("run_id", .string("run-1")),
            ])),
        ]))]))
        try await store.save(orphaned)

        let reason = "The app stopped before this run finished."
        let changed = try await store.reconcileOrphanedRuns("zeta", reason: reason)
        #expect(changed)
        let loaded = try await store.load("zeta")
        #expect(loaded.runs.first?["status"] == .string("interrupted"))
        #expect(loaded.runs.first?["error"] == .string(reason))
        #expect(loaded.runs.first?["finishedAt"] != nil)
        #expect(loaded.conversation.last?["kind"]?["activity"]?["phase"] == .string("interrupted"))

        let again = try await store.reconcileOrphanedRuns("zeta", reason: reason)
        #expect(!again)
    }

    /// A restore of a Goal session whose last run never finished resumes the Goal, reads that run as stored, and saves it
    /// as interrupted. Stored paths are rebased to the workspace the session opens in.
    @Test func restoreResumesInterruptedGoalAndRebasesPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root)
        var stored = Self.session(id: "eta")
        stored.workingDirectory = "/workspace/yeet/src"
        stored.contextRoots = ["docs"]
        stored.runs = [.object([JSONMember("id", .string("run-1")), JSONMember("status", .string("running"))])]
        stored.conversation.append(.object([JSONMember("kind", .object([
            JSONMember("type", .string("user")),
            JSONMember("content", .string("ship it")),
        ]))]))
        try await store.save(stored)
        try await store.setGoalMode("eta", enabled: true)

        let restored = try await store.restore("eta", workspace: URL(fileURLWithPath: "/new/root", isDirectory: true))
        #expect(restored.goalMode)
        #expect(restored.resumeGoal)
        #expect(restored.autonomyMode == .goal)
        #expect(restored.workingDirectory == "/new/root/src")
        #expect(restored.contextRoots == ["/new/root/docs"])
        #expect(restored.runs.first?["status"] == .string("interrupted"))
        #expect(try await store.load("eta").runs.first?["status"] == .string("interrupted"))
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
