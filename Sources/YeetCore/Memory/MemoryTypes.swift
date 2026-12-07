import Foundation

/// The kind of a memory record. Raw values are the strings the Rust store writes into its databases.
public enum MemoryKind: String, Equatable, Sendable {
    case explicit
    case wholeSession = "whole-session"
}

/// Where a record is stored. Shared records are visible to model access. Local-only records live in a second database
/// that shared consumers never read.
public enum Privacy: String, Equatable, Sendable {
    case shared
    case localOnly = "local-only"

    /// The attached database that holds records of this privacy level.
    var schema: String {
        self == .shared ? "main" : "protected"
    }
}

/// Scope is assigned by the host, never taken from a model.
public enum MemoryScope: Equatable, Sendable {
    case workspace(String)
    case userGlobal

    /// The string the databases index scope by. User-global records use the empty string.
    var key: String {
        switch self {
        case .workspace(let id): return id
        case .userGlobal: return ""
        }
    }
}

/// What a caller may do with the memory store. Management authority comes only from a locally authorized user-management
/// host. A shared consumer reads and writes shared memory in one workspace.
public struct MemoryAccess: Sendable {
    let workspaceId: String
    let management: Bool

    public static func localManagement(workspaceId: String) throws -> MemoryAccess {
        guard !workspaceId.isEmpty else { throw MemoryError.workspaceIdentityRequired }
        return MemoryAccess(workspaceId: workspaceId, management: true)
    }

    public static func sharedConsumer(workspaceId: String) throws -> MemoryAccess {
        guard !workspaceId.isEmpty else { throw MemoryError.workspaceIdentityRequired }
        return MemoryAccess(workspaceId: workspaceId, management: false)
    }

    func allows(_ scope: MemoryScope, _ privacy: Privacy) -> Bool {
        (privacy == .shared || management)
            && (scope == .userGlobal || scope == .workspace(workspaceId))
    }
}

/// Enablement and profile choices for one kind of memory (Rust `KindSettings`).
public struct MemoryKindSettings: Equatable, Sendable {
    public var enabled: Bool
    public var localOnly: Bool
    public var sharedProfileId: String?
    public var localProfileId: String?

    public init(enabled: Bool = false, localOnly: Bool = false, sharedProfileId: String? = nil, localProfileId: String? = nil) {
        self.enabled = enabled
        self.localOnly = localOnly
        self.sharedProfileId = sharedProfileId
        self.localProfileId = localProfileId
    }
}

/// The per-workspace memory settings. `revision` guards against concurrent edits (Rust `MemorySettings`).
public struct MemorySettings: Equatable, Sendable {
    public var revision: UInt64
    public var explicit: MemoryKindSettings
    public var wholeSession: MemoryKindSettings

    public init(revision: UInt64 = 0, explicit: MemoryKindSettings = MemoryKindSettings(), wholeSession: MemoryKindSettings = MemoryKindSettings()) {
        self.revision = revision
        self.explicit = explicit
        self.wholeSession = wholeSession
    }

    func kind(_ kind: MemoryKind) -> MemoryKindSettings {
        kind == .explicit ? explicit : wholeSession
    }
}

/// Where a whole-session record came from. Source identity is what suppression and re-capture match on.
public struct MemorySource: Equatable, Sendable {
    public var sessionId: String
    public var windowId: String
    public var sourceRevision: String
    public var start: UInt64
    public var end: UInt64

    public init(sessionId: String, windowId: String, sourceRevision: String, start: UInt64, end: UInt64) {
        self.sessionId = sessionId
        self.windowId = windowId
        self.sourceRevision = sourceRevision
        self.start = start
        self.end = end
    }
}

/// One stored memory. Only the store creates these, so its fields are read-only to callers.
public struct MemoryRecord: Equatable, Sendable {
    public internal(set) var id: String
    public internal(set) var revision: UInt64
    public internal(set) var kind: MemoryKind
    public internal(set) var scope: MemoryScope
    public internal(set) var privacy: Privacy
    public internal(set) var text: String
    public internal(set) var tags: [String]
    public internal(set) var source: MemorySource?
    public internal(set) var edited: Bool
    public internal(set) var createdAt: String
    public internal(set) var updatedAt: String
    public internal(set) var indexingStatus: String
}

/// A new memory to store (Rust `SaveMemory`).
public struct SaveMemory: Sendable {
    public let kind: MemoryKind
    public let scope: MemoryScope
    public let privacy: Privacy
    public let text: String
    public let tags: [String]
    public let source: MemorySource?

    public init(kind: MemoryKind, scope: MemoryScope, privacy: Privacy, text: String, tags: [String], source: MemorySource?) {
        self.kind = kind
        self.scope = scope
        self.privacy = privacy
        self.text = text
        self.tags = tags
        self.source = source
    }

    func validate() throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 128 * 1024 else {
            throw MemoryError.invalid("memory text must contain 1..131072 bytes")
        }
        guard tags.count <= 32, tags.allSatisfy({ $0.utf8.count <= 128 }) else {
            throw MemoryError.invalid("invalid memory tags")
        }
        if case .workspace(let id) = scope {
            guard !id.isEmpty, id.utf8.count <= 256 else { throw MemoryError.invalid("invalid workspace identity") }
        }
        guard kind != .wholeSession || source != nil else {
            throw MemoryError.invalid("session memory requires provenance")
        }
        if let source {
            guard !source.sessionId.isEmpty, !source.sourceRevision.isEmpty, source.start <= source.end else {
                throw MemoryError.invalid("invalid source provenance")
            }
        }
    }
}

/// A list request. A limit of zero means the default of 50, and larger limits are clamped to 100.
public struct MemoryFilter: Sendable {
    public var kind: MemoryKind?
    public var privacy: Privacy?
    public var query: String?
    public var after: String?
    public var limit: Int

    public init(kind: MemoryKind? = nil, privacy: Privacy? = nil, query: String? = nil, after: String? = nil, limit: Int = 0) {
        self.kind = kind
        self.privacy = privacy
        self.query = query
        self.after = after
        self.limit = limit
    }
}

public struct MemoryPage: Equatable, Sendable {
    public let records: [MemoryRecord]
    public let nextCursor: String?

    public var json: JSONValue {
        .object([
            JSONMember("records", .array(records.map(\.json))),
            JSONMember("nextCursor", nextCursor.map { JSONValue.string($0) } ?? .null),
        ])
    }
}

/// Memory store failures. Each message matches the Rust store, so the same text reaches the user on either side.
public enum MemoryError: Error, Equatable, CustomStringConvertible {
    /// No SQLite library on this platform. The store is unavailable rather than silently memory-less.
    case unavailable
    case database(String)
    case corrupt(String)
    case invalid(String)
    case notFound
    case revisionConflict
    case scopeDenied
    case disabled
    case sourceSuppressed
    case managementRequired
    case consentRequired
    case invalidBulkSelection
    case queryTooLarge
    case emptySearchQuery
    case protectedCaptureUnavailable
    /// Embedding profiles are not ported yet. Settings that name one are refused, not guessed at.
    case embeddingProfilesUnsupported
    case newerDatabase
    case captureCapacity
    case workspaceIdentityRequired

    public var description: String {
        switch self {
        case .unavailable: return "memory storage is not available on this platform yet"
        case .database(let detail): return "memory database error: \(detail)"
        case .corrupt(let detail): return "corrupt memory record: \(detail)"
        case .invalid(let reason): return reason
        case .notFound: return "memory_not_found"
        case .revisionConflict: return "revision_conflict"
        case .scopeDenied: return "scope_denied"
        case .disabled: return "memory_disabled"
        case .sourceSuppressed: return "source_suppressed"
        case .managementRequired: return "management authorization required"
        case .consentRequired: return "consent_required"
        case .invalidBulkSelection: return "invalid_bulk_selection"
        case .queryTooLarge: return "query_too_large"
        case .emptySearchQuery: return "empty_search_query"
        case .protectedCaptureUnavailable:
            return "protected_capture_unavailable: local-only capture requires guarded local execution"
        case .embeddingProfilesUnsupported: return "embedding profiles are not supported by this build"
        case .newerDatabase: return "memory database requires a newer Yeet version"
        case .captureCapacity: return "session_capture_capacity"
        case .workspaceIdentityRequired: return "workspace identity is required"
        }
    }
}

// MARK: - Stored JSON

/// Parses a stored body. A body that does not parse is corrupt, not a reason to guess at its contents.
func memoryJSON(parsing text: String) throws -> JSONValue {
    do {
        return try JSONValue(parsing: Data(text.utf8))
    } catch {
        throw MemoryError.corrupt("record is not valid JSON")
    }
}

/// The compact form the databases store, with members in declaration order as serde writes them.
func compactText(_ value: JSONValue) -> String {
    String(decoding: value.compactData(), as: UTF8.self)
}

/// Reads the members of one stored JSON object, and fails closed on anything missing or mistyped.
struct MemoryFields {
    private let members: [JSONMember]
    private let name: String

    init(_ value: JSONValue, _ name: String) throws {
        guard case .object(let members) = value else { throw MemoryError.corrupt("\(name) is not an object") }
        self.members = members
        self.name = name
    }

    func value(_ key: String) throws -> JSONValue {
        guard let value = members.first(where: { $0.key == key })?.value else {
            throw MemoryError.corrupt("\(name) is missing \(key)")
        }
        return value
    }

    /// `nil` when the field is absent or null. Optional fields are written as `null`, but a missing one reads the same.
    func optional(_ key: String) -> JSONValue? {
        guard let value = members.first(where: { $0.key == key })?.value, value != .null else { return nil }
        return value
    }

    func string(_ key: String) throws -> String {
        guard case .string(let text) = try value(key) else { throw MemoryError.corrupt("\(name).\(key) is not a string") }
        return text
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = optional(key) else { return nil }
        guard case .string(let text) = value else { throw MemoryError.corrupt("\(name).\(key) is not a string") }
        return text
    }

    func bool(_ key: String) throws -> Bool {
        guard case .bool(let flag) = try value(key) else { throw MemoryError.corrupt("\(name).\(key) is not a boolean") }
        return flag
    }

    func unsigned(_ key: String) throws -> UInt64 {
        switch try value(key) {
        case .integer(let number) where number >= 0:
            return UInt64(number)
        case .unsignedInteger(let number):
            return number
        default:
            throw MemoryError.corrupt("\(name).\(key) is not an unsigned integer")
        }
    }

    func strings(_ key: String) throws -> [String] {
        guard case .array(let items) = try value(key) else { throw MemoryError.corrupt("\(name).\(key) is not an array") }
        return try items.map { item in
            guard case .string(let text) = item else { throw MemoryError.corrupt("\(name).\(key) has a non-string item") }
            return text
        }
    }

    func rawValue<T: RawRepresentable>(_ key: String) throws -> T where T.RawValue == String {
        guard let value = T(rawValue: try string(key)) else { throw MemoryError.corrupt("\(name).\(key) has an unknown value") }
        return value
    }

    /// Settings are deny-unknown-fields in the Rust store, so an unexpected member means a newer or foreign writer.
    func rejectUnknown(_ allowed: Set<String>) throws {
        for member in members where !allowed.contains(member.key) {
            throw MemoryError.corrupt("\(name) has unknown field \(member.key)")
        }
    }
}

extension MemoryScope {
    init(json value: JSONValue) throws {
        let fields = try MemoryFields(value, "memory scope")
        switch try fields.string("kind") {
        case "workspace":
            self = .workspace(try fields.string("workspaceId"))
        case "user-global":
            self = .userGlobal
        default:
            throw MemoryError.corrupt("memory scope has an unknown kind")
        }
    }

    var json: JSONValue {
        switch self {
        case .workspace(let id):
            return .object([JSONMember("kind", .string("workspace")), JSONMember("workspaceId", .string(id))])
        case .userGlobal:
            return .object([JSONMember("kind", .string("user-global"))])
        }
    }
}

extension MemorySource {
    init(json value: JSONValue) throws {
        let fields = try MemoryFields(value, "memory source")
        try fields.rejectUnknown(["sessionId", "windowId", "sourceRevision", "start", "end"])
        self.init(
            sessionId: try fields.string("sessionId"),
            windowId: try fields.string("windowId"),
            sourceRevision: try fields.string("sourceRevision"),
            start: try fields.unsigned("start"),
            end: try fields.unsigned("end"))
    }

    var json: JSONValue {
        .object([
            JSONMember("sessionId", .string(sessionId)),
            JSONMember("windowId", .string(windowId)),
            JSONMember("sourceRevision", .string(sourceRevision)),
            JSONMember("start", .unsignedInteger(start)),
            JSONMember("end", .unsignedInteger(end)),
        ])
    }
}

extension MemoryRecord {
    init(json value: JSONValue) throws {
        let fields = try MemoryFields(value, "memory record")
        self.init(
            id: try fields.string("id"),
            revision: try fields.unsigned("revision"),
            kind: try fields.rawValue("kind"),
            scope: try MemoryScope(json: fields.value("scope")),
            privacy: try fields.rawValue("privacy"),
            text: try fields.string("text"),
            tags: try fields.strings("tags"),
            source: try fields.optional("source").map { try MemorySource(json: $0) },
            edited: try fields.bool("edited"),
            createdAt: try fields.string("createdAt"),
            updatedAt: try fields.string("updatedAt"),
            indexingStatus: try fields.string("indexingStatus"))
    }

    public var json: JSONValue {
        .object([
            JSONMember("id", .string(id)),
            JSONMember("revision", .unsignedInteger(revision)),
            JSONMember("kind", .string(kind.rawValue)),
            JSONMember("scope", scope.json),
            JSONMember("privacy", .string(privacy.rawValue)),
            JSONMember("text", .string(text)),
            JSONMember("tags", .array(tags.map { JSONValue.string($0) })),
            JSONMember("source", source?.json ?? .null),
            JSONMember("edited", .bool(edited)),
            JSONMember("createdAt", .string(createdAt)),
            JSONMember("updatedAt", .string(updatedAt)),
            JSONMember("indexingStatus", .string(indexingStatus)),
        ])
    }
}

extension MemoryKindSettings {
    init(json value: JSONValue) throws {
        let fields = try MemoryFields(value, "memory kind settings")
        try fields.rejectUnknown(["enabled", "localOnly", "sharedProfileId", "localProfileId"])
        self.init(
            enabled: try fields.bool("enabled"),
            localOnly: try fields.bool("localOnly"),
            sharedProfileId: try fields.optionalString("sharedProfileId"),
            localProfileId: try fields.optionalString("localProfileId"))
    }

    var json: JSONValue {
        .object([
            JSONMember("enabled", .bool(enabled)),
            JSONMember("localOnly", .bool(localOnly)),
            JSONMember("sharedProfileId", sharedProfileId.map { JSONValue.string($0) } ?? .null),
            JSONMember("localProfileId", localProfileId.map { JSONValue.string($0) } ?? .null),
        ])
    }
}

extension MemorySettings {
    public init(json value: JSONValue) throws {
        let fields = try MemoryFields(value, "memory settings")
        try fields.rejectUnknown(["revision", "explicit", "wholeSession"])
        self.init(
            revision: try fields.unsigned("revision"),
            explicit: try MemoryKindSettings(json: fields.value("explicit")),
            wholeSession: try MemoryKindSettings(json: fields.value("wholeSession")))
    }

    public var json: JSONValue {
        .object([
            JSONMember("revision", .unsignedInteger(revision)),
            JSONMember("explicit", explicit.json),
            JSONMember("wholeSession", wholeSession.json),
        ])
    }
}
