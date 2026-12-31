import Foundation
import GenericAI

/// A model stream that delivered no event for too long. The wording matches Rust's idle-timeout error.
public struct ModelStreamTimeoutError: Error, CustomStringConvertible, Equatable, Sendable {
    public let seconds: TimeInterval

    public init(seconds: TimeInterval) { self.seconds = seconds }

    public var description: String {
        let shown = seconds.rounded() == seconds ? String(Int(seconds)) : "\(seconds)"
        return "model stream timed out: no provider data for \(shown)s"
    }
}

/// Which provider failures are worth another request, and how long to wait before one.
public enum ModelRecovery {
    /// Retries after the first attempt (Rust `API_RETRY_LIMIT`).
    public static let defaultRetryLimit = 5
    /// Seconds before another request (Rust `API_RETRY_DELAY`).
    public static let defaultRetryDelay: TimeInterval = 60

    /// Whether a failed model call may be repeated. Permanent failures (authentication, a bad request, a missing model,
    /// quota exhaustion) return false and surface directly.
    public static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is ModelStreamTimeoutError { return true }
        if error is Harness.HarnessError { return false }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled: return false
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .notConnectedToInternet, .resourceUnavailable:
                return true
            default:
                return isRetryable(message: url.localizedDescription)
            }
        }
        if let ai = error as? GenericAIError {
            switch ai {
            case .missingAPIKey, .unsupported:
                return false
            case .noResponse:
                return true
            case .http(let status, let body):
                return isRetryable(message: "HTTP \(status): \(body)")
            case .provider(let message), .invalidResponse(let message):
                return isRetryable(message: message)
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: ns.code) {
            case .cancelled: return false
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .notConnectedToInternet, .resourceUnavailable:
                return true
            default: break
            }
        }
        return isRetryable(message: String(describing: error))
    }

    /// Rust `retryable_goal_error` on an error message.
    public static func isRetryable(message: String) -> Bool {
        let lower = message.lowercased()
        let permanent = [
            "cancelled", "canceled", "authentication", "not authenticated", "unauthorized", "forbidden", "api key",
            "no model is configured", "no model selected", "unknown provider", "unsupported provider",
            "exceed the fresh working-context budget", "workspace mutation lease",
            "previously submitted context changed", "quota or credits exhausted", "insufficient_quota",
            "credit_balance_exhausted",
        ]
        if permanent.contains(where: lower.contains) { return false }
        let transient = [
            "rate limit", "rate-limited", "too many requests", "temporarily unavailable", "temporary unavailable",
            "service unavailable", "bad gateway", "gateway timeout", "provider overloaded", "overloaded",
            "timed out", "timeout", "broken pipe", "connection reset", "connection aborted", "connection refused",
            "connection closed", "stream ended unexpectedly", "provider bridge closed", "unexpected eof",
        ]
        if transient.contains(where: lower.contains) { return true }
        let scalars = Array(lower.unicodeScalars)
        var index = 0
        while index < scalars.count {
            guard (48...57).contains(scalars[index].value) else { index += 1; continue }
            var end = index
            while end < scalars.count, (48...57).contains(scalars[end].value) { end += 1 }
            if end - index == 3, let code = Int(String(String.UnicodeScalarView(scalars[index..<end]))),
               code == 408 || code == 409 || code == 425 || code == 429 || (500...599).contains(code) {
                return true
            }
            index = end
        }
        return false
    }

    /// Waits `delay` seconds in 100 ms slices (Rust `wait_for_goal`). Returns false as soon as `gate` returns false,
    /// and throws when the task is cancelled.
    public static func wait(delay: TimeInterval, gate: (@Sendable () async -> Bool)? = nil) async throws -> Bool {
        try Task.checkCancellation()
        if let gate, !(await gate()) { return false }
        guard delay > 0 else { return true }
        let deadline = ContinuousClock.now.advanced(by: .nanoseconds(Int64(delay * 1_000_000_000)))
        while true {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero { return true }
            try await Task.sleep(for: min(remaining, .milliseconds(100)))
            if let gate, !(await gate()) { return false }
        }
    }
}

/// Tracks whether a stream attempt emitted reply text, so a retry can discard it before starting over.
final class StreamAttemptState: @unchecked Sendable {
    private let lock = NSLock()
    private var emitted = false

    func noteText() {
        lock.lock()
        emitted = true
        lock.unlock()
    }

    var emittedText: Bool {
        lock.lock()
        defer { lock.unlock() }
        return emitted
    }
}

private actor StreamIdleDeadline {
    private var deadline: ContinuousClock.Instant
    private let idle: Duration

    init(idle: Duration) {
        self.idle = idle
        deadline = ContinuousClock.now.advanced(by: idle)
    }

    func touch() { deadline = ContinuousClock.now.advanced(by: idle) }
    func expired() -> Bool { ContinuousClock.now >= deadline }
}

private final class StreamTimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false

    func mark() {
        lock.lock()
        marked = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return marked
    }
}

extension Harness {
    /// Consumes one model stream, forwarding deltas to `out`, with an idle timeout in seconds (0 turns it off).
    /// Cancelling the calling task cancels the stream. Returns the final response.
    func consumeModelStream(_ provider: any Provider, _ request: ChatRequest, idleTimeout: TimeInterval,
                            out: AsyncThrowingStream<Harness.Event, Error>.Continuation,
                            attempt: StreamAttemptState) async throws -> ChatResponse {
        if idleTimeout <= 0 {
            var response: ChatResponse?
            for try await event in provider.stream(request) {
                try Task.checkCancellation()
                switch event {
                case .text(let text):
                    if !text.isEmpty { attempt.noteText() }
                    out.yield(.text(text))
                case .reasoning(let text):
                    out.yield(.reasoning(text))
                case .toolCall:
                    break
                case .done(let result):
                    response = result
                }
            }
            try Task.checkCancellation()
            guard let response else { throw GenericAIError.noResponse }
            return response
        }
        let idle = Duration.nanoseconds(Int64(max(0, idleTimeout) * 1_000_000_000))
        let deadline = StreamIdleDeadline(idle: idle)
        let timedOut = StreamTimeoutFlag()
        let continuation = out
        let consumer = Task.detached { () async throws -> ChatResponse in
            var response: ChatResponse?
            for try await event in provider.stream(request) {
                await deadline.touch()
                try Task.checkCancellation()
                switch event {
                case .text(let text):
                    if !text.isEmpty { attempt.noteText() }
                    continuation.yield(.text(text))
                case .reasoning(let text):
                    continuation.yield(.reasoning(text))
                case .toolCall:
                    break
                case .done(let result):
                    response = result
                }
            }
            try Task.checkCancellation()
            guard let response else { throw GenericAIError.noResponse }
            return response
        }
        let watcher = Task.detached { () async -> Void in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                if await deadline.expired() {
                    timedOut.mark()
                    consumer.cancel()
                    return
                }
            }
        }
        return try await withTaskCancellationHandler {
            do {
                let response = try await consumer.value
                watcher.cancel()
                return response
            } catch {
                watcher.cancel()
                if timedOut.value { throw ModelStreamTimeoutError(seconds: idleTimeout) }
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            consumer.cancel()
            watcher.cancel()
        }
    }
}
