import Foundation

// The restart reconcile of runs that were still running when the app stopped (Rust `reconcile_orphaned_runs`). It only
// rewrites stored runs and their transcript activity. The active run and turn pointers are runtime state and are never
// stored, so there is nothing to clear here.

extension StoredSession {
    /// Marks each run still recorded as `running` as interrupted, with `reason` as its error, and marks the activity
    /// entries of those runs interrupted too. An activity that already reached `done`, `failed`, or `interrupted` keeps its
    /// phase. Returns whether any run was orphaned. When none was, the session is left untouched.
    public mutating func reconcileOrphanedRuns(reason: String, now: SessionTimestamp = .now()) -> Bool {
        let stamp = JSONValue.string(now.rfc3339Text)
        var orphaned = Set<String>()
        runs = runs.map { run in
            guard reconcileText(run["status"]) == "running", let id = reconcileText(run["id"]) else { return run }
            orphaned.insert(id)
            return reconcileSetting(run, [
                ("status", .string("interrupted")),
                ("finishedAt", stamp),
                ("error", .string(reason)),
            ])
        }
        guard !orphaned.isEmpty else { return false }

        conversation = conversation.map { entry in
            // `ModelActivity` serializes its run id as `run_id`, unlike the camelCase run records.
            guard let kind = entry["kind"], reconcileText(kind["type"]) == "activity",
                  let activity = kind["activity"], let runId = reconcileText(activity["run_id"]),
                  orphaned.contains(runId)
            else { return entry }
            if let phase = reconcileText(activity["phase"]), ["done", "failed", "interrupted"].contains(phase) {
                return entry
            }
            let updated = reconcileSetting(activity, [
                ("phase", .string("interrupted")),
                ("title", .string("Interrupted")),
                ("detail", .string(reason)),
            ])
            return reconcileSetting(entry, [("kind", reconcileSetting(kind, [("activity", updated)]))])
        }
        updatedAt = now
        return true
    }
}

extension SessionStore {
    /// Reconciles one stored session that a restart found still running. Its running runs are marked interrupted, and the
    /// session is saved only when something changed. The caller must not reconcile a session that another live process is
    /// running, because that run cannot be told apart from an orphaned one. Returns whether the session changed.
    public func reconcileOrphanedRuns(_ id: String, reason: String) async throws -> Bool {
        let changed: StoredSession? = try withSessionLock(id, exclusive: true) { () throws -> StoredSession? in
            var session = try loadUnlocked(id)
            guard session.reconcileOrphanedRuns(reason: reason) else { return nil }
            try saveUnlocked(session)
            return session
        }
        guard let changed else { return false }
        // The transcript has committed and its locks are released, so memory capture runs now, as it does after `save`.
        await captureMemory(changed)
        return true
    }
}

private func reconcileText(_ value: JSONValue?) -> String? {
    guard case .string(let text)? = value else { return nil }
    return text
}

/// `value` with each `(key, new)` replaced in place, or appended when the key is absent. A non-object is returned as is.
private func reconcileSetting(_ value: JSONValue, _ updates: [(String, JSONValue)]) -> JSONValue {
    guard case .object(var members) = value else { return value }
    for (key, update) in updates {
        if let index = members.firstIndex(where: { $0.key == key }) {
            members[index].value = update
        } else {
            members.append(JSONMember(key, update))
        }
    }
    return .object(members)
}
