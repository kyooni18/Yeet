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

/// One command an extension declares in its manifest.
public struct ExtensionCommand: Equatable, Sendable {
    public var name: String
    public var description: String
}

/// The `extension.json` file of an extension, read with the same defaults and checks as `src/extensions.rs`.
/// A value type: a manifest is data, so copies share nothing and need no locking.
public struct ExtensionManifest: Equatable, Sendable {
    public static let supportedSchemaVersion: UInt32 = 1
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
        return ExtensionManifest(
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
    }

    /// The checks `ExtensionManifest::validate` makes, in the same order.
    public func validate() throws {
        guard schemaVersion == Self.supportedSchemaVersion else {
            throw ExtensionError(
                "unsupported extension schemaVersion \(schemaVersion) (expected \(Self.supportedSchemaVersion))"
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
    guard let value = object["schemaVersion"] else { return ExtensionManifest.supportedSchemaVersion }
    switch value {
    case .integer(let number) where number >= 0 && number <= Int64(UInt32.max):
        return UInt32(number)
    case .unsignedInteger(let number) where number <= UInt64(UInt32.max):
        return UInt32(number)
    default:
        throw ExtensionError("invalid type: `schemaVersion` must be an unsigned 32-bit integer")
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
