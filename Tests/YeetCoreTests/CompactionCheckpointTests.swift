import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite struct CompactionCheckpointTests {
    /// The latest checkpoint replaces earlier turns with its summary and keeps its tail; later turns follow.
    @Test func replayStartsFromLatestCheckpoint() {
        func entry(_ type: String, _ fields: [JSONMember]) -> JSONValue {
            .object([JSONMember("id", .string(UUID().uuidString)), JSONMember("kind", .object([JSONMember("type", .string(type))] + fields))])
        }
        func text(_ type: String, _ content: String) -> JSONValue { entry(type, [JSONMember("content", .string(content))]) }
        func checkpoint(_ summary: String, kept: UInt64) -> JSONValue {
            entry("system", [JSONMember("content", .string("Compacted")), JSONMember("compaction", .object([
                JSONMember("summary", .string(summary)), JSONMember("keptMessages", .unsignedInteger(kept))]))])
        }
        var session = StoredSession(id: "s", title: "t", createdAt: .now(), updatedAt: .now(), workspaceRoot: "/", model: "m/x")
        session.conversation = [
            text("user", "one"), text("assistant", "1"), text("user", "two"), text("assistant", "2"),
            checkpoint("first", kept: 2), text("user", "three"), text("system", "Run failed: x"),
            checkpoint("second", kept: 1), text("assistant", "3"),
        ]
        #expect(session.messages.map(\.text) == [Compaction.header + "second", "three", "3"])
    }
}
