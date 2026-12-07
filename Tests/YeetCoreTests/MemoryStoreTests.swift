import Foundation
import Testing
@testable import YeetCore

@Suite(.enabled(if: !Platform.isWindows))
struct MemoryStoreTests {
    @Test func explicitMemoryLifecycleAndSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MemoryStore(directory: root)
        let manager = try MemoryAccess.localManagement(workspaceId: "ws")
        let consumer = try MemoryAccess.sharedConsumer(workspaceId: "ws")

        // Explicit memory stays off until the workspace enables it.
        await Self.expectMemoryError(.disabled) {
            _ = try await store.save(consumer, Self.explicit("prefers tabs"))
        }
        var next = try await store.settings(workspaceId: "ws")
        next.explicit.enabled = true
        #expect(try await store.updateSettings(manager, next).revision == 1)

        let saved = try await store.save(consumer, Self.explicit("prefers tabs"))
        #expect(saved.revision == 1 && saved.scope == .workspace("ws") && saved.privacy == .shared)
        #expect(try await store.get(consumer, id: saved.id) == saved)
        #expect(try await store.list(consumer, MemoryFilter(query: "tabs")).records.map(\.id) == [saved.id])

        // An edit is a new revision. A stale revision is refused, and the old words stop matching the search.
        await Self.expectMemoryError(.revisionConflict) {
            _ = try await store.edit(manager, id: saved.id, revision: 9, text: "prefers spaces", tags: [])
        }
        let edited = try await store.edit(manager, id: saved.id, revision: 1, text: "prefers spaces", tags: [])
        #expect(edited.revision == 2 && edited.edited)
        #expect(try await store.list(consumer, MemoryFilter(query: "tabs")).records.isEmpty)
        #expect(try await store.list(consumer, MemoryFilter(query: "spaces")).records.map(\.id) == [saved.id])

        // Agents forget only the revision they can see now.
        await Self.expectMemoryError(.revisionConflict) {
            try await store.forgetExplicit(consumer, id: saved.id, revision: 1)
        }
        try await store.forgetExplicit(consumer, id: saved.id, revision: 2)
        await Self.expectMemoryError(.notFound) {
            _ = try await store.get(consumer, id: saved.id)
        }
    }

    @Test func embeddingProfilesAreImmutableAndVectorsCoverTheWholeRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MemoryStore(directory: root)
        let manager = try MemoryAccess.localManagement(workspaceId: "ws")
        let profile = EmbeddingProfile(id: "p", execution: .managedLocal, model: "m", source: "m@r", resolvedModel: "r",
                                       dimensions: 2, preprocessingRevision: "v1")
        // The fingerprint is persisted with every vector, so its encoding must not drift.
        #expect(try profile.fingerprint() == profile.fingerprint())
        try await store.registerProfile(manager, profile)
        var changed = profile
        changed.dimensions = 3
        await #expect(throws: (any Error).self) { try await store.registerProfile(manager, changed) }

        let record = try await store.save(manager, Self.explicit("alpha beta"))
        // A leaf set that leaves a suffix uncovered is refused instead of silently indexing part of the text.
        await #expect(throws: (any Error).self) {
            try await store.putVectors(manager, id: record.id, revision: record.revision, profile: profile,
                                       leaves: [EmbeddedLeaf(start: 0, end: 5, text: "alpha", vector: [1, 0])])
        }
        try await store.putVectors(manager, id: record.id, revision: record.revision, profile: profile,
                                   leaves: [EmbeddedLeaf(start: 0, end: 10, text: "alpha beta", vector: [1, 0])])
        let hits = try await store.recall(manager, query: "zzz", semantic: (profile, [1, 0]), limit: 5)
        #expect(hits.map(\.record.id) == [record.id])
    }

    @Test func deletedSourceNeverReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MemoryStore(directory: root)
        let manager = try MemoryAccess.localManagement(workspaceId: "ws")
        let consumer = try MemoryAccess.sharedConsumer(workspaceId: "ws")
        var next = try await store.settings(workspaceId: "ws")
        next.wholeSession.enabled = true
        _ = try await store.updateSettings(manager, next)

        let source = MemorySource(sessionId: "s1", windowId: "w1", sourceRevision: "r1", start: 0, end: 10)
        let transcript = SaveMemory(kind: .wholeSession, scope: .workspace("ws"), privacy: .shared,
                                    text: "transcript text", tags: [], source: source)
        let captured = try await store.save(manager, transcript)

        // Moving to local-only hides the record from shared consumers and keeps it for management.
        let protected = try await store.setPrivacy(
            manager, id: captured.id, revision: captured.revision, privacy: .localOnly, confirmDeclassification: false)
        #expect(protected.privacy == .localOnly && protected.revision == 2)
        #expect(try await store.list(consumer, MemoryFilter()).records.isEmpty)
        #expect(try await store.list(manager, MemoryFilter(privacy: .localOnly)).records.map(\.id) == [captured.id])

        // A deleted source is suppressed, so re-capturing the same transcript span cannot revive it.
        try await store.delete(manager, id: captured.id, revision: 2)
        await Self.expectMemoryError(.sourceSuppressed) {
            _ = try await store.save(manager, transcript)
        }
    }

    private static func explicit(_ text: String) -> SaveMemory {
        SaveMemory(kind: .explicit, scope: .workspace("ws"), privacy: .shared, text: text, tags: [], source: nil)
    }

    private static func expectMemoryError(_ expected: MemoryError, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected \(expected)")
        } catch let error as MemoryError {
            #expect(error == expected)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
