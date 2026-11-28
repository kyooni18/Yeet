import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite struct MemoryAndQuestionTests {
    @Test func savedMemoryIsSearchedReadAndForgotten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.appendingPathComponent("memory", isDirectory: true)
        // Saving needs the workspace's explicit memory enabled, as the Rust settings require.
        let workspaceId = try SessionWorkspace.ensureId(at: root)
        let setup = try MemoryStore(directory: directory)
        _ = try await setup.updateSettings(
            MemoryAccess.localManagement(workspaceId: workspaceId),
            MemorySettings(revision: 0, explicit: MemoryKindSettings(enabled: true)))
        let tools = Dictionary(uniqueKeysWithValues: MemoryTools.all(directory: directory, workspaceRoot: root).map { ($0.name, $0) })
        func call(_ name: String, _ args: JSON) async -> ToolResult {
            await tools[name]!(ToolCall(id: "1", name: name, arguments: args))
        }

        let saved = JSON(parsing: await call("memory_save", ["text": "Use tabs for indentation"]).text)
        let id = try #require(saved?["id"]?.string)
        #expect(saved?["revision"]?.int == 1)
        let found = JSON(parsing: await call("memory_search", ["query": "tabs"]).text)
        #expect(found?["memories"]?.array?.count == 1)
        let got = JSON(parsing: await call("memory_get", .object(["id": .string(id)])).text)
        #expect(got?["text"]?.string == "Use tabs for indentation" && got?["nextOffset"] == .null)
        let forgotten = await call("memory_forget", .object(["id": .string(id), "revision": .number(1)]))
        #expect(!forgotten.isError)
        #expect(await call("memory_get", .object(["id": .string(id)])).isError)
    }

    @Test func questionIsDismissedAtOnceWithoutAnInterface() async {
        let tool = UserQuestionTool.tool(UserQuestionBroker())
        let result = await tool(ToolCall(id: "1", name: "ask_user", arguments: ["question": "Proceed?", "options": ["yes", "no"]]))
        #expect(JSON(parsing: result.text)?["dismissed"]?.bool == true)
    }

    @Test func answeredQuestionReturnsTheAnswer() async throws {
        let broker = UserQuestionBroker()
        broker.isAnswerable = true
        let tool = UserQuestionTool.tool(broker)
        let asking = Task { await tool(ToolCall(id: "1", name: "ask_user", arguments: ["question": "Proceed?", "options": ["yes", "no"]])) }
        while broker.pending == nil { try? await Task.sleep(for: .milliseconds(1)) }
        broker.resolve(try #require(broker.pending).id, "no")
        let answer = JSON(parsing: await asking.value.text)
        #expect(answer?["answer"]?.string == "no" && answer?["custom"]?.bool == false)
    }
}
