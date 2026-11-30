import Foundation
import YeetCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Runs due scheduled tasks while its host is open (Rust `tasks::Scheduler`, which Rust hosts in its background daemon;
/// Swift has none, so the TUI hosts it). One process at a time owns the scheduler through an exclusive lock on
/// `tasks.scheduler.lock`, the lease Rust uses, so Rust and Swift never run the same task twice.
public final class TaskScheduler: @unchecked Sendable {
    public static let maxActive = 4
    public static let timeout: Duration = .seconds(3_600)

    private let configDirectory: URL
    private let lock = NSLock()
    private var leaseDescriptor: Int32 = -1
    private var active = 0
    private var loop: Task<Void, Never>?

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    deinit {
        loop?.cancel()
        if leaseDescriptor >= 0 { close(leaseDescriptor) }
    }

    /// True while this process owns the scheduler lease.
    public var isOwner: Bool { lock.withLock { leaseDescriptor >= 0 } }

    /// Whether any process (this one or another, such as Rust's daemon) owns the scheduler lease now.
    public var isRunningAnywhere: Bool {
        if isOwner { return true }
        let fd = open(configDirectory.appendingPathComponent("tasks.scheduler.lock").path, O_RDWR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if tryLockExclusive(fd) {
            unlockFile(fd)
            return false
        }
        return true
    }

    /// Starts checking for due tasks once a second.
    public func start() {
        guard loop == nil else { return }
        loop = Task.detached { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// One pass: take the lease if free, settle runs a previous owner left behind, then start due tasks.
    func tick() {
        do {
            let store = try TaskStore(directory: configDirectory)
            if !isOwner {
                guard try acquireLease() else { return }
                for task in try store.list() where task.running {
                    try store.finish(task.id, result: "Interrupted: scheduler restarted; not replayed", sessionID: task.sessionID)
                }
            }
            while lock.withLock({ active < Self.maxActive }), let task = try store.claim() {
                lock.withLock { active += 1 }
                Task.detached { [configDirectory] in
                    let (result, session) = await Self.execute(task, configDirectory: configDirectory)
                    try? TaskStore(directory: configDirectory).finish(task.id, result: result, sessionID: session)
                    self.lock.withLock { self.active -= 1 }
                }
            }
        } catch {
            // A transient store error is retried on the next tick.
        }
    }

    private func acquireLease() throws -> Bool {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let fd = open(configDirectory.appendingPathComponent("tasks.scheduler.lock").path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        guard tryLockExclusive(fd) else {
            close(fd)
            return false
        }
        lock.withLock { leaseDescriptor = fd }
        return true
    }

    /// Runs one task as a new saved session in its folder with its model. Permission and `ask_user` requests are refused,
    /// since nobody is there to answer them. Runs over an hour are stopped.
    static func execute(_ task: ScheduledTask, configDirectory: URL) async -> (String, String?) {
        let folder = URL(fileURLWithPath: task.draft.folder)
        let harness = await HarnessSetup.make(configDirectory: configDirectory, workspace: folder, interactive: false)
        await harness.update { $0.defaultModel = task.draft.model }
        let runner = SessionRunner(harness: harness, store: SessionStore(configDirectory: configDirectory), workspace: folder)
        let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
        let sessionID: String
        do {
            sessionID = try await runner.start(task.draft.prompt) { continuation.yield($0) }
        } catch {
            return ("Failed: \(error)", nil)
        }
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            runner.cancel()
        }
        defer { watchdog.cancel() }
        for await update in updates {
            guard case .settled(let outcome) = update else { continue }
            switch outcome.status {
            case .completed: return ("Completed", sessionID)
            case .cancelled: return ("Failed: Timed out after one hour", sessionID)
            case .failed(let message): return ("Failed: \(message)", sessionID)
            }
        }
        return ("Failed: the run ended without settling", sessionID)
    }
}

// Non-blocking exclusive advisory lock on a whole file descriptor, released by `unlockFile` or `close`.
#if os(Windows)
import WinSDK

private func lockHandle(_ fd: Int32) -> HANDLE? { HANDLE(bitPattern: _get_osfhandle(fd)) }

func tryLockExclusive(_ fd: Int32) -> Bool {
    var overlapped = OVERLAPPED()
    return LockFileEx(lockHandle(fd), DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY), 0, 1, 0, &overlapped)
}

func unlockFile(_ fd: Int32) {
    var overlapped = OVERLAPPED()
    _ = UnlockFileEx(lockHandle(fd), 0, 1, 0, &overlapped)
}
#else
func tryLockExclusive(_ fd: Int32) -> Bool { flock(fd, LOCK_EX | LOCK_NB) == 0 }
func unlockFile(_ fd: Int32) { flock(fd, LOCK_UN) }
#endif
