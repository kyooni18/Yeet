import Foundation

/// A view the user visited, as the Rust workbench lists it under Recent views. The list holds one entry per target, most
/// recent first, and keeps the last 20 visits.
public struct RecentView: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        case session(String)
        /// The session tab before the session has an id, titled "Current session", as Rust records it when the Home is hidden
        /// and no session is current yet.
        case currentSession
        /// A changed file's path relative to the git root, shown as a diff.
        case diff(String)
    }

    public let target: Target
    public let visitedAt: Date

    /// Rust's elapsed label for a visit: seconds, minutes or hours, with no "ago".
    public func elapsed(now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(visitedAt)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        return "\(seconds / 3600)h"
    }
}
