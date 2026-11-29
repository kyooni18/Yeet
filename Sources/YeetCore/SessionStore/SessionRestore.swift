import Foundation

/// A stored session as a restore hands it to the runtime. Runs left running are already reconciled as interrupted, and
/// paths are rebased to the workspace the session opens in. Runtime-only state (the active turn, streaming buffers, the
/// model coordinator, agent groups) is not here: the caller restores that itself.
public struct RestoredSession: Equatable, Sendable {
    public var id: String
    public var title: String
    public var createdAt: SessionTimestamp
    public var model: String
    public var agentMode: AgentMode
    /// Autonomy after the Goal rule: a session stored before autonomy modes existed, with Goal mode on, runs in Goal.
    public var autonomyMode: AutonomyMode
    public var goalMode: Bool
    /// Goal mode is on, the last run never finished, and the user has written a turn. The caller resumes the goal.
    public var resumeGoal: Bool
    public var tokenUsage: JSONValue
    public var creditUsage: JSONValue
    public var conversation: [JSONValue]
    public var modelHistory: JSONValue
    public var runs: [JSONValue]
    public var debate: JSONValue?
    public var retainedDebateKnowledge: [JSONValue]
    public var workingDirectory: String?
    public var contextRoots: [String]
    public var attachedHarnessCapabilities: [String]?
    public var disabledCapabilities: [String]
    public var permissionGrants: [JSONValue]
}

extension SessionStore {
    /// The reason recorded on runs that a restart found still running. Rust passes the same text.
    static let restoreInterruptionReason = "The app stopped before this run finished."

    /// Restores a stored session into `workspace`, the root its paths are rebased to. Runs still recorded as running are
    /// reconciled as interrupted, and the session is saved only when one changed. Goal resume reads the runs as stored,
    /// before that reconcile, so a Goal whose run was interrupted still resumes.
    ///
    /// The caller must not restore a session that a live run in this process is writing: a persisted running run cannot
    /// be told apart from an orphan. Rust refuses that case before loading; the check belongs to the runtime, not ported.
    public func restore(_ id: String, workspace: URL) async throws -> RestoredSession {
        let root = workspace.path
        let (restored, changed) = try withSessionLock(id, exclusive: true) { () throws -> (RestoredSession, StoredSession?) in
            var session = try loadUnlocked(id)
            let goal = try goalModeUnlocked(id)
            let resumeGoal = goal
                && (session.runs.last.map(isRunningRun) ?? true)
                && session.conversation.contains(where: isUserEntry)
            // A session stored before autonomy modes existed kept only the Goal flag. Keep its old resume semantics.
            let autonomy: AutonomyMode = (session.autonomyMode == .manual && goal) ? .goal : session.autonomyMode
            if let debate = session.debate {
                session.debate = interruptedDebate(debate)
            }
            let storedRoot = session.workspaceRoot
            let reconciled = session.reconcileOrphanedRuns(reason: Self.restoreInterruptionReason)
            if reconciled {
                try saveUnlocked(session)
            }
            let view = RestoredSession(
                id: session.id,
                title: session.title,
                createdAt: session.createdAt,
                model: session.model,
                agentMode: session.agentMode,
                autonomyMode: autonomy,
                goalMode: goal,
                resumeGoal: resumeGoal,
                tokenUsage: session.tokenUsage,
                creditUsage: session.creditUsage,
                conversation: session.conversation,
                modelHistory: session.modelHistory,
                runs: session.runs,
                debate: session.debate,
                retainedDebateKnowledge: session.retainedDebateKnowledge,
                workingDirectory: session.workingDirectory.map { rebasePath($0, storedRoot: storedRoot, workspace: root) },
                contextRoots: session.contextRoots.map { rebasePath($0, storedRoot: storedRoot, workspace: root) },
                attachedHarnessCapabilities: session.attachedHarnessCapabilities,
                disabledCapabilities: session.disabledCapabilities.filter { !ProjectCapabilities.isPermanentCore($0) },
                permissionGrants: session.permissionGrants)
            let changed: StoredSession? = reconciled ? session : nil
            return (view, changed)
        }
        if let changed {
            // The restore has committed and its locks are released, so memory capture runs now, as it does after `save`.
            await captureMemory(changed)
        }
        return restored
    }
}

/// Whether a stored run is still recorded as running. A run with no status is not.
private func isRunningRun(_ run: JSONValue) -> Bool {
    if case .string("running")? = run["status"] { return true }
    return false
}

/// Whether a conversation entry is a user turn: `{"kind": {"type": "user", ...}}`.
private func isUserEntry(_ entry: JSONValue) -> Bool {
    if case .string("user")? = entry["kind"]?["type"] { return true }
    return false
}

/// Rust `load_session`: a debate that never reached a verdict and did not fail is shown as interrupted by a restore.
private func interruptedDebate(_ debate: JSONValue) -> JSONValue {
    guard case .string(let status)? = debate["status"], status != "Failed" else { return debate }
    switch debate["verdict"] {
    case nil, .null?: break
    default: return debate
    }
    return storedSetting(debate, [("status", .string("Interrupted · Restored saved record"))])
}

/// Rust `resolve_workspace_path`: a relative path lands under the workspace, and an absolute path under the stored
/// workspace root moves to the current one. Any other absolute path is kept. The result is lexically normalized.
private func rebasePath(_ path: String, storedRoot: String, workspace: String) -> String {
    let style = PathRules.native
    if !PathRules.isAbsolute(path, style: style) {
        return PathRules.lexicalNormalize(joinedPath(workspace, path), style: style)
    }
    if !storedRoot.isEmpty, let relative = PathRules.components(below: storedRoot, path, style: style) {
        return PathRules.lexicalNormalize(joinedPath(workspace, relative.joined(separator: "/")), style: style)
    }
    return PathRules.lexicalNormalize(path, style: style)
}

private func joinedPath(_ root: String, _ relative: String) -> String {
    guard !relative.isEmpty else { return root }
    return root.hasSuffix("/") ? root + relative : root + "/" + relative
}
