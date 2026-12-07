import Foundation

// The sandbox policy a project saves in `.yeet/sandbox.json`. The schema, validation and presets follow the Rust harness
// (`Harness/sandbox.rs` and `Harness/service/settings_support.rs`), so a file written by either side loads in the other.

/// A sandbox policy that is invalid, or a file that cannot be read or written.
public struct SandboxPolicyError: Error, Equatable, Sendable, CustomStringConvertible {
    public let description: String

    init(_ description: String) {
        self.description = description
    }
}

public struct SandboxPolicy: Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case sandboxed, unlimited
    }

    /// Which workspace paths the shell may read.
    public enum WorkspaceRead: Equatable, Sendable {
        case none
        case all
        /// Workspace-relative paths, each a file or a directory.
        case paths(Set<String>)
    }

    public struct NetworkEndpoint: Equatable, Hashable, Sendable {
        public let host: String
        /// Nil allows every port on the host.
        public let port: UInt16?

        public init(host: String, port: UInt16?) {
            self.host = host
            self.port = port
        }
    }

    public struct Limits: Equatable, Sendable {
        public var wallTimeSeconds: UInt64
        public var maxStdoutBytes: UInt64
        public var maxStderrBytes: UInt64
        public var maxMemoryBytes: UInt64
        public var maxProcesses: UInt64

        /// The defaults. Foreground waits already yield to a job handle, so the sandbox does not need a short deadline.
        public static let standard = Limits(
            wallTimeSeconds: 86_400, maxStdoutBytes: 1_048_576, maxStderrBytes: 1_048_576,
            maxMemoryBytes: 536_870_912, maxProcesses: 32)

        /// The built-in limits before November 2026. A saved policy holding exactly these was never tuned, so it loads as
        /// `standard` instead of killing commands after 30 seconds.
        static let legacy = Limits(
            wallTimeSeconds: 30, maxStdoutBytes: 1_048_576, maxStderrBytes: 1_048_576,
            maxMemoryBytes: 536_870_912, maxProcesses: 32)
    }

    public var mode: Mode = .sandboxed
    public var autoApprove = false
    public var workspaceRead: WorkspaceRead = .none
    public var scratchWritable = true
    public var networkAllow: Set<NetworkEndpoint> = []
    public var environment: [String: String] = [:]
    public var secretIDs: Set<String> = []
    public var limits = Limits.standard
    /// Command prefixes the user allowed to run without asking, such as `["cargo", "build"]`.
    public var allowedCommands: Set<[String]> = []

    public init() {}

    /// The defaults with the whole workspace readable.
    public static let balanced: SandboxPolicy = {
        var policy = SandboxPolicy()
        policy.workspaceRead = .all
        return policy
    }()

    /// Unrestricted execution, which is what a missing policy file means.
    public static let unlimited: SandboxPolicy = {
        var policy = SandboxPolicy()
        policy.mode = .unlimited
        policy.autoApprove = true
        policy.workspaceRead = .all
        return policy
    }()

    /// The named presets the Permissions dialog offers, as the Rust settings do.
    public enum Preset: String, CaseIterable, Sendable {
        case safe, balanced, unlimited

        public var policy: SandboxPolicy {
            switch self {
            case .safe:
                SandboxPolicy()
            case .balanced:
                SandboxPolicy.balanced
            case .unlimited:
                SandboxPolicy.unlimited
            }
        }
    }

    /// The preset this policy equals, or nil for a custom policy.
    public var preset: Preset? {
        Preset.allCases.first { $0.policy == self }
    }

    /// Checks the limits, environment, secret ids and command rules, as the Rust store does before saving.
    public func validate() throws {
        try limits.validate()
        try SandboxPolicy.validateEnvironment(environment)
        for id in secretIDs {
            try SandboxPolicy.validateSecretID(id)
        }
        for rule in allowedCommands {
            try SandboxPolicy.validateCommandRule(rule)
        }
    }

    public static func validateEnvironment(_ values: [String: String]) throws {
        for (key, value) in values {
            guard let first = key.utf8.first, first == UInt8(ascii: "_") || isASCIILetter(first),
                  key.utf8.allSatisfy({ $0 == UInt8(ascii: "_") || isASCIILetter($0) || isASCIIDigit($0) })
            else { throw SandboxPolicyError("invalid environment key: \(key)") }
            if value.contains("\0") { throw SandboxPolicyError("invalid environment value for \(key)") }
        }
    }

    public static func validateSecretID(_ value: String) throws {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count),
              bytes.allSatisfy({ isASCIILetter($0) || isASCIIDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") })
        else { throw SandboxPolicyError("invalid secret id: \(value)") }
    }

    /// The shape of an allowed command prefix: one to eight non-empty single-line words.
    public static func validateCommandRule(_ rule: [String]) throws {
        guard (1...8).contains(rule.count) else {
            throw SandboxPolicyError("An allowed command needs one to eight words")
        }
        let valid = rule.allSatisfy { word in
            !word.isEmpty && word.utf8.count <= 256 && !word.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" })
        }
        guard valid else { throw SandboxPolicyError("Allowed command words must be non-empty single-line text") }
    }

    /// A workspace-relative path: no empty, `.` or `..` parts, and no backslash or leading or trailing slash.
    public static func validateRelativePath(_ value: String) throws -> String {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        let valid = !value.isEmpty && value.utf8.count <= 4096 && !value.contains("\0") && !value.contains("\\")
            && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        guard valid else { throw SandboxPolicyError("invalid workspace-relative path: \(value)") }
        return value
    }

    public static func validateHost(_ host: String) throws -> String {
        let lowered = host.lowercased()
        let labels = lowered.split(separator: ".", omittingEmptySubsequences: false)
        let valid = !lowered.isEmpty && lowered.utf8.count <= 253 && !lowered.hasPrefix(".") && !lowered.hasSuffix(".")
            && labels.allSatisfy { label in
                let bytes = Array(label.utf8)
                return (1...63).contains(bytes.count) && isASCIIAlphanumeric(bytes[0]) && isASCIIAlphanumeric(bytes[bytes.count - 1])
                    && bytes.allSatisfy { isASCIIAlphanumeric($0) || $0 == UInt8(ascii: "-") }
            }
        guard valid else { throw SandboxPolicyError("invalid network host: \(host)") }
        return lowered
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
    private static func isASCIIDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool { isASCIILetter(byte) || isASCIIDigit(byte) }
}

extension SandboxPolicy.Limits {
    public func validate() throws {
        guard (1...86_400).contains(wallTimeSeconds) else { throw SandboxPolicyError("invalid wallTimeSeconds") }
        guard (1...67_108_864).contains(maxStdoutBytes) else { throw SandboxPolicyError("invalid maxStdoutBytes") }
        guard (1...67_108_864).contains(maxStderrBytes) else { throw SandboxPolicyError("invalid maxStderrBytes") }
        guard (67_108_864...34_359_738_368).contains(maxMemoryBytes) else { throw SandboxPolicyError("invalid maxMemoryBytes") }
        guard (1...1024).contains(maxProcesses) else { throw SandboxPolicyError("invalid maxProcesses") }
    }
}

/// Reads and writes `.yeet/sandbox.json` for one workspace.
public struct SandboxPolicyStore: Sendable {
    public let workspaceRoot: URL

    /// Resolves the root and requires a directory, as the project settings store does.
    public init(workspaceRoot: URL) throws {
        var isDirectory: ObjCBool = false
        let resolved = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SandboxPolicyError("Sandbox workspace root is not a directory: \(workspaceRoot.path)")
        }
        self.workspaceRoot = resolved
    }

    public var directory: URL { workspaceRoot.appendingPathComponent(".yeet", isDirectory: true) }

    public var fileURL: URL { directory.appendingPathComponent("sandbox.json") }

    /// A missing directory or file loads as `SandboxPolicy.unlimited`, as the Rust store does.
    public func load() throws -> SandboxPolicy {
        guard FileManager.default.fileExists(atPath: directory.path) else { return .unlimited }
        try rejectSymlink(directory)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .unlimited }
        try rejectSymlink(fileURL)
        return try SandboxPolicy.decode(Data(contentsOf: fileURL))
    }

    public func save(_ policy: SandboxPolicy) throws {
        try policy.validate()
        if FileManager.default.fileExists(atPath: directory.path) {
            try rejectSymlink(directory)
        }
        try PrivateFiles.prepareDirectory(directory)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try rejectSymlink(fileURL)
        }
        do {
            try PrivateFiles.replace(
                try policy.encoded(),
                at: fileURL,
                tempName: ".sandbox.json.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp")
        } catch let error as FileWriteError {
            throw SandboxPolicyError(error.description)
        }
    }

    /// Deletes the saved policy. The next load then reads as `SandboxPolicy.unlimited`.
    public func reset() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try rejectSymlink(fileURL)
        try FileManager.default.removeItem(at: fileURL)
    }

    private func rejectSymlink(_ url: URL) throws {
        if PrivateFiles.isSymbolicLink(url) {
            throw SandboxPolicyError("Refusing sandbox policy symlink: \(url.path)")
        }
    }
}

// MARK: - Schema version 1

private let schemaMessage = "Invalid sandbox policy: document does not match version 1 schema"

extension SandboxPolicy {
    /// Decodes a version 1 document. Unknown fields are rejected, `secretIds` is accepted as an alias, a legacy limit
    /// set loads as `standard`, and network endpoints shadowed by a whole-host wildcard are dropped.
    static func decode(_ data: Data) throws -> SandboxPolicy {
        let root = try JSONSerialization.jsonObject(with: data)
        guard let members = root as? [String: Any] else { throw SandboxPolicyError(schemaMessage) }
        try rejectUnknown(members, allowed: ["version", "mode", "autoApprove", "workspaceRead", "scratchWritable",
                                             "networkAllow", "environment", "secretIDs", "secretIds", "limits", "allowedCommands"])
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            throw SandboxPolicyError(schemaMessage)
        }
        guard document.version == 1 else {
            throw SandboxPolicyError("Unsupported sandbox policy version: \(document.version)")
        }
        if let read = members["workspaceRead"] as? [String: Any] {
            try rejectUnknown(read, allowed: ["mode", "paths"])
        }
        for endpoint in members["networkAllow"] as? [Any] ?? [] {
            if let fields = endpoint as? [String: Any] { try rejectUnknown(fields, allowed: ["host", "port"]) }
        }
        if let limits = members["limits"] as? [String: Any] {
            try rejectUnknown(limits, allowed: ["wallTimeSeconds", "maxStdoutBytes", "maxStderrBytes", "maxMemoryBytes", "maxProcesses"])
        }

        var policy = SandboxPolicy()
        policy.mode = document.mode ?? .sandboxed
        policy.autoApprove = document.autoApprove ?? false
        policy.workspaceRead = try document.workspaceRead.value()
        policy.scratchWritable = document.scratchWritable
        policy.networkAllow = Set(try document.networkAllow.map {
            NetworkEndpoint(host: try validateHost($0.host), port: $0.port)
        })
        policy.environment = document.environment
        policy.secretIDs = Set(document.secretIDs)
        policy.allowedCommands = Set(document.allowedCommands ?? [])
        let limits = document.limits.value()
        try limits.validate()
        policy.limits = limits == Limits.legacy ? .standard : limits
        try policy.validate()
        policy.normalizeNetwork()
        return policy
    }

    /// Drops port-specific endpoints whose host is already allowed on every port, as the Rust loader does.
    public mutating func normalizeNetwork() {
        let wildcards = Set(networkAllow.filter { $0.port == nil }.map(\.host))
        networkAllow = networkAllow.filter { $0.port == nil || !wildcards.contains($0.host) }
    }

    /// The saved document as `serde_json::to_string_pretty` prints it in `yeet sandbox`, members in Rust field order.
    public var rendered: JSONValue {
        let read: JSONValue
        switch workspaceRead {
        case .none, .paths([]): read = .object([JSONMember("mode", .string("none"))])
        case .all: read = .object([JSONMember("mode", .string("all"))])
        case .paths(let paths):
            read = .object([JSONMember("mode", .string("paths")),
                            JSONMember("paths", .array(paths.sorted().map { .string($0) }))])
        }
        var members = [
            JSONMember("version", .unsignedInteger(1)),
            JSONMember("mode", .string(mode.rawValue)),
            JSONMember("autoApprove", .bool(autoApprove)),
            JSONMember("workspaceRead", read),
            JSONMember("scratchWritable", .bool(scratchWritable)),
            JSONMember("networkAllow", .array(networkAllow
                .sorted { ($0.host, $0.port ?? 0) < ($1.host, $1.port ?? 0) }
                .map { .object([JSONMember("host", .string($0.host)),
                                JSONMember("port", $0.port.map { .unsignedInteger(UInt64($0)) } ?? .null)]) })),
            JSONMember("environment", .object(environment.keys.sorted().map { JSONMember($0, .string(environment[$0]!)) })),
            JSONMember("secretIDs", .array(secretIDs.sorted().map { .string($0) })),
            JSONMember("limits", .object([
                JSONMember("wallTimeSeconds", .unsignedInteger(limits.wallTimeSeconds)),
                JSONMember("maxStdoutBytes", .unsignedInteger(limits.maxStdoutBytes)),
                JSONMember("maxStderrBytes", .unsignedInteger(limits.maxStderrBytes)),
                JSONMember("maxMemoryBytes", .unsignedInteger(limits.maxMemoryBytes)),
                JSONMember("maxProcesses", .unsignedInteger(limits.maxProcesses)),
            ])),
        ]
        if !allowedCommands.isEmpty {
            members.append(JSONMember("allowedCommands", .array(allowedCommands
                .sorted { $0.lexicographicallyPrecedes($1) }
                .map { .array($0.map { .string($0) }) })))
        }
        return .object(members)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(Document(self))
        data.append(UInt8(ascii: "\n"))
        return data
    }

    private static func rejectUnknown(_ fields: [String: Any], allowed: Set<String>) throws {
        if let extra = fields.keys.first(where: { !allowed.contains($0) }) {
            throw SandboxPolicyError("Invalid sandbox policy: unknown field \(extra)")
        }
    }

    /// The version 1 document. Keys match the Rust serde names.
    private struct Document: Codable {
        var version: UInt64
        var mode: Mode?
        var autoApprove: Bool?
        var workspaceRead: WorkspaceReadDocument
        var scratchWritable: Bool
        var networkAllow: [EndpointDocument]
        var environment: [String: String]
        var secretIDs: [String]
        var limits: LimitsDocument
        var allowedCommands: [[String]]?

        init(_ policy: SandboxPolicy) {
            version = 1
            mode = policy.mode
            autoApprove = policy.autoApprove
            workspaceRead = WorkspaceReadDocument(policy.workspaceRead)
            scratchWritable = policy.scratchWritable
            networkAllow = policy.networkAllow
                .sorted { ($0.host, $0.port ?? 0) < ($1.host, $1.port ?? 0) }
                .map { EndpointDocument(host: $0.host, port: $0.port) }
            environment = policy.environment
            secretIDs = policy.secretIDs.sorted()
            limits = LimitsDocument(policy.limits)
            allowedCommands = policy.allowedCommands.isEmpty
                ? nil
                : policy.allowedCommands.sorted { $0.lexicographicallyPrecedes($1) }
        }

        enum CodingKeys: String, CodingKey {
            case version, mode, autoApprove, workspaceRead, scratchWritable, networkAllow, environment
            case secretIDs, secretIds, limits, allowedCommands
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(UInt64.self, forKey: .version)
            mode = try container.decodeIfPresent(Mode.self, forKey: .mode)
            autoApprove = try container.decodeIfPresent(Bool.self, forKey: .autoApprove)
            workspaceRead = try container.decode(WorkspaceReadDocument.self, forKey: .workspaceRead)
            scratchWritable = try container.decode(Bool.self, forKey: .scratchWritable)
            networkAllow = try container.decode([EndpointDocument].self, forKey: .networkAllow)
            environment = try container.decode([String: String].self, forKey: .environment)
            secretIDs = try container.decodeIfPresent([String].self, forKey: .secretIDs)
                ?? container.decode([String].self, forKey: .secretIds)
            limits = try container.decode(LimitsDocument.self, forKey: .limits)
            allowedCommands = try container.decodeIfPresent([[String]].self, forKey: .allowedCommands)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try container.encode(mode, forKey: .mode)
            try container.encode(autoApprove, forKey: .autoApprove)
            try container.encode(workspaceRead, forKey: .workspaceRead)
            try container.encode(scratchWritable, forKey: .scratchWritable)
            try container.encode(networkAllow, forKey: .networkAllow)
            try container.encode(environment, forKey: .environment)
            try container.encode(secretIDs, forKey: .secretIDs)
            try container.encode(limits, forKey: .limits)
            try container.encodeIfPresent(allowedCommands, forKey: .allowedCommands)
        }
    }

    private struct WorkspaceReadDocument: Codable {
        var mode: String
        var paths: [String]?

        init(_ read: WorkspaceRead) {
            switch read {
            case .none, .paths([]):
                mode = "none"
                paths = nil
            case .all:
                mode = "all"
                paths = nil
            case .paths(let values):
                mode = "paths"
                paths = values.sorted()
            }
        }

        func value() throws -> WorkspaceRead {
            switch mode {
            case "none", "all":
                guard paths == nil else { throw SandboxPolicyError("workspaceRead.paths is only valid for paths mode") }
                return mode == "all" ? .all : .none
            case "paths":
                guard let paths else { throw SandboxPolicyError("workspaceRead.paths is required") }
                guard !paths.isEmpty else { throw SandboxPolicyError("workspaceRead.paths must contain at least one path") }
                return .paths(Set(try paths.map(SandboxPolicy.validateRelativePath)))
            default:
                throw SandboxPolicyError("invalid workspaceRead.mode: \(mode)")
            }
        }
    }

    /// `port` is written as `null` when absent, as serde does for an `Option` without a skip.
    private struct EndpointDocument: Codable {
        var host: String
        var port: UInt16?

        enum CodingKeys: String, CodingKey { case host, port }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(host, forKey: .host)
            try container.encode(port, forKey: .port)
        }
    }

    private struct LimitsDocument: Codable {
        var wallTimeSeconds: UInt64
        var maxStdoutBytes: UInt64
        var maxStderrBytes: UInt64
        var maxMemoryBytes: UInt64
        var maxProcesses: UInt64

        init(_ limits: Limits) {
            wallTimeSeconds = limits.wallTimeSeconds
            maxStdoutBytes = limits.maxStdoutBytes
            maxStderrBytes = limits.maxStderrBytes
            maxMemoryBytes = limits.maxMemoryBytes
            maxProcesses = limits.maxProcesses
        }

        func value() -> Limits {
            Limits(
                wallTimeSeconds: wallTimeSeconds, maxStdoutBytes: maxStdoutBytes, maxStderrBytes: maxStderrBytes,
                maxMemoryBytes: maxMemoryBytes, maxProcesses: maxProcesses)
        }
    }
}
