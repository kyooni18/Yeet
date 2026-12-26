import Foundation

/// A top-level run that holds the run slot. Cancelling it wakes the task even if it is waiting for its next event. It settles on
/// its own and releases the slot.
public final class RunToken: @unchecked Sendable {
    public let id: String
    private let lock = NSLock()
    private var cancelled = false
    private var task: Task<Void, Never>?

    init(id: String) {
        self.id = id
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLock {
            guard !cancelled else { return true }
            self.task = task
            return false
        }
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            defer { self.task = nil }
            return self.task
        }
        task?.cancel()
    }
}

/// Holds the top-level run slot. One top-level run is admitted at a time, as in the Rust run manager. The key loop cancels
/// and the run's own task releases, so the lock guards both.
public final class RunManager: @unchecked Sendable {
    private let lock = NSLock()
    private var active: RunToken?

    public init() {}

    /// True while a run holds the slot, including after a cancel and until the run settles.
    public var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active != nil
    }

    /// Takes the slot for run `id`. Returns nil while another run holds it.
    public func admit(_ id: String) -> RunToken? {
        lock.lock()
        defer { lock.unlock() }
        guard active == nil else { return nil }
        let token = RunToken(id: id)
        active = token
        return token
    }

    /// Asks the run holding the slot to stop. The slot is freed when that run releases it.
    public func cancelActive() {
        let token = lock.withLock { active }
        token?.cancel()
    }

    /// Frees the slot when `token` still holds it. A late release from an earlier run leaves a newer run in place.
    public func release(_ token: RunToken) {
        lock.lock()
        defer { lock.unlock() }
        if active === token {
            active = nil
        }
    }
}
