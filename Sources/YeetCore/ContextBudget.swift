import Foundation
import GenericAI

/// Context-window budgets and the proactive rollover decision (Rust `agent/context.rs` budgets and
/// `agent/loop_budget.rs`). Budgets are tokens. The request size is UTF-8 bytes, where Rust counts characters.
enum ContextBudget {
    /// Tokens held back for the compaction pass itself (Rust `CONTEXT_COMPACTION_RESERVE_TOKENS`).
    static let compactionReserveTokens: UInt64 = 16_384
    /// The proactive rollover fires at this percent of the rollover budget (Rust `PROACTIVE_ROLLOVER_PERCENT`).
    static let proactiveRolloverPercent: UInt64 = 80

    /// The model's context window, or the unknown-model default, capped by the project's working-set limit.
    static func working(capacity: UInt64?, policy: ContextSettings) -> UInt64 {
        let model = capacity ?? policy.unknownModelTokens
        return policy.workingSetTokens.map { min(model, $0) } ?? model
    }

    /// The working budget at the rollover percent (Rust `rollover_budget`).
    static func rollover(capacity: UInt64?, policy: ContextSettings) -> UInt64 {
        saturatingMultiply(working(capacity: capacity, policy: policy), policy.rolloverPercent) / 100
    }

    /// The rollover budget less the compaction reserve, and never below half of it (Rust `compaction_pressure_budget`).
    static func compactionPressure(rolloverBudget: UInt64) -> UInt64 {
        let remaining = rolloverBudget > compactionReserveTokens ? rolloverBudget - compactionReserveTokens : 0
        return max(remaining, rolloverBudget / 2)
    }

    /// The context size that fires the proactive rollover: the rollover budget at the proactive percent, rounded up, at least 1.
    static func proactiveThreshold(rolloverBudget: UInt64) -> UInt64 {
        let scaled = saturatingMultiply(rolloverBudget, proactiveRolloverPercent)
        return max(1, scaled / 100 + (scaled % 100 == 0 ? 0 : 1))
    }

    private static func saturatingMultiply(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? .max : product
    }
}

/// Counters for the replayed window (Rust `LoopBudget`). Aggregate usage never stops a task. Only the window being
/// replayed is bounded, so a long task may roll over as often as it needs.
struct LoopBudget: Sendable {
    /// Input tokens across every model call of the run, including windows already rolled over.
    private(set) var cumulativeInputTokens: UInt64 = 0
    private(set) var rollovers = 0
    /// Model calls since the last rollover. A response without usage still counts.
    private(set) var windowModelCalls = 0
    private var lastRolloverInputTokens: UInt64 = 0
    private var windowMinRequestBytes: Int?

    var inputTokensSinceRollover: UInt64 {
        cumulativeInputTokens > lastRolloverInputTokens ? cumulativeInputTokens - lastRolloverInputTokens : 0
    }

    /// Records the size of a request before it is sent. The window's smallest request is the growth baseline.
    mutating func observeRequest(bytes: Int) {
        windowMinRequestBytes = min(windowMinRequestBytes ?? bytes, bytes)
    }

    mutating func observeUsage(_ usage: Usage?) {
        windowModelCalls += 1
        guard let usage else { return }
        cumulativeInputTokens += UInt64(max(0, usage.inputTokens))
    }

    /// The reason a rollover is due, or nil while the window is below the proactive threshold (Rust
    /// `proactive_rollover_reason`). The reason is telemetry: the caller only needs to know whether it is non-nil.
    func proactiveRolloverReason(requestBytes: Int, estimatedContextTokens: UInt64, rolloverBudget: UInt64) -> String? {
        let threshold = ContextBudget.proactiveThreshold(rolloverBudget: rolloverBudget)
        guard estimatedContextTokens >= threshold else { return nil }
        let baseline = windowMinRequestBytes ?? requestBytes
        let growth = requestBytes > baseline ? requestBytes - baseline : 0
        return "estimatedContextTokens=\(estimatedContextTokens); proactiveBudgetTokens=\(threshold); "
            + "rolloverBudgetTokens=\(rolloverBudget); contextGrowthBytes=\(growth); "
            + "inputTokensSinceRollover=\(inputTokensSinceRollover); modelCallsInWindow=\(windowModelCalls)"
    }

    mutating func recordRollover() {
        lastRolloverInputTokens = cumulativeInputTokens
        rollovers += 1
        windowMinRequestBytes = nil
        windowModelCalls = 0
    }
}
