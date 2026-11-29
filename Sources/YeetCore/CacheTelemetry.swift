import Foundation

/// Cache telemetry summaries ported from `src/cli/cache_report.rs`.
///
/// Each summary reads a JSONL event log line by line, skips lines that do not parse, and returns the same keys in the
/// same order as the Rust report. Rates are `null` when their denominator is zero. Count maps are sorted by key, as
/// Rust's `BTreeMap` is.
public enum CacheTelemetry {
    /// Summarizes per-attempt cache diagnostics and tool-use efficiency from an agent `events.jsonl`.
    public static func summarizeAgentEvents(_ content: String) -> JSONValue {
        var tally = AgentCacheTally()
        for event in jsonLines(content) {
            tally.absorb(event)
        }
        return tally.report()
    }

    /// Summarizes response usage from `debates/events.jsonl`.
    public static func summarizeDebateEvents(_ content: String) -> JSONValue {
        var tally = DebateCacheTally()
        for event in jsonLines(content) {
            tally.absorb(event)
        }
        return tally.report()
    }
}

// MARK: - Agent events

fileprivate struct AgentCacheTally {
    private var attempts: UInt64 = 0
    private var rootModelAttempts: UInt64 = 0
    private var repeatedToolRoundAttempts: UInt64 = 0
    private var cacheResetMissAttempts: UInt64 = 0
    private var cacheReuseExpectedAttempts: UInt64 = 0
    private var cacheReuseExpectedMissAttempts: UInt64 = 0
    private var runIDs = Set<String>()
    private var currentRunID: String?
    private var run = RunTrackers()
    private var toolRounds = Set<RunStep>()
    private var cacheEpochs = Set<RunStep>()
    private var cacheEpochReasons: [String: UInt64] = [:]
    private var missesByEpochReason: [String: UInt64] = [:]
    private var budgetStages: [String: UInt64] = [:]
    private var outcomes = AttemptOutcomes()
    private var providerMisses = ProviderMissTally()
    private var rootScope = MeasuredScope()
    private var followupScope = MeasuredScope()
    private var stableScope = MeasuredScope()
    private var stableReuse = StableReuseTally()
    private var surface = CacheSurfaceTally()
    private var changes = ChangeCounts()
    private var continuity = ContinuityTally()
    private var limits = AttemptLimits()
    private var turnBoundary = TurnBoundaryTally()
    private var tools = ToolUseTally()
    private var visibleResults = VisibleToolResultTally()

    mutating func absorb(_ record: JSONValue) {
        switch jsonString(record["type"]) ?? "" {
        case "agent-tool-call":
            absorbToolCall(record)
        case "agent-tool-finished":
            absorbToolFinished(record)
        case "agent-model-attempt-finished":
            guard let diagnostics = record["payload"]?["cacheDiagnostics"] else { return }
            absorbAttempt(runID: jsonString(record["runId"]) ?? "unknown", diagnostics)
        default:
            return
        }
    }

    private mutating func absorbToolCall(_ record: JSONValue) {
        guard let call = record["payload"]?["call"], let name = jsonString(call["name"]) else { return }
        let runID = jsonString(record["runId"]) ?? "unknown"
        tools.recordCall(runID: runID, name: name, arguments: call["arguments"].map(canonicalKey) ?? "")
    }

    private mutating func absorbToolFinished(_ record: JSONValue) {
        guard let text = jsonString(record["payload"]?["result"]),
              let result = try? JSONValue(parsing: Data(text.utf8)) else { return }
        tools.recordResult(toolName: jsonString(record["payload"]?["call"]?["name"]), result: result)
    }

    private mutating func absorbAttempt(runID: String, _ diagnostics: JSONValue) {
        runIDs.insert(runID)
        if currentRunID != runID {
            currentRunID = runID
            run = RunTrackers()
        }
        attempts += 1

        let input = jsonCount(diagnostics["inputTokens"]) ?? 0
        let cached = min(jsonCount(diagnostics["cachedInputTokens"]) ?? 0, input)
        let status = jsonString(diagnostics["cacheStatus"]) ?? "unknown"
        let epochReason = jsonString(diagnostics["cacheEpochReason"]) ?? "unknown"

        limits.record(diagnostics)
        if let stage = jsonString(diagnostics["turnBudgetStage"]) {
            budgetStages[stage, default: 0] += 1
        }
        providerMisses.recordDiagnostic(diagnostics)

        let toolRound = jsonCount(diagnostics["toolRound"])
        let isRootAttempt = toolRound == 0
        if isRootAttempt {
            rootModelAttempts += 1
            turnBoundary.record(diagnostics)
        }
        if let toolRound {
            if !toolRounds.insert(RunStep(runID: runID, step: toolRound)).inserted {
                repeatedToolRoundAttempts += 1
            }
        }
        let visibleChars = jsonCount(diagnostics["modelVisibleToolResultChars"]) ?? 0
        visibleResults.record(runID: runID, toolRound: toolRound, visibleChars: visibleChars)

        let stablePrefixChanged = run.stablePrefix.observe(jsonString(diagnostics["stablePrefixHash"]))
        let toolSchemaChanged = run.toolSchema.observe(jsonString(diagnostics["toolSchemaHash"]))
        let cacheSurfaceChanged = run.cacheSurface.observe(jsonString(diagnostics["cacheSurfaceHash"]))
        let breakpointChanged = run.breakpointPlan.observe(jsonString(diagnostics["breakpointPlanHash"]))
        let promptKeyChanged = run.promptCacheKey.observe(jsonString(diagnostics["promptCacheKeyHash"]))
        let contextKeyChanged = run.contextKey.observe(jsonString(diagnostics["contextKey"]))
        let contextWindowChanged = run.contextWindow.observe(jsonString(diagnostics["contextWindowId"]))
        let cacheEpoch = jsonCount(diagnostics["cacheEpoch"])
        let epochChanged = run.cacheEpoch.observe(cacheEpoch)
        if let cacheEpoch {
            cacheEpochs.insert(RunStep(runID: runID, step: cacheEpoch))
        }
        changes.stablePrefix += (stablePrefixChanged ? 1 : 0)
        changes.toolSchema += (toolSchemaChanged ? 1 : 0)
        changes.cacheSurface += (cacheSurfaceChanged ? 1 : 0)
        changes.breakpointPlan += (breakpointChanged ? 1 : 0)
        changes.promptCacheKey += (promptKeyChanged ? 1 : 0)
        changes.contextKey += (contextKeyChanged ? 1 : 0)
        changes.contextWindow += (contextWindowChanged ? 1 : 0)
        changes.cacheEpoch += (epochChanged ? 1 : 0)

        cacheEpochReasons[epochReason, default: 0] += 1
        let historyContinues = jsonBool(diagnostics["historyPrefixContinues"])
        let wireContinues = jsonBool(diagnostics["wireHistoryPrefixContinues"])
        let relevantRewrite = jsonBool(diagnostics["cacheRelevantHistoryRewriteDetected"]) ?? (historyContinues == false)
        continuity.record(historyContinues: historyContinues, wireContinues: wireContinues, relevantRewrite: relevantRewrite)

        let unchanged = !stablePrefixChanged && !toolSchemaChanged && !cacheSurfaceChanged
            && !promptKeyChanged && !contextKeyChanged && !contextWindowChanged && !epochChanged
        let stableSurface = epochReason == "stable" && !relevantRewrite && wireContinues != false && unchanged

        let cacheReuseExpected = (jsonCount(diagnostics["expectedCacheReuses"]) ?? 0) > 0
        if cacheReuseExpected {
            cacheReuseExpectedAttempts += 1
        }
        if stableSurface && status == "miss" {
            providerMisses.recordStableMiss(attribution: jsonString(diagnostics["cacheMissAttribution"]))
        }

        outcomes.record(
            status: status,
            input: input,
            cached: cached,
            cacheWrite: jsonCount(diagnostics["cacheWriteInputTokens"]),
            ordinary: jsonCount(diagnostics["ordinaryInputTokens"]),
            costEquivalent: jsonCount(diagnostics["costEquivalentInputTokens"])
        )
        if status == "miss" {
            missesByEpochReason[epochReason, default: 0] += 1
            if epochReason != "stable" {
                cacheResetMissAttempts += 1
            }
            if cacheReuseExpected {
                cacheReuseExpectedMissAttempts += 1
            }
        }

        if status == "hit" || status == "miss" {
            let hit = status == "hit"
            if isRootAttempt {
                rootScope.record(hit: hit, input: input, cached: cached)
            } else {
                followupScope.record(hit: hit, input: input, cached: cached)
            }
            if stableSurface {
                stableScope.record(hit: hit, input: input, cached: cached)
                if let previousInput = run.previousInputTokens {
                    stableReuse.record(previousInput: previousInput, input: input, cached: cached)
                }
            }
        }

        if let surfaceTokens = jsonCount(diagnostics["estimatedCacheSurfaceTokens"]) {
            surface.record(surfaceTokens)
        }
        run.previousInputTokens = input
    }

    func report() -> JSONValue {
        let hasAttempts = attempts > 0
        let runCount = UInt64(runIDs.count)
        let executedRounds = UInt64(toolRounds.filter { $0.step > 0 }.count)
        let visibleRoundCount = UInt64(visibleResults.measuredRoundCount)
        func gated(_ value: UInt64) -> JSONValue {
            optionalCount(hasAttempts ? value : nil)
        }

        var report = ReportBuilder()
        report.put("telemetryAvailable", .bool(hasAttempts))
        report.put("turns", runCount)
        report.put("attempts", attempts)
        report.put("maximumTurnCumulativeInputTokens", gated(limits.turnCumulativeInputTokens))
        report.put("maximumTurnCostEquivalentInputTokens", gated(limits.turnCostEquivalentInputTokens))
        report.put("maximumTurnCumulativeRequestChars", gated(limits.turnCumulativeRequestChars))
        report.put("maximumTurnRollovers", gated(limits.turnRollovers))
        report.put("maximumSearchLoadedToolCount", gated(limits.searchLoadedToolCount))
        report.put("maximumWindowModelCalls", gated(limits.windowModelCalls))
        report.put("windowLifecycleStageAttemptCounts", countsObject(budgetStages))
        report.put("toolRounds", UInt64(toolRounds.count))
        report.put("executedToolRounds", executedRounds)
        report.put("modelAttemptsPerTurn", rateValue(attempts, runCount))
        report.put("toolRoundsPerTurn", rateValue(executedRounds, runCount))
        report.put("totalToolCalls", tools.totalCalls)
        report.put("toolCallsPerRound", rateValue(tools.totalCalls, executedRounds))
        report.put("toolCallCounts", countsObject(tools.callCounts))
        report.put("exactRepeatedToolCalls", tools.exactRepeats)
        report.put("duplicateToolResults", tools.duplicateResults)
        report.put("duplicateReadResults", tools.duplicateReadResults)
        report.put("duplicateReadBytesAvoided", tools.duplicateReadBytesAvoided)
        report.put("averageNewModelVisibleToolResultCharsPerRound", rateValue(visibleResults.newChars, visibleRoundCount))
        report.put("maximumNewModelVisibleToolResultCharsPerRound", optionalCount(visibleRoundCount > 0 ? visibleResults.maximumNewChars : nil))
        report.put("schemaPromotionCount", changes.toolSchema)
        report.put("wireRewriteCount", continuity.wireRewrites)
        report.put("costEquivalentInputTokensPerTurn", rateValue(outcomes.costEquivalentInputTokens, runCount))
        report.put("rootModelAttempts", rootModelAttempts)
        report.put("turnBoundaryPrunedRequestOnlyMessages", turnBoundary.prunedMessages)
        report.put("turnBoundaryPrunedRequestOnlyChars", turnBoundary.prunedChars)
        report.put("turnsWithPrunedRequestOnlyHistory", turnBoundary.turnsWithPrunedHistory)
        report.put("repeatedToolRoundAttempts", repeatedToolRoundAttempts)
        report.put("measuredAttempts", outcomes.measured.measuredAttempts)
        report.put("unreportedAttempts", outcomes.unreportedAttempts)
        report.put("disabledAttempts", outcomes.disabledAttempts)
        report.put("unknownAttempts", outcomes.unknownAttempts)
        report.put("hitAttempts", outcomes.measured.hitAttempts)
        report.put("missAttempts", outcomes.measured.missAttempts)
        report.put("cacheAttemptHitRate", rateValue(outcomes.measured.hitAttempts, outcomes.measured.measuredAttempts))
        report.put("inputTokens", outcomes.inputTokens)
        report.put("cacheMeasuredInputTokens", outcomes.measured.measuredInputTokens)
        report.put("cacheUnreportedInputTokens", outcomes.unreportedInputTokens)
        report.put("cacheDisabledInputTokens", outcomes.disabledInputTokens)
        report.put("cacheUnknownInputTokens", outcomes.unknownInputTokens)
        report.put("cachedInputTokens", outcomes.measured.cachedInputTokens)
        report.put("cacheWriteInputTokens", outcomes.cacheWriteInputTokens)
        report.put("cacheWriteMeasuredInputTokens", outcomes.cacheWriteMeasuredInputTokens)
        report.put("ordinaryInputTokens", outcomes.ordinaryInputTokens)
        report.put("costEquivalentInputTokens", outcomes.costEquivalentInputTokens)
        report.put("costEquivalentInputRate", rateValue(outcomes.costEquivalentInputTokens, outcomes.inputTokens))
        report.put("providerCacheDiagnosticAttempts", providerMisses.diagnosticAttempts)
        report.put("providerCacheMissAttempts", providerMisses.missAttempts)
        report.put("providerCacheMissedTokens", providerMisses.missedTokens)
        report.put("providerComparisonReusableTokens", providerMisses.reusableTokens)
        report.put("providerCacheMissReasons", countsObject(providerMisses.missReasons))
        report.put("stableProviderReportedMissAttempts", providerMisses.stableReportedMisses)
        report.put("stableProviderUnattributedMissAttempts", providerMisses.stableUnattributedMisses)
        report.put("cacheHitRate", rateValue(outcomes.measured.cachedInputTokens, outcomes.measured.measuredInputTokens))
        report.put("cacheWriteRate", rateValue(outcomes.cacheWriteInputTokens, outcomes.cacheWriteMeasuredInputTokens))
        report.put("ordinaryInputRate", rateValue(outcomes.ordinaryInputTokens, outcomes.measured.measuredInputTokens))
        report.put("cacheMeasurementCoverageRate", rateValue(outcomes.measured.measuredInputTokens, outcomes.inputTokens))
        report.put("cacheWriteMeasurementCoverageRate", rateValue(outcomes.cacheWriteMeasuredInputTokens, outcomes.inputTokens))
        report.put("attemptMeasurementCoverageRate", rateValue(outcomes.measured.measuredAttempts, attempts))
        report.put("rootMeasuredAttempts", rootScope.measuredAttempts)
        report.put("rootHitAttempts", rootScope.hitAttempts)
        report.put("rootMissAttempts", rootScope.missAttempts)
        report.put("rootCacheMeasuredInputTokens", rootScope.measuredInputTokens)
        report.put("rootCachedInputTokens", rootScope.cachedInputTokens)
        report.put("rootCacheHitRate", rateValue(rootScope.cachedInputTokens, rootScope.measuredInputTokens))
        report.put("followupMeasuredAttempts", followupScope.measuredAttempts)
        report.put("followupHitAttempts", followupScope.hitAttempts)
        report.put("followupMissAttempts", followupScope.missAttempts)
        report.put("followupCacheMeasuredInputTokens", followupScope.measuredInputTokens)
        report.put("followupCachedInputTokens", followupScope.cachedInputTokens)
        report.put("followupCacheHitRate", rateValue(followupScope.cachedInputTokens, followupScope.measuredInputTokens))
        report.put("stableSurfaceMeasuredAttempts", stableScope.measuredAttempts)
        report.put("stableSurfaceHitAttempts", stableScope.hitAttempts)
        report.put("stableSurfaceMissAttempts", stableScope.missAttempts)
        report.put("stableSurfaceAttemptHitRate", rateValue(stableScope.hitAttempts, stableScope.measuredAttempts))
        report.put("stablePreviousRequestInputTokens", stableReuse.reusableInputTokens)
        report.put("stablePreviousRequestCachedInputTokens", stableReuse.reusableCachedTokens)
        report.put("stablePreviousRequestReuseRate", rateValue(stableReuse.reusableCachedTokens, stableReuse.reusableInputTokens))
        report.put("stablePreviousRequestCurrentInputTokens", stableReuse.currentInputTokens)
        report.put("stableNovelInputTokens", stableReuse.novelInputTokens)
        report.put("stablePreviousRequestShareCeilingRate", rateValue(stableReuse.reusableInputTokens, stableReuse.currentInputTokens))
        report.put("stableNovelInputRate", rateValue(stableReuse.novelInputTokens, stableReuse.currentInputTokens))
        report.put("stableSurfaceCacheMeasuredInputTokens", stableScope.measuredInputTokens)
        report.put("stableSurfaceCachedInputTokens", stableScope.cachedInputTokens)
        report.put("stableSurfaceCacheHitRate", rateValue(stableScope.cachedInputTokens, stableScope.measuredInputTokens))
        report.put("cacheResetMissAttempts", cacheResetMissAttempts)
        report.put("cacheReuseExpectedAttempts", cacheReuseExpectedAttempts)
        report.put("cacheReuseExpectedMissAttempts", cacheReuseExpectedMissAttempts)
        report.put("averageEstimatedCacheSurfaceTokens", rateValue(surface.tokens, surface.measuredAttempts))
        report.put("minimumEstimatedCacheSurfaceTokens", optionalCount(surface.minimum))
        report.put("maximumEstimatedCacheSurfaceTokens", optionalCount(surface.measuredAttempts > 0 ? surface.maximum : nil))
        report.put("intraTurnStablePrefixChanges", changes.stablePrefix)
        report.put("intraTurnToolSchemaChanges", changes.toolSchema)
        report.put("intraTurnCacheSurfaceChanges", changes.cacheSurface)
        report.put("intraTurnBreakpointPlanChanges", changes.breakpointPlan)
        report.put("intraTurnPromptCacheKeyChanges", changes.promptCacheKey)
        report.put("intraTurnContextKeyChanges", changes.contextKey)
        report.put("intraTurnContextWindowChanges", changes.contextWindow)
        report.put("intraTurnCacheEpochChanges", changes.cacheEpoch)
        report.put("cacheEpochsObserved", UInt64(cacheEpochs.count))
        report.put("cacheEpochReasonCounts", countsObject(cacheEpochReasons))
        report.put("missAttemptsByCacheEpochReason", countsObject(missesByEpochReason))
        report.put("historyPrefixContinuityMeasuredAttempts", continuity.historyMeasured)
        report.put("historyPrefixRewrites", continuity.historyRewrites)
        report.put("wireHistoryPrefixContinuityMeasuredAttempts", continuity.wireMeasured)
        report.put("wireHistoryPrefixRewrites", continuity.wireRewrites)
        report.put("cacheRelevantHistoryRewrites", continuity.relevantRewrites)
        report.put("maximumModelVisibleToolResultChars", gated(limits.modelVisibleToolResultChars))
        report.put("maximumSystemInstructionChars", gated(limits.systemInstructionChars))
        report.put("maximumContextEstimatedTokens", gated(limits.contextEstimatedTokens))
        report.put("cacheHitRateSemantics", .string(cacheHitRateSemantics))
        report.put("cacheAttemptHitRateSemantics", .string("model attempts reporting a nonzero cache read divided by attempts with explicit cache-read telemetry"))
        report.put("stablePreviousRequestReuseSemantics", .string("on stable measured follow-up attempts, cached tokens divided by the immediately preceding request's input tokens, capped by the current request size; this estimates how much of the previously available prompt was reused"))
        report.put("stablePreviousRequestShareCeilingSemantics", .string("on stable measured follow-up attempts with a prior request, immediately preceding request input tokens divided by current request input tokens; this is the maximum current-request cache share attainable from immediate-prefix reuse before provider/cache misses"))
        report.put("stableNovelInputSemantics", .string("on the same stable follow-ups, current request input tokens not present in the immediately preceding request; this novel tail is expected to remain uncached on its first appearance and should not be mislabeled as a cache failure"))
        report.put("rootAttemptSemantics", .string("rootModelAttempts counts toolRound=0; repeatedToolRoundAttempts counts additional model attempts for an already-seen run/toolRound"))
        report.put("stableSurfaceSemantics", .string("stable-surface attempts exclude cache-relevant semantic or wire-history rewrites and changes to stable prefix, tool schema, cache surface, prompt cache key, context key/window, or cache epoch; completed-turn post-base pruning and request-local breakpoint rotation do not disqualify stability"))
        report.put("continuitySemantics", .string("historyPrefixRewrites tracks durable semantic divergence; wireHistoryPrefixRewrites also tracks request-only wire ordering/content; cacheRelevantHistoryRewrites excludes completed-turn divergence after an append-only reusable base prefix"))
        report.put("note", hasAttempts ? .null : .string("No per-attempt cache telemetry exists in this session; run a new turn with the current Yeet build."))
        return report.json
    }
}

// MARK: - Debate events

fileprivate struct DebateCacheTally {
    private var turns = Set<String>()
    private var attempts: UInt64 = 0
    private var unreportedAttempts: UInt64 = 0
    private var unreportedInputTokens: UInt64 = 0
    private var inputTokens: UInt64 = 0
    private var cacheWriteInputTokens: UInt64 = 0
    private var costEquivalentInputTokens: UInt64 = 0
    private var overall = MeasuredScope()
    private var rootScope = MeasuredScope()
    private var followupScope = MeasuredScope()

    mutating func absorb(_ event: JSONValue) {
        guard jsonString(event["type"]) == "debate-research",
              jsonString(event["payload"]?["event"]) == "response",
              let usage = event["payload"]?["detail"]?["response"]?["usage"] else { return }

        attempts += 1
        let input = jsonCount(usage["inputTokens"]) ?? 0
        inputTokens = inputTokens.saturatingAdd(input)
        cacheWriteInputTokens = cacheWriteInputTokens.saturatingAdd(min(jsonCount(usage["cacheWriteInputTokens"]) ?? 0, input))
        costEquivalentInputTokens = costEquivalentInputTokens.saturatingAdd(jsonCount(usage["costEquivalentInputTokens"]) ?? input)

        let runID = jsonString(event["runId"]) ?? "unknown"
        let stage = jsonUnsigned(event["payload"]?["stage"]) ?? 0
        let pro = jsonBool(event["payload"]?["pro"]) ?? false
        turns.insert("\(runID):\(stage):\(pro)")
        let isRootRound = jsonUnsigned(event["payload"]?["detail"]?["round"]) == 0

        guard let measured = jsonCount(usage["cacheMeasuredInputTokens"]) else {
            unreportedAttempts += 1
            unreportedInputTokens = unreportedInputTokens.saturatingAdd(input)
            return
        }
        let cached = min(jsonCount(usage["cachedInputTokens"]) ?? 0, measured)
        let hit = cached > 0
        overall.record(hit: hit, input: measured, cached: cached)
        if isRootRound {
            rootScope.record(hit: hit, input: measured, cached: cached)
        } else {
            followupScope.record(hit: hit, input: measured, cached: cached)
        }
    }

    func report() -> JSONValue {
        var report = ReportBuilder()
        report.put("turns", UInt64(turns.count))
        report.put("attempts", attempts)
        report.put("measuredAttempts", overall.measuredAttempts)
        report.put("unreportedAttempts", unreportedAttempts)
        report.put("hitAttempts", overall.hitAttempts)
        report.put("missAttempts", overall.missAttempts)
        report.put("cacheAttemptHitRate", rateValue(overall.hitAttempts, overall.measuredAttempts))
        report.put("inputTokens", inputTokens)
        report.put("cacheMeasuredInputTokens", overall.measuredInputTokens)
        report.put("cacheUnreportedInputTokens", unreportedInputTokens)
        report.put("cachedInputTokens", overall.cachedInputTokens)
        report.put("cacheWriteInputTokens", cacheWriteInputTokens)
        report.put("costEquivalentInputTokens", costEquivalentInputTokens)
        report.put("cacheHitRate", rateValue(overall.cachedInputTokens, overall.measuredInputTokens))
        report.put("costEquivalentInputRate", rateValue(costEquivalentInputTokens, inputTokens))
        report.put("cacheMeasurementCoverageRate", rateValue(overall.measuredInputTokens, inputTokens))
        report.put("attemptMeasurementCoverageRate", rateValue(overall.measuredAttempts, attempts))
        report.put("rootMeasuredAttempts", rootScope.measuredAttempts)
        report.put("rootHitAttempts", rootScope.hitAttempts)
        report.put("rootMissAttempts", rootScope.missAttempts)
        report.put("rootCacheMeasuredInputTokens", rootScope.measuredInputTokens)
        report.put("rootCachedInputTokens", rootScope.cachedInputTokens)
        report.put("rootCacheHitRate", rateValue(rootScope.cachedInputTokens, rootScope.measuredInputTokens))
        report.put("followupMeasuredAttempts", followupScope.measuredAttempts)
        report.put("followupHitAttempts", followupScope.hitAttempts)
        report.put("followupMissAttempts", followupScope.missAttempts)
        report.put("followupCacheMeasuredInputTokens", followupScope.measuredInputTokens)
        report.put("followupCachedInputTokens", followupScope.cachedInputTokens)
        report.put("followupCacheHitRate", rateValue(followupScope.cachedInputTokens, followupScope.measuredInputTokens))
        report.put("telemetryAvailable", .bool(attempts > 0))
        report.put("telemetrySource", .string("debates/events.jsonl"))
        report.put("cacheHitRateSemantics", .string(cacheHitRateSemantics))
        report.put("cacheAttemptHitRateSemantics", .string("debate model responses reporting a nonzero cache read divided by responses with explicit cache-read telemetry"))
        report.put("note", attempts > 0 ? .string("Debate cache usage is available; detailed agent cache-surface/continuity diagnostics are not emitted by debate research yet.") : .null)
        return report.json
    }
}

// MARK: - Shared accumulators

fileprivate let cacheHitRateSemantics = "cached input tokens divided by measured input tokens; this is a token-cost reuse share, not the fraction of model attempts that hit the cache"

/// Cache-measured responses. `hit` means a nonzero cache read.
fileprivate struct MeasuredScope {
    var measuredAttempts: UInt64 = 0
    var hitAttempts: UInt64 = 0
    var missAttempts: UInt64 = 0
    var measuredInputTokens: UInt64 = 0
    var cachedInputTokens: UInt64 = 0

    mutating func record(hit: Bool, input: UInt64, cached: UInt64) {
        measuredAttempts += 1
        if hit {
            hitAttempts += 1
        } else {
            missAttempts += 1
        }
        measuredInputTokens = measuredInputTokens.saturatingAdd(input)
        cachedInputTokens = cachedInputTokens.saturatingAdd(cached)
    }
}

fileprivate struct AttemptOutcomes {
    var measured = MeasuredScope()
    var unreportedAttempts: UInt64 = 0
    var disabledAttempts: UInt64 = 0
    var unknownAttempts: UInt64 = 0
    var inputTokens: UInt64 = 0
    var disabledInputTokens: UInt64 = 0
    var unknownInputTokens: UInt64 = 0
    var unreportedInputTokens: UInt64 = 0
    var cacheWriteInputTokens: UInt64 = 0
    var cacheWriteMeasuredInputTokens: UInt64 = 0
    var ordinaryInputTokens: UInt64 = 0
    var costEquivalentInputTokens: UInt64 = 0

    mutating func record(status: String, input: UInt64, cached: UInt64, cacheWrite: UInt64?, ordinary: UInt64?, costEquivalent: UInt64?) {
        inputTokens = inputTokens.saturatingAdd(input)
        switch status {
        case "hit", "miss":
            measured.record(hit: status == "hit", input: input, cached: cached)
        case "unreported":
            unreportedAttempts += 1
            unreportedInputTokens = unreportedInputTokens.saturatingAdd(input)
        case "disabled":
            disabledAttempts += 1
            disabledInputTokens = disabledInputTokens.saturatingAdd(input)
        default:
            unknownAttempts += 1
            unknownInputTokens = unknownInputTokens.saturatingAdd(input)
        }
        if let cacheWrite {
            cacheWriteInputTokens = cacheWriteInputTokens.saturatingAdd(min(cacheWrite, input))
            cacheWriteMeasuredInputTokens = cacheWriteMeasuredInputTokens.saturatingAdd(input)
        }
        ordinaryInputTokens = ordinaryInputTokens.saturatingAdd(ordinary ?? 0)
        costEquivalentInputTokens = costEquivalentInputTokens.saturatingAdd(costEquivalent ?? 0)
    }
}

fileprivate struct ProviderMissTally {
    var diagnosticAttempts: UInt64 = 0
    var missAttempts: UInt64 = 0
    var missedTokens: UInt64 = 0
    var reusableTokens: UInt64 = 0
    var missReasons: [String: UInt64] = [:]
    var stableReportedMisses: UInt64 = 0
    var stableUnattributedMisses: UInt64 = 0

    mutating func recordDiagnostic(_ diagnostics: JSONValue) {
        let diagnosticType = jsonString(diagnostics["providerCacheDiagnosticType"])
        if diagnosticType != nil {
            diagnosticAttempts += 1
        }
        guard diagnosticType == "cache_miss" else { return }
        missAttempts += 1
        missedTokens = missedTokens.saturatingAdd(jsonCount(diagnostics["providerCacheMissedTokens"]) ?? 0)
        reusableTokens = reusableTokens.saturatingAdd(jsonCount(diagnostics["providerComparisonReusableTokens"]) ?? 0)
        if let reason = jsonString(diagnostics["providerCacheMissReason"]) {
            missReasons[reason, default: 0] += 1
        }
    }

    /// Splits stable-surface misses by how the provider attributed them.
    mutating func recordStableMiss(attribution: String?) {
        if attribution == "provider-reported" {
            stableReportedMisses += 1
        } else if attribution == nil || attribution == "stable-provider-miss-unattributed" {
            stableUnattributedMisses += 1
        }
    }
}

fileprivate struct StableReuseTally {
    /// Immediately preceding request input, capped by the current request size.
    var reusableInputTokens: UInt64 = 0
    var reusableCachedTokens: UInt64 = 0
    var currentInputTokens: UInt64 = 0
    var novelInputTokens: UInt64 = 0

    mutating func record(previousInput: UInt64, input: UInt64, cached: UInt64) {
        let reusable = min(previousInput, input)
        currentInputTokens = currentInputTokens.saturatingAdd(input)
        novelInputTokens = novelInputTokens.saturatingAdd(input.saturatingSub(reusable))
        reusableInputTokens = reusableInputTokens.saturatingAdd(reusable)
        reusableCachedTokens = reusableCachedTokens.saturatingAdd(min(cached, reusable))
    }
}

fileprivate struct CacheSurfaceTally {
    var tokens: UInt64 = 0
    var measuredAttempts: UInt64 = 0
    var minimum: UInt64?
    var maximum: UInt64 = 0

    mutating func record(_ surfaceTokens: UInt64) {
        tokens = tokens.saturatingAdd(surfaceTokens)
        measuredAttempts += 1
        minimum = min(minimum ?? surfaceTokens, surfaceTokens)
        maximum = max(maximum, surfaceTokens)
    }
}

fileprivate struct ChangeCounts {
    var stablePrefix: UInt64 = 0
    var toolSchema: UInt64 = 0
    var cacheSurface: UInt64 = 0
    var breakpointPlan: UInt64 = 0
    var promptCacheKey: UInt64 = 0
    var contextKey: UInt64 = 0
    var contextWindow: UInt64 = 0
    var cacheEpoch: UInt64 = 0
}

fileprivate struct ContinuityTally {
    var historyMeasured: UInt64 = 0
    var historyRewrites: UInt64 = 0
    var wireMeasured: UInt64 = 0
    var wireRewrites: UInt64 = 0
    var relevantRewrites: UInt64 = 0

    mutating func record(historyContinues: Bool?, wireContinues: Bool?, relevantRewrite: Bool) {
        if let historyContinues {
            historyMeasured += 1
            if !historyContinues {
                historyRewrites += 1
            }
        }
        if let wireContinues {
            wireMeasured += 1
            if !wireContinues {
                wireRewrites += 1
            }
        }
        if relevantRewrite {
            relevantRewrites += 1
        }
    }
}

fileprivate struct AttemptLimits {
    var turnCumulativeInputTokens: UInt64 = 0
    var turnCostEquivalentInputTokens: UInt64 = 0
    var turnCumulativeRequestChars: UInt64 = 0
    var turnRollovers: UInt64 = 0
    var searchLoadedToolCount: UInt64 = 0
    var windowModelCalls: UInt64 = 0
    var modelVisibleToolResultChars: UInt64 = 0
    var systemInstructionChars: UInt64 = 0
    var contextEstimatedTokens: UInt64 = 0

    mutating func record(_ diagnostics: JSONValue) {
        turnCumulativeInputTokens = max(turnCumulativeInputTokens, jsonCount(diagnostics["turnCumulativeInputTokens"]) ?? 0)
        turnCostEquivalentInputTokens = max(turnCostEquivalentInputTokens, jsonCount(diagnostics["turnCostEquivalentInputTokens"]) ?? 0)
        turnCumulativeRequestChars = max(turnCumulativeRequestChars, jsonCount(diagnostics["turnCumulativeRequestChars"]) ?? 0)
        turnRollovers = max(turnRollovers, jsonCount(diagnostics["turnRolloverCount"]) ?? 0)
        searchLoadedToolCount = max(searchLoadedToolCount, jsonCount(diagnostics["searchLoadedToolCount"]) ?? 0)
        windowModelCalls = max(windowModelCalls, jsonCount(diagnostics["windowModelCalls"]) ?? 0)
        modelVisibleToolResultChars = max(modelVisibleToolResultChars, jsonCount(diagnostics["modelVisibleToolResultChars"]) ?? 0)
        systemInstructionChars = max(systemInstructionChars, jsonCount(diagnostics["systemInstructionChars"]) ?? 0)
        contextEstimatedTokens = max(contextEstimatedTokens, jsonCount(diagnostics["contextEstimatedTokens"]) ?? 0)
    }
}

fileprivate struct TurnBoundaryTally {
    var prunedMessages: UInt64 = 0
    var prunedChars: UInt64 = 0
    var turnsWithPrunedHistory: UInt64 = 0

    mutating func record(_ diagnostics: JSONValue) {
        let messages = jsonCount(diagnostics["turnStartPrunedRequestOnlyMessages"]) ?? 0
        prunedMessages = prunedMessages.saturatingAdd(messages)
        prunedChars = prunedChars.saturatingAdd(jsonCount(diagnostics["turnStartPrunedRequestOnlyChars"]) ?? 0)
        if messages > 0 {
            turnsWithPrunedHistory += 1
        }
    }
}

fileprivate struct ToolUseTally {
    private(set) var totalCalls: UInt64 = 0
    private(set) var exactRepeats: UInt64 = 0
    private(set) var duplicateResults: UInt64 = 0
    private(set) var duplicateReadResults: UInt64 = 0
    private(set) var duplicateReadBytesAvoided: UInt64 = 0
    private(set) var callCounts: [String: UInt64] = [:]
    private var seenCalls = Set<ToolCallIdentity>()

    mutating func recordCall(runID: String, name: String, arguments: String) {
        totalCalls += 1
        callCounts[name, default: 0] += 1
        if !seenCalls.insert(ToolCallIdentity(runID: runID, name: name, arguments: arguments)).inserted {
            exactRepeats += 1
        }
    }

    mutating func recordResult(toolName: String?, result: JSONValue) {
        let efficiency = toolResultEfficiency(result)
        duplicateResults = duplicateResults.saturatingAdd(efficiency.duplicates)
        duplicateReadBytesAvoided = duplicateReadBytesAvoided.saturatingAdd(efficiency.avoidedBytes)
        if toolName == "read_file" || toolName == "read_files" {
            duplicateReadResults = duplicateReadResults.saturatingAdd(efficiency.duplicates)
        }
    }
}

fileprivate struct VisibleToolResultTally {
    private var previousChars: [String: UInt64] = [:]
    private var measuredRounds = Set<RunStep>()
    private(set) var newChars: UInt64 = 0
    private(set) var maximumNewChars: UInt64 = 0

    var measuredRoundCount: Int { measuredRounds.count }

    /// Counts how many model-visible tool-result characters each executed round added to its run.
    mutating func record(runID: String, toolRound: UInt64?, visibleChars: UInt64) {
        if let toolRound, toolRound > 0, measuredRounds.insert(RunStep(runID: runID, step: toolRound)).inserted {
            let added = visibleChars.saturatingSub(previousChars[runID] ?? 0)
            newChars = newChars.saturatingAdd(added)
            maximumNewChars = max(maximumNewChars, added)
        }
        previousChars[runID] = visibleChars
    }
}

/// Per-run change trackers. They reset whenever the run changes.
fileprivate struct RunTrackers {
    var stablePrefix = ChangeTracker<String>()
    var toolSchema = ChangeTracker<String>()
    var cacheSurface = ChangeTracker<String>()
    var breakpointPlan = ChangeTracker<String>()
    var promptCacheKey = ChangeTracker<String>()
    var contextKey = ChangeTracker<String>()
    var contextWindow = ChangeTracker<String>()
    var cacheEpoch = ChangeTracker<UInt64>()
    /// The previous attempt's input tokens in this run, used for stable-prefix reuse.
    var previousInputTokens: UInt64?
}

/// Reports whether a value changed. A change needs a previous value, and only a non-nil observation advances it.
fileprivate struct ChangeTracker<Value: Equatable> {
    private var previous: Value?

    mutating func observe(_ current: Value?) -> Bool {
        guard let current else { return false }
        let changed = previous.map { $0 != current } ?? false
        previous = current
        return changed
    }
}

fileprivate struct RunStep: Hashable {
    let runID: String
    let step: UInt64
}

fileprivate struct ToolCallIdentity: Hashable {
    let runID: String
    let name: String
    let arguments: String
}

// MARK: - Debate-free JSON helpers

fileprivate struct ReportBuilder {
    private var members: [JSONMember] = []

    mutating func put(_ key: String, _ value: JSONValue) {
        members.append(JSONMember(key, value))
    }

    mutating func put(_ key: String, _ count: UInt64) {
        put(key, .unsignedInteger(count))
    }

    var json: JSONValue {
        .object(members)
    }
}

/// Mirrors the Rust `rate` closure: `null` when the denominator is zero.
fileprivate func rateValue(_ numerator: UInt64, _ denominator: UInt64) -> JSONValue {
    denominator > 0 ? .double(Double(numerator) / Double(denominator)) : .null
}

fileprivate func optionalCount(_ value: UInt64?) -> JSONValue {
    if let value {
        return .unsignedInteger(value)
    }
    return .null
}

fileprivate func countsObject(_ counts: [String: UInt64]) -> JSONValue {
    let members = counts
        .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
        .map { JSONMember($0.key, .unsignedInteger($0.value)) }
    return .object(members)
}

/// Stands in for serde_json's compact string of a tool-call argument. `prettyData` is injective over the parsed tree
/// (object keys keep insertion order), so equal keys mean equal arguments.
fileprivate func canonicalKey(_ value: JSONValue) -> String {
    String(decoding: value.prettyData(), as: UTF8.self)
}

/// `tool_result_efficiency`: arrays recurse, objects count only their own `duplicate` and `duplicateReadBytesAvoided`.
fileprivate func toolResultEfficiency(_ value: JSONValue) -> (duplicates: UInt64, avoidedBytes: UInt64) {
    switch value {
    case .array(let items):
        var total: (duplicates: UInt64, avoidedBytes: UInt64) = (0, 0)
        for item in items {
            let current = toolResultEfficiency(item)
            total.duplicates = total.duplicates.saturatingAdd(current.duplicates)
            total.avoidedBytes = total.avoidedBytes.saturatingAdd(current.avoidedBytes)
        }
        return total
    case .object:
        let duplicate = jsonBool(value["duplicate"]) == true
        return (duplicate ? 1 : 0, jsonCount(value["duplicateReadBytesAvoided"]) ?? 0)
    default:
        return (0, 0)
    }
}

/// Parses each line on its own. The split happens on the `\n` byte because Swift treats `\r\n` as one `Character`.
fileprivate func jsonLines(_ content: String) -> [JSONValue] {
    content.utf8.split(separator: UInt8(ascii: "\n")).compactMap { line in
        var bytes = line
        if bytes.last == UInt8(ascii: "\r") {
            bytes = bytes.dropLast()
        }
        return try? JSONValue(parsing: Data(bytes))
    }
}

fileprivate func jsonString(_ value: JSONValue?) -> String? {
    guard case .string(let text)? = value else { return nil }
    return text
}

fileprivate func jsonBool(_ value: JSONValue?) -> Bool? {
    guard case .bool(let flag)? = value else { return nil }
    return flag
}

/// serde_json's `Value::as_u64`: non-negative integers only.
fileprivate func jsonUnsigned(_ value: JSONValue?) -> UInt64? {
    switch value {
    case .unsignedInteger(let number)?:
        return number
    case .integer(let number)?:
        return number >= 0 ? UInt64(number) : nil
    default:
        return nil
    }
}

/// The Rust `u64_value` helper: a non-negative integer, or a string that parses as one.
fileprivate func jsonCount(_ value: JSONValue?) -> UInt64? {
    if let number = jsonUnsigned(value) {
        return number
    }
    guard let text = jsonString(value) else { return nil }
    return parseRustUnsigned(text)
}

/// Rust's `u64::from_str`: an optional `+` followed by ASCII digits, rejected on overflow.
fileprivate func parseRustUnsigned(_ text: String) -> UInt64? {
    let digits = text.hasPrefix("+") ? text.dropFirst() : text[...]
    guard !digits.isEmpty, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
    return UInt64(digits)
}

fileprivate extension UInt64 {
    /// Rust's `saturating_add`, which the report uses for token totals.
    func saturatingAdd(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }

    /// Rust's `saturating_sub`.
    func saturatingSub(_ other: UInt64) -> UInt64 {
        self > other ? self - other : 0
    }
}
