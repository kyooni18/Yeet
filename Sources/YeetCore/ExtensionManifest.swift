import Foundation

/// Failures from reading, checking, installing and removing extensions. The service layer shows them as they are.
public struct ExtensionError: Error, Equatable, CustomStringConvertible {
    public let message: String

    init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// A manifest's `entry` block: the command the extension runs, with its arguments and environment.
public struct ExtensionEntry: Equatable, Sendable {
    public var command: String
    public var args: [String]
    public var env: [String: String]
}

/// One thing a version 2 extension may do to Yeet.
public enum ExtensionPermission: String, Equatable, Sendable, CaseIterable {
    /// Rewrite or refuse prompts.
    case prompt
    /// Add to the system instructions.
    case context
    /// Change a model call: model, reasoning, limits, offered tools.
    case request
    /// Offer new tools to the model.
    case tools
    /// Refuse or change tool calls and their results.
    case interceptTools = "tools.intercept"
    /// Replace built-in tools, or answer their calls.
    case overrideTools = "tools.override"
    /// Keep a run going after the model stops.
    case `continue`
    /// Write compaction summaries.
    case compaction
    /// Submit prompts and cancel runs.
    case session
}

/// One command an extension declares in its manifest.
public struct ExtensionCommand: Equatable, Sendable {
    public var name: String
    public var description: String
}

/// The `extension.json` file of an extension, read with the same defaults and checks as `src/extensions.rs`.
/// A value type: a manifest is data, so copies share nothing and need no locking.
public struct ExtensionManifest: Equatable, Sendable {
    /// 1 observes runs and answers commands. 2 can also control them, within its `permissions`.
    public static let supportedSchemaVersion: UInt32 = 2
    public static let fileName = "extension.json"

    public var schemaVersion: UInt32
    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var autoStart: Bool
    public var platforms: [String]
    public var events: [String]
    public var commands: [ExtensionCommand]
    public var entry: ExtensionEntry
    /// What a version 2 extension may do. A hook or action outside these is ignored.
    public var permissions: [ExtensionPermission] = []
    /// Default settings, which the user's own (`yeet extension config`) override.
    public var settings: JSONValue = .object([])
    /// A required extension that fails refuses the prompt or the tool call it was asked about, instead of being skipped.
    public var required = false
    public var timeoutSeconds = 10
    public var toolTimeoutSeconds = 600

    /// The platform name manifests compare against, as `current_platform` reports it.
    public static let currentPlatform: String = {
        #if os(macOS)
        return "macos"
        #elseif os(Windows)
        return "windows"
        #elseif os(Linux)
        return "linux"
        #else
        return "unknown"
        #endif
    }()

    public var supportsCurrentPlatform: Bool {
        platforms.isEmpty || platforms.contains { asciiLowercased($0) == asciiLowercased(Self.currentPlatform) }
    }

    /// Reads and checks a manifest file. A read failure, a parse failure and a failed check each throw.
    public static func load(from url: URL) throws -> ExtensionManifest {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ExtensionError("read \(url.path): \(error.localizedDescription)")
        }
        let manifest: ExtensionManifest
        do {
            manifest = try decode(data)
        } catch {
            throw ExtensionError("parse \(url.path): \(error)")
        }
        try manifest.validate()
        return manifest
    }

    /// Reads the fields of a manifest. Missing optional fields take the same defaults as serde in `src/extensions.rs`.
    /// A field of the wrong type is an error, and a `null` in place of a value counts as the wrong type.
    static func decode(_ data: Data) throws -> ExtensionManifest {
        let json = try JSONValue(parsing: data)
        guard case .object = json else { throw ExtensionError("expected a JSON object") }
        let entryValue = try requiredObject(json, "entry")
        var manifest = ExtensionManifest(
            schemaVersion: try schemaVersionField(json),
            id: try requiredString(json, "id"),
            name: try requiredString(json, "name"),
            version: try requiredString(json, "version"),
            description: try optionalString(json, "description") ?? "",
            autoStart: try optionalBool(json, "autoStart") ?? false,
            platforms: try optionalStringArray(json, "platforms") ?? [],
            events: try optionalStringArray(json, "events") ?? ["state"],
            commands: try optionalObjectArray(json, "commands").map { item in
                ExtensionCommand(
                    name: try requiredString(item, "name"),
                    description: try optionalString(item, "description") ?? ""
                )
            },
            entry: ExtensionEntry(
                command: try requiredString(entryValue, "command"),
                args: try optionalStringArray(entryValue, "args") ?? [],
                env: try optionalStringMap(entryValue, "env") ?? [:]
            )
        )
        manifest.permissions = try (optionalStringArray(json, "permissions") ?? []).map { name in
            guard let permission = ExtensionPermission(rawValue: name) else {
                throw ExtensionError("unknown extension permission: \(name)")
            }
            return permission
        }
        if json["settings"] != nil { manifest.settings = try requiredObject(json, "settings") }
        manifest.required = try optionalBool(json, "required") ?? false
        manifest.timeoutSeconds = try optionalSeconds(json, "timeoutSeconds") ?? manifest.timeoutSeconds
        manifest.toolTimeoutSeconds = try optionalSeconds(json, "toolTimeoutSeconds") ?? manifest.toolTimeoutSeconds
        return manifest
    }

    /// The checks `ExtensionManifest::validate` makes, in the same order.
    public func validate() throws {
        guard (1...Self.supportedSchemaVersion).contains(schemaVersion) else {
            throw ExtensionError(
                "unsupported extension schemaVersion \(schemaVersion) (expected 1...\(Self.supportedSchemaVersion))"
            )
        }
        try Self.validateID(id)
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ExtensionError("extension name must not be empty")
        }
        if version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ExtensionError("extension version must not be empty")
        }
        if entry.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ExtensionError("extension entry.command must not be empty")
        }
        var seen = Set<String>()
        for command in commands {
            try Self.validateCommandName(command.name)
            guard seen.insert(asciiLowercased(command.name)).inserted else {
                throw ExtensionError("duplicate extension command: \(command.name)")
            }
        }
    }

    /// Extension ids use letters, digits, '.', '_' or '-'.
    public static func validateID(_ id: String) throws {
        let allowed = id.utf8.allSatisfy { isASCIIAlphanumeric($0) || isOneOf($0, "-_.") }
        guard !id.isEmpty, allowed else {
            throw ExtensionError("invalid extension id \"\(id)\"; use letters, digits, '.', '_' or '-'")
        }
    }

    /// Command names use letters, digits, '_' or '-', and never start with a slash.
    public static func validateCommandName(_ name: String) throws {
        let allowed = name.utf8.allSatisfy { isASCIIAlphanumeric($0) || isOneOf($0, "-_") }
        guard !name.isEmpty, !name.hasPrefix("/"), allowed else {
            throw ExtensionError(
                "invalid extension command \"\(name)\"; use letters, digits, '_' or '-' without a leading slash"
            )
        }
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isOneOf(_ byte: UInt8, _ symbols: String) -> Bool {
        symbols.utf8.contains(byte)
    }
}

private func schemaVersionField(_ object: JSONValue) throws -> UInt32 {
    guard let value = object["schemaVersion"] else { return 1 }
    switch value {
    case .integer(let number) where number >= 0 && number <= Int64(UInt32.max):
        return UInt32(number)
    case .unsignedInteger(let number) where number <= UInt64(UInt32.max):
        return UInt32(number)
    default:
        throw ExtensionError("invalid type: `schemaVersion` must be an unsigned 32-bit integer")
    }
}

private func optionalSeconds(_ object: JSONValue, _ key: String) throws -> Int? {
    guard let value = object[key] else { return nil }
    switch value {
    case .integer(let number) where (1...86_400).contains(number): return Int(number)
    case .unsignedInteger(let number) where (1...86_400).contains(number): return Int(number)
    default: throw ExtensionError("invalid type: `\(key)` must be a number of seconds from 1 to 86400")
    }
}

private func requiredObject(_ object: JSONValue, _ key: String) throws -> JSONValue {
    guard let value = object[key] else { throw ExtensionError("missing field `\(key)`") }
    guard case .object = value else { throw ExtensionError("invalid type: `\(key)` must be an object") }
    return value
}

private func requiredString(_ object: JSONValue, _ key: String) throws -> String {
    guard let value = object[key] else { throw ExtensionError("missing field `\(key)`") }
    return try string(value, key)
}

private func optionalString(_ object: JSONValue, _ key: String) throws -> String? {
    guard let value = object[key] else { return nil }
    return try string(value, key)
}

private func optionalBool(_ object: JSONValue, _ key: String) throws -> Bool? {
    guard let value = object[key] else { return nil }
    guard case .bool(let flag) = value else { throw ExtensionError("invalid type: `\(key)` must be a boolean") }
    return flag
}

private func optionalStringArray(_ object: JSONValue, _ key: String) throws -> [String]? {
    guard let value = object[key] else { return nil }
    guard case .array(let items) = value else { throw ExtensionError("invalid type: `\(key)` must be an array") }
    return try items.map { try string($0, key) }
}

private func optionalObjectArray(_ object: JSONValue, _ key: String) throws -> [JSONValue] {
    guard let value = object[key] else { return [] }
    guard case .array(let items) = value else { throw ExtensionError("invalid type: `\(key)` must be an array") }
    for item in items {
        guard case .object = item else { throw ExtensionError("invalid type: `\(key)` items must be objects") }
    }
    return items
}

private func optionalStringMap(_ object: JSONValue, _ key: String) throws -> [String: String]? {
    guard let value = object[key] else { return nil }
    guard case .object(let members) = value else { throw ExtensionError("invalid type: `\(key)` must be an object") }
    var map: [String: String] = [:]
    for member in members {
        map[member.key] = try string(member.value, member.key)
    }
    return map
}

private func string(_ value: JSONValue, _ key: String) throws -> String {
    guard case .string(let text) = value else { throw ExtensionError("invalid type: `\(key)` must be a string") }
    return text
}
