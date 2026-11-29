import Foundation
import GenericAI
import Testing
@testable import YeetCore

@Suite struct ContextBudgetTests {
    /// Same integer arithmetic as Rust: the unknown-model default, the working-set cap, and the rollover percent.
    @Test func budgetsUseTheWorkingSetCapAndRolloverPercent() {
        var policy = ContextSettings()
        #expect(ContextBudget.working(capacity: nil, policy: policy) == 32_768)
        #expect(ContextBudget.rollover(capacity: nil, policy: policy) == 29_491)
        #expect(ContextBudget.working(capacity: 200_000, policy: policy) == 200_000)

        policy.workingSetTokens = 64_000
        #expect(ContextBudget.working(capacity: 200_000, policy: policy) == 64_000)
        #expect(ContextBudget.rollover(capacity: 200_000, policy: policy) == 57_600)
        #expect(ContextBudget.compactionPressure(rolloverBudget: 57_600) == 41_216)
        #expect(ContextBudget.compactionPressure(rolloverBudget: 20_000) == 10_000)
    }

    /// Rust `rollover_tracks_trace_growth_not_large_immutable_prompt`: the decision follows the current window, and a
    /// rollover resets the window's counters while the run's cumulative input keeps counting.
    @Test func proactiveRolloverFollowsTheWindowNotTheRun() {
        var budget = LoopBudget()
        budget.observeRequest(bytes: 80_000)
        budget.observeUsage(Usage(inputTokens: 2_000, cachedInputTokens: 1_800))
        #expect(budget.proactiveRolloverReason(requestBytes: 80_000, estimatedContextTokens: 20_000, rolloverBudget: 100_000) == nil)

        budget.observeRequest(bytes: 150_000)
        #expect(budget.proactiveRolloverReason(requestBytes: 150_000, estimatedContextTokens: 85_000, rolloverBudget: 100_000) != nil)

        budget.recordRollover()
        budget.observeRequest(bytes: 82_000)
        #expect(budget.proactiveRolloverReason(requestBytes: 82_000, estimatedContextTokens: 20_000, rolloverBudget: 100_000) == nil)
        #expect(budget.cumulativeInputTokens == 2_000 && budget.windowModelCalls == 0 && budget.rollovers == 1)
        #expect(budget.inputTokensSinceRollover == 0)
    }
}
