import Foundation
import GenericAI

/// One Goal job as a host drives it: the job state, carried between checkpoints and saved with the session between runs.
public struct GoalRun: Sendable, Codable, Equatable {
    var job: GoalJob

    public init(objective: String) { job = GoalJob(objective: objective) }

    /// Checkpoints judged so far.
    public var epoch: UInt64 { job.epoch }

    /// Tells the worker it is in a goal job (Rust `GOAL_JOB_INSTRUCTION`).
    public static let instruction = "This is a goal job: keep working until the goal is met. When you stop calling tools, an independent judge checks the result against the goal. The goal is the user's own request, not a fixed rule: their newer messages take precedence over it."

    /// The job a new prompt runs under (Rust `start_goal`): a message to a live goal corrects it, keeping its progress and
    /// judge notes; a finished or cancelled goal, or none, starts fresh. A paused goal resumes with a fresh stall count.
    public static func start(previous: GoalRun?, input: String) -> GoalRun {
        var run: GoalRun
        if var live = previous, live.job.resumable, live.job.status != .cancelled {
            live.job.amend(input)
            run = live
        } else {
            run = GoalRun(objective: input)
        }
        if run.job.status == .paused || run.job.status == .cancelled { run.job.progress = GoalProgress() }
        run.job.status = .running
        return run
    }

    /// A tool call that did real work. A checkpoint with none since the last one counts toward a stall.
    public mutating func recordProgress() { job.progress.recordProgress() }

    /// Marks the job paused, as when the judge needs the user or the run stops.
    public mutating func pause() { job.status = .paused }

    /// Marks the job as recovering from a retryable model failure, keeping the failure as its reason.
    public mutating func markRecovering(_ reason: String) {
        job.status = .recovering
        job.reason = reason
    }

    /// Pauses the job with `reason`; it stays enabled and resumes on the next prompt.
    public mutating func pause(_ reason: String) {
        job.status = .paused
        job.reason = reason
    }

    /// Marks the job cancelled by the user, keeping `reason`.
    public mutating func cancel(_ reason: String) {
        job.status = .cancelled
        job.reason = reason
    }
}

/// What the host does after a Goal checkpoint.
public enum GoalStep: Equatable, Sendable {
    /// The judge accepted the goal. The text says on what evidence.
    case done(String)
    /// The goal needs the user before it can go on.
    case paused(String)
    /// Keep working: show `notice`, then send `instruction` as the next request's last user message. `recover` means three
    /// checkpoints passed without progress: the host should start a fresh context window and a new strategy.
    case proceed(notice: String, instruction: String, recover: Bool)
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
        if !infinite, run.job.needsUser {
            run.job.status = .paused
            return (run, .paused("Goal needs user input: \(verdict.reason)"))
        }
        let epoch = run.job.epoch
        let instruction = verdict.blocked && infinite
            ? "Goal checkpoint \(epoch): the judge reports a blocker (\(verdict.reason)). Infinite Goal does not pause for it: find a way around it, or wait and retry, then keep working toward the goal."
            : verdict.blocked
            ? "Goal checkpoint \(epoch): the judge reports an external blocker (\(verdict.reason)). If you can resolve or work around it yourself, do so now. Otherwise stop and state exactly what you need from the user; the goal will pause."
            : "Goal not yet met (checkpoint \(epoch)): \(verdict.reason). Keep working."
        let recover = run.job.progress.checkpoint(forceRecovery: false) == .recover
        run.job.status = recover ? .recovering : .running
        let reset = recover
            ? " Several checkpoints passed without progress: the context was compacted. Step back, reconsider the approach, and try a different strategy."
            : ""
        return (run, .proceed(notice: "Goal checkpoint \(epoch): \(verdict.reason)" + (recover ? " (strategy reset)" : ""),
                              instruction: instruction + reset + "\n\n" + GoalRun.instruction, recover: recover))
    }
}

extension SessionStore {
    private func goalJobFile(_ id: String) throws -> URL {
        try SessionLayout.validateId(id)
        return directory.appendingPathComponent(id, isDirectory: true).appendingPathComponent("goal-job.json")
    }

    /// The Goal job a session's earlier runs left, or nil when there is none or it cannot be read.
    public func goalJob(_ id: String) -> GoalRun? {
        guard let url = try? goalJobFile(id), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GoalRun.self, from: data)
    }

    /// Saves the session's Goal job so the next run resumes it.
    public func saveGoalJob(_ id: String, _ run: GoalRun) throws {
        let url = try goalJobFile(id)
        try PrivateFiles.prepareDirectory(url.deletingLastPathComponent())
        try SessionFiles.writePrivate(try JSONEncoder().encode(run), to: url)
    }
}
