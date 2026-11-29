import Testing
@testable import YeetCore

@Suite struct CacheTelemetryTests {
    /// Agent log: a root miss, then a stable follow-up hit that reuses the previous request, a repeated read with its
    /// duplicate result, and a malformed line that must be skipped. An empty log reports unavailable telemetry with the
    /// full 122-key layout.
    @Test func agentSummaryMeasuresReuseAndSkipsMalformedLines() {
        let log = #"""
        {"type":"agent-tool-call","runId":"r1","payload":{"call":{"name":"read_file","arguments":{"path":"a.txt"}}}}
        {"type":"agent-tool-call","runId":"r1","payload":{"call":{"name":"read_file","arguments":{"path":"a.txt"}}}}
        {"type":"agent-tool-finished","runId":"r1","payload":{"call":{"name":"read_file"},"result":"{\"duplicate\":true,\"duplicateReadBytesAvoided\":\"40\"}"}}
        { not json
        {"type":"agent-model-attempt-finished","runId":"r1","payload":{"cacheDiagnostics":{"inputTokens":1000,"cachedInputTokens":0,"cacheStatus":"miss","toolRound":0,"cacheEpochReason":"stable"}}}
        {"type":"agent-model-attempt-finished","runId":"r1","payload":{"cacheDiagnostics":{"inputTokens":1200,"cachedInputTokens":1000,"cacheStatus":"hit","toolRound":1,"cacheEpochReason":"stable"}}}
        """#
        let report = CacheTelemetry.summarizeAgentEvents(log)
        #expect(report["attempts"] == .unsignedInteger(2) && report["turns"] == .unsignedInteger(1))
        #expect(report["cacheAttemptHitRate"] == .double(0.5))
        #expect(report["stablePreviousRequestReuseRate"] == .double(1))
        #expect(report["exactRepeatedToolCalls"] == .unsignedInteger(1))
        #expect(report["duplicateReadBytesAvoided"] == .unsignedInteger(40))
        #expect(report["note"] == .some(.null))

        let empty = CacheTelemetry.summarizeAgentEvents("")
        #expect(empty["telemetryAvailable"] == .bool(false) && empty["cacheHitRate"] == .some(.null))
        guard case .object(let members) = empty else {
            Issue.record("agent summary is not a JSON object")
            return
        }
        #expect(members.count == 122)
    }

    /// Debate log: a root measured response, an unreported response that still counts toward input and cost, and a
    /// non-response event that must be ignored.
    @Test func debateSummaryCountsOnlyResponseUsage() {
        let log = #"""
        {"type":"debate-research","runId":"d1","payload":{"event":"response","stage":0,"pro":false,"detail":{"round":0,"response":{"usage":{"inputTokens":100,"cacheMeasuredInputTokens":100,"cachedInputTokens":60}}}}}
        {"type":"debate-research","runId":"d1","payload":{"event":"response","stage":0,"pro":false,"detail":{"round":1,"response":{"usage":{"inputTokens":50}}}}}
        {"type":"debate-research","runId":"d1","payload":{"event":"request"}}
        """#
        let report = CacheTelemetry.summarizeDebateEvents(log)
        #expect(report["attempts"] == .unsignedInteger(2) && report["measuredAttempts"] == .unsignedInteger(1))
        #expect(report["unreportedAttempts"] == .unsignedInteger(1) && report["hitAttempts"] == .unsignedInteger(1))
        #expect(report["turns"] == .unsignedInteger(1))
        #expect(report["cacheHitRate"] == .double(0.6))
        #expect(report["costEquivalentInputTokens"] == .unsignedInteger(150))
    }
}
