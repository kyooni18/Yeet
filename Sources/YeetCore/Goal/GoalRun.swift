import Foundation
import GenericAI

/// One Goal job as a host drives it: the job state, carried between checkpoints of a run.
public struct GoalRun: Sendable {
    var job: GoalJob

    public init(objective: String) { job = GoalJob(objective: objective) }

    /// Checkpoints judged so far.
    public var epoch: UInt64 { job.epoch }
}

/// What the host does after a Goal checkpoint.
public enum GoalStep: Equatable, Sendable {
    /// The judge accepted the goal. The text says on what evidence.
    case done(String)
    /// The goal needs the user before it can go on.
    case paused(String)
    /// Keep working: show `notice`, then send `instruction` as the next request's last user message.
    case proceed(notice: String, instruction: String)
}

extension Harness {
    /// Judges a Goal checkpoint against the tool observations in `history`, as Rust `judge_goal` does, and decides the
    /// next step. An invalid judge reply is asked to repair its format up to twice; after that it counts as a failure.
    /// An `infinite` goal never pauses for a blocker: it is told to find a way around it and keep working.
    public func goalCheckpoint(_ run: GoalRun, history: [Message], model: String, infinite: Bool = false) async throws -> (GoalRun, GoalStep) {
        var run = run
        let (provider, name) = try resolve(model)
        let evidence = "CURRENT TOOL OBSERVATIONS (tool messages only; no assistant claims):\n" + GoalJudge.renderEvidence(history)
        let base: [Message] = [.system(GoalJudge.systemInstruction), .user("GOAL:\n\(run.job.brief)\n\nWORKER EVIDENCE:\n\(evidence)")]
        var verdict = GoalJudge.verdict(from: "")
        var previous: String?
        for attempt in 0...2 {
            try Task.checkCancellation()
            var messages = base
            if attempt > 0 {
                if let previous, !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { messages.append(.assistant(previous)) }
                messages.append(.user("Judge protocol repair: the previous response was not valid JSON. Return exactly one JSON object matching the required verdict/evidence/remaining schema. No markdown, prose, or code fences."))
            }
            let response = try await provider.complete(ChatRequest(model: name, messages: messages, maxTokens: 2_048, temperature: 0))
            record(response.usage, model)
            verdict = GoalJudge.verdict(from: response.text)
            if verdict.reason != "strict goal judge returned invalid JSON" { break }
            previous = response.text
        }
        run.job.checkpoint(verdict)
        if verdict.passed { return (run, .done("Goal met: \(verdict.reason)")) }
        if !infinite, run.job.needsUser { return (run, .paused("Goal needs user input: \(verdict.reason)")) }
        let epoch = run.job.epoch
        let instruction = verdict.blocked && infinite
            ? "Goal checkpoint \(epoch): the judge reports a blocker (\(verdict.reason)). Infinite Goal does not pause for it: find a way around it, or wait and retry, then keep working toward the goal."
            : verdict.blocked
            ? "Goal checkpoint \(epoch): the judge reports an external blocker (\(verdict.reason)). If you can resolve or work around it yourself, do so now. Otherwise stop and state exactly what you need from the user; the goal will pause."
            : "Goal not yet met (checkpoint \(epoch)): \(verdict.reason). Keep working."
        return (run, .proceed(notice: "Goal checkpoint \(epoch): \(verdict.reason)", instruction: instruction))
    }
}
