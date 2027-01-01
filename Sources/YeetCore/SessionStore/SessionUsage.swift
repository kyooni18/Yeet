import GenericAI

/// Provider totals span turns. The context estimate covers only the replayable history after compaction.
public struct SessionUsage: Equatable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var context: Int

    public init(input: Int, output: Int, cacheRead: Int, cacheWrite: Int, context: Int) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.context = context
    }
}

extension StoredSession {
    private func tokenCount(_ key: String) -> Int {
        switch tokenUsage[key] {
        case .integer(let value): max(0, Int(clamping: value))
        case .unsignedInteger(let value): Int(clamping: value)
        default: 0
        }
    }

    public func usageSnapshot(context: Int? = nil) -> SessionUsage {
        SessionUsage(input: tokenCount("inputTokens"), output: tokenCount("outputTokens"),
                     cacheRead: tokenCount("cachedInputTokens"), cacheWrite: tokenCount("cacheWriteTokens"),
                     context: context ?? Compaction.estimate(messages))
    }

    /// Record each completed model turn once, including intermediate tool calls. Preserve other metadata.
    public mutating func recordTurnUsage(_ usage: Usage) {
        guard case .object(var fields) = tokenUsage else { return }
        for (key, delta) in [("inputTokens", usage.inputTokens), ("outputTokens", usage.outputTokens),
                             ("cachedInputTokens", usage.cachedInputTokens), ("cacheWriteTokens", usage.cacheWriteTokens),
                             ("reasoningTokens", usage.reasoningTokens)] where delta > 0 {
            let old = tokenCount(key)
            let value = JSONValue.integer(Int64(old + min(delta, Int.max - old)))
            if let index = fields.firstIndex(where: { $0.key == key }) {
                fields[index].value = value
            } else {
                fields.append(JSONMember(key, value))
            }
        }
        tokenUsage = .object(fields)
    }
}
