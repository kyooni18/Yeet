import Foundation

/// The two append-only logs of a session, one per folder.
public enum SessionEventLog: Sendable {
    case tasks
    case debates

    var folder: String {
        switch self {
        case .tasks: return "tasks"
        case .debates: return "debates"
        }
    }
}

/// The append-only event log (spec §12.3). Task events go to `tasks/events.jsonl`, debate events to
/// `debates/events.jsonl`. Both logs share one sequence, kept in `.event-seq`.
extension SessionStore {
    /// Appends one event and returns its sequence number.
    ///
    /// `event` is an object with a `type` string. The record keeps everything else as its `payload`. An event without
    /// a string `type` is recorded as `unknown` in the task stream.
    public func appendEvent(sessionId: String, runId: String?, event: JSONValue) throws -> UInt64 {
        try withSessionLock(sessionId, exclusive: true) {
            let (type, payload) = Self.split(event)
            let isDebate = type.hasPrefix("debate")
            let root = directory.appendingPathComponent(sessionId, isDirectory: true)
            let folder = root.appendingPathComponent(isDebate ? "debates" : "tasks", isDirectory: true)
            try PrivateFiles.prepareDirectory(root)
            try PrivateFiles.prepareDirectory(folder)

            // The counter advances before the record is written. A crash between the two leaves a gap, never a reused
            // sequence number.
            let sequence = try nextSequence(in: root)
            let record = JSONValue.object([
                JSONMember("schemaVersion", .integer(1)),
                JSONMember("seq", .unsignedInteger(sequence)),
                JSONMember("eventId", .string(UUID().uuidString.lowercased())),
                JSONMember("timestamp", .string(SessionTimestamp.now().serdeText)),
                JSONMember("sessionId", .string(sessionId)),
                JSONMember("runId", runId.map { JSONValue.string($0) } ?? .null),
                JSONMember("stream", .string(isDebate ? "debate" : "agent")),
                JSONMember("type", .string(type)),
                JSONMember("payload", payload),
            ]).compactData()
            try SessionFiles.appendRecord(
                record + Data("\n".utf8), to: folder.appendingPathComponent("events.jsonl"))
            return sequence
        }
    }

    /// Every event of the session in sequence order. Torn or non-record lines are skipped, because an interrupted
    /// append can leave one behind.
    public func readEvents(sessionId: String) throws -> [JSONValue] {
        try withSessionLock(sessionId, exclusive: false) {
            let root = directory.appendingPathComponent(sessionId, isDirectory: true)
            var entries: [(sequence: UInt64, position: Int, record: JSONValue)] = []
            for folder in ["tasks", "debates"] {
                let log = root.appendingPathComponent(folder).appendingPathComponent("events.jsonl")
                guard let data = try Self.readIfPresent(log) else { continue }
                guard String(data: data, encoding: .utf8) != nil else {
                    throw SessionStoreError.invalidEventLog(log.path)
                }
                for line in Self.lines(of: data) {
                    guard let record = try? JSONValue(parsing: line), case .object = record,
                          let sequence = Self.sequence(of: record)
                    else { continue }
                    entries.append((sequence, entries.count, record))
                }
            }
            entries.sort { ($0.sequence, $0.position) < ($1.sequence, $1.position) }
            return entries.map(\.record)
        }
    }

    /// The text of one event log, or empty when the session has not written to it. The text is not parsed, so a caller
    /// can summarize one stream on its own, as `yeet cache` does. Invalid UTF-8 is an error.
    public func readEventLog(sessionId: String, stream: SessionEventLog) throws -> String {
        try withSessionLock(sessionId, exclusive: false) {
            let log = directory.appendingPathComponent(sessionId, isDirectory: true)
                .appendingPathComponent(stream.folder, isDirectory: true)
                .appendingPathComponent("events.jsonl")
            guard let data = try Self.readIfPresent(log) else { return "" }
            guard let text = String(data: data, encoding: .utf8) else {
                throw SessionStoreError.invalidEventLog(log.path)
            }
            return text
        }
    }

    // MARK: - Sequence

    /// Reserves the next sequence number and stores it. A missing or corrupt counter is rebuilt from the logs. Restarting
    /// at zero would reuse numbers and reorder history.
    private func nextSequence(in root: URL) throws -> UInt64 {
        let counter = root.appendingPathComponent(SessionLayout.eventSequenceFile)
        var stored: UInt64?
        if let data = try Self.readIfPresent(counter) {
            // Invalid UTF-8 is an error, as Rust's `read_to_string` makes it; only unparsable text triggers a rebuild.
            guard let text = String(data: data, encoding: .utf8) else {
                throw SessionStoreError.invalidField(SessionLayout.eventSequenceFile)
            }
            stored = UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let current = try stored ?? rebuildSequence(in: root)
        let next = current == .max ? current : current + 1
        try SessionFiles.writePrivate(Data(String(next).utf8), to: counter)
        return next
    }

    /// The highest sequence seen in either log, or the total line count when that is larger.
    private func rebuildSequence(in root: URL) throws -> UInt64 {
        var highest: UInt64 = 0
        var lineCount: UInt64 = 0
        for folder in ["tasks", "debates"] {
            let log = root.appendingPathComponent(folder).appendingPathComponent("events.jsonl")
            guard let data = try Self.readIfPresent(log) else { continue }
            for line in Self.lines(of: data) {
                lineCount += 1
                if let record = try? JSONValue(parsing: line), let sequence = Self.sequence(of: record) {
                    highest = max(highest, sequence)
                }
            }
        }
        return max(highest, lineCount)
    }

    private static func sequence(of record: JSONValue) -> UInt64? {
        switch record["seq"] {
        case .integer(let value)?: return value >= 0 ? UInt64(value) : nil
        case .unsignedInteger(let value)?: return value
        default: return nil
        }
    }

    // MARK: - Parsing

    /// Splits an event into its `type` and the payload that remains. A non-object event is its own payload.
    private static func split(_ event: JSONValue) -> (type: String, payload: JSONValue) {
        guard case .object(let members) = event else { return ("unknown", event) }
        let type: String
        if case .string(let value)? = members.first(where: { $0.key == "type" })?.value {
            type = value
        } else {
            type = "unknown"
        }
        return (type, .object(members.filter { $0.key != "type" }))
    }

    /// Splits a log into lines the way `BufRead::lines` does: a final newline does not begin another line, and a
    /// trailing carriage return is dropped.
    private static func lines(of data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if data.last == 0x0A {
            parts.removeLast()
        }
        return parts.map { part in
            part.last == 0x0D ? Data(part.dropLast()) : Data(part)
        }
    }
}
