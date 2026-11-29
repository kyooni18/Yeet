import Foundation
import GenericAI
import Testing
@testable import YeetCore

/// The tool work of earlier runs is replayed to the model from the saved model history, followed by the new prompt.
@Test func replayKeepsToolWorkAndTheNewPrompt() {
    let call = ToolCall(id: "c1", name: "read_file", arguments: ["path": "a.txt"])
    let history: [Message] = [.user("read a"), Message(.assistant, parts: [.text("Reading."), .toolCall(call)]),
                              .tool(ToolResult(callID: "c1", name: "read_file", content: [.text("hello")])), .assistant("It says hello.")]
    func entry(_ type: String, _ fields: [JSONMember]) -> JSONValue {
        .object([JSONMember("id", .string(UUID().uuidString)), JSONMember("kind", .object([JSONMember("type", .string(type))] + fields))])
    }
    func activity(_ phase: String, id: String = UUID().uuidString) -> JSONValue {
        .object([JSONMember("id", .string(id)), JSONMember("kind", .object([
            JSONMember("type", .string("activity")), JSONMember("activity", .object([JSONMember("phase", .string(phase))])),
        ]))])
    }
    var session = StoredSession(id: "s", title: "t", createdAt: .now(), updatedAt: .now(), workspaceRoot: "/", model: "m/x")
    session.modelHistory = ModelHistory.encode(history)
    session.conversation = [
        entry("user", [JSONMember("content", .string("read a"))]), entry("assistant", [JSONMember("content", .string("It says hello."))]),
        activity("done"), entry("user", [JSONMember("content", .string("again"))]), activity("thinking", id: "current"),
    ]
    #expect(session.messages(excludingEntry: "current") == history + [.user("again")])

    // A run that crashed leaves its activity entry mid-run and its replies after it; the history saved at its last step
    // already holds them, so only the next prompt follows.
    session.conversation = [
        entry("user", [JSONMember("content", .string("read a"))]), activity("thinking"),
        entry("assistant", [JSONMember("content", .string("Reading."))]), entry("user", [JSONMember("content", .string("after crash"))]),
    ]
    #expect(session.messages == history + [.user("after crash")])
}
