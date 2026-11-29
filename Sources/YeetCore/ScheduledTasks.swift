import Foundation

/// When a scheduled task runs (Rust `tasks::Schedule`). Stored as `{"kind":"at","at":…}`, `{"kind":"interval","seconds":…}`
/// or `{"kind":"quota_reset"}`.
public enum TaskSchedule: Equatable, Sendable, Codable {
    case at(Date)
    case interval(seconds: UInt64)
    /// The next five-hour provider quota reset. Rust resolves it from provider telemetry, which Swift does not read yet.
    case quotaReset

    private enum Keys: String, CodingKey { case kind, at, seconds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "at": self = .at(try TaskDates.decode(c.decode(String.self, forKey: .at)))
        case "interval": self = .interval(seconds: try c.decode(UInt64.self, forKey: .seconds))
        case "quota_reset": self = .quotaReset
        case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown schedule \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .at(let date): try c.encode("at", forKey: .kind); try c.encode(TaskDates.encode(date), forKey: .at)
        case .interval(let seconds): try c.encode("interval", forKey: .kind); try c.encode(seconds, forKey: .seconds)
        case .quotaReset: try c.encode("quota_reset", forKey: .kind)
        }
    }

    /// The form text the Tasks dialog edits: `every SECONDS`, `at RFC3339` or `quota`.
    public var text: String {
        switch self {
        case .at(let date): "at " + TaskDates.encode(date)
        case .interval(let seconds): "every \(seconds)"
        case .quotaReset: "quota"
        }
    }

    /// Reads the form text, as Rust `TaskPanel::draft` does.
    public static func parse(_ text: String) throws -> TaskSchedule {
        let value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("at ") {
            guard let date = try? TaskDates.decode(String(value.dropFirst(3)).trimmingCharacters(in: .whitespaces)) else {
                throw TaskError("Use at YYYY-MM-DDTHH:MM:SS+HH:MM (or Z)")
            }
            return .at(date)
        }
        if value.hasPrefix("every ") {
            guard let seconds = UInt64(value.dropFirst(6).trimmingCharacters(in: .whitespaces)) else { throw TaskError("Use every SECONDS") }
            return .interval(seconds: seconds)
        }
        if value == "quota" { return .quotaReset }
        throw TaskError("Schedule: at RFC3339, every SECONDS, or quota")
    }
}

/// What a task runs: a prompt, in a folder, with a model, on a schedule.
public struct TaskDraft: Equatable, Sendable, Codable {
    public var name: String
    public var prompt: String
    public var folder: String
    public var model: String
    public var schedule: TaskSchedule

    public init(name: String, prompt: String, folder: String, model: String, schedule: TaskSchedule) {
        self.name = name; self.prompt = prompt; self.folder = folder; self.model = model; self.schedule = schedule
    }
}

/// One scheduled task as the store keeps it (Rust `tasks::Task`).
public struct ScheduledTask: Equatable, Sendable, Codable {
    public var id: String
    public var draft: TaskDraft
    public var enabled: Bool
    public var nextRun: Date?
    public var running: Bool
    public var lastRun: Date?
    public var lastResult: String?
    public var sessionID: String?

    private enum CodingKeys: String, CodingKey {
        case id, draft, enabled, running
        case nextRun = "next_run", lastRun = "last_run", lastResult = "last_result", sessionID = "session_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        draft = try c.decode(TaskDraft.self, forKey: .draft)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        running = try c.decode(Bool.self, forKey: .running)
        nextRun = try c.decodeIfPresent(String.self, forKey: .nextRun).map(TaskDates.decode)
        lastRun = try c.decodeIfPresent(String.self, forKey: .lastRun).map(TaskDates.decode)
        lastResult = try c.decodeIfPresent(String.self, forKey: .lastResult)
        sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(draft, forKey: .draft)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(nextRun.map(TaskDates.encode), forKey: .nextRun)
        try c.encode(running, forKey: .running)
        try c.encode(lastRun.map(TaskDates.encode), forKey: .lastRun)
        try c.encode(lastResult, forKey: .lastResult)
        try c.encode(sessionID, forKey: .sessionID)
    }

    init(id: String, draft: TaskDraft) {
        self.id = id; self.draft = draft; enabled = true; running = false
    }
}

/// A change the Tasks dialog asks for (Rust `TaskAction`).
public enum TaskAction: Sendable {
    case save(id: String?, draft: TaskDraft)
    case setEnabled(id: String, enabled: Bool)
    case delete(id: String)
}

public struct TaskError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// RFC 3339 in UTC, as chrono writes it; fractional seconds are optional on read.
enum TaskDates {
    static func encode(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func decode(_ text: String) throws -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = f.date(from: text) { return date }
        f.formatOptions = [.withInternetDateTime]
        if let date = f.date(from: text) { return date }
        // chrono writes nanoseconds, which ISO8601DateFormatter does not read: keep milliseconds.
        if let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            let fraction = text[text.index(after: dot)..<end].prefix(3)
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = f.date(from: String(text[..<dot]) + "." + fraction + text[end...]) { return date }
        }
        throw TaskError("Invalid timestamp: \(text)")
    }
}

/// Scheduled agent tasks in `tasks.sqlite3` under the config folder, the table and JSON bodies Rust `TaskStore` uses, so
/// both read the same tasks. Every change is one immediate transaction.
public final class TaskStore: @unchecked Sendable {
    private let db: MemoryDatabase
    public let directory: URL

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("tasks.sqlite3").path
        db = try MemoryDatabase(path: path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try db.exec("CREATE TABLE IF NOT EXISTS scheduled_tasks (id TEXT PRIMARY KEY, body TEXT NOT NULL)")
    }

    public func list() throws -> [ScheduledTask] {
        try Self.list(db)
    }

    private static func list(_ db: MemoryDatabase) throws -> [ScheduledTask] {
        try db.rows("SELECT body FROM scheduled_tasks ORDER BY rowid").compactMap { row in
            guard case .text(let body)? = row.first else { return nil }
            return try JSONDecoder().decode(ScheduledTask.self, from: Data(body.utf8))
        }
    }

    private func get(_ id: String) throws -> ScheduledTask {
        guard let row = try db.rows("SELECT body FROM scheduled_tasks WHERE id=?1", [.text(id)]).first,
              case .text(let body)? = row.first else { throw TaskError("Task no longer exists") }
        return try JSONDecoder().decode(ScheduledTask.self, from: Data(body.utf8))
    }

    private func write(_ task: ScheduledTask) throws {
        let body = String(decoding: try JSONEncoder().encode(task), as: UTF8.self)
        _ = try db.run("INSERT INTO scheduled_tasks(id, body) VALUES (?1, ?2) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
                       [.text(task.id), .text(body)])
    }

    /// Applies a dialog change with Rust `TaskStore::apply`'s checks. `quotaReset` is the provider's next five-hour reset.
    public func apply(_ action: TaskAction, quotaReset: Date? = nil, now: Date = Date()) throws {
        try db.transaction {
            switch action {
            case .save(let id, var draft):
                draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !draft.name.isEmpty, draft.name.utf8.count <= 200 else { throw TaskError("Name must be 1–200 bytes") }
                let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty, draft.prompt.utf8.count <= 100_000, !prompt.hasPrefix("/") else {
                    throw TaskError("Enter an agent prompt (not a slash command), up to 100 KB")
                }
                let model = draft.model.trimmingCharacters(in: .whitespaces)
                guard model.utf8.count <= 500, let slash = model.firstIndex(of: "/"), slash != model.startIndex,
                      model.index(after: slash) != model.endIndex else { throw TaskError("Model must be provider/model") }
                draft.model = model
                let folder = URL(fileURLWithPath: (draft.folder as NSString).expandingTildeInPath).resolvingSymlinksInPath()
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    throw TaskError("Folder must be a directory")
                }
                draft.folder = folder.path
                let next: Date
                switch draft.schedule {
                case .at(let at) where at > now: next = at
                case .interval(let seconds) where (1...315_360_000).contains(seconds): next = now.addingTimeInterval(TimeInterval(seconds))
                case .quotaReset:
                    guard let reset = quotaReset, reset > now else {
                        throw TaskError("Provider has no future 5h quota reset; use a timestamp or interval")
                    }
                    next = reset
                default: throw TaskError("Choose a future timestamp or interval of 1–315360000 seconds")
                }
                var task = try id.map(get) ?? ScheduledTask(id: UUID().uuidString.lowercased(), draft: draft)
                guard !task.running else { throw TaskError("Cannot edit a running task") }
                task.draft = draft
                task.nextRun = next
                try write(task)
            case .setEnabled(let id, let enabled):
                var task = try get(id)
                if enabled, task.nextRun == nil { throw TaskError("Edit the completed task to schedule it again") }
                task.enabled = enabled
                try write(task)
            case .delete(let id):
                guard try !get(id).running else { throw TaskError("Cannot delete a running task; pause it first and wait for completion") }
                _ = try db.run("DELETE FROM scheduled_tasks WHERE id=?1", [.text(id)])
            }
        }
    }

    /// Takes the earliest due task and marks it running. The next run advances before dispatch, so a crash never replays
    /// a run (Rust `claim`).
    public func claim(now: Date = Date()) throws -> ScheduledTask? {
        try db.transaction {
            let due = try Self.list(db).filter { $0.enabled && !$0.running && ($0.nextRun.map { $0 <= now } ?? false) }
            guard var task = due.min(by: { $0.nextRun! < $1.nextRun! }) else { return nil }
            task.running = true
            task.lastRun = now
            task.lastResult = "Running"
            task.sessionID = nil
            if case .interval(let seconds) = task.draft.schedule {
                task.nextRun = now.addingTimeInterval(TimeInterval(seconds))
            } else {
                task.nextRun = nil
            }
            try write(task)
            return task
        }
    }

    /// Records how a run ended. A one-shot task is disabled; an interval task's next run starts from now, so missed ticks
    /// coalesce instead of bursting (Rust `finish`).
    public func finish(_ id: String, result: String, sessionID: String?, now: Date = Date()) throws {
        try db.transaction {
            var task = try get(id)
            task.running = false
            task.lastResult = result
            task.sessionID = sessionID
            if task.nextRun == nil { task.enabled = false }
            if case .interval(let seconds) = task.draft.schedule { task.nextRun = now.addingTimeInterval(TimeInterval(seconds)) }
            try write(task)
        }
    }

    /// A session that belongs to a running task is not free for other turns.
    public func sessionIsBusy(_ sessionID: String) throws -> Bool {
        try list().contains { $0.running && $0.sessionID == sessionID }
    }
}
