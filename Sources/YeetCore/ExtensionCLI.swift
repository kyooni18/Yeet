import Foundation

/// A manifest's `entry` block: the command the extension runs and its arguments and environment.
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
            throw CLIError("read \(url.path): \(error.localizedDescription)")
        }
        let manifest: ExtensionManifest
        do {
            manifest = try decode(data)
        } catch {
            throw CLIError("parse \(url.path): \(error)")
        }
        try manifest.validate()
        return manifest
    }

    /// Reads the fields of a manifest. Missing optional fields take the same defaults as serde in `src/extensions.rs`.
    /// A field of the wrong type is an error, and a `null` in place of a value counts as the wrong type.
    static func decode(_ data: Data) throws -> ExtensionManifest {
        let json = try JSONValue(parsing: data)
        guard case .object = json else { throw CLIError("expected a JSON object") }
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
            throw CLIError(
                "unsupported extension schemaVersion \(schemaVersion) (expected \(Self.supportedSchemaVersion))"
            )
        }
        try ExtensionCLI.validateID(id)
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError("extension name must not be empty")
        }
        if version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError("extension version must not be empty")
        }
        if entry.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError("extension entry.command must not be empty")
        }
        var seen = Set<String>()
        for command in commands {
            try ExtensionCLI.validateCommandName(command.name)
            guard seen.insert(asciiLowercased(command.name)).inserted else {
                throw CLIError("duplicate extension command: \(command.name)")
            }
        }
    }
}

/// Where an installed extension lives: the user's config directory, or the workspace's `.yeet/extensions`.
public enum ExtensionScope: String, Equatable, Sendable {
    case global
    case project
}

/// An extension found on disk, with the folder it was read from.
public struct DiscoveredExtension: Equatable, Sendable {
    public let manifest: ExtensionManifest
    public let directory: URL
    public let scope: ExtensionScope
}

/// The `yeet extension` subcommands that work on files: listing, validating, installing and removing. Running an
/// extension needs the runtime host, which is not ported yet.
public struct ExtensionCLI {
    public let config: ConfigStore
    public let workspace: URL

    public init(config: ConfigStore, workspace: URL) {
        self.config = config
        self.workspace = workspace
    }

    /// Runs one subcommand. `arguments` are the words after `extension`, as `run_cli` receives them.
    public func run(_ arguments: [String]) throws -> [String] {
        try config.ensure()
        let rest = Array(arguments.dropFirst())
        switch arguments.first ?? "list" {
        case "list":
            return try list()
        case "path":
            return [globalRoot.path]
        case "validate":
            guard let source = rest.first else { throw CLIError("Usage: yeet extension validate PATH") }
            let (manifest, manifestURL) = try manifestFromSource(URL(fileURLWithPath: source))
            return ["\(manifest.name) \(manifest.version) (\(manifest.id))", manifestURL.path]
        case "install":
            return try install(rest)
        case "remove":
            return try remove(rest)
        default:
            throw CLIError(
                "Usage: yeet extension [list|path|validate PATH|install PATH [--project] [--force]|remove ID [--project]]"
            )
        }
    }

    /// Extensions found in both scopes. A project extension replaces a global one with the same id.
    public func discover() throws -> [String: DiscoveredExtension] {
        var extensions: [String: DiscoveredExtension] = [:]
        try discoverRoot(globalRoot, scope: .global, into: &extensions)
        try discoverRoot(projectRoot, scope: .project, into: &extensions)
        return extensions
    }

    static func validateID(_ id: String) throws {
        let allowed = id.utf8.allSatisfy { isASCIIAlphanumeric($0) || isOneOf($0, "-_.") }
        guard !id.isEmpty, allowed else {
            throw CLIError("invalid extension id \"\(id)\"; use letters, digits, '.', '_' or '-'")
        }
    }

    static func validateCommandName(_ name: String) throws {
        let allowed = name.utf8.allSatisfy { isASCIIAlphanumeric($0) || isOneOf($0, "-_") }
        guard !name.isEmpty, !name.hasPrefix("/"), allowed else {
            throw CLIError(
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

    private var globalRoot: URL {
        config.directory.appendingPathComponent("extensions")
    }

    private var projectRoot: URL {
        workspace.appendingPathComponent(".yeet").appendingPathComponent("extensions")
    }

    private func root(project: Bool) -> URL {
        project ? projectRoot : globalRoot
    }

    private func list() throws -> [String] {
        let extensions = try discover()
        guard !extensions.isEmpty else { return ["No Yeet extensions installed."] }
        return extensions.sorted { utf8Precedes($0.key, $1.key) }.map { entry in
            let manifest = entry.value.manifest
            return [
                manifest.id,
                manifest.version,
                entry.value.scope.rawValue,
                manifest.autoStart ? "auto" : "manual",
                manifest.supportsCurrentPlatform ? "compatible" : "incompatible",
            ].joined(separator: "\t")
        }
    }

    private func install(_ args: [String]) throws -> [String] {
        guard let source = args.first else {
            throw CLIError("Usage: yeet extension install PATH [--project] [--force]")
        }
        let project = args.contains("--project")
        let force = args.contains("--force")
        for value in args.dropFirst() where value != "--project" && value != "--force" {
            throw CLIError("unknown extension install option: \(value)")
        }
        let (manifest, manifestURL) = try manifestFromSource(URL(fileURLWithPath: source))
        let sourceDirectory = manifestURL.deletingLastPathComponent()
        let scopeRoot = root(project: project)
        try FileManager.default.createDirectory(at: scopeRoot, withIntermediateDirectories: true)
        let destination = scopeRoot.appendingPathComponent(manifest.id)
        if FileManager.default.fileExists(atPath: destination.path) {
            guard force else {
                throw CLIError(
                    "extension \(manifest.id) is already installed at \(destination.path); use --force to replace it"
                )
            }
            try FileManager.default.removeItem(at: destination)
        }
        try copyDirectory(sourceDirectory, to: destination)
        return ["Installed \(manifest.name) \(manifest.version) to \(destination.path)"]
    }

    private func remove(_ args: [String]) throws -> [String] {
        guard let id = args.first else { throw CLIError("Usage: yeet extension remove ID [--project]") }
        try Self.validateID(id)
        let project = args.contains("--project")
        for value in args.dropFirst() where value != "--project" {
            throw CLIError("unknown extension remove option: \(value)")
        }
        let destination = root(project: project).appendingPathComponent(id)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw CLIError("extension \(id) is not installed in \(project ? "project" : "global") scope")
        }
        try FileManager.default.removeItem(at: destination)
        return ["Removed extension \(id)"]
    }

    /// A source is either an extension folder or its manifest file.
    private func manifestFromSource(_ source: URL) throws -> (ExtensionManifest, URL) {
        var isDirectory: ObjCBool = false
        let manifestURL: URL
        if FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue {
            manifestURL = source.appendingPathComponent(ExtensionManifest.fileName)
        } else {
            manifestURL = source
        }
        guard manifestURL.lastPathComponent == ExtensionManifest.fileName else {
            throw CLIError(
                "extension source must be a directory containing \(ExtensionManifest.fileName) or the manifest itself"
            )
        }
        return (try ExtensionManifest.load(from: manifestURL), manifestURL)
    }

    private func discoverRoot(
        _ root: URL,
        scope: ExtensionScope,
        into extensions: inout [String: DiscoveredExtension]
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root.path) else { return }
        for name in try fileManager.contentsOfDirectory(atPath: root.path).sorted(by: utf8Precedes) {
            let directory = root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            let manifestURL = directory.appendingPathComponent(ExtensionManifest.fileName)
            var isFile: ObjCBool = false
            guard fileManager.fileExists(atPath: manifestURL.path, isDirectory: &isFile), !isFile.boolValue else {
                continue
            }
            let manifest = try ExtensionManifest.load(from: manifestURL)
            extensions[manifest.id] = DiscoveredExtension(manifest: manifest, directory: directory, scope: scope)
        }
    }

    /// Copies regular files and folders. Symbolic links are skipped, as in `copy_directory`.
    private func copyDirectory(_ source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fileManager.contentsOfDirectory(atPath: source.path) {
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            let type = try fileManager.attributesOfItem(atPath: from.path)[.type] as? FileAttributeType
            if type == .typeDirectory {
                try copyDirectory(from, to: to)
            } else if type == .typeRegular {
                try fileManager.copyItem(at: from, to: to)
            }
        }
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
        throw CLIError("invalid type: `schemaVersion` must be an unsigned 32-bit integer")
    }
}

private func requiredObject(_ object: JSONValue, _ key: String) throws -> JSONValue {
    guard let value = object[key] else { throw CLIError("missing field `\(key)`") }
    guard case .object = value else { throw CLIError("invalid type: `\(key)` must be an object") }
    return value
}

private func requiredString(_ object: JSONValue, _ key: String) throws -> String {
    guard let value = object[key] else { throw CLIError("missing field `\(key)`") }
    return try string(value, key)
}

private func optionalString(_ object: JSONValue, _ key: String) throws -> String? {
    guard let value = object[key] else { return nil }
    return try string(value, key)
}

private func optionalBool(_ object: JSONValue, _ key: String) throws -> Bool? {
    guard let value = object[key] else { return nil }
    guard case .bool(let flag) = value else { throw CLIError("invalid type: `\(key)` must be a boolean") }
    return flag
}

private func optionalStringArray(_ object: JSONValue, _ key: String) throws -> [String]? {
    guard let value = object[key] else { return nil }
    guard case .array(let items) = value else { throw CLIError("invalid type: `\(key)` must be an array") }
    return try items.map { try string($0, key) }
}

private func optionalObjectArray(_ object: JSONValue, _ key: String) throws -> [JSONValue] {
    guard let value = object[key] else { return [] }
    guard case .array(let items) = value else { throw CLIError("invalid type: `\(key)` must be an array") }
    for item in items {
        guard case .object = item else { throw CLIError("invalid type: `\(key)` items must be objects") }
    }
    return items
}

private func optionalStringMap(_ object: JSONValue, _ key: String) throws -> [String: String]? {
    guard let value = object[key] else { return nil }
    guard case .object(let members) = value else { throw CLIError("invalid type: `\(key)` must be an object") }
    var map: [String: String] = [:]
    for member in members {
        map[member.key] = try string(member.value, member.key)
    }
    return map
}

private func string(_ value: JSONValue, _ key: String) throws -> String {
    guard case .string(let text) = value else { throw CLIError("invalid type: `\(key)` must be a string") }
    return text
}
