import Foundation
import Testing
@testable import YeetCore

@Suite(.enabled(if: !Platform.isWindows))
struct MemoryCaptureTests {
    /// History from before whole-session capture was enabled is never backfilled, memory tool calls never enter the
    /// shared text, and saving an unchanged transcript again adds nothing.
    @Test func capturesOnlyNewCompletedTurnsWithoutMemoryTools() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let memory = try MemoryStore(directory: config.appendingPathComponent("memory", isDirectory: true))
        let manager = try MemoryAccess.localManagement(workspaceId: "ws")
        let consumer = try MemoryAccess.sharedConsumer(workspaceId: "ws")
        var next = try await memory.settings(workspaceId: "ws")
        next.wholeSession.enabled = true
        _ = try await memory.updateSettings(manager, next)
        let sessions = SessionStore(configDirectory: config)

        let old = Self.session(id: "old", turns: [
            Self.user("u1", "old question"), Self.assistant("a1", "old answer"),
        ], runs: [
            Self.run("r1", turn: "u1", status: "completed", startedAt: SessionTimestamp(unixSeconds: 1_700_000_000, nanoseconds: 0)),
        ])
        try await sessions.save(old)
        #expect(try await memory.list(consumer, MemoryFilter()).records.isEmpty)

        let memoryCall = JSONValue.object([JSONMember("id", .string("c1")), JSONMember("name", .string("memory_save"))])
        let fresh = Self.session(id: "new", turns: [
            Self.user("u2", "remember tabs"),
            Self.assistant("a2", "tabs are preferred", calls: [memoryCall]),
        ], runs: [
            Self.run("r2", turn: "u2", status: "completed", startedAt: .now()),
        ])
        try await sessions.save(fresh)
        let captured = try await memory.list(consumer, MemoryFilter()).records
        #expect(captured.count == 1)
        #expect(captured.first?.text.contains("tabs are preferred") == true)
        #expect(captured.first?.text.contains("memory_save") == false)

        try await sessions.save(fresh)
        #expect(try await memory.list(consumer, MemoryFilter()).records.count == 1)
    }

    /// A changed completed turn replaces its captured span, and a turn that is still running is never captured.
    @Test func changedTurnRetiresItsSpanAndRunningTurnIsSkipped() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let memory = try MemoryStore(directory: config.appendingPathComponent("memory", isDirectory: true))
        let manager = try MemoryAccess.localManagement(workspaceId: "ws")
        let consumer = try MemoryAccess.sharedConsumer(workspaceId: "ws")
        var next = try await memory.settings(workspaceId: "ws")
        next.wholeSession.enabled = true
        _ = try await memory.updateSettings(manager, next)
        let sessions = SessionStore(configDirectory: config)

        let started = SessionTimestamp.now()
        try await sessions.save(Self.session(id: "s1", turns: [
            Self.user("u1", "question"), Self.assistant("a1", "first answer"),
        ], runs: [
            Self.run("r1", turn: "u1", status: "completed", startedAt: started),
        ], updatedAt: started))
        #expect(try await memory.list(consumer, MemoryFilter()).records.map(\.text).contains { $0.contains("first answer") })

        let later = SessionTimestamp.now()
        try await sessions.save(Self.session(id: "s1", turns: [
            Self.user("u1", "question"), Self.assistant("a1", "second answer"),
            Self.user("u2", "follow-up"), Self.assistant("a2", "partial"),
        ], runs: [
            Self.run("r1", turn: "u1", status: "completed", startedAt: started),
            Self.run("r2", turn: "u2", status: "running", startedAt: later),
        ], updatedAt: later))
        let texts = try await memory.list(consumer, MemoryFilter()).records.map(\.text)
        #expect(texts.count == 1)
        #expect(texts.first?.contains("second answer") == true)
        #expect(texts.allSatisfy { !$0.contains("partial") && !$0.contains("first answer") })
    }

    private static func session(
        id: String, turns: [JSONValue], runs: [JSONValue], updatedAt: SessionTimestamp = .now()
    ) -> StoredSession {
        StoredSession(
            id: id, title: "Capture", createdAt: updatedAt, updatedAt: updatedAt,
            workspaceRoot: "/workspace/yeet", model: "test-model", workspaceId: "ws",
            conversation: turns, runs: runs)
    }

    private static func user(_ id: String, _ text: String) -> JSONValue {
        .object([
            JSONMember("id", .string(id)),
            JSONMember("kind", .object([JSONMember("type", .string("user")), JSONMember("content", .string(text))])),
        ])
    }

    private static func assistant(_ id: String, _ text: String, calls: [JSONValue] = []) -> JSONValue {
        .object([
            JSONMember("id", .string(id)),
            JSONMember("kind", .object([
                JSONMember("type", .string("assistant")),
                JSONMember("content", .string(text)),
                JSONMember("toolCalls", .array(calls)),
            ])),
        ])
    }

    private static func run(_ id: String, turn: String, status: String, startedAt: SessionTimestamp) -> JSONValue {
        .object([
            JSONMember("id", .string(id)),
            JSONMember("kind", .string("turn")),
            JSONMember("status", .string(status)),
            JSONMember("startedAt", .string(startedAt.serdeText)),
            JSONMember("model", .string("test-model")),
            JSONMember("userEntryId", .string(turn)),
        ])
    }
}
