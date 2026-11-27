import Foundation

/// A `config.json` failure. The text matches the Rust harness messages so CLI output stays the same.
public struct ConfigError: Error, Equatable, CustomStringConvertible {
    public let message: String

    init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// Theme choice in `config.json`. `dark` and `light` fall back to the shared `theme`.
public struct ThemeSettings: Equatable, Sendable {
    public var theme: String?
    public var dark: String?
    public var light: String?
    public var appearance: String?
}

/// Port of `src/config.rs` for `config.json`: model, reasoning level, theme, appearance and context lengths.
///
/// Deliberate differences from Rust:
/// - A malformed file throws and is left untouched. Rust replaces it with defaults on the next write.
/// - `agentGroup` and its legacy `swarm` key are kept as opaque JSON. Normalizing them needs `model.rs`.
/// - Theme writes are not ported. They need `theme_resources` validation.
/// - Reasoning levels exclude Rust's `auto`, per the user's decision.
/// - `sandboxShell` is a new key. Absent or `true` keeps the shell sandbox on; `false` is an explicit opt-out.
///   Rust refuses unsandboxed model shell execution instead (`shell.rs:687`).
/// - Unix modes are 0700 (directory) and 0600 (files). Windows ACLs are not applied yet.
public struct ConfigStore: Sendable {
    /// Accepted reasoning levels. Rust's `REASONING_LEVELS` also has `auto`; the Swift port drops it.
    public static let reasoningLevels = ["low", "medium", "high", "xhigh", "max"]

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public init() {
        self.init(directory: Self.defaultDirectory())
    }

    public var configURL: URL {
        directory.appendingPathComponent("config.json")
    }

    /// Creates the directory, and a default `config.json` when none exists.
    public func ensure() throws {
        try prepareDirectory()
        if FileManager.default.fileExists(atPath: configURL.path) {
            try setPermissions(configURL, mode: 0o600)
        } else {
            try write(ConfigDocument())
        }
    }

    public func model() throws -> String? {
        try read().model
    }

    @discardableResult
    public func setModel(_ value: String) throws -> String {
        let model = try Self.validateModelID(value)
        var document = try read()
        document.version = 1
        document.model = model
        try write(document)
        return model
    }

    public func reasoningLevel() throws -> String? {
        try read().reasoningLevel.flatMap(Self.normalizeReasoningLevel)
    }

    @discardableResult
    public func setReasoningLevel(_ level: String) throws -> String {
        guard let normalized = Self.normalizeReasoningLevel(level) else {
            throw ConfigError("Invalid reasoning level: \(level). Use low, medium, high, xhigh, or max.")
        }
        var document = try read()
        document.version = 1
        document.reasoningLevel = normalized
        try write(document)
        return normalized
    }

    public func themeSettings() throws -> ThemeSettings {
        let document = try read()
        return ThemeSettings(
            theme: document.theme,
            dark: document.themeDark ?? document.theme,
            light: document.themeLight ?? document.theme,
            appearance: document.appearance
        )
    }

    public func setAppearance(_ value: String) throws {
        let appearance = asciiLowercased(value.trimmingCharacters(in: .whitespacesAndNewlines))
        guard ["auto", "dark", "light"].contains(appearance) else {
            throw ConfigError("Appearance must be auto, dark, or light")
        }
        var document = try read()
        document.version = 1
        document.appearance = appearance == "auto" ? nil : appearance
        try write(document)
    }

    /// Whether model shell commands run under the sandbox. Absent means true. `false` is an explicit,
    /// unsandboxed opt-out. Rust has no such key and refuses unsandboxed model shell execution.
    public func sandboxShell() throws -> Bool {
        switch try read().extra["sandboxShell"] {
        case nil: return true
        case .bool(let enabled)?: return enabled
        default: throw ConfigError("config.json field sandboxShell must be true or false")
        }
    }

    @discardableResult
    public func setSandboxShell(_ enabled: Bool) throws -> Bool {
        var document = try read()
        document.version = 1
        document.extra["sandboxShell"] = .bool(enabled)
        try write(document)
        return enabled
    }

    /// Context length for a model. Zero counts as unset, as in Rust.
    public func contextLength(model: String) throws -> UInt64? {
        try read().contextLengths[model].flatMap { $0 > 0 ? $0 : nil }
    }

    /// Nil or zero removes the entry. An empty model id is ignored, as in Rust.
    public func setContextLength(model: String, length: UInt64?) throws {
        guard !model.isEmpty else { return }
        var document = try read()
        if let length, length > 0 {
            document.contextLengths[model] = length
        } else {
            document.contextLengths.removeValue(forKey: model)
        }
        try write(document)
    }

    public func contextLengthOverride(model: String) throws -> UInt64? {
        try read().contextLengthOverrides[model].flatMap { $0 > 0 ? $0 : nil }
    }

    public func setContextLengthOverride(model: String, length: UInt64?) throws {
        guard !model.isEmpty else { return }
        var document = try read()
        if let length, length > 0 {
            document.contextLengthOverrides[model] = length
        } else {
            document.contextLengthOverrides.removeValue(forKey: model)
        }
        try write(document)
    }

    public static func validateModelID(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.firstIndex(of: "/") else {
            throw ConfigError("Invalid model id: \(value). Use provider/model.")
        }
        let provider = trimmed[..<slash]
        let model = trimmed[trimmed.index(after: slash)...]
        guard !provider.isEmpty, !model.isEmpty, !provider.contains(where: \.isWhitespace) else {
            throw ConfigError("Invalid model id: \(value). Use provider/model.")
        }
        return trimmed
    }

    public static func normalizeReasoningLevel(_ value: String) -> String? {
        let normalized = asciiLowercased(value.trimmingCharacters(in: .whitespacesAndNewlines))
        return reasoningLevels.first { $0 == normalized }
    }

    /// Accepts `128000`, `128k`, `1m`, and `_` or `,` separators. Rejects zero and overflow.
    public static func parseContextLength(_ value: String) throws -> UInt64 {
        let compact = asciiLowercased(
            value.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0 != "_" && $0 != "," }
        )
        guard !compact.isEmpty else { throw ConfigError("Context length cannot be empty") }
        var number = Substring(compact)
        var multiplier: UInt64 = 1
        if compact.hasSuffix("k") {
            number = number.dropLast()
            multiplier = 1_000
        } else if compact.hasSuffix("m") {
            number = number.dropLast()
            multiplier = 1_000_000
        }
        guard let base = UInt64(number) else {
            throw ConfigError("Invalid context length: \(value). Use a positive integer such as 128000, 128k, or 1m.")
        }
        let (length, overflow) = base.multipliedReportingOverflow(by: multiplier)
        guard !overflow else { throw ConfigError("Context length is too large: \(value)") }
        guard length > 0 else { throw ConfigError("Context length must be greater than zero") }
        return length
    }

    /// Rust `default_config_directory`: `YEET_CONFIG_DIR`, then a legacy `~/.yeet` (always on macOS),
    /// then the platform config directory (`%APPDATA%\Yeet` on Windows, `$XDG_CONFIG_HOME/yeet` on Linux).
    public static func defaultDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        if let explicit = environment["YEET_CONFIG_DIR"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        let legacy = homeDirectory.appendingPathComponent(".yeet", isDirectory: true)
        #if os(macOS)
        return legacy
        #elseif os(Windows)
        if exists(legacy) { return legacy }
        if let appData = environment["APPDATA"], !appData.isEmpty {
            return URL(fileURLWithPath: appData, isDirectory: true).appendingPathComponent("Yeet", isDirectory: true)
        }
        return legacy
        #else
        if exists(legacy) { return legacy }
        let xdg = environment["XDG_CONFIG_HOME"] ?? ""
        let base = xdg.hasPrefix("/")
            ? URL(fileURLWithPath: xdg, isDirectory: true)
            : homeDirectory.appendingPathComponent(".config", isDirectory: true)
        return base.appendingPathComponent("yeet", isDirectory: true)
        #endif
    }

    private func read() throws -> ConfigDocument {
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return ConfigDocument()
        }
        let data = try Data(contentsOf: configURL)
        let json: JSONValue
        do {
            json = try JSONValue(parsing: data)
        } catch {
            throw ConfigError("Could not parse \(configURL.path): \(error)")
        }
        return try ConfigDocument(json: json)
    }

    private func write(_ document: ConfigDocument) throws {
        try prepareDirectory()
        var data = document.json().prettyData()
        data.append(UInt8(ascii: "\n"))
        let temporary = directory.appendingPathComponent(".config.json.\(ProcessInfo.processInfo.processIdentifier).tmp")
        // Created private from the start, so the contents are never readable by others.
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        ) else {
            throw ConfigError("Could not write \(temporary.path)")
        }
        if FileManager.default.fileExists(atPath: configURL.path) {
            _ = try FileManager.default.replaceItemAt(configURL, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: configURL)
        }
        try setPermissions(configURL, mode: 0o600)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try setPermissions(directory, mode: 0o700)
    }

    private func setPermissions(_ url: URL, mode: Int) throws {
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
        #endif
    }
}

/// `config.json` as typed fields in Rust's declaration order. Unknown keys follow, sorted by UTF-8 bytes,
/// which matches the `BTreeMap` that serde flattens into the Rust struct.
private struct ConfigDocument {
    var version: UInt64 = 1
    var model: String?
    var reasoningLevel: String?
    var theme: String?
    var themeDark: String?
    var themeLight: String?
    var appearance: String?
    var contextLengths: [String: UInt64] = [:]
    var contextLengthOverrides: [String: UInt64] = [:]
    var agentGroup: JSONValue?
    var extra: [String: JSONValue] = [:]

    init() {}

    init(json: JSONValue) throws {
        guard case .object(let members) = json else {
            throw ConfigError("config.json must be a JSON object")
        }
        var fields = Dictionary(uniqueKeysWithValues: members.map { ($0.key, $0.value) })
        switch fields.removeValue(forKey: "version") {
        case nil: version = 1
        case .unsignedInteger(let number)?: version = number
        case .integer(let number)? where number >= 0: version = UInt64(number)
        default: throw ConfigError("config.json field version must be a non-negative integer")
        }
        if version == 0 { version = 1 }
        model = try Self.stringField(fields.removeValue(forKey: "model"), "model")
        reasoningLevel = try Self.stringField(fields.removeValue(forKey: "reasoningLevel"), "reasoningLevel")
        theme = try Self.stringField(fields.removeValue(forKey: "theme"), "theme")
        themeDark = try Self.stringField(fields.removeValue(forKey: "themeDark"), "themeDark")
        themeLight = try Self.stringField(fields.removeValue(forKey: "themeLight"), "themeLight")
        appearance = try Self.stringField(fields.removeValue(forKey: "appearance"), "appearance")
        contextLengths = try Self.lengthMap(fields.removeValue(forKey: "contextLengths"), "contextLengths")
        contextLengthOverrides = try Self.lengthMap(
            fields.removeValue(forKey: "contextLengthOverrides"),
            "contextLengthOverrides"
        )
        // `swarm` is the legacy alias of `agentGroup`. Both at once is an error, as in serde.
        let current = fields.removeValue(forKey: "agentGroup")
        let legacy = fields.removeValue(forKey: "swarm")
        if current != nil, legacy != nil {
            throw ConfigError("config.json has both agentGroup and its legacy swarm key")
        }
        agentGroup = (current ?? legacy).flatMap { $0 == .null ? nil : $0 }
        // Agent mode no longer exists. Do not carry the legacy selector forward.
        fields.removeValue(forKey: "agentMode")
        extra = fields
    }

    func json() -> JSONValue {
        var members = [JSONMember("version", .unsignedInteger(version))]
        if let model { members.append(JSONMember("model", .string(model))) }
        if let reasoningLevel { members.append(JSONMember("reasoningLevel", .string(reasoningLevel))) }
        if let theme { members.append(JSONMember("theme", .string(theme))) }
        if let themeDark { members.append(JSONMember("themeDark", .string(themeDark))) }
        if let themeLight { members.append(JSONMember("themeLight", .string(themeLight))) }
        if let appearance { members.append(JSONMember("appearance", .string(appearance))) }
        if !contextLengths.isEmpty {
            members.append(JSONMember("contextLengths", Self.lengthsJSON(contextLengths)))
        }
        if !contextLengthOverrides.isEmpty {
            members.append(JSONMember("contextLengthOverrides", Self.lengthsJSON(contextLengthOverrides)))
        }
        if let agentGroup { members.append(JSONMember("agentGroup", agentGroup)) }
        for (key, value) in extra.sorted(by: { Self.byteOrder($0.key, $1.key) }) {
            members.append(JSONMember(key, value))
        }
        return .object(members)
    }

    private static func stringField(_ value: JSONValue?, _ key: String) throws -> String? {
        switch value {
        case nil, .null?: return nil
        case .string(let text)?: return text
        default: throw ConfigError("config.json field \(key) must be a string")
        }
    }

    private static func unsignedField(_ value: JSONValue?, _ key: String) throws -> UInt64? {
        switch value {
        case nil, .null?: return nil
        case .unsignedInteger(let number)?: return number
        case .integer(let number)? where number >= 0: return UInt64(number)
        default: throw ConfigError("config.json field \(key) must be a non-negative integer")
        }
    }

    private static func lengthMap(_ value: JSONValue?, _ key: String) throws -> [String: UInt64] {
        guard let value else { return [:] }
        guard case .object(let members) = value else {
            throw ConfigError("config.json field \(key) must be an object")
        }
        var lengths: [String: UInt64] = [:]
        for member in members {
            guard let length = try unsignedField(member.value, key) else {
                throw ConfigError("config.json field \(key) must hold integers")
            }
            lengths[member.key] = length
        }
        return lengths
    }

    private static func lengthsJSON(_ lengths: [String: UInt64]) -> JSONValue {
        .object(lengths.sorted { byteOrder($0.key, $1.key) }.map { JSONMember($0.key, .unsignedInteger($0.value)) })
    }

    private static func byteOrder(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}

/// ASCII-only lowercasing, like Rust `to_ascii_lowercase`. Non-ASCII letters, such as the Kelvin sign, stay as they are.
private func asciiLowercased(_ value: String) -> String {
    var out = ""
    for scalar in value.unicodeScalars {
        if (0x41...0x5A).contains(scalar.value), let lower = Unicode.Scalar(scalar.value + 0x20) {
            out.unicodeScalars.append(lower)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}
