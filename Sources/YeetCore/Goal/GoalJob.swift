import Foundation

/// Where a Goal job stands. Raw values are the stored snake_case names.
enum GoalStatus: String, Codable, Equatable, Sendable {
    case running
    case recovering
    case paused
    case succeeded
    case cancelled
}

/// What a checkpoint asks the driver to do next.
enum GoalCheckpointAction: Equatable, Sendable {
    case proceed
    case recover
}

/// Execution progress is monotonic: pruning or rolling over messages cannot erase it, so a stalled job is told apart
/// from one that is working.
struct GoalProgress: Codable, Equatable, Sendable {
    var generation: UInt64 = 0
    var checkpointGeneration: UInt64 = 0
    var idleCheckpoints: UInt64 = 0
    var recoveries: UInt64 = 0

    private enum CodingKeys: String, CodingKey {
        case generation
        case checkpointGeneration = "checkpoint_generation"
        case idleCheckpoints = "idle_checkpoints"
        case recoveries
    }

    mutating func recordProgress() {
        saturatingIncrement(&generation)
    }

    /// Long-running Goal work is persistent. A stall asks for a strategy reset and a fresh context window. It never
    /// exhausts a recovery budget or pauses the job.
    mutating func checkpoint(forceRecovery: Bool) -> GoalCheckpointAction {
        if generation > checkpointGeneration {
            idleCheckpoints = 0
            recoveries = 0
        } else {
            saturatingIncrement(&idleCheckpoints)
        }
        checkpointGeneration = generation

        if !forceRecovery && idleCheckpoints < 3 {
            return .proceed
        }
        saturatingIncrement(&recoveries)
        idleCheckpoints = 0
        return .recover
    }
}

/// One executed tool call that the judge may cite. The excerpt is bounded; the full result stays in the history.
struct GoalObservation: Codable, Equatable, Sendable {
    var windowId: String
    var item: Int
    var toolCallId: String
    var toolName: String
    var succeeded: Bool
    var workspaceMutated: Bool = false
    var validationCall: Bool = false
    var excerpt: String

    private enum CodingKeys: String, CodingKey {
        case windowId = "window_id"
        case item
        case toolCallId = "tool_call_id"
        case toolName = "tool_name"
        case succeeded
        case workspaceMutated = "workspace_mutated"
        case validationCall = "validation_call"
        case excerpt
    }
}

extension GoalObservation {
    /// The two flags default to `false` when absent, as the Rust record does. An extension keeps the memberwise init.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        windowId = try container.decode(String.self, forKey: .windowId)
        item = try container.decode(Int.self, forKey: .item)
        toolCallId = try container.decode(String.self, forKey: .toolCallId)
        toolName = try container.decode(String.self, forKey: .toolName)
        succeeded = try container.decode(Bool.self, forKey: .succeeded)
        workspaceMutated = try container.decodeIfPresent(Bool.self, forKey: .workspaceMutated) ?? false
        validationCall = try container.decodeIfPresent(Bool.self, forKey: .validationCall) ?? false
        excerpt = try container.decode(String.self, forKey: .excerpt)
    }
}

/// The durable state of a Goal: the objective, what the judge last said, and the observations behind it.
struct GoalJob: Codable, Equatable, Sendable {
    var objective: String
    var status: GoalStatus
    var progress: GoalProgress
    var epoch: UInt64
    /// Judge assessments are navigation hints, never independent proof.
    var remaining: [String]
    var assessedEvidence: [String]
    var observations: [GoalObservation]
    var nextAction: String?
    var reason: String?
    /// User messages sent while the goal runs. They refine or replace parts of the objective, so the newest wins.
    var amendments: [String]
    /// Consecutive judge checkpoints that reported an external blocker.
    var blockedCheckpoints: UInt64

    private enum CodingKeys: String, CodingKey {
        case objective
        case status
        case progress
        case epoch
        case remaining
        case assessedEvidence = "assessed_evidence"
        case observations
        case nextAction = "next_action"
        case reason
        case amendments
        case blockedCheckpoints = "blocked_checkpoints"
    }

    init(objective: String) {
        self.objective = objective
        status = .running
        progress = GoalProgress()
        epoch = 0
        remaining = [objective]
        assessedEvidence = []
        observations = []
        nextAction = nil
        reason = nil
        amendments = []
        blockedCheckpoints = 0
    }

    /// The goal as the user states it now: the original request, then later corrections, which take precedence.
    var brief: String {
        guard !amendments.isEmpty else { return objective }
        var text = objective
            + "\n\nLater user messages (newest last; they override the text above where they conflict):"
        for amendment in amendments {
            text += "\n- " + amendment
        }
        return text
    }

    var resumable: Bool {
        status != .succeeded
    }

    /// A second consecutive blocked verdict, after the worker was asked to clear the blocker itself, means only the
    /// user can unblock the goal.
    var needsUser: Bool {
        blockedCheckpoints >= 2
    }

    /// Records a user correction. Judge items written against the old wording are dropped, so they cannot steer the
    /// worker back to superseded work.
    mutating func amend(_ instruction: String) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        amendments.append(trimmed)
        if amendments.count > 8 {
            amendments.removeFirst()
        }
        remaining = []
        nextAction = nil
        blockedCheckpoints = 0
    }

    mutating func checkpoint(_ verdict: GoalVerdict) {
        saturatingIncrement(&epoch)
        if verdict.passed || !verdict.remaining.isEmpty {
            remaining = verdict.remaining
        }
        assessedEvidence = verdict.evidence
        nextAction = remaining.first
        reason = verdict.reason
        if verdict.passed {
            status = .succeeded
        }
        if verdict.blocked {
            saturatingIncrement(&blockedCheckpoints)
        } else {
            blockedCheckpoints = 0
        }
    }

    mutating func observe(_ observation: GoalObservation) {
        var kept = observation
        kept.excerpt = String(String.UnicodeScalarView(observation.excerpt.unicodeScalars.prefix(1_000)))
        observations.append(kept)
        if observations.count > 24 {
            observations.removeFirst()
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        objective = try container.decode(String.self, forKey: .objective)
        status = try container.decode(GoalStatus.self, forKey: .status)
        progress = try container.decode(GoalProgress.self, forKey: .progress)
        epoch = try container.decode(UInt64.self, forKey: .epoch)
        remaining = try container.decode([String].self, forKey: .remaining)
        assessedEvidence = try container.decode([String].self, forKey: .assessedEvidence)
        observations = try container.decode([GoalObservation].self, forKey: .observations)
        nextAction = try container.decodeIfPresent(String.self, forKey: .nextAction)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        amendments = try container.decodeIfPresent([String].self, forKey: .amendments) ?? []
        blockedCheckpoints = try container.decodeIfPresent(UInt64.self, forKey: .blockedCheckpoints) ?? 0
    }
}

private func saturatingIncrement(_ value: inout UInt64) {
    if value < .max {
        value += 1
    }
}
