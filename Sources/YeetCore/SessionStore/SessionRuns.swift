import Foundation

/// The terminal and running states of a stored run, spelled as Rust's `RunStatus` serializes them.
public enum StoredRunStatus: String, Sendable {
    case running
    case completed
    case interrupted
    case failed
}

// Run records in `runs`, written when a top-level run starts and finished when it settles (Rust `start_run` and
// `finish_run`). The record is written before any model call, so a restart can find a run that never settled.

extension StoredSession {
    /// Appends a `running` record for a top-level agent run. `conversationStart` is the index of the run's user entry.
    public mutating func startRun(id: String, model: String, conversationStart: Int, userEntryID: String,
                                  now: SessionTimestamp = .now()) {
        runs.append(.object([
            JSONMember("id", .string(id)),
            JSONMember("kind", .string("agent")),
            JSONMember("status", .string(StoredRunStatus.running.rawValue)),
            JSONMember("startedAt", .string(now.rfc3339Text)),
            JSONMember("model", .string(model)),
            JSONMember("conversationStart", .integer(Int64(conversationStart))),
            JSONMember("userEntryId", .string(userEntryID)),
        ]))
    }

    /// Marks the run `id` with a terminal status. A run that is not recorded is left alone.
    public mutating func finishRun(id: String, status: StoredRunStatus, error: String?,
                                   now: SessionTimestamp = .now()) {
        runs = runs.map { run in
            guard storedText(run["id"]) == id else { return run }
            var updates: [(String, JSONValue)] = [
                ("status", .string(status.rawValue)),
                ("finishedAt", .string(now.rfc3339Text)),
            ]
            if let error { updates.append(("error", .string(error))) }
            return storedSetting(run, updates)
        }
    }
}
