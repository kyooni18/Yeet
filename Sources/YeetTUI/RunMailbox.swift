import Foundation
import YeetService

/// Carries run updates from a run's task to the key loop, which drains them between keys. The run never draws, because
/// only the key loop may touch the terminal.
final class RunMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [RunUpdate] = []

    func post(_ update: RunUpdate) {
        lock.lock()
        defer { lock.unlock() }
        pending.append(update)
    }

    /// Takes every update posted so far, in order.
    func drain() -> [RunUpdate] {
        lock.lock()
        defer { lock.unlock() }
        let updates = pending
        pending = []
        return updates
    }
}
