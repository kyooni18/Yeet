import Foundation

/// Port of `src/project_settings.rs`: `.yeet/settings.json` for one workspace. Capabilities, the web backend,
/// context budgets and `openaiFlex` are typed. Other top-level keys are kept, as in Rust.
///
/// Deliberate differences from Rust:
/// - Duplicate keys are accepted, and the last value wins. Rust's typed reader rejects them.
/// - Windows ACLs are not applied yet.
public struct ProjectSettingsError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String

    init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

private let schemaMismatch = ProjectSettingsError("Invalid project settings: document does not match version 1 schema")

/// Web search backend. `serialName` is the on-disk name. `decoding` also accepts serde's aliases.
public enum ServiceBackend: Equatable, Sendable {
    case builtin
    case agentReach
    case searxng
    case mcp

    /// Rust `ServiceBackend::parse` for user input: trims, lowercases ASCII, and accepts more aliases.
    public static func parse(_ value: String) throws -> ServiceBackend {
        switch asciiLowercased(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case "builtin", "internal", "native", "auto", "automatic": return .builtin
        case "agent-reach", "exa": return .agentReach
        case "searxng", "searx": return .searxng
        case "mcp", "external": return .mcp
        case let other:
            throw ProjectSettingsError("Unknown backend '\(other)'; expected auto, agent-reach, searxng, or mcp")
        }
    }

    /// The name written to `settings.json`, serde's kebab-case of the variant.
    public var serialName: String {
        switch self {
        case .builtin: return "builtin"
        case .agentReach: return "agent-reach"
        case .searxng: return "searxng"
        case .mcp: return "mcp"
        }
    }

    /// Reads a stored name the way serde does: the wire names, plus the `auto` and `automatic` aliases.
    static func decoding(_ name: String) -> ServiceBackend? {
        switch name {
        case "builtin", "auto", "automatic": return .builtin
        case "agent-reach": return .agentReach
        case "searxng": return .searxng
        case "mcp": return .mcp
        default: return nil
        }
    }
}

public struct ProjectCapabilities: Equatable, Sendable {
    /// `nil` omits the key, as Rust's `Option` does.
    public var attached: [String]?
    public var disabled: [String] = []

    /// The built-in capability that owns `tool`, as in Rust `tools/spec.rs`. The core file, search, symbol and shell tools
    /// map to their capabilities too, so disabling one hides its tools. Tools no capability owns are always offered.
    /// `skill_run_script` runs through the shell, so it follows `builtin:shell`.
    public static func capability(forTool tool: String) -> String? {
        switch tool {
        case "read_file", "list_files", "view_image": "builtin:file-read"
        case "apply_file_edits": "builtin:file-write"
        case "search_workspace": "builtin:workspace-search"
        case "outline", "find_symbol": "builtin:code-symbols"
        case "run_shell", "shell_job", "skill_run_script": "builtin:shell"
        case "memory_save", "memory_search", "memory_get", "memory_forget": "builtin:memory"
        case "computer_use", "computer_use_reset": "builtin:computer-use"
        case "read_document": "builtin:document-read"
        case "analyze_data": "builtin:data-analysis"
        default: nil
        }
    }

    /// Whether `tool` may be offered and run with `disabled` capabilities, as Rust `ToolCatalog::tool_enabled`.
    public static func toolEnabled(_ tool: String, disabled: [String]) -> Bool {
        guard let id = capability(forTool: tool) else { return true }
        return !disabled.contains(id)
    }

    /// Removed from Yeet. Dropped on load and on save.
    static func isRetired(_ value: String) -> Bool {
        ["lead", "context-mode", "builtin:artifacts"].contains(value)
    }

    mutating func normalize() {
        attached = attached.map { values in uniqueSorted(values.filter { !Self.isRetired($0) }) }
        disabled = uniqueSorted(disabled.filter { !Self.isRetired($0) })
    }
}

public struct WebBackendSettings: Equatable, Sendable {
    public var backend = ServiceBackend.builtin
    public var server = "web"
    /// `nil` omits the key.
    public var searxngURL: String?

    mutating func normalize() {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        server = trimmed.isEmpty ? "web" : trimmed
    }
}

public struct ContextSettings: Equatable, Sendable, Codable {
    /// Explicit working-set cap in tokens. `nil` omits the key.
    public var workingSetTokens: UInt64?
    public var unknownModelTokens: UInt64 = 32_768
    public var warningPercent: UInt64 = 70
    public var rolloverPercent: UInt64 = 90
    /// Opt-in ranked repository outline overlay. Off by default: three-run A/Bs showed no cost win.
    public var repoMap = false

    public func validate() throws {
        let budgetRange: ClosedRange<UInt64> = 4096...2_000_000
        let workingSetOK = workingSetTokens.map { budgetRange.contains($0) } ?? true
        // Written as comparisons, not `1..<rollover`, so a zero rollover cannot trap.
        let warningOK = warningPercent >= 1 && warningPercent < rolloverPercent
        guard workingSetOK, budgetRange.contains(unknownModelTokens), warningOK, (2...90).contains(rolloverPercent) else {
            throw ProjectSettingsError(
                "Invalid context settings: explicit working-set caps and unknown-model budgets must be 4096..2000000 and 0 < warningPercent < rolloverPercent <= 90"
            )
        }
    }
}

public struct ProjectSettings: Equatable, Sendable {
    public var version: UInt64 = 1
    public var capabilities = ProjectCapabilities()
    /// Rust's `Default` is `true`. A file without the key decodes to `false`, as serde does.
    public var openaiFlex = true
    public var web = WebBackendSettings()
    public var context = ContextSettings()
    /// Keys this port does not model. Written after the known keys, in UTF-8 byte order, as Rust's flattened `BTreeMap`.
    public var extra: [String: JSONValue] = [:]

    /// Parses a document the way Rust's typed reader does. Any shape mismatch throws the same message.
    static func decode(_ data: Data) throws -> ProjectSettings {
        guard let json = try? JSONValue(parsing: data) else { throw schemaMismatch }
        var fields = try object(json)
        var settings = ProjectSettings()
        settings.version = try fields.removeValue(forKey: "version").map(unsigned) ?? 1
        if let value = fields.removeValue(forKey: "capabilities") {
            var capabilities = try object(value)
            settings.capabilities.attached = try nullable(capabilities.removeValue(forKey: "attached"), textList)
            if let disabled = capabilities.removeValue(forKey: "disabled") {
                settings.capabilities.disabled = try textList(disabled)
            }
        }
        settings.openaiFlex = try fields.removeValue(forKey: "openaiFlex").map(flag) ?? false
        if let value = fields.removeValue(forKey: "web") {
            var web = try object(value)
            if let backend = web.removeValue(forKey: "backend") {
                settings.web.backend = try serialBackend(backend)
            }
            if let server = web.removeValue(forKey: "server") {
                settings.web.server = try text(server)
            }
            settings.web.searxngURL = try nullable(web.removeValue(forKey: "searxngUrl"), text)
        }
        if let value = fields.removeValue(forKey: "context") {
            var context = try object(value)
            settings.context.workingSetTokens = try nullable(context.removeValue(forKey: "workingSetTokens"), unsigned)
            if let tokens = context.removeValue(forKey: "unknownModelTokens") {
                settings.context.unknownModelTokens = try unsigned(tokens)
            }
            if let warning = context.removeValue(forKey: "warningPercent") {
                settings.context.warningPercent = try unsigned(warning)
            }
            if let rollover = context.removeValue(forKey: "rolloverPercent") {
                settings.context.rolloverPercent = try unsigned(rollover)
            }
            if let repoMap = context.removeValue(forKey: "repoMap") {
                settings.context.repoMap = try flag(repoMap)
            }
        }
        settings.extra = fields
        return settings
    }

    /// Output matches Rust `serde_json::to_vec_pretty`, plus the trailing newline that `save` writes.
    func encoded() -> Data {
        var data = json().prettyData()
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// Known keys in Rust's declaration order, then the extras.
    private func json() -> JSONValue {
        var members = [JSONMember("version", .unsignedInteger(version))]

        var capabilityMembers: [JSONMember] = []
        if let attached = capabilities.attached {
            capabilityMembers.append(JSONMember("attached", Self.strings(attached)))
        }
        capabilityMembers.append(JSONMember("disabled", Self.strings(capabilities.disabled)))
        members.append(JSONMember("capabilities", .object(capabilityMembers)))

        members.append(JSONMember("openaiFlex", .bool(openaiFlex)))

        var webMembers = [
            JSONMember("backend", .string(web.backend.serialName)),
            JSONMember("server", .string(web.server)),
        ]
        if let searxngURL = web.searxngURL {
            webMembers.append(JSONMember("searxngUrl", .string(searxngURL)))
        }
        members.append(JSONMember("web", .object(webMembers)))

        var contextMembers: [JSONMember] = []
        if let workingSetTokens = context.workingSetTokens {
            contextMembers.append(JSONMember("workingSetTokens", .unsignedInteger(workingSetTokens)))
        }
        contextMembers.append(JSONMember("unknownModelTokens", .unsignedInteger(context.unknownModelTokens)))
        contextMembers.append(JSONMember("warningPercent", .unsignedInteger(context.warningPercent)))
        contextMembers.append(JSONMember("rolloverPercent", .unsignedInteger(context.rolloverPercent)))
        contextMembers.append(JSONMember("repoMap", .bool(context.repoMap)))
        members.append(JSONMember("context", .object(contextMembers)))

        for (key, value) in extra.sorted(by: { utf8Precedes($0.key, $1.key) }) {
            members.append(JSONMember(key, value))
        }
        return .object(members)
    }

    private static func strings(_ values: [String]) -> JSONValue {
        .array(values.map { JSONValue.string($0) })
    }
}

/// Reads and writes `.yeet/settings.json` under one workspace root. Port of `ProjectSettingsStore`.
public struct ProjectSettingsStore: Sendable {
    public let workspaceRoot: URL

    /// Resolves the root and requires a directory, as Rust `ProjectSettingsStore::new` does.
    public init(workspaceRoot: URL) throws {
        var isDirectory: ObjCBool = false
        let resolved = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ProjectSettingsError("Project settings workspace root is not a directory: \(workspaceRoot.path)")
        }
        self.workspaceRoot = resolved
    }

    public var directory: URL { workspaceRoot.appendingPathComponent(".yeet", isDirectory: true) }

    public var settingsURL: URL { directory.appendingPathComponent("settings.json") }

    /// Creates `.yeet` (private) and a default `settings.json` when none exists.
    public func ensure() throws {
        try prepareDirectory()
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            try rejectSymlink(settingsURL)
            try PrivateFiles.setMode(settingsURL, 0o600)
        } else {
            try save(ProjectSettings())
        }
    }

    /// A missing file reads as the defaults, so `openaiFlex` is `true` there.
    public func load() throws -> ProjectSettings {
        try prepareDirectory()
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return ProjectSettings() }
        try rejectSymlink(settingsURL)
        var settings = try ProjectSettings.decode(Data(contentsOf: settingsURL))
        if settings.version == 0 { settings.version = 1 }
        settings.capabilities.normalize()
        // Retired built-in memory settings.
        settings.extra.removeValue(forKey: "memory")
        settings.extra.removeValue(forKey: "foundationMemory")
        settings.web.normalize()
        try settings.context.validate()
        return settings
    }

    public func save(_ settings: ProjectSettings) throws {
        try prepareDirectory()
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            try rejectSymlink(settingsURL)
        }
        var normalized = settings
        normalized.version = 1
        normalized.capabilities.normalize()
        normalized.web.normalize()
        try normalized.context.validate()
        do {
            try PrivateFiles.replace(
                normalized.encoded(),
                at: settingsURL,
                tempName: ".settings.json.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp"
            )
        } catch let error as FileWriteError {
            throw ProjectSettingsError(error.description)
        }
    }

    public func saveCapabilities(attached: [String]?, disabled: [String]) throws {
        var settings = try load()
        settings.capabilities = ProjectCapabilities(attached: attached, disabled: disabled)
        try save(settings)
    }

    public func saveOpenAIFlex(_ enabled: Bool) throws {
        var settings = try load()
        settings.openaiFlex = enabled
        try save(settings)
    }

    public func saveWebBackend(_ backend: ServiceBackend, server: String?) throws {
        var settings = try load()
        settings.web.backend = backend
        if let server { settings.web.server = server }
        settings.web.normalize()
        try save(settings)
    }

    private func prepareDirectory() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try rejectSymlink(directory)
        }
        try PrivateFiles.prepareDirectory(directory)
    }

    private func rejectSymlink(_ url: URL) throws {
        if PrivateFiles.isSymbolicLink(url) {
            throw ProjectSettingsError("Refusing project settings symlink: \(url.path)")
        }
    }
}

// MARK: - Decoding helpers. Each throws the schema message on a type mismatch, as serde does.

private func object(_ value: JSONValue) throws -> [String: JSONValue] {
    guard case .object(let members) = value else { throw schemaMismatch }
    return Dictionary(members.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last })
}

/// Absent or `null` gives `nil`. Anything else is decoded.
private func nullable<T>(_ value: JSONValue?, _ decode: (JSONValue) throws -> T) rethrows -> T? {
    guard let value, value != .null else { return nil }
    return try decode(value)
}

private func unsigned(_ value: JSONValue) throws -> UInt64 {
    switch value {
    case .unsignedInteger(let number): return number
    case .integer(let number) where number >= 0: return UInt64(number)
    default: throw schemaMismatch
    }
}

private func flag(_ value: JSONValue) throws -> Bool {
    guard case .bool(let enabled) = value else { throw schemaMismatch }
    return enabled
}

private func text(_ value: JSONValue) throws -> String {
    guard case .string(let string) = value else { throw schemaMismatch }
    return string
}

private func textList(_ value: JSONValue) throws -> [String] {
    guard case .array(let items) = value else { throw schemaMismatch }
    return try items.map(text)
}

private func serialBackend(_ value: JSONValue) throws -> ServiceBackend {
    guard case .string(let name) = value, let backend = ServiceBackend.decoding(name) else { throw schemaMismatch }
    return backend
}

private func uniqueSorted(_ values: [String]) -> [String] {
    Array(Set(values)).sorted(by: utf8Precedes)
}
