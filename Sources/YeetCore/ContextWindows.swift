import Foundation
import GenericAI

enum ContextWindowError: Error, CustomStringConvertible {
    case invalidManifest
    case immutableArchive(String)
    case historyUnavailable

    var description: String {
        switch self {
        case .invalidManifest: "Invalid context window manifest"
        case .immutableArchive(let path): "Archived context window is immutable and already exists: \(path)"
        case .historyUnavailable: "History unavailable"
        }
    }
}

/// Recoverable session context windows (Rust `agent/context.rs`, `ContextMemory`).
/// Compaction archives the full pre-compaction history as an immutable window file and starts a new
/// active window. The active messages are kept by the session store; this archive keeps the omitted
/// windows so `context_history` can read them again after the session is reopened.
public final class ContextWindowArchive: @unchecked Sendable {
    @TaskLocal static var current: ContextWindowArchive?

    struct Window: Equatable, Sendable {
        let id: String
        let number: Int
    }

    public let root: URL?
    private let lock = NSLock()
    private var loaded = false
    private var windows: [Window] = []
    private var activeMessages: [Message] = []
    private var activeItems: [JSONValue] = []
    private var archivedItems: [String: [JSONValue]] = [:]
    private var rolloverRequested = false

    public init(root: URL?) {
        self.root = root
    }

    var sessionID: String? {
        root?.deletingLastPathComponent().lastPathComponent
    }

    var isPersistent: Bool { root != nil }

    private var stateURL: URL? {
        root?.appendingPathComponent("state.json")
    }

    private func ensureLoadedLocked() throws {
        if loaded { return }
        if let root, let stateURL, FileManager.default.fileExists(atPath: stateURL.path) {
            let data = try Data(contentsOf: stateURL)
            let manifest = try JSONValue(parsing: data)
            guard case .array(let items)? = manifest["windows"], !items.isEmpty else {
                throw ContextWindowError.invalidManifest
            }
            var parsed: [Window] = []
            for item in items {
                guard let id = item["id"]?.stringValue, UUID(uuidString: id) != nil,
                      let number = item["number"]?.intValue, number > 0 else {
                    throw ContextWindowError.invalidManifest
                }
                parsed.append(Window(id: id, number: number))
            }
            windows = parsed
            activeMessages = ModelHistory.decode(manifest["active"] ?? .array([]))
            activeItems = itemArray(ModelHistory.encode(activeMessages))
        } else {
            windows = [Window(id: UUID().uuidString.lowercased(), number: 1)]
            activeMessages = []
            activeItems = []
        }
        loaded = true
    }

    private func persistLocked() throws {
        guard let root, let stateURL else { return }
        try PrivateFiles.prepareDirectory(root)
        let manifest = JSONValue.object([
            JSONMember("windows", .array(windows.map { window in
                .object([JSONMember("id", .string(window.id)),
                         JSONMember("number", .integer(Int64(window.number)))])
            })),
            JSONMember("active", ModelHistory.encode(activeMessages)),
        ])
        try SessionFiles.writePrivate(manifest.prettyData(), to: stateURL)
    }

    private func itemArray(_ value: JSONValue) -> [JSONValue] {
        if case .array(let items) = value { return items }
        return []
    }

    func syncActive(_ messages: [Message]) {
        lock.lock(); defer { lock.unlock() }
        try? ensureLoadedLocked()
        activeMessages = messages
        activeItems = itemArray(ModelHistory.encode(messages))
    }

    /// Updates `state.json` when the session has already persisted context state. A session that has
    /// never compacted keeps no context directory.
    public func updatePersistedActive(_ messages: [Message]) {
        lock.lock(); defer { lock.unlock() }
        guard let stateURL, FileManager.default.fileExists(atPath: stateURL.path) else { return }
        guard (try? ensureLoadedLocked()) != nil else { return }
        activeMessages = messages
        activeItems = itemArray(ModelHistory.encode(messages))
        try? persistLocked()
    }

    /// Archives the full pre-compaction history as the current window and moves to a new active window.
    func rollover(history: [Message], next: [Message]) throws {
        lock.lock(); defer { lock.unlock() }
        try ensureLoadedLocked()
        guard let current = windows.last else { throw ContextWindowError.invalidManifest }
        let archived = itemArray(ModelHistory.encode(history))
        if let root {
            try PrivateFiles.prepareDirectory(root)
            let url = root.appendingPathComponent(current.id + ".json")
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                let existing = try JSONValue(parsing: data)
                guard existing == .array(archived) else {
                    throw ContextWindowError.immutableArchive(url.path)
                }
            } else {
                let data = JSONValue.array(archived).compactData()
                try SessionFiles.writeNew(data, to: url)
                try PrivateFiles.setMode(url, 0o600)
            }
        }
        archivedItems[current.id] = archived
        let oldWindows = windows
        let oldActive = activeMessages
        let oldItems = activeItems
        windows.append(Window(id: UUID().uuidString.lowercased(), number: current.number + 1))
        activeMessages = next
        activeItems = itemArray(ModelHistory.encode(next))
        rolloverRequested = false
        do {
            try persistLocked()
        } catch {
            windows = oldWindows
            activeMessages = oldActive
            activeItems = oldItems
            throw error
        }
    }

    func requestRollover() throws {
        lock.lock(); defer { lock.unlock() }
        try ensureLoadedLocked()
        guard root != nil else { throw ArgumentError("Save a session before rollover") }
        rolloverRequested = true
    }

    func consumeRolloverRequest() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard rolloverRequested else { return false }
        rolloverRequested = false
        return true
    }

    func contextStatus(capacity: UInt64?, policy: ContextSettings) throws -> String {
        lock.lock(); defer { lock.unlock() }
        try ensureLoadedLocked()
        let estimated = UInt64(Compaction.estimate(activeMessages))
        let workingBudget = ContextBudget.working(capacity: capacity, policy: policy)
        let rolloverBudget = ContextBudget.rollover(capacity: capacity, policy: policy)
        let compactionPressure = ContextBudget.compactionPressure(rolloverBudget: rolloverBudget)
        let remaining: Any = capacity.map { Int64(clamping: $0 > estimated ? $0 - estimated : 0) } ?? NSNull()
        let workingRemaining = Int64(clamping: workingBudget > estimated ? workingBudget - estimated : 0)
        let lowBudget = estimated >= workingBudget &* policy.warningPercent / 100
        let source: String
        if policy.workingSetTokens != nil {
            source = "project-limit"
        } else if capacity != nil {
            source = "model-context"
        } else {
            source = "unknown-model-default"
        }
        let current = windows.last ?? Window(id: "", number: 0)
        let session: Any = sessionID.map { $0 as Any } ?? NSNull()
        let capacityValue: Any = capacity.map { Int64(clamping: $0) } ?? NSNull()
        let limitValue: Any = policy.workingSetTokens.map { Int64(clamping: $0) } ?? NSNull()
        return ToolJSON.encode([
            "agentId": "root",
            "sessionId": session,
            "windowId": current.id,
            "windowNumber": current.number,
            "estimatedInputTokens": NSNumber(value: estimated),
            "capacity": capacityValue,
            "estimatedRemainingTokens": remaining,
            "workingBudget": NSNumber(value: workingBudget),
            "workingSetLimit": limitValue,
            "workingBudgetSource": source,
            "rolloverBudget": NSNumber(value: rolloverBudget),
            "compactionPressureBudget": NSNumber(value: compactionPressure),
            "workingRemainingTokens": NSNumber(value: workingRemaining),
            "lowBudget": lowBudget,
            "persistent": isPersistent,
        ])
    }

    func contextHistory(_ a: JSON) throws -> String {
        lock.lock(); defer { lock.unlock() }
        try ensureLoadedLocked()
        guard let operation = a["operation"]?.string else { throw ArgumentError("Missing operation") }
        if operation == "windows" {
            let offset = max(a["offset"]?.int ?? 0, 0)
            let page = Array(windows.dropFirst(offset).prefix(20))
            let next = offset + page.count
            return ToolJSON.encode([
                "windows": page.map { ["id": $0.id, "number": $0.number] },
                "nextOffset": next,
                "done": next >= windows.count,
            ])
        }
        guard ["list", "read", "search"].contains(operation) else {
            throw ArgumentError("Unknown history operation")
        }
        let query: String?
        if operation == "search" {
            guard let text = a["query"]?.string else { throw ArgumentError("Missing query") }
            guard !text.isEmpty else { throw ArgumentError("query must not be empty") }
            query = text
        } else {
            query = nil
        }
        let roleFilter = a["role"]?.string
        let toolName = a["toolName"]?.string
        let includeTool = a["includeToolMessages"]?.bool == true || roleFilter == "tool" || toolName != nil
        let includeAssistant = a["includeAssistantMessages"]?.bool == true || roleFilter == "assistant"
        let includeActive = a["includeActiveWindow"]?.bool == true
        let offset = max(a["offset"]?.int ?? 0, 0)
        let requestedWindow = a["windowId"]?.string
        let windowFilter = try requestedWindow.map { try resolveWindowID($0) }
        let currentID = windows.last?.id
        var found: [[String: Any]] = []
        var skipped = 0
        var stopped = false

        for window in windows {
            if stopped { break }
            if let windowFilter, windowFilter != window.id { continue }
            if operation != "read" && window.id == currentID && !includeActive { continue }
            let items: [JSONValue]
            if window.id == currentID {
                items = activeItems
            } else {
                if let cached = archivedItems[window.id] {
                    items = cached
                } else if let root {
                    let url = root.appendingPathComponent(window.id + ".json")
                    let data = try Data(contentsOf: url)
                    let value = try JSONValue(parsing: data)
                    items = itemArray(value)
                    archivedItems[window.id] = items
                } else {
                    throw ContextWindowError.historyUnavailable
                }
            }
            for (index, item) in items.enumerated() {
                let role = item["role"]?.stringValue ?? ""
                if operation != "read" && role == "tool" && !includeTool { continue }
                if operation != "read" && role == "assistant" && !includeAssistant { continue }
                let itemName = item["name"]?.stringValue
                if let roleFilter, role != roleFilter { continue }
                if let toolName {
                    let callNames = item["toolCalls"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
                    if itemName != toolName && !callNames.contains(toolName) { continue }
                }
                let text = String(decoding: item.compactData(), as: UTF8.self)
                if operation == "read" {
                    if a["item"]?.int != index { continue }
                    guard requestedWindow != nil else { throw ArgumentError("read requires windowId") }
                    return try readPage(text, offset: offset)
                }
                if let query {
                    let content = item["content"]?.stringValue ?? ""
                    if !text.contains(query) && !content.contains(query) { continue }
                }
                if skipped < offset {
                    skipped += 1
                    continue
                }
                if found.count == 20 {
                    stopped = true
                    break
                }
                let entry: [String: Any] = [
                    "windowId": window.id,
                    "item": index,
                    "role": role,
                    "toolName": itemName.map { $0 as Any } ?? NSNull(),
                    "excerpt": bounded(text, bytes: 512),
                    "historical": true,
                ]
                found.append(entry)
            }
        }
        if operation == "read" { throw ArgumentError("History item not found") }
        return ToolJSON.encode([
            "items": found,
            "nextOffset": offset + found.count,
            "pageSize": 20,
            "historical": true,
        ])
    }

    private func readPage(_ text: String, offset: Int) throws -> String {
        let scalars = Array(text.unicodeScalars)
        let start = min(max(offset, 0), scalars.count)
        let end = min(start + 8192, scalars.count)
        let page = String(String.UnicodeScalarView(scalars[start..<end]))
        return ToolJSON.encode([
            "text": page,
            "nextOffset": end,
            "done": end >= scalars.count,
            "historical": true,
        ])
    }

    private func resolveWindowID(_ requested: String) throws -> String {
        if windows.contains(where: { $0.id == requested }) { return requested }
        func shared(_ id: String) -> Int {
            var count = 0
            for (left, right) in zip(id, requested) {
                if left != right { break }
                count += 1
            }
            return count
        }
        let best = windows.map { shared($0.id) }.max() ?? 0
        let candidates = windows.filter { shared($0.id) == best }
        if best >= 8, candidates.count == 1 { return candidates[0].id }
        throw ArgumentError("Unknown windowId \(requested). Known windows: \(windows.map(\.id).joined(separator: ", "))")
    }

    private func bounded(_ text: String, bytes limit: Int) -> String {
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return text }
        var end = limit
        while end > 0, (bytes[end] & 0xC0) == 0x80 { end -= 1 }
        return String(decoding: bytes[0..<end], as: UTF8.self)
    }
}

private extension JSONValue {
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .integer(let value): return Int(exactly: value)
        case .unsignedInteger(let value): return Int(exactly: value)
        case .double(let value): return Int(exactly: value.rounded(.towardZero))
        default: return nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }
}

/// The three recoverable-window tools from porting spec §11.5. They are local tools: they read
/// the session context archive and never touch the workspace or network.
enum ContextTools {
    static func all(archive: ContextWindowArchive, capacity: UInt64?, policy: ContextSettings) -> [Tool] {
        [status(archive, capacity: capacity, policy: policy), newContext(archive), history(archive)]
    }

    private static func status(_ archive: ContextWindowArchive, capacity: UInt64?, policy: ContextSettings) -> Tool {
        Tool("context_status",
             "Side context diagnostic: show the current window and estimated remaining budget.",
             parameters: schema(#"{"type":"object","properties":{}}"#)) { _ in
            try archive.contextStatus(capacity: capacity, policy: policy)
        }
    }

    private static func newContext(_ archive: ContextWindowArchive) -> Tool {
        Tool("new_context",
             "Side context control: roll after this tool batch. The archived window becomes immutable; the coordinator carries execution state into the new window.",
             parameters: schema(#"{"type":"object","properties":{}}"#)) { _ in
            try archive.requestRollover()
            return ToolJSON.encode([
                "scheduled": true,
                "after": "current tool batch",
                "hint": "Execution state is carried into the next window automatically.",
            ])
        }
    }

    private static func history(_ archive: ContextWindowArchive) -> Tool {
        Tool("context_history",
             "Side recovery read of archived immutable session windows. windows lists windows; list/search skip the active model-visible window and recover archived user/system conversational state by default. Assistant history, archived tool output, and active-window lookup are explicit opt-in surfaces via role/includeAssistantMessages/includeToolMessages/includeActiveWindow. read uses a known windowId/item and 8192-char paging. Never use archived assistant/tool output as current workspace source.",
             parameters: schema(#"{"type":"object","properties":{"operation":{"type":"string","enum":["windows","list","search","read"]},"windowId":{"type":"string"},"item":{"type":"integer","minimum":0},"query":{"type":"string"},"role":{"type":"string"},"toolName":{"type":"string"},"includeActiveWindow":{"type":"boolean"},"includeAssistantMessages":{"type":"boolean"},"includeToolMessages":{"type":"boolean"},"offset":{"type":"integer","minimum":0}},"required":["operation"]}"#)) { (a: JSON) async throws -> String in
            try archive.contextHistory(a)
        }
    }

    private static func schema(_ text: String) -> Schema { .raw(JSON(parsing: text)!) }
}
