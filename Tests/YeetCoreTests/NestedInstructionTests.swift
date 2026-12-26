import Foundation
import GenericAI
import Testing
@testable import YeetCore

private actor NestedInstructionProbe: Provider {
    let target: URL
    var requests: [ChatRequest] = []
    var existedBeforeRetry = false

    init(target: URL) { self.target = target }

    nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                continuation.yield(.done(await respond(request)))
                continuation.finish()
            }
        }
    }

    private func respond(_ request: ChatRequest) -> ChatResponse {
        requests.append(request)
        let patch = "*** Begin Patch\n*** Add File: Sources/Nested/new.txt\n+done\n*** End Patch"
        let edit = ToolCall(id: "\(requests.count)", name: "apply_file_edits", arguments: ["patch": .string(patch)])
        switch requests.count {
        case 1, 2:
            if requests.count == 2 { existedBeforeRetry = FileManager.default.fileExists(atPath: target.path) }
            return ChatResponse(message: Message(.assistant, parts: [.toolCall(edit)]), finishReason: .toolCalls)
        case 3:
            let read = ToolCall(id: "3", name: "read_file", arguments: ["requests": [
                ["path": "Sources/Nested/new.txt"], ["path": "Tests/fixture.txt"],
            ]])
            return ChatResponse(message: Message(.assistant, parts: [.toolCall(read)]), finishReason: .toolCalls)
        default:
            return ChatResponse(message: .assistant("done"), finishReason: .stop)
        }
    }

    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

@Test func nestedInstructionsReachTheModelBeforeAnEditAndStayOutOfHistory() async throws {
    let fs = FileManager.default
    let scratch = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = scratch.appendingPathComponent("workspace")
    defer { try? fs.removeItem(at: scratch) }

    func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try fs.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    try write("Sources/AGENTS.md", "Parent marker.")
    try write("Sources/Nested/YEET.md", "Nested marker. 한국어")
    try write("Tests/AGENT.md", "Sibling marker.")
    try write("Tests/fixture.txt", "read me")
    #if !os(Windows)
    let outside = scratch.appendingPathComponent("outside.md")
    try "Outside marker.".write(to: outside, atomically: true, encoding: .utf8)
    try fs.createSymbolicLink(at: root.appendingPathComponent("Sources/Nested/AGENT.md"), withDestinationURL: outside)
    #endif

    let target = root.appendingPathComponent("Sources/Nested/new.txt")
    let provider = NestedInstructionProbe(target: target)
    let h = Harness(settings: .init())
    await h.register(provider, as: "mock")
    await h.useBuiltinTools(Workspace(root: root))
    let (_, result) = try await h.complete("go", model: "mock/m")

    let requests = await provider.requests
    try #require(requests.count == 4)
    #expect(!(await provider.existedBeforeRetry))
    let toolResults = result.messages.flatMap(\.toolResults)
    #expect(toolResults.map(\.isError) == [true, false, false])
    #expect(try String(contentsOf: target, encoding: .utf8) == "done\n")

    let system = requests.map { $0.messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n") }
    #expect(!system[0].contains("Parent marker."))
    let parent = try #require(system[1].range(of: "Parent marker."))
    let child = try #require(system[1].range(of: "Nested marker. 한국어"))
    #expect(parent.lowerBound < child.lowerBound)
    #expect(!system[1].contains("Sibling marker."))
    #expect(system[1] == system[2])
    #expect(system[3].contains("Sibling marker."))
    #expect(system[3].components(separatedBy: "Nested marker.").count == 2)
    #expect(system.allSatisfy { !$0.contains("Outside marker.") })
    #expect(result.messages.allSatisfy { $0.role != .system && !$0.text.contains("Nested marker.") })
}
