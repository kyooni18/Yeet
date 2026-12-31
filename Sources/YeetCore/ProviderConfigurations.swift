import Foundation

/// An OpenAI-compatible endpoint saved in `config.json` under `providers`. It ports
/// `StoredOpenAICompatibleProviderConfiguration` and `normalizeStoredProvider` in `RuntimeSource/src/auth.ts`.
public struct ProviderConfiguration: Equatable, Sendable {
    public var id: String
    public var baseUrl: String
    public var headers: [String: String]?
    public var requireApiKey: Bool?
    /// Nil on a save keeps the list already saved for this id. An empty list clears it.
    public var excludedModels: [String]?

    public init(
        id: String,
        baseUrl: String,
        headers: [String: String]? = nil,
        requireApiKey: Bool? = nil,
        excludedModels: [String]? = nil
    ) {
        self.id = id
        self.baseUrl = baseUrl
        self.headers = headers
        self.requireApiKey = requireApiKey
        self.excludedModels = excludedModels
    }

    /// Validates and trims the fields as the TypeScript harness does. The messages match it.
    public func normalized() throws -> ProviderConfiguration {
        ProviderConfiguration(
            id: try Self.normalizedID(id),
            baseUrl: try Self.normalizedBaseURL(baseUrl),
            headers: try Self.normalizedHeaders(headers),
            requireApiKey: requireApiKey,
            excludedModels: Self.normalizedExcludedModels(excludedModels)
        )
    }

    /// Ids of the built-in providers. A custom endpoint cannot take one of them.
    static let reservedIDs: Set<String> = [
        "openai", "codex-cli", "grok-cli", "anthropic", "antigravity", "gemini", "gemini-web", "mistral", "claude", "claude-api", "claude-code",
        "openrouter", "opencode", "opencode-go", "exaone",
    ]

    private static func normalizedID(_ value: String) throws -> String {
        let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = Array(id.unicodeScalars)
        func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
            default: return false
            }
        }
        guard let first = scalars.first, isAlphanumeric(first),
              scalars.allSatisfy({ isAlphanumeric($0) || $0 == "." || $0 == "_" || $0 == "-" })
        else {
            throw ConfigError("Provider id must use only letters, numbers, '.', '_' or '-' and cannot contain '/'")
        }
        guard !reservedIDs.contains(id) else {
            throw ConfigError("Provider id \(id) is reserved by a built-in provider")
        }
        return id
    }

    private static func normalizedBaseURL(_ value: String) throws -> String {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased()
        else {
            throw ConfigError("Invalid provider base URL: \(value)")
        }
        guard scheme == "http" || scheme == "https" else {
            throw ConfigError("Provider base URL must use http:// or https://")
        }
        guard let host = url.host, !host.isEmpty else {
            throw ConfigError("Provider base URL must include a host")
        }
        guard (url.user ?? "").isEmpty, (url.password ?? "").isEmpty else {
            throw ConfigError("Provider base URL must not embed credentials")
        }
        guard (url.query ?? "").isEmpty, (url.fragment ?? "").isEmpty else {
            throw ConfigError("Provider base URL must not include a query or fragment")
        }
        var text = url.absoluteString
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private static func normalizedHeaders(_ headers: [String: String]?) throws -> [String: String]? {
        guard let headers else { return nil }
        var output: [String: String] = [:]
        for (rawName, rawValue) in headers.sorted(by: { utf8Precedes($0.key, $1.key) }) {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw ConfigError("Provider header names must not be empty") }
            guard !containsLineBreak(name), !containsLineBreak(rawValue) else {
                throw ConfigError("Provider header \(name) must not contain line breaks")
            }
            output[name] = rawValue
        }
        return output.isEmpty ? nil : output
    }

    private static func containsLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
    }

    private static func normalizedExcludedModels(_ models: [String]?) -> [String]? {
        guard let models else { return nil }
        let trimmed = Set(models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return trimmed.isEmpty ? nil : trimmed.sorted(by: utf8Precedes)
    }
}

extension ConfigStore {
    /// The saved OpenAI-compatible endpoints, sorted by id. A malformed hand-edited entry is skipped, so it cannot stop
    /// startup, as in the TypeScript harness. Saving through `setProviderConfiguration` validates the entry.
    public func providerConfigurations() throws -> [ProviderConfiguration] {
        guard case .object(let members)? = try read().extra["providers"] else { return [] }
        let saved: [ProviderConfiguration] = members.compactMap { member in
            guard case .object(let fields) = member.value,
                  case .string(let baseUrl)? = fields.first(where: { $0.key == "baseUrl" })?.value
            else { return nil }
            var headers: [String: String]?
            if case .object(let pairs)? = fields.first(where: { $0.key == "headers" })?.value {
                headers = Dictionary(uniqueKeysWithValues: pairs.compactMap { pair in
                    if case .string(let text) = pair.value { return (pair.key, text) }
                    return nil
                })
            }
            var requireApiKey: Bool?
            if case .bool(let flag)? = fields.first(where: { $0.key == "requireApiKey" })?.value {
                requireApiKey = flag
            }
            var excludedModels: [String]?
            if case .array(let items)? = fields.first(where: { $0.key == "excludedModels" })?.value {
                excludedModels = items.compactMap { item in
                    if case .string(let text) = item { return text }
                    return nil
                }
            }
            let id: String
            if case .string(let text)? = fields.first(where: { $0.key == "id" })?.value {
                id = text
            } else {
                id = member.key
            }
            return try? ProviderConfiguration(
                id: id,
                baseUrl: baseUrl,
                headers: headers,
                requireApiKey: requireApiKey,
                excludedModels: excludedModels
            ).normalized()
        }
        return saved.sorted { $0.id.localizedCompare($1.id) == .orderedAscending }
    }

    /// Saves an endpoint, replacing any endpoint with the same id, and returns the normalized form. When the input has no
    /// `excludedModels`, the list already saved for the id is kept.
    public func setProviderConfiguration(_ provider: ProviderConfiguration) throws -> ProviderConfiguration {
        var candidate = provider
        if candidate.excludedModels == nil {
            let id = provider.id.trimmingCharacters(in: .whitespacesAndNewlines)
            candidate.excludedModels = try providerConfigurations().first { $0.id == id }?.excludedModels
        }
        let saved = try candidate.normalized()
        var document = try read()
        var members: [JSONMember] = []
        if case .object(let existing)? = document.extra["providers"] {
            members = existing
        }
        let entry = Self.providerJSON(saved)
        if let index = members.firstIndex(where: { $0.key == saved.id }) {
            members[index] = JSONMember(saved.id, entry)
        } else {
            members.append(JSONMember(saved.id, entry))
        }
        document.extra["providers"] = .object(members)
        try write(document)
        return saved
    }

    /// Removes an endpoint and the key saved for it. Returns false when no endpoint has the id.
    public func removeProviderConfiguration(id: String) throws -> Bool {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw ConfigError("Provider id is required") }
        var document = try read()
        guard case .object(var members)? = document.extra["providers"],
              let index = members.firstIndex(where: { $0.key == id })
        else {
            return false
        }
        members.remove(at: index)
        document.extra["providers"] = members.isEmpty ? nil : .object(members)
        try write(document)
        try removeCredentialRecord(provider: id)
        return true
    }

    private static func providerJSON(_ provider: ProviderConfiguration) -> JSONValue {
        var members = [JSONMember("id", .string(provider.id)), JSONMember("baseUrl", .string(provider.baseUrl))]
        if let headers = provider.headers {
            let pairs = headers.sorted { utf8Precedes($0.key, $1.key) }.map { JSONMember($0.key, .string($0.value)) }
            members.append(JSONMember("headers", .object(pairs)))
        }
        if let requireApiKey = provider.requireApiKey {
            members.append(JSONMember("requireApiKey", .bool(requireApiKey)))
        }
        if let excluded = provider.excludedModels {
            members.append(JSONMember("excludedModels", .array(excluded.map { JSONValue.string($0) })))
        }
        return .object(members)
    }

    /// Drops the saved key for `provider` from `credentials.json`, as the bridge's logout does. A missing file or entry is
    /// left alone.
    private func removeCredentialRecord(provider: String) throws {
        let url = directory.appendingPathComponent("credentials.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard case .object(var members) = try JSONValue(parsing: Data(contentsOf: url)),
              let index = members.firstIndex(where: { $0.key == "providers" }),
              case .object(var providers) = members[index].value,
              let entry = providers.firstIndex(where: { $0.key == provider })
        else {
            return
        }
        providers.remove(at: entry)
        members[index] = JSONMember("providers", .object(providers))
        var data = JSONValue.object(members).prettyData()
        data.append(UInt8(ascii: "\n"))
        do {
            try PrivateFiles.replace(data, at: url, tempName: ".credentials.json.\(ProcessInfo.processInfo.processIdentifier).tmp")
        } catch let error as FileWriteError {
            throw ConfigError(error.description)
        }
    }
}
