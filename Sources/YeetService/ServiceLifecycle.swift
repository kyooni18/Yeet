import Foundation
import YeetCore

/// The part of Rust `HarnessService::spawn` that is ported so far: the session store is prepared, and the restart-time
/// memory reconcile of the workspace runs on a background task. A stored session is restored on request through
/// `restoreSession`, which applies the orphaned-run reconcile. The rest of the service (runs, agent groups, workers, and
/// the runtime that a restored session is rebound to) is not ported yet.
public actor ServiceLifecycle {
    private let sessions: SessionStore
    private let workspace: URL
    private var reconcile: Task<Void, Never>?

    public init(config: ConfigStore, workspace: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) {
        sessions = SessionStore(configDirectory: config.directory)
        self.workspace = workspace.resolvingSymlinksInPath()
    }

    /// Prepares the session store, then starts the memory reconcile when a memory store exists. A reconcile is begun only
    /// when none is recorded, so a second `start` changes nothing while the first one is running or has finished.
    public func start() async throws {
        try await sessions.prepare()
        guard reconcile == nil else { return }
        reconcile = await sessions.startMemoryReconcile(workspace: workspace)
    }

    /// Cancels the reconcile if it is still running. It stops between sessions. The next `start` begins a new one.
    public func stop() {
        reconcile?.cancel()
        reconcile = nil
    }

    /// Waits for the reconcile that `start` began. It returns at once when none was begun.
    public func waitForReconcile() async {
        guard let reconcile else { return }
        await reconcile.value
    }

    /// Restores a stored session into this workspace. See `SessionStore.restore`. Startup restores no session.
    public func restoreSession(_ id: String) async throws -> RestoredSession {
        try await sessions.restore(id, workspace: workspace)
    }
}
