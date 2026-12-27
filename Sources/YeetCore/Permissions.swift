import Foundation

/// A question the user answers before a tool acts outside the workspace, or runs a command that needs approval.
public struct PermissionRequest: Sendable, Equatable, Identifiable {
    public let id: String
    /// `file` for a path outside the workspace, `shell` for a restricted command.
    public let kind: String
    /// The path or the command the request is about.
    public let target: String
    /// What the request allows, such as `outside-context file read` or `git push`. A session grant matches on it.
    public let operation: String
    /// Why the tool asks, shown to the user.
    public let reason: String
    /// The call blocked by this request, when made during a model tool call.
    public let callID: String?

    init(id: String, kind: String, target: String, operation: String, reason: String, callID: String? = nil) {
        self.id = id
        self.kind = kind
        self.target = target
        self.operation = operation
        self.reason = reason
        self.callID = callID
    }
}

/// The user's answer: refuse, allow this request once, or allow every request of the same kind and operation for the session.
public enum PermissionDecision: Sendable, Equatable {
    case deny
    case once
    case session
}

/// Holds the requests that wait for the user and the "allow for this session" grants. A tool calls `request` and waits;
/// the interface that shows `pending` answers it with `resolve`. Until the interface sets `isAnswerable`, a request is refused.
public final class PermissionBroker: @unchecked Sendable {
    @TaskLocal static var toolCallID: String?

    private struct Waiting {
        let request: PermissionRequest
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var waiting: [Waiting] = []
    /// Requests cancelled before they started waiting, so their late registration resumes at once.
    private var cancelled: Set<String> = []
    private var grants: Set<String> = []
    private var onChange: (@Sendable () -> Void)?
    private var answerable = false

    public init() {}

    /// True while an interface can answer requests. A request made while none can is refused at once, so a headless run never waits.
    public var isAnswerable: Bool {
        get { locked { answerable } }
        set { locked { answerable = newValue } }
    }

    /// The request to answer now: the oldest one still waiting.
    public var pending: PermissionRequest? {
        locked { waiting.first?.request }
    }

    /// The outstanding requests in prompt order, including those queued behind the first.
    public var pendingRequests: [PermissionRequest] {
        locked { waiting.map(\.request) }
    }

    /// The "allow for this session" grants, for saving with the session.
    public var sessionGrants: [String] {
        locked { grants.sorted() }
    }

    public func restoreSessionGrants(_ values: [String]) {
        locked { grants = Set(values) }
    }

    /// Forgets every "allow for this session" grant.
    public func clearSessionGrants() {
        locked { grants.removeAll() }
    }

    /// Called whenever a request starts waiting or is answered, from whichever thread did it.
    public func setChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        locked { onChange = handler }
    }

    /// Returns true when the user allows `operation` on `target`. A session grant for the same kind and operation answers at once.
    public func request(kind: String, target: String, operation: String, reason: String) async -> Bool {
        let (granted, canAnswer) = locked { (grants.contains(Self.grantKey(kind: kind, operation: operation)), answerable) }
        if granted { return true }
        guard canAnswer else { return false }
        let request = PermissionRequest(id: UUID().uuidString, kind: kind, target: target, operation: operation,
                                        reason: reason, callID: Self.toolCallID)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let (resumeNow, notify): (Bool, (@Sendable () -> Void)?) = locked {
                    if cancelled.remove(request.id) != nil { return (true, nil) }
                    waiting.append(Waiting(request: request, continuation: continuation))
                    return (false, onChange)
                }
                if resumeNow {
                    continuation.resume(returning: false)
                } else {
                    notify?()
                }
            }
        } onCancel: {
            self.cancel(request.id)
        }
    }

    /// Answers the waiting request `id`. Returns false when no request with that id is waiting.
    @discardableResult
    public func resolve(_ id: String, _ decision: PermissionDecision) -> Bool {
        let (entry, notify): (Waiting?, (@Sendable () -> Void)?) = locked {
            guard let index = waiting.firstIndex(where: { $0.request.id == id }) else { return (nil, nil) }
            let entry = waiting.remove(at: index)
            if decision == .session {
                grants.insert(Self.grantKey(kind: entry.request.kind, operation: entry.request.operation))
            }
            return (entry, onChange)
        }
        guard let entry else { return false }
        entry.continuation.resume(returning: decision != .deny)
        notify?()
        return true
    }

    private func cancel(_ id: String) {
        let (entry, notify): (Waiting?, (@Sendable () -> Void)?) = locked {
            guard let index = waiting.firstIndex(where: { $0.request.id == id }) else {
                cancelled.insert(id)
                return (nil, nil)
            }
            return (waiting.remove(at: index), onChange)
        }
        entry?.continuation.resume(returning: false)
        notify?()
    }

    /// The grant key: the kind and the operation, as Yeet keys its session approvals.
    static func grantKey(kind: String, operation: String) -> String {
        "\(kind)\u{1}\(operation)"
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
