import Foundation
import YeetCore

/// Who may use the MCP server: the access key, the OAuth clients that registered, and the grants the owner approved.
/// Kept in `<config>/mcpserver/auth.json`, which `yeet mcpserver` commands and the running server both write; tokens and
/// the key are stored only as hashes. Without a key nothing is accepted.
final class MCPAuthStore: @unchecked Sendable {
    struct Key: Codable, Equatable {
        /// `sha256` for a generated key, whose length makes guessing pointless; `argon2` for one the owner chose.
        var kind: String
        var hash: String
    }

    struct Client: Codable, Equatable {
        var name: String
        var redirectURIs: [String]
        var createdAt: Double
    }

    struct Token: Codable, Equatable {
        var hash: String
        var expiresAt: Double
        /// When a refresh token was exchanged for the next one.
        var replacedAt: Double?
    }

    struct Grant: Codable, Equatable {
        var clientID: String
        var clientName: String
        var redirectHost: String
        var resource: String
        var scope: String
        var createdAt: Double
        var refreshedAt: Double
        var access: [Token]
        var refresh: [Token]
    }

    struct State: Codable, Equatable {
        var key: Key?
        var clients: [String: Client] = [:]
        var grants: [String: Grant] = [:]
    }

    struct Issued {
        var access: String
        var refresh: String
        var scope: String
    }

    enum KeyCheck { case accepted, wrong, throttled }

    static let accessLifetime = 3600.0
    static let refreshLifetime = 30 * 86_400.0
    /// A client whose answer got lost, or that refreshed twice at once, may send the old refresh token again this soon.
    static let refreshGrace = 30.0
    static let maxTokens = 16
    static let maxUnapprovedClients = 256
    /// How long a client that registered can count on being remembered while its owner finds the access key.
    static let registrationLife = 900.0
    static let minKeyLength = 12
    static let keyPrefix = "yeet_mcp", accessPrefix = "yeet_at", refreshPrefix = "yeet_rt", codePrefix = "yeet_ac"
    static func isOAuthToken(_ text: String) -> Bool { [accessPrefix, refreshPrefix, codePrefix].contains { text.hasPrefix($0 + "_") } }

    let file: URL
    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var cached: (stamp: Stamp, state: State)?
    /// Slow key checks. The total also bounds how much memory and time Argon2 can be made to use.
    private var guesses = MCPRateLimit(perSource: 10, total: 120, window: 60)
    private var registrations = MCPRateLimit(perSource: 20, total: 256, window: registrationLife)
    /// Digests of keys that were wrong for `hash`, so a client that keeps sending an old key costs nothing.
    private var refused: (hash: String, digests: Set<String>) = ("", [])
    /// The last Argon2 key that verified: the hash it matched and the SHA-256 of the key.
    private var verified: (hash: String, digest: String)?

    init(configDirectory: URL, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) throws {
        let directory = BackgroundService.mcpServer.directory(configDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent("auth.json")
        self.now = now
        _ = try state()
    }

    // MARK: File

    /// Which version of the file was read. Every write replaces the file, so its number changes too.
    private struct Stamp: Equatable { var number: Int; var size: Int; var modified: Date }

    private func stamp() -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
        return Stamp(number: (attributes[.systemFileNumber] as? NSNumber)?.intValue ?? 0,
                     size: (attributes[.size] as? NSNumber)?.intValue ?? 0,
                     modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    /// The current state. A file that cannot be read throws; it never reads as "no key yet", which would let the next start
    /// print a new one.
    func state() throws -> State { try lock.withLock { try load() } }

    private func load() throws -> State {
        guard let stamp = stamp() else {
            if FileManager.default.fileExists(atPath: file.path) { throw damaged("it cannot be read") }
            cached = nil
            return State()
        }
        if let cached, cached.stamp == stamp { return cached.state }
        do {
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            cached = (stamp, state)
            return state
        } catch { throw damaged("\(error)") }
    }

    private func damaged(_ reason: String) -> MCPError {
        MCPError("the MCP server's sign-in file \(file.path) is damaged; move it away to start over (\(reason))")
    }

    /// Reads, changes and writes the file while other Yeet processes wait.
    @discardableResult
    private func change<T>(_ body: (inout State) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let guardFile = try SessionFileLock(file.appendingPathExtension("lock"), exclusive: true)
        defer { withExtendedLifetime(guardFile) {} }
        cached = nil
        let before = try load()
        var state = before
        let result = try body(&state)
        guard state != before else { return result }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        let temporary = file.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw MCPError("could not write \(temporary.path)")
        }
        #if os(Windows)
        if FileManager.default.fileExists(atPath: file.path) { _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary) }
        else { try FileManager.default.moveItem(at: temporary, to: file) }
        #else
        guard rename(temporary.path, file.path) == 0 else { throw MCPError("could not write \(file.path): \(String(cString: strerror(errno)))") }
        #endif
        cached = nil
        return result
    }

    // MARK: Access key

    /// Sets the access key, or makes one, and returns it. Every client approved with the old key is signed out.
    func setKey(_ chosen: String?) throws -> String {
        if let chosen, chosen.count < Self.minKeyLength { throw MCPError("the access key must be at least \(Self.minKeyLength) characters") }
        if let chosen, Self.isOAuthToken(chosen) {
            throw MCPError("the access key cannot start like an OAuth token")
        }
        let key = chosen ?? RemoteAuth.randomToken(Self.keyPrefix)
        var salt = [UInt8](repeating: 0, count: 16)
        for index in salt.indices { salt[index] = .random(in: .min ... .max) }
        let stored = chosen == nil ? Key(kind: "sha256", hash: RemoteAuth.sessionKey(key)) : Key(kind: "argon2", hash: Argon2.hash(key, salt: salt))
        try change { state in
            state.key = stored
            state.grants = [:]
        }
        return key
    }

    var hasKey: Bool { get throws { try state().key != nil } }

    /// Checks a key without the slow hash: nil when only `checkKey` can tell.
    func checkKeyQuickly(_ candidate: String) throws -> Bool? {
        guard let key = try state().key else { return false }
        let digest = RemoteAuth.sessionKey(candidate)
        if key.kind == "sha256" { return Self.same(digest, key.hash) }
        guard key.kind == "argon2" else { return false }
        let known = lock.withLock { verified }
        if let known, known.hash == key.hash, Self.same(known.digest, digest) { return true }
        if candidate.count < Self.minKeyLength || candidate.utf8.count > 1024 { return false }
        return lock.withLock { refused.hash == key.hash && refused.digests.contains(digest) } ? false : nil
    }

    /// Checks a key, slowly for one the owner chose. A guess is counted before the check, so parallel guesses count too.
    func checkKey(_ candidate: String, from source: String = "") throws -> KeyCheck {
        if let quick = try checkKeyQuickly(candidate) { return quick ? .accepted : .wrong }
        guard let key = try state().key else { return .wrong }
        guard lock.withLock({ guesses.take(source, at: now()) }) else { return .throttled }
        guard Argon2.verify(candidate, phc: key.hash) else {
            lock.withLock {
                if refused.hash != key.hash || refused.digests.count >= 256 { refused = (key.hash, []) }
                refused.digests.insert(RemoteAuth.sessionKey(candidate))
            }
            return .wrong
        }
        lock.withLock {
            guesses.forget(source)
            verified = (key.hash, RemoteAuth.sessionKey(candidate))
        }
        return .accepted
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: Clients

    /// Registers a client. Clients nobody approved are forgotten, oldest first, once there are too many, but never while
    /// their owner may still be approving them: nil refuses the new one instead, as when its source registers too often.
    func register(_ client: Client, from source: String = "") throws -> String? {
        guard lock.withLock({ registrations.take(source, at: now()) }) else { return nil }
        let id = RemoteAuth.randomToken("yeet_client")
        return try change { state in
            let approved = Set(state.grants.values.map(\.clientID))
            let unapproved = state.clients.filter { !approved.contains($0.key) }.sorted { $0.value.createdAt < $1.value.createdAt }
            for (old, client) in unapproved.dropLast(Self.maxUnapprovedClients - 1) {
                guard client.createdAt + Self.registrationLife <= now() else { return nil }
                state.clients[old] = nil
            }
            state.clients[id] = client
            return id
        }
    }

    // MARK: Grants

    /// Starts a grant the owner approved, and its first tokens.
    func grant(clientID: String, clientName: String, redirectHost: String, resource: String, scope: String) throws -> (id: String, tokens: Issued) {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        return try change { state in
            state.grants = state.grants.filter { $0.value.refresh.contains { $0.expiresAt > now() } }
            var grant = Grant(clientID: clientID, clientName: clientName, redirectHost: redirectHost, resource: resource, scope: scope,
                              createdAt: now(), refreshedAt: now(), access: [], refresh: [])
            let tokens = issue(&grant)
            state.grants[id] = grant
            return (id, tokens)
        }
    }

    private func issue(_ grant: inout Grant) -> Issued {
        let access = RemoteAuth.randomToken(Self.accessPrefix), refresh = RemoteAuth.randomToken(Self.refreshPrefix)
        grant.access = (grant.access.filter { $0.expiresAt > now() } + [Token(hash: RemoteAuth.sessionKey(access), expiresAt: now() + Self.accessLifetime)]).suffix(Self.maxTokens)
        grant.refresh = (grant.refresh.filter { $0.expiresAt > now() } + [Token(hash: RemoteAuth.sessionKey(refresh), expiresAt: now() + Self.refreshLifetime)]).suffix(Self.maxTokens)
        grant.refreshedAt = now()
        return Issued(access: access, refresh: refresh, scope: grant.scope)
    }

    /// The grant a live access token belongs to.
    func grant(accessToken: String) throws -> (id: String, grant: Grant)? {
        let hash = RemoteAuth.sessionKey(accessToken)
        for (id, grant) in try state().grants where grant.access.contains(where: { $0.hash == hash && $0.expiresAt > now() }) { return (id, grant) }
        return nil
    }

    /// Exchanges a refresh token for new tokens. Nil when it is not valid: an old one that comes back after the grace
    /// period was copied, so it also ends the grant.
    func refresh(_ token: String, clientID: String, resource: String?) throws -> Issued? {
        let hash = RemoteAuth.sessionKey(token)
        return try change { state in
            guard let (id, found) = state.grants.first(where: { $0.value.refresh.contains { $0.hash == hash } }),
                  let index = found.refresh.firstIndex(where: { $0.hash == hash }),
                  found.clientID == clientID, resource == nil || resource == found.resource,
                  found.refresh[index].expiresAt > now() else { return nil }
            var grant = found
            if let replaced = grant.refresh[index].replacedAt, replaced + Self.refreshGrace < now() {
                state.grants[id] = nil
                return nil
            }
            if grant.refresh[index].replacedAt == nil { grant.refresh[index].replacedAt = now() }
            let tokens = issue(&grant)
            state.grants[id] = grant
            return tokens
        }
    }

    /// Ends the grant a token belongs to.
    func revoke(token: String) throws {
        let hash = RemoteAuth.sessionKey(token)
        try change { state in
            state.grants = state.grants.filter { !($0.value.access + $0.value.refresh).contains { $0.hash == hash } }
        }
    }

    /// Ends one grant, or all of them for `all`. Returns how many ended.
    func revoke(grant id: String) throws -> Int {
        try change { state in
            let before = state.grants.count
            if id == "all" { state.grants = [:] } else { state.grants[id] = nil }
            return before - state.grants.count
        }
    }
}
