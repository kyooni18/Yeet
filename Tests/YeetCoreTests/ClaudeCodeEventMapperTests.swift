import Foundation
import GenericAI
import Testing
@testable import YeetCore

/// Decodes real `claude -p --output-format stream-json --verbose` captures (docs/claude-code-backend/samples) into the
/// events SessionRunner consumes: streamed text exactly once, each tool call after its turn, results with their error flag,
/// and one `.finished` that carries the transcript and usage.
@Test func claudeCodeSamplesMapToHarnessEvents() throws {
    let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("docs/claude-code-backend/samples")

    func decode(_ name: String) throws -> (events: [Harness.Event], mapper: ClaudeCodeEventMapper) {
        let text = try String(contentsOf: samples.appendingPathComponent(name), encoding: .utf8)
        var mapper = ClaudeCodeEventMapper()
        var events: [Harness.Event] = []
        for line in text.split(whereSeparator: \.isNewline) { events += try mapper.map(line: String(line)) }
        return (events, mapper)
    }

    // Plain reply, no partial messages: the text comes from the complete assistant block.
    let hi = try decode("say-hi.jsonl")
    let hiText = hi.events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
    #expect(hiText.hasPrefix("Hi!"))
    #expect(hi.mapper.sessionID == "70d33d67-3f6b-4dd3-9d9e-0cdd2dd52940")
    guard case .finished(let hiResult)? = hi.events.last else { Issue.record("no .finished"); return }
    #expect(hiResult.messages.last?.text == hiText)
    #expect(hiResult.usage.cachedInputTokens == 20611)

    // Tool run with --include-partial-messages: deltas stream the text, and complete blocks do not repeat it.
    let tool = try decode("tool-glob.jsonl")
    let toolText = tool.events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
    #expect(toolText.hasPrefix("Foundation search returned a storage error"))
    #expect(toolText.hasSuffix("did not get project context from it."))
    #expect(toolText.components(separatedBy: "The directory holds").count == 2)
    let calls = tool.events.compactMap { if case .toolCall(let c) = $0 { c } else { nil } }
    let results = tool.events.compactMap { if case .toolResult(let r) = $0 { r } else { nil } }
    #expect(calls.map(\.name) == ["ToolSearch", "mcp__claude_ai_Foundation__search", "Glob"])
    #expect(results.map(\.callID) == calls.map(\.id))
    #expect(results.map(\.isError) == [false, true, false])
    #expect(results.last?.text.contains("say-hi.jsonl") == true)
    #expect(calls.last?.arguments["pattern"]?.string == "*")
    // Each call follows the `.turn` that made it, as Harness.loop orders them, so SessionRunner flushes the round first.
    for call in calls {
        let callIndex = tool.events.firstIndex { if case .toolCall(let c) = $0 { c.id == call.id } else { false } }!
        let turnIndex = tool.events.firstIndex { if case .turn(_, let r) = $0 { r.message.toolCalls.contains(call) } else { false } }!
        #expect(turnIndex < callIndex)
    }
    guard case .finished(let toolResult)? = tool.events.last else { Issue.record("no .finished"); return }
    #expect(toolResult.turns == 4)
    #expect(toolResult.messages.map(\.role) == [.assistant, .tool, .assistant, .tool, .assistant, .tool, .assistant])
}
