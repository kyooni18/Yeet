import Foundation

/// Goal mode's on/off flag (Rust `set_goal_mode` / `goal_mode`). The flag is written in place under the session's
/// exclusive lock, outside the committed generation, so it never shows a half-written value.
extension SessionStore {
    public func setGoalMode(_ id: String, enabled: Bool) throws {
        try withSessionLock(id, exclusive: true) {
            let root = directory.appendingPathComponent(id, isDirectory: true)
            try PrivateFiles.prepareDirectory(root)
            let data = JSONValue.object([JSONMember("enabled", .bool(enabled))]).prettyData()
            try SessionFiles.writePrivate(data, to: root.appendingPathComponent(SessionLayout.goalStateFile))
        }
    }

    /// `false` when the session has never set Goal mode, or when the flag holds no boolean `enabled`.
    public func goalMode(_ id: String) throws -> Bool {
        try withSessionLock(id, exclusive: false) {
            try goalModeUnlocked(id)
        }
    }

    /// The flag read under a session lock the caller already holds. It takes no lock of its own.
    func goalModeUnlocked(_ id: String) throws -> Bool {
        let file = directory.appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(SessionLayout.goalStateFile)
        guard let data = try Self.readIfPresent(file) else { return false }
        if case .bool(let enabled)? = try JSONValue(parsing: data)["enabled"] {
            return enabled
        }
        return false
    }
}
