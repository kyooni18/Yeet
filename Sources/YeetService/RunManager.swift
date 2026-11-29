import Foundation

/// A top-level run that holds the run slot. Cancelling it asks the run to stop at its next event. The run then settles on
/// its own and releases the slot.
public final class RunToken: @unchecked Sendable {
    public let id: String
    private let lock = NSLock()
    private var cancelled = false

    init(id: String) {
        self.id = id
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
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
        lock.lock()
        defer { lock.unlock() }
        active?.cancel()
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
