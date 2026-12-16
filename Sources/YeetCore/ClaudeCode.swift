//! Claude Code as a run backend (prototype): turns the `claude -p --output-format stream-json` event stream into the
//! `Harness.Event`s every Yeet frontend already consumes through `SessionRunner`. Claude Code runs its own agent loop and
//! tools, so it replaces `Harness.run` for a run rather than acting as a `GenericAI.Provider` (a provider answers one model
//! call, and the harness would then execute the returned tool calls a second time). See docs/claude-code-backend/PLAN.md.
import Foundation
import GenericAI

public struct ClaudeCodeError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// Maps stream-json lines to `Harness.Event`s, one line at a time.
///
/// Contract: text streams from `stream_event` deltas when the process runs with `--include-partial-messages`, and from the
/// complete `assistant` blocks otherwise, never from both. An assistant message (one API response, which Claude Code emits
/// as one `assistant` line per content block) is closed by the next tool result, the next message or the `result` line;
/// closing it emits `.turn` and then its `.toolCall`s, the order `Harness.loop` uses. Events of subagents (a non-null
/// `parent_tool_use_id`) are skipped in this prototype.
public struct ClaudeCodeEventMapper {
    /// Claude Code's session id, from the first line that carries one. `--resume <id>` continues it.
    public private(set) var sessionID: String?
    /// The model `system/init` reported.
    public private(set) var model: String?

    private var partial = false
    private var turn = 0
    private var messages: [Message] = []
    private var open: (id: String, parts: [Part])?
    private var toolNames: [String: String] = [:]

    public init() {}

    /// The events for one stdout line. Lines that are not JSON, and event types Yeet has no use for, map to nothing.
    /// Throws when the `result` line reports a failed run.
    public mutating func map(line: String) throws -> [Harness.Event] {
        guard let event = JSON(parsing: line), let type = event["type"]?.string else { return [] }
        if sessionID == nil { sessionID = event["session_id"]?.string }
        if let parent = event["parent_tool_use_id"], !parent.isNull { return [] }
        switch type {
        case "system":
            if event["subtype"]?.string == "init" { model = event["model"]?.string }
            return []
        case "stream_event":
            return streamDelta(event["event"])
        case "assistant":
            return assistant(event["message"])
        case "user":
            return toolResults(event["message"])
        case "result":
            return try result(event)
        default:
            return []
        }
    }

    private mutating func streamDelta(_ event: JSON?) -> [Harness.Event] {
        guard event?["type"]?.string == "content_block_delta", let delta = event?["delta"] else { return [] }
        switch delta["type"]?.string {
        case "text_delta":
            partial = true
            return delta["text"]?.string.map { [.text($0)] } ?? []
        case "thinking_delta":
            partial = true
            return delta["thinking"]?.string.map { [.reasoning($0)] } ?? []
        default:
            return []
        }
    }

    private mutating func assistant(_ message: JSON?) -> [Harness.Event] {
        guard let message, let id = message["id"]?.string else { return [] }
        var out: [Harness.Event] = []
        if let current = open, current.id != id { out += close() }
        if open == nil { open = (id, []) }
        for block in message["content"]?.array ?? [] {
            switch block["type"]?.string {
            case "text":
                guard let text = block["text"]?.string else { continue }
                open?.parts.append(.text(text))
                if !partial { out.append(.text(text)) }
            case "thinking":
                // Claude Code may send an empty thinking text with only a signature; there is nothing to show then.
                guard let text = block["thinking"]?.string, !text.isEmpty else { continue }
                open?.parts.append(.reasoning(Reasoning(text, signature: block["signature"]?.string, format: "anthropic")))
                if !partial { out.append(.reasoning(text)) }
            case "tool_use":
                guard let callID = block["id"]?.string, let name = block["name"]?.string else { continue }
                toolNames[callID] = name
                open?.parts.append(.toolCall(ToolCall(id: callID, name: name, arguments: block["input"] ?? .object([:]))))
            default:
                continue
            }
        }
        return out
    }

    /// Ends the open assistant message: `.turn` with the whole message, then each call it made.
    private mutating func close() -> [Harness.Event] {
        guard let current = open else { return [] }
        open = nil
        turn += 1
        let message = Message(.assistant, parts: current.parts)
        messages.append(message)
        let finish: FinishReason = message.toolCalls.isEmpty ? .stop : .toolCalls
        return [.turn(turn, ChatResponse(message: message, finishReason: finish, model: model, id: current.id))]
            + message.toolCalls.map { .toolCall($0) }
    }

    private mutating func toolResults(_ message: JSON?) -> [Harness.Event] {
        var out = close()
        var results: [ToolResult] = []
        for block in message?["content"]?.array ?? [] where block["type"]?.string == "tool_result" {
            guard let callID = block["tool_use_id"]?.string else { continue }
            let result = ToolResult(callID: callID, name: toolNames[callID], content: Self.resultContent(block["content"]),
                                    isError: block["is_error"]?.bool ?? false)
            results.append(result)
            out.append(.toolResult(result))
        }
        if !results.isEmpty { messages.append(.tool(results)) }
        return out
    }

    /// A tool result's content is a string, or an array of blocks (text, image, tool_reference…). Text is kept as text;
    /// other blocks are kept as their JSON so nothing is silently dropped.
    static func resultContent(_ content: JSON?) -> [Part] {
        if let text = content?.string { return [.text(text)] }
        return (content?.array ?? []).map { block in
            if block["type"]?.string == "text", let text = block["text"]?.string { return .text(text) }
            return .text(block.jsonString)
        }
    }

    private mutating func result(_ event: JSON) throws -> [Harness.Event] {
        let out = close()
        if event["is_error"]?.bool == true || event["subtype"]?.string != "success" {
            let reason = event["result"]?.string ?? event["subtype"]?.string ?? "unknown error"
            throw ClaudeCodeError("Claude Code run failed: \(reason)")
        }
        let finish: FinishReason = switch event["stop_reason"]?.string {
        case "max_tokens": .length
        case "end_turn", nil: .stop
        case let other?: .other(other)
        }
        let result = Harness.Result(messages: messages, usage: Self.usage(event["usage"]),
                                    turns: event["num_turns"]?.int ?? turn, finishReason: finish)
        return out + [.finished(result)]
    }

    /// Anthropic usage → GenericAI usage, whose `inputTokens` include cached reads and cache writes.
    static func usage(_ u: JSON?) -> Usage {
        let read = u?["cache_read_input_tokens"]?.int ?? 0
        let write = u?["cache_creation_input_tokens"]?.int ?? 0
        return Usage(inputTokens: (u?["input_tokens"]?.int ?? 0) + read + write,
                     outputTokens: u?["output_tokens"]?.int ?? 0,
                     cachedInputTokens: read, cacheWriteTokens: write,
                     reasoningTokens: u?["output_tokens_details"]?["thinking_tokens"]?.int ?? 0,
                     requests: u?["iterations"]?.array?.count ?? 1)
    }
}

/// Runs one prompt through the `claude` CLI and streams the mapped events. A prototype: one prompt per process, written on
/// stdin as a stream-json user message; `resume` continues a Claude Code session. Cancelling the stream ends the process.
public enum ClaudeCodeRunner {
    /// The arguments for one headless run. `--verbose` is required by `--output-format stream-json` with `-p`.
    public static func arguments(model: String?, resume: String?, permissionMode: String?) -> [String] {
        var args = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose",
                    "--include-partial-messages"]
        if let model, !model.isEmpty { args += ["--model", model] }
        if let resume { args += ["--resume", resume] }
        if let permissionMode { args += ["--permission-mode", permissionMode] }
        return args
    }

    /// The stdin line that sends `prompt` as a user turn.
    static func userLine(_ prompt: String) -> String {
        JSON.object(["type": "user", "message": .object(["role": "user", "content": .string(prompt)])]).jsonString + "\n"
    }

    public static func run(_ prompt: String, model: String? = nil, resume: String? = nil, permissionMode: String? = nil,
                           workingDirectory: URL? = nil) -> AsyncThrowingStream<Harness.Event, Error> {
        AsyncThrowingStream { continuation in
            let process = HostCommand.process("claude", arguments(model: model, resume: resume, permissionMode: permissionMode))
            if let workingDirectory { process.currentDirectoryURL = workingDirectory }
            let stdin = Pipe(), stdout = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            let task = Task {
                do {
                    try process.run()
                    stdin.fileHandleForWriting.write(Data(userLine(prompt).utf8))
                    try stdin.fileHandleForWriting.close()
                    var mapper = ClaudeCodeEventMapper()
                    var finished = false
                    func handle(_ line: String) throws {
                        for event in try mapper.map(line: line) {
                            if case .finished = event { finished = true }
                            continuation.yield(event)
                        }
                    }
                    #if canImport(Darwin)
                    for try await line in stdout.fileHandleForReading.bytes.lines { try handle(line) }
                    #else
                    // Elsewhere the output is read whole, then replayed line by line (no live streaming).
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) { try handle(String(line)) }
                    #endif
                    process.waitUntilExit()
                    if !finished {
                        throw ClaudeCodeError("claude exited with status \(process.terminationStatus) before a result")
                    }
                    continuation.finish()
                } catch {
                    if process.isRunning { process.terminate() }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                if process.isRunning { process.terminate() }
            }
        }
    }
}
