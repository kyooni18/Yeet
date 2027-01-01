import Foundation
import GenericAI

/// The points of the run loop that code outside it can control. Every method has a default that changes nothing, so a
/// conformer implements only what it needs. `ExtensionProcess` implements this for out-of-process extensions; a host
/// written in Swift may conform directly and pass it to `Harness.setEngineExtensions`.
///
/// Several extensions apply in order. Each sees what the ones before it changed, and the first refusal wins.
public protocol EngineExtension: Sendable {
    var id: String { get }
    /// Tools this extension offers. A tool replaces an existing one of the same name only when `replaces` is true.
    func providedTools() async -> [ExtensionTool]
    /// Seen once per run, before the first model call, with the newest user text.
    func prompt(_ text: String, _ run: RunInfo) async -> PromptVerdict
    /// Sections added to the system instructions. Read once per run, so the provider's prompt cache stays valid.
    func systemSections(_ run: RunInfo) async -> [String]
    /// Changes to the model call about to be made.
    func request(_ run: RunInfo) async -> RequestAdjustment
    /// Before a tool runs: let it run (possibly with other arguments), refuse it, or answer it instead of running it.
    func beforeTool(_ call: ToolCall, _ run: RunInfo) async -> ToolVerdict
    /// After a tool ran: the result the model reads.
    func afterTool(_ call: ToolCall, _ result: ToolResult, _ run: RunInfo) async -> ToolResult
    /// The model answered without tools. A non-nil instruction keeps the run going.
    func beforeStop(_ reply: String, _ run: RunInfo) async -> String?
    /// A summary to compact `transcript` with, instead of asking a model.
    func summarize(_ transcript: String, _ run: RunInfo) async -> String?
    /// Everything the run reports. It cannot change anything.
    func observe(_ observation: RunObservation, _ run: RunInfo) async
}

extension EngineExtension {
    public func providedTools() async -> [ExtensionTool] { [] }
    public func prompt(_ text: String, _ run: RunInfo) async -> PromptVerdict { .init() }
    public func systemSections(_ run: RunInfo) async -> [String] { [] }
    public func request(_ run: RunInfo) async -> RequestAdjustment { .init() }
    public func beforeTool(_ call: ToolCall, _ run: RunInfo) async -> ToolVerdict { .proceed(call) }
    public func afterTool(_ call: ToolCall, _ result: ToolResult, _ run: RunInfo) async -> ToolResult { result }
    public func beforeStop(_ reply: String, _ run: RunInfo) async -> String? { nil }
    public func summarize(_ transcript: String, _ run: RunInfo) async -> String? { nil }
    public func observe(_ observation: RunObservation, _ run: RunInfo) async {}
}

/// What an extension is told about the run it is acting on.
public struct RunInfo: Sendable, Equatable {
    public var model: String
    public var workspace: String
    /// The saved session, when the host runs one.
    public var sessionID: String?
    /// 1 for the first model call. 0 before it.
    public var turn: Int

    public init(model: String, workspace: String, sessionID: String? = nil, turn: Int = 0) {
        self.model = model; self.workspace = workspace; self.sessionID = sessionID; self.turn = turn
    }

    /// The saved session of the current run. A host that keeps sessions sets it around `Harness.run`.
    @TaskLocal public static var currentSessionID: String?
}

public struct ExtensionTool: Sendable {
    public var tool: Tool
    public var replaces: Bool

    public init(_ tool: Tool, replaces: Bool = false) {
        self.tool = tool; self.replaces = replaces
    }
}

public struct PromptVerdict: Sendable, Equatable {
    /// Replaces the prompt the model reads.
    public var text: String?
    /// Refuses the run with this reason.
    public var block: String?
    /// Text sent with the first model call only.
    public var context: String?

    public init(text: String? = nil, block: String? = nil, context: String? = nil) {
        self.text = text; self.block = block; self.context = context
    }
}

/// What an extension changes about one model call. Unset fields keep the run's values.
public struct RequestAdjustment: Sendable, Equatable {
    public var model: String?
    public var reasoning: String?
    public var temperature: Double?
    public var maxTokens: Int?
    /// Tools left out of this call.
    public var hiddenTools: Set<String>
    /// Text sent with this call only.
    public var note: String?

    public init(model: String? = nil, reasoning: String? = nil, temperature: Double? = nil, maxTokens: Int? = nil,
                hiddenTools: Set<String> = [], note: String? = nil) {
        self.model = model; self.reasoning = reasoning; self.temperature = temperature
        self.maxTokens = maxTokens; self.hiddenTools = hiddenTools; self.note = note
    }

    /// Later values win; hidden tools and notes add up.
    mutating func merge(_ other: RequestAdjustment) {
        model = other.model ?? model
        reasoning = other.reasoning ?? reasoning
        temperature = other.temperature ?? temperature
        maxTokens = other.maxTokens ?? maxTokens
        hiddenTools.formUnion(other.hiddenTools)
        if let added = other.note { note = note.map { $0 + "\n" + added } ?? added }
    }
}

public enum ToolVerdict: Sendable {
    case proceed(ToolCall)
    case deny(String)
    /// The call does not run; this is its result.
    case respond(ToolResult)
}

public enum RunObservation: Sendable {
    case started
    case toolStarted(ToolCall)
    case toolFinished(ToolResult)
    case turn(number: Int, text: String)
    /// `error` is nil for a run that completed or was cancelled.
    case finished(error: String?, cancelled: Bool)
}

/// The run loop's own limits, from the `engine` object of `config.json`.
public struct LoopPolicy: Sendable, Codable, Equatable {
    /// Model calls in one run before it stops with an error. nil = no limit.
    public var maxTurns: Int?
    /// Whether the tool calls of one reply run at the same time. Off, they run one by one in order.
    public var parallelTools: Bool
    /// Replies cut at the output-token limit that are continued.
    public var lengthContinuations: Int
    /// Paused replies that are continued between tool rounds.
    public var pauseContinuations: Int
    /// Times a reply with unusable tool calls, or an empty one, is asked for again.
    public var repairAttempts: Int
    /// Times Stop hooks and extensions together may keep a run going.
    public var stopContinuations: Int

    public init(maxTurns: Int? = nil, parallelTools: Bool = true, lengthContinuations: Int = 1,
                pauseContinuations: Int = 5, repairAttempts: Int = 1, stopContinuations: Int = 3) {
        self.maxTurns = maxTurns; self.parallelTools = parallelTools
        self.lengthContinuations = lengthContinuations; self.pauseContinuations = pauseContinuations
        self.repairAttempts = repairAttempts; self.stopContinuations = stopContinuations
    }

    /// Overlays the fields present in `object`. Fields of the wrong type or below zero are ignored.
    mutating func apply(_ object: [String: Any]) {
        func count(_ key: String) -> Int? { (object[key] as? Int).flatMap { $0 >= 0 ? $0 : nil } }
        if let value = count("maxTurns"), value > 0 { maxTurns = value }
        if let value = object["parallelTools"] as? Bool { parallelTools = value }
        if let value = count("lengthContinuations") { lengthContinuations = value }
        if let value = count("pauseContinuations") { pauseContinuations = value }
        if let value = count("repairAttempts") { repairAttempts = value }
        if let value = count("stopContinuations") { stopContinuations = value }
    }
}

/// The chain over several extensions.
extension Array where Element == any EngineExtension {
    func prompt(_ original: String, _ run: RunInfo) async throws -> PromptVerdict {
        var text = original
        var verdict = PromptVerdict()
        var context: [String] = []
        for item in self {
            let next = await item.prompt(text, run)
            if let reason = next.block { throw Harness.HarnessError.blocked("\(item.id): \(reason)") }
            if let changed = next.text { text = changed; verdict.text = changed }
            if let added = next.context, !added.isEmpty { context.append(added) }
        }
        if !context.isEmpty { verdict.context = context.joined(separator: "\n") }
        return verdict
    }

    func systemSections(_ run: RunInfo) async -> [String] {
        var sections: [String] = []
        for item in self { sections += await item.systemSections(run).filter { !$0.isEmpty } }
        return sections
    }

    func request(_ run: RunInfo) async -> RequestAdjustment {
        var adjustment = RequestAdjustment()
        for item in self { adjustment.merge(await item.request(run)) }
        return adjustment
    }

    /// The call to run, or the result that stands in for it. `changedBy` names who replaced the arguments.
    func beforeTool(_ original: ToolCall, _ run: RunInfo) async -> (call: ToolCall, result: ToolResult?, changedBy: [String]) {
        var call = original
        var changedBy: [String] = []
        for item in self {
            switch await item.beforeTool(call, run) {
            case .proceed(let next):
                if next.arguments != call.arguments { changedBy.append(item.id) }
                call.arguments = next.arguments
            case .deny(let reason):
                return (call, ToolResult(call: original, "Refused by extension \(item.id): \(reason)", isError: true), changedBy)
            case .respond(let result):
                return (call, ToolResult(callID: original.id, name: original.name, content: result.content,
                                         isError: result.isError), changedBy)
            }
        }
        return (call, nil, changedBy)
    }

    func afterTool(_ call: ToolCall, _ original: ToolResult, _ run: RunInfo) async -> ToolResult {
        var result = original
        for item in self { result = await item.afterTool(call, result, run) }
        return result
    }

    func beforeStop(_ reply: String, _ run: RunInfo) async -> String? {
        var instructions: [String] = []
        for item in self {
            if let next = await item.beforeStop(reply, run), !next.isEmpty { instructions.append(next) }
        }
        return instructions.isEmpty ? nil : instructions.joined(separator: "\n")
    }

    func summarize(_ transcript: String, _ run: RunInfo) async -> String? {
        for item in self {
            if let summary = await item.summarize(transcript, run), !summary.isEmpty { return summary }
        }
        return nil
    }

    func observe(_ observation: RunObservation, _ run: RunInfo) async {
        for item in self { await item.observe(observation, run) }
    }

    /// `box` with the tools of the extensions added. A name already taken is kept unless the new tool `replaces` it.
    func addTools(to box: inout Toolbox, where enabled: (Tool) -> Bool) async {
        for item in self {
            for provided in await item.providedTools() where enabled(provided.tool) {
                if box[provided.tool.name] == nil || provided.replaces { box.add([provided.tool]) }
            }
        }
    }
}
