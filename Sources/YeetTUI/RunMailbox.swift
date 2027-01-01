import Foundation
import YeetCore
import YeetService
import YeetTUIScreens

/// Carries run updates from a run's task to the key loop, which drains them between keys. The run never draws, because
/// only the key loop may touch the terminal. Each update carries the serial of the run it came from.
final class RunMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(serial: Int, update: RunUpdate)] = []
    private var signalled = false
    /// Called once per batch of posts, from the posting thread, so the loop can wake and drain them.
    nonisolated(unsafe) var onPost: (@Sendable () -> Void)?

    func post(_ update: RunUpdate, serial: Int) {
        lock.lock()
        defer { lock.unlock() }
        pending.append((serial, update))
        guard !signalled else { return }
        signalled = true
        onPost?()
    }

    /// Takes every update posted so far, in order.
    func drain() -> [(serial: Int, update: RunUpdate)] {
        lock.lock()
        defer { lock.unlock() }
        let updates = pending
        pending = []
        signalled = false
        return updates
    }
}

/// Carries finished diff reads from their background threads to the key loop, which hands each to its tab.
final class DiffMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [DiffLoad.Result] = []
    /// Called once per batch of posts, from the posting thread, so the loop can wake and drain them.
    nonisolated(unsafe) var onPost: (@Sendable () -> Void)?

    func run(_ load: DiffLoad) {
        DispatchQueue.global(qos: .userInitiated).async { self.post(load.run()) }
    }

    private func post(_ result: DiffLoad.Result) {
        lock.lock()
        defer { lock.unlock() }
        pending.append(result)
        if pending.count == 1 { onPost?() }
    }

    func drain() -> [DiffLoad.Result] {
        lock.lock()
        defer { lock.unlock() }
        let results = pending
        pending = []
        return results
    }
}

/// Carries what extensions ask for, and what their commands answer, to the key loop.
final class ExtensionMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [ExtensionAction] = []
    /// Called once per batch of posts, from the posting thread, so the loop can wake and drain them.
    nonisolated(unsafe) var onPost: (@Sendable () -> Void)?

    func post(_ action: ExtensionAction) {
        lock.lock()
        defer { lock.unlock() }
        pending.append(action)
        if pending.count == 1 { onPost?() }
    }

    func drain() -> [ExtensionAction] {
        lock.lock()
        defer { lock.unlock() }
        let actions = pending
        pending = []
        return actions
    }
}
