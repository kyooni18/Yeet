import Foundation

/// How the agent is driven within a session. Raw values are the stored snake_case names.
public enum AgentMode: String, Sendable, Equatable {
    case single
    case adaptive
}

/// How far a session runs without the user. Raw values are the stored snake_case names.
public enum AutonomyMode: String, Sendable, Equatable {
    case manual
    case goal
    case infinite
    case autonomous
}

/// One session as the store persists it.
///
/// The store interprets only the fields it must index or check: identity, timestamps, workspace, and the component
/// split. Harness-owned payloads (messages, runs, debate state, usage) stay opaque `JSONValue`s, so the store never
/// drops or reorders data it does not understand.
public struct StoredSession: Equatable, Sendable {
    public var id: String
    public var title: String
    public var createdAt: SessionTimestamp
    public var updatedAt: SessionTimestamp
    /// Last known location only. Identity is `workspaceId`, which lives in the workspace itself.
    public var workspaceRoot: String
    public var workspaceId: String?
    public var workingDirectory: String?
    public var contextRoots: [String]
    public var model: String
    public var agentMode: AgentMode
    public var autonomyMode: AutonomyMode
    public var tokenUsage: JSONValue
    public var creditUsage: JSONValue
    public var attachedHarnessCapabilities: [String]?
    public var disabledCapabilities: [String]
    public var permissionGrants: [JSONValue]
    public var conversation: [JSONValue]
    public var modelHistory: JSONValue
    public var runs: [JSONValue]
    /// `nil` when the session has no debate. An explicit `null` is normalized to `nil`.
    public var debate: JSONValue?
    public var retainedDebateKnowledge: [JSONValue]

    public init(
        id: String,
        title: String,
        createdAt: SessionTimestamp,
        updatedAt: SessionTimestamp,
        workspaceRoot: String,
        model: String,
        workspaceId: String? = nil,
        workingDirectory: String? = nil,
        contextRoots: [String] = [],
        agentMode: AgentMode = .single,
        autonomyMode: AutonomyMode = .manual,
        tokenUsage: JSONValue = .object([]),
        creditUsage: JSONValue = .integer(0),
        attachedHarnessCapabilities: [String]? = nil,
        disabledCapabilities: [String] = [],
        permissionGrants: [JSONValue] = [],
        conversation: [JSONValue] = [],
        modelHistory: JSONValue = .array([]),
        runs: [JSONValue] = [],
        debate: JSONValue? = nil,
        retainedDebateKnowledge: [JSONValue] = []
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.workspaceRoot = workspaceRoot
        self.workspaceId = workspaceId
        self.workingDirectory = workingDirectory
        self.contextRoots = contextRoots
        self.model = model
        self.agentMode = agentMode
        self.autonomyMode = autonomyMode
        self.tokenUsage = tokenUsage
        self.creditUsage = creditUsage
        self.attachedHarnessCapabilities = attachedHarnessCapabilities
        self.disabledCapabilities = disabledCapabilities
        self.permissionGrants = permissionGrants
        self.conversation = conversation
        self.modelHistory = modelHistory
        self.runs = runs
        if case .null? = debate {
            self.debate = nil
        } else {
            self.debate = debate
        }
        self.retainedDebateKnowledge = retainedDebateKnowledge
    }

    /// The `metadata.json` view: every field except the component payloads, plus the layout version and message count.
    /// Optional and empty fields are omitted, as the Rust store does.
    func metadataValue() -> JSONValue {
        var members: [JSONMember] = [
            JSONMember("version", .integer(Int64(SessionLayout.version))),
            JSONMember("id", .string(id)),
            JSONMember("title", .string(title)),
            JSONMember("createdAt", .string(createdAt.serdeText)),
            JSONMember("updatedAt", .string(updatedAt.serdeText)),
            JSONMember("workspaceRoot", .string(workspaceRoot)),
        ]
        if let workspaceId {
            members.append(JSONMember("workspaceId", .string(workspaceId)))
        }
        if let workingDirectory {
            members.append(JSONMember("workingDirectory", .string(workingDirectory)))
        }
        if !contextRoots.isEmpty {
            members.append(JSONMember("contextRoots", Self.strings(contextRoots)))
        }
        members.append(JSONMember("model", .string(model)))
        members.append(JSONMember("agentMode", .string(agentMode.rawValue)))
        members.append(JSONMember("autonomyMode", .string(autonomyMode.rawValue)))
        members.append(JSONMember("tokenUsage", tokenUsage))
        members.append(JSONMember("creditUsage", creditUsage))
        if let attachedHarnessCapabilities {
            members.append(JSONMember("attachedHarnessCapabilities", Self.strings(attachedHarnessCapabilities)))
        }
        if !disabledCapabilities.isEmpty {
            members.append(JSONMember("disabledCapabilities", Self.strings(disabledCapabilities)))
        }
        if !permissionGrants.isEmpty {
            members.append(JSONMember("permissionGrants", .array(permissionGrants)))
        }
        members.append(JSONMember("messageCount", .integer(Int64(conversation.count))))
        return .object(members)
    }

    /// Every component value this session writes, keyed by component. Absent components are omitted: the debate state
    /// exists only when there is a debate, and retained knowledge only when it is non-empty.
    func componentValues() -> [SessionComponent: JSONValue] {
        var values: [SessionComponent: JSONValue] = [
            .metadata: metadataValue(),
            .conversation: .array(conversation),
            .modelHistory: modelHistory,
            .runs: .array(runs),
        ]
        if !retainedDebateKnowledge.isEmpty {
            values[.retainedKnowledge] = .array(retainedDebateKnowledge)
        }
        if let debate {
            values[.debateState] = debate
        }
        return values
    }

    /// Rebuilds a session from its stored components. Components that were not written come in as `nil`.
    init(
        metadata: JSONValue,
        conversation: JSONValue,
        modelHistory: JSONValue,
        runs: JSONValue?,
        retainedDebateKnowledge: JSONValue?,
        debate: JSONValue?
    ) throws {
        guard case .object = metadata else { throw SessionStoreError.invalidField("metadata") }
        let version = try Self.integer(metadata, "version")
        guard version >= 0, version <= Int64(SessionLayout.version) else {
            throw SessionStoreError.unsupportedSessionVersion(UInt64(max(0, version)))
        }
        self.id = try Self.string(metadata, "id")
        self.title = try Self.string(metadata, "title")
        self.createdAt = try Self.timestamp(metadata, "createdAt")
        self.updatedAt = try Self.timestamp(metadata, "updatedAt")
        self.workspaceRoot = try Self.string(metadata, "workspaceRoot")
        self.workspaceId = try Self.optionalString(metadata, "workspaceId")
        self.workingDirectory = try Self.optionalString(metadata, "workingDirectory")
        self.contextRoots = try Self.optionalStrings(metadata, "contextRoots") ?? []
        self.model = try Self.string(metadata, "model")
        self.agentMode = try Self.mode(metadata, "agentMode", default: .single)
        self.autonomyMode = try Self.mode(metadata, "autonomyMode", default: .manual)
        self.tokenUsage = metadata["tokenUsage"] ?? .object([])
        self.creditUsage = metadata["creditUsage"] ?? .integer(0)
        self.attachedHarnessCapabilities = try Self.optionalStrings(metadata, "attachedHarnessCapabilities")
        // Rust accepted the legacy name `disabledLazyCapabilities` as an alias when reading.
        self.disabledCapabilities = try Self.optionalStrings(metadata, "disabledCapabilities")
            ?? Self.optionalStrings(metadata, "disabledLazyCapabilities") ?? []
        self.permissionGrants = try Self.optionalArray(metadata, "permissionGrants") ?? []

        self.conversation = try Self.array(conversation, "conversation")
        self.modelHistory = modelHistory
        self.runs = try runs.map { try Self.array($0, "runs") } ?? []
        self.retainedDebateKnowledge = try retainedDebateKnowledge.map { try Self.array($0, "debates/knowledge") } ?? []
        if case .null? = debate {
            self.debate = nil
        } else {
            self.debate = debate
        }
    }

    // MARK: - Field decoding

    private static func strings(_ values: [String]) -> JSONValue {
        .array(values.map { JSONValue.string($0) })
    }

    private static func string(_ object: JSONValue, _ key: String) throws -> String {
        guard case .string(let value)? = object[key] else { throw SessionStoreError.invalidField(key) }
        return value
    }

    private static func optionalString(_ object: JSONValue, _ key: String) throws -> String? {
        switch object[key] {
        case nil, .null?: return nil
        case .string(let value)?: return value
        default: throw SessionStoreError.invalidField(key)
        }
    }

    private static func integer(_ object: JSONValue, _ key: String) throws -> Int64 {
        switch object[key] {
        case .integer(let value)?: return value
        case .unsignedInteger(let value)? where value <= UInt64(Int64.max): return Int64(value)
        default: throw SessionStoreError.invalidField(key)
        }
    }

    private static func timestamp(_ object: JSONValue, _ key: String) throws -> SessionTimestamp {
        guard let text = try? string(object, key), let value = SessionTimestamp(rfc3339: text) else {
            throw SessionStoreError.invalidField(key)
        }
        return value
    }

    private static func mode<Mode: RawRepresentable>(
        _ object: JSONValue, _ key: String, default fallback: Mode
    ) throws -> Mode where Mode.RawValue == String {
        guard let raw = try optionalString(object, key) else { return fallback }
        guard let mode = Mode(rawValue: raw) else { throw SessionStoreError.invalidField(key) }
        return mode
    }

    private static func optionalStrings(_ object: JSONValue, _ key: String) throws -> [String]? {
        guard let items = try optionalArray(object, key) else { return nil }
        return try items.map { item in
            guard case .string(let value) = item else { throw SessionStoreError.invalidField(key) }
            return value
        }
    }

    private static func optionalArray(_ object: JSONValue, _ key: String) throws -> [JSONValue]? {
        switch object[key] {
        case nil, .null?: return nil
        case .array(let items)?: return items
        default: throw SessionStoreError.invalidField(key)
        }
    }

    private static func array(_ value: JSONValue, _ name: String) throws -> [JSONValue] {
        guard case .array(let items) = value else { throw SessionStoreError.invalidField(name) }
        return items
    }
}
