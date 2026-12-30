#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import YeetCore

/// Remote authentication (Rust `RemoteAuthRuntime`), on the same files: `remote/auth.json` holds the argon2id access-key
/// hash and the passkeys in webauthn-rs form, and `remote/sessions.json` the SHA-256 of each browser session token.
public final class RemoteAuth: @unchecked Sendable {
    static let sessionSeconds: UInt64 = 12 * 60 * 60
    static let enrollSeconds: UInt64 = 10 * 60
    static let maxSessions = 256
    static let maxFailures = 10
    static let cookieName = "yeet_remote_session"

    let directory: URL
    let publicOrigin: URL?
    let webauthn: WebAuthn?
    private let lock = NSLock()
    private var document: [String: Any] = [:]
    private var sessions: [String: UInt64] = [:]
    private var enrollments: [String: UInt64] = [:]
    /// Set once a link was issued, so its expiry does not open a server that was started behind it.
    private var enrolling = false
    private var pending: [String: (challenge: [UInt8], enrollment: String?, expires: UInt64)] = [:]
    private var failures: [UInt64] = []
    /// Sessions signed in with a scoped key, apart from `sessions` so an older server never reads them as full access.
    private var scopedSessions: [String: (key: String, expires: UInt64)] = [:]
    private var authStamp = ""
    private var keysStamp = ""
    private var scopedKeys: [RemoteAccessKey] = []
    /// Once authentication was asked for, revoking the last key never opens a running server.
    private var latched = false
    public let keyStore: RemoteAccessKeyStore

    var authPath: URL { directory.appendingPathComponent("auth.json") }
    var sessionsPath: URL { directory.appendingPathComponent("sessions.json") }

    public init(configDirectory: URL, publicOrigin: URL?) throws {
        directory = configDirectory.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.publicOrigin = publicOrigin
        keyStore = RemoteAccessKeyStore(configDirectory: configDirectory)
        webauthn = publicOrigin.flatMap { origin in origin.host.map { WebAuthn(rpID: $0, origin: origin) } }
        if let stored = Self.readJSON(authPath), Self.isAuthDocument(stored) {
            document = stored
        } else if Self.isMissing(authPath) {
            document = ["version": 1, "passkeys": [Any]()]
        } else { // Never read a damaged file as "no key is set": that would let everyone in.
            throw AuthError("\(authPath.path) cannot be read; restore it, or delete it to set up Remote again")
        }
        let now = Self.now
        sessions = ((Self.readJSON(sessionsPath)?["sessions"] as? [String: Any]) ?? [:])
            .compactMapValues { ($0 as? NSNumber)?.uint64Value }.filter { $0.value > now }
        for (token, value) in (Self.readJSON(sessionsPath)?["scoped"] as? [String: [String: Any]]) ?? [:] {
            if let key = value["key"] as? String, let expires = (value["expires"] as? NSNumber)?.uint64Value, expires > now {
                scopedSessions[token] = (key, expires)
            }
        }
        authStamp = Self.stamp(authPath)
        _ = try keyStore.list() // A damaged key file stops the start rather than reading as "no keys".
        if !passkeys.isEmpty && webauthn == nil {
            throw AuthError("Remote has passkeys configured; restart with --origin https://host when not using localhost")
        }
    }

    /// True only when nothing is there. A file that cannot be examined is not missing.
    static func isMissing(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoSuchFile
        }
    }

    static var now: UInt64 { UInt64(Date().timeIntervalSince1970) }

    static func readJSON(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func isAuthDocument(_ object: [String: Any]) -> Bool {
        let key = object["key_hash"], passkeys = object["passkeys"]
        return (key == nil || key is NSNull || key is String) && (passkeys == nil || passkeys is [[String: Any]])
    }

    static func writePrivate(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let temporary = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
        // rename(2), not replaceItemAt: Linux Foundation's replaceItemAt fails when the destination does not exist yet.
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
    }

    private var passkeys: [[String: Any]] { document["passkeys"] as? [[String: Any]] ?? [] }
    private var keyHash: String? { document["key_hash"] as? String }

    private func pruneLocked() {
        let now = Self.now
        enrollments = enrollments.filter { $0.value > now }
        sessions = sessions.filter { $0.value > now }
        scopedSessions = scopedSessions.filter { $0.value.expires > now }
        pending = pending.filter { $0.value.expires > now }
    }

    // MARK: Status

    static func stamp(_ url: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "" }
        return "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(attributes[.size] ?? 0):\(attributes[.systemFileNumber] ?? 0)"
    }

    /// Picks up changes another process (the TUI, `yeet remote`) made to the key files.
    private func reloadLocked() {
        let auth = Self.stamp(authPath)
        if auth != authStamp, let stored = Self.readJSON(authPath), Self.isAuthDocument(stored) {
            authStamp = auth
            if stored["key_hash"] as? String != keyHash { sessions = [:] }
            document = stored
        }
        let keys = Self.stamp(keyStore.path)
        if keys != keysStamp {
            keysStamp = keys
            // An unreadable file keeps authentication on and signs no scoped key in.
            do { scopedKeys = try keyStore.list() } catch { scopedKeys = []; latched = true }
        }
    }

    private func requiredLocked() -> Bool {
        pruneLocked()
        reloadLocked()
        if keyHash != nil || !passkeys.isEmpty || enrolling || !scopedKeys.isEmpty { latched = true }
        return latched
    }

    public var required: Bool { lock.withLock { requiredLocked() } }

    var methods: (key: Bool, passkey: Bool) {
        lock.withLock { _ = requiredLocked(); return (keyHash != nil || !scopedKeys.isEmpty, !passkeys.isEmpty && webauthn != nil) }
    }

    var hasOwnerKey: Bool { lock.withLock { reloadLocked(); return keyHash != nil } }

    static func token(cookie header: String?) -> String? {
        header?.split(separator: ";").lazy.compactMap { pair -> String? in
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            return parts.count == 2 && parts[0] == Self.cookieName ? String(parts[1]) : nil
        }.first
    }

    /// What the cookie's session may do, or nil when it may do nothing.
    func access(cookie header: String?) -> RemoteAccess? {
        lock.withLock {
            guard requiredLocked() else { return .owner }
            guard let token = Self.token(cookie: header) else { return nil }
            let session = Self.sessionKey(token), now = Self.now
            if (sessions[session] ?? 0) > now { return .owner }
            guard let scoped = scopedSessions[session], scoped.expires > now,
                  let key = scopedKeys.first(where: { $0.id == scoped.key }), !key.isExpired(at: now) else { return nil }
            return key.access
        }
    }

    func isAuthorized(cookie header: String?) -> Bool { access(cookie: header) != nil }

    func signOut(cookie header: String?) {
        guard let token = Self.token(cookie: header) else { return }
        lock.withLock {
            let session = Self.sessionKey(token)
            sessions[session] = nil
            scopedSessions[session] = nil
            persistSessionsLocked()
        }
    }

    var clearedCookie: String { "\(Self.cookieName)=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0" }

    /// Browsers send `Origin` on cross-site POSTs and WebSocket upgrades; only this server's own origin may drive it.
    func originAllowed(origin: String?, host: String?) -> Bool {
        guard let origin else { return true }
        guard let url = URL(string: origin), ["http", "https"].contains(url.scheme ?? ""), let originHost = url.host else { return false }
        let authority = url.port.map { "\(originHost):\($0)" } ?? originHost
        if let publicOrigin, let publicHost = publicOrigin.host,
           authority == (publicOrigin.port.map { "\(publicHost):\($0)" } ?? publicHost) { return true }
        if !required { // Without a key, another page on this machine (another port) must not drive it either.
            let brackets = CharacterSet(charactersIn: "[]")
            func bare(_ text: String) -> String { text.lowercased().components(separatedBy: brackets).joined() }
            return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(originHost) && host.map(bare) == bare(authority)
        }
        return host?.lowercased() == authority.lowercased()
    }

    static func sessionKey(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func randomToken(_ prefix: String) -> String {
        prefix + "_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func sessionCookie(_ token: String) -> String {
        let secure = publicOrigin?.scheme == "https" ? "; Secure" : ""
        return "\(Self.cookieName)=\(token); Path=/; HttpOnly; SameSite=Strict; Max-Age=\(Self.sessionSeconds)\(secure)"
    }

    private func persistSessionsLocked() {
        let scoped = scopedSessions.mapValues { ["key": $0.key, "expires": $0.expires] as [String: Any] }
        try? Self.writePrivate(["version": 1, "sessions": sessions, "scoped": scoped] as [String: Any], to: sessionsPath)
    }

    private func issueSessionLocked(key: RemoteAccessKey? = nil) -> String {
        pruneLocked()
        if sessions.count + scopedSessions.count >= Self.maxSessions {
            let oldest = sessions.min { $0.value < $1.value }
            let oldestScoped = scopedSessions.min { $0.value.expires < $1.value.expires }
            if let oldestScoped, oldestScoped.value.expires <= (oldest?.value ?? .max) {
                scopedSessions[oldestScoped.key] = nil
            } else if let oldest {
                sessions[oldest.key] = nil
            }
        }
        let token = Self.randomToken("session")
        let expires = Self.now + Self.sessionSeconds
        if let key {
            scopedSessions[Self.sessionKey(token)] = (key.id, min(expires, key.expiresAt ?? expires))
        } else {
            sessions[Self.sessionKey(token)] = expires
        }
        persistSessionsLocked()
        return token
    }

    // MARK: Access key

    /// Counts a guess before its slow check, so parallel guesses share one limit; a correct key clears the count.
    func takeGuess() -> Bool {
        lock.withLock {
            failures = failures.filter { $0 + 60 > Self.now }
            guard failures.count < Self.maxFailures else { return false }
            failures.append(Self.now)
            return true
        }
    }

    /// A session token for a correct key, nil otherwise.
    func verifyAccessKey(_ key: String) -> String? {
        if let scoped = keyStore.find(secret: key) {
            return lock.withLock {
                reloadLocked()
                failures.removeAll()
                return issueSessionLocked(key: scoped)
            }
        }
        guard let hash = lock.withLock({ reloadLocked(); return keyHash }) else { return nil }
        guard Argon2.verify(key, phc: hash) else { return nil }
        return lock.withLock { failures.removeAll(); return issueSessionLocked() }
    }

    /// Sets a new access key (at least 12 characters) and returns it.
    public func setAccessKey(_ key: String? = nil) throws -> String {
        let value = key ?? Self.randomToken("yeet").replacingOccurrences(of: "yeet_", with: "yeet_")
        guard value.count >= 12 else { throw AuthError("remote access key must be at least 12 characters") }
        var salt = [UInt8](repeating: 0, count: 16)
        for i in salt.indices { salt[i] = UInt8.random(in: 0...255) }
        let hash = Argon2.hash(value, salt: salt)
        try lock.withLock {
            document["key_hash"] = hash
            try Self.writePrivate(document, to: authPath)
            sessions = [:] // A changed key signs every browser out.
            persistSessionsLocked()
        }
        return value
    }

    // MARK: Passkeys

    /// A one-time passkey enrollment link, valid for ten minutes.
    public func issueEnrollment() throws -> String {
        guard let publicOrigin else { throw AuthError("passkeys require --origin https://host when not using localhost") }
        let token = Self.randomToken("enroll")
        lock.withLock { pruneLocked(); enrolling = true; enrollments[token] = Self.now + Self.enrollSeconds }
        var base = publicOrigin.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return "\(base)/enroll?token=\(token)"
    }

    func enrollmentValid(_ token: String) -> Bool {
        lock.withLock { pruneLocked(); return enrollments[token] != nil }
    }

    private func credentialDescriptors() -> [[String: Any]] {
        passkeys.compactMap { ($0["cred"] as? [String: Any])?["cred_id"] as? String }.map { ["type": "public-key", "id": $0] }
    }

    func beginRegistration(_ enrollment: String) throws -> [String: Any] {
        guard let webauthn else { throw AuthError("passkeys are not available without an origin") }
        guard enrollmentValid(enrollment) else { throw AuthError("passkey enrollment token is invalid or expired") }
        let challenge = webauthn.random()
        let transaction = Self.randomToken("reg")
        return lock.withLock {
            if document["passkey_user_id"] as? String == nil { document["passkey_user_id"] = UUID().uuidString.lowercased() }
            // The document is ours, but it is read back from disk: never force-cast a field a
            // tampered or future-format file could have replaced with a non-string.
            let user = (document["passkey_user_id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            let userID = withUnsafeBytes(of: user.uuid) { Array($0) }
            pending[transaction] = (challenge, enrollment, Self.now + Self.enrollSeconds)
            return ["transaction": transaction, "options": ["publicKey": [
                "rp": ["id": webauthn.rpID, "name": "Yeet Remote"],
                "user": ["id": Base64URL.encode(userID), "name": "yeet", "displayName": "Yeet"],
                "challenge": Base64URL.encode(challenge),
                "pubKeyCredParams": [["type": "public-key", "alg": -7]],
                "timeout": 300_000, "attestation": "none", "excludeCredentials": credentialDescriptors(),
                "authenticatorSelection": ["residentKey": "discouraged", "requireResidentKey": false,
                                           "userVerification": "preferred"],
            ] as [String: Any]]]
        }
    }

    func finishRegistration(transaction: String, credential: [String: Any]) throws -> String {
        guard let webauthn else { throw AuthError("passkeys are not available without an origin") }
        guard let state = lock.withLock({ pending.removeValue(forKey: transaction) }), state.expires > Self.now,
              let enrollment = state.enrollment, enrollmentValid(enrollment) else {
            throw AuthError("passkey registration expired")
        }
        let response = credential["response"] as? [String: Any] ?? [:]
        guard let clientData = (response["clientDataJSON"] as? String).flatMap(Base64URL.decode),
              let attestation = (response["attestationObject"] as? String).flatMap(Base64URL.decode) else {
            throw AuthError("the credential is incomplete")
        }
        try webauthn.checkClientData(clientData, type: "webauthn.create", challenge: state.challenge)
        var offset = 0
        guard let authData = try CBOR.decode(attestation, &offset)["authData"]?.bytes else { throw AuthError("no authenticator data") }
        let parsed = try webauthn.parseAuthenticatorData(authData)
        guard let id = parsed.credentialID, let key = parsed.publicKey, key[3]?.integer == -7, key[-1]?.integer == 1,
              let x = key[-2]?.bytes, let y = key[-3]?.bytes, x.count == 32, y.count == 32 else {
            throw AuthError("only ES256 (P-256) passkeys are supported")
        }
        let flags = parsed.flags
        let passkey: [String: Any] = ["cred": [
            "cred_id": Base64URL.encode(id),
            "cred": ["type_": "ES256", "key": ["EC_EC2": ["curve": "SECP256R1", "x": Base64URL.encode(x), "y": Base64URL.encode(y)]]],
            "counter": parsed.counter, "transports": NSNull(), "user_verified": flags & 0x04 != 0,
            "backup_eligible": flags & 0x08 != 0, "backup_state": flags & 0x10 != 0,
            "registration_policy": "preferred",
            "extensions": ["cred_protect": "NotRequested", "hmac_create_secret": "NotRequested", "appid": "NotRequested",
                           "cred_props": "Ignored"],
            "attestation": ["data": "None", "metadata": "None"], "attestation_format": "none",
        ] as [String: Any]]
        return try lock.withLock {
            document["passkeys"] = passkeys + [passkey]
            try Self.writePrivate(document, to: authPath)
            enrollments[enrollment] = nil
            return issueSessionLocked()
        }
    }

    func beginAuthentication() throws -> [String: Any] {
        guard let webauthn else { throw AuthError("passkeys are not available without an origin") }
        let descriptors = lock.withLock { credentialDescriptors() }
        guard !descriptors.isEmpty else { throw AuthError("no passkeys are registered") }
        let challenge = webauthn.random()
        let transaction = Self.randomToken("auth")
        lock.withLock { pruneLocked(); pending[transaction] = (challenge, nil, Self.now + Self.enrollSeconds) }
        return ["transaction": transaction, "options": ["publicKey": [
            "challenge": Base64URL.encode(challenge), "timeout": 300_000, "rpId": webauthn.rpID,
            "allowCredentials": descriptors, "userVerification": "preferred",
        ] as [String: Any]]]
    }

    func finishAuthentication(transaction: String, credential: [String: Any], enrollment: String?) throws -> String {
        guard let webauthn else { throw AuthError("passkeys are not available without an origin") }
        guard let state = lock.withLock({ pending.removeValue(forKey: transaction) }), state.expires > Self.now else {
            throw AuthError("passkey authentication expired")
        }
        let response = credential["response"] as? [String: Any] ?? [:]
        guard let rawID = (credential["rawId"] as? String).flatMap(Base64URL.decode),
              let clientData = (response["clientDataJSON"] as? String).flatMap(Base64URL.decode),
              let authData = (response["authenticatorData"] as? String).flatMap(Base64URL.decode),
              let signature = (response["signature"] as? String).flatMap(Base64URL.decode) else {
            throw AuthError("the credential is incomplete")
        }
        try webauthn.checkClientData(clientData, type: "webauthn.get", challenge: state.challenge)
        let parsed = try webauthn.parseAuthenticatorData(authData)
        return try lock.withLock {
            var keys = passkeys
            guard let index = keys.firstIndex(where: {
                (($0["cred"] as? [String: Any])?["cred_id"] as? String).flatMap(Base64URL.decode) == rawID
            }), var cred = keys[index]["cred"] as? [String: Any],
                let ec = ((cred["cred"] as? [String: Any])?["key"] as? [String: Any])?["EC_EC2"] as? [String: Any],
                let x = (ec["x"] as? String).flatMap(Base64URL.decode), let y = (ec["y"] as? String).flatMap(Base64URL.decode) else {
                throw AuthError("unknown passkey")
            }
            guard WebAuthn.verify(x: x, y: y, signature: signature, authenticatorData: authData, clientData: clientData) else {
                throw AuthError("the passkey signature is invalid")
            }
            let stored = (cred["counter"] as? NSNumber)?.uint32Value ?? 0
            if parsed.counter != 0 || stored != 0 {
                guard parsed.counter > stored else { throw AuthError("the passkey counter went backwards") }
                cred["counter"] = parsed.counter
                keys[index]["cred"] = cred
                document["passkeys"] = keys
                try? Self.writePrivate(document, to: authPath)
            }
            if let enrollment {
                pruneLocked()
                guard enrollments.removeValue(forKey: enrollment) != nil else {
                    throw AuthError("passkey enrollment token is invalid or expired")
                }
            }
            return issueSessionLocked()
        }
    }
}
