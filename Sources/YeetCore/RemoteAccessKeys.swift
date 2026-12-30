#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What a Remote access key may do beyond reading. Reading sessions, files and changes always comes with a key.
public enum RemotePermission: String, CaseIterable, Codable, Sendable {
    case prompt, approve, manage, admin

    public var title: String {
        switch self {
        case .prompt: "Send prompts"
        case .approve: "Approve actions"
        case .manage: "Change settings"
        case .admin: "Manage access keys"
        }
    }

    public var detail: String {
        switch self {
        case .prompt: "Start and stop runs, answer questions, rename sessions"
        case .approve: "Allow shell commands and other gated actions"
        case .manage: "Models, sandbox, capabilities, providers, tasks, delete sessions"
        case .admin: "Create and revoke keys; needs every workspace"
        }
    }
}

/// What one signed-in Remote client may do, and where.
public struct RemoteAccess: Equatable, Sendable {
    /// The scoped key's id, or nil for the owner (owner key, passkey, the local app, or a server without authentication).
    public let keyID: String?
    public let name: String
    public let permissions: Set<RemotePermission>
    /// Resolved folders the client may open, with everything below them. Empty means every workspace.
    public let workspaces: [String]

    public static let owner = RemoteAccess(keyID: nil, name: "Owner", permissions: Set(RemotePermission.allCases), workspaces: [])

    public init(keyID: String?, name: String, permissions: Set<RemotePermission>, workspaces: [String]) {
        self.keyID = keyID
        self.name = name
        self.permissions = permissions
        self.workspaces = workspaces
    }

    public var isRestricted: Bool { !workspaces.isEmpty }

    public func can(_ permission: RemotePermission) -> Bool { permissions.contains(permission) }

    public static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public func allows(path: String) -> Bool {
        guard isRestricted else { return true }
        guard !path.isEmpty else { return false }
        let target = Self.resolved(path)
        return workspaces.contains { target == $0 || target.hasPrefix($0 == "/" ? "/" : $0 + "/") }
    }
}

/// One scoped key. Only the SHA-256 of its secret is kept: the secret is 256 random bits, so a slow password hash adds nothing.
public struct RemoteAccessKey: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var hash: String
    /// The first characters of the secret, to tell keys apart.
    public var hint: String
    public var permissions: [String]
    public var workspaces: [String]
    public var createdAt: UInt64
    public var expiresAt: UInt64?

    public var granted: Set<RemotePermission> { Set(permissions.compactMap(RemotePermission.init(rawValue:))) }
    public var access: RemoteAccess { RemoteAccess(keyID: id, name: name, permissions: granted, workspaces: workspaces) }

    public func isExpired(at now: UInt64 = RemoteAccessKeyStore.now) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

public struct RemoteAccessKeyError: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public var errorDescription: String? { description }
    public init(_ description: String) { self.description = description }
}

/// `remote/keys.json`: the scoped access keys, shared by the Remote server, the TUI and `yeet remote key`.
public struct RemoteAccessKeyStore: Sendable {
    public struct Created: Sendable {
        public let key: RemoteAccessKey
        public let secret: String
        /// Set when this was the first restricted key and nothing else could have managed it: a new full-access key.
        public let ownerSecret: String?
    }

    private struct Document: Codable {
        var version = 1
        var keys: [RemoteAccessKey] = []
    }

    public static let maxKeys = 64
    public static var now: UInt64 { UInt64(Date().timeIntervalSince1970) }
    public let directory: URL
    public var path: URL { directory.appendingPathComponent("keys.json") }

    public init(configDirectory: URL) {
        directory = configDirectory.appendingPathComponent("remote")
    }

    /// Throws for a damaged file, so it is never read as "no keys".
    public func list() throws -> [RemoteAccessKey] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        do { return try JSONDecoder().decode(Document.self, from: Data(contentsOf: path)).keys } catch {
            throw RemoteAccessKeyError("\(path.path) cannot be read; restore it, or delete it to remove every scoped key")
        }
    }

    public static func hash(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func find(secret: String) -> RemoteAccessKey? {
        let digest = Self.hash(secret)
        return (try? list())?.first { $0.hash == digest && !$0.isExpired() }
    }

    /// Whether an owner key or passkey is set up in `auth.json`.
    public var hasOwnerCredential: Bool {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("auth.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["key_hash"] is String || !((object["passkeys"] as? [Any])?.isEmpty ?? true)
    }

    public func create(name: String, permissions: Set<RemotePermission>, workspaces: [String],
                       expiresInDays: Int? = nil) throws -> Created {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64 else { throw RemoteAccessKeyError("give the key a name of at most 64 characters") }
        var folders: [String] = []
        for workspace in workspaces where !workspace.trimmingCharacters(in: .whitespaces).isEmpty {
            let folder = RemoteAccess.resolved(workspace.trimmingCharacters(in: .whitespaces))
            var isDirectory: ObjCBool = false
            guard folder.hasPrefix("/") || folder.dropFirst().hasPrefix(":"),
                  FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw RemoteAccessKeyError("\(workspace) is not a folder")
            }
            if !folders.contains(folder) { folders.append(folder) }
        }
        if permissions.contains(.admin) && !folders.isEmpty {
            throw RemoteAccessKeyError("a key that manages access keys must have every workspace")
        }
        if let expiresInDays, !(1...3650).contains(expiresInDays) { throw RemoteAccessKeyError("expiry must be 1 to 3650 days") }
        return try locked {
            var keys = try list()
            guard keys.count < Self.maxKeys else { throw RemoteAccessKeyError("revoke a key first: \(Self.maxKeys) is the limit") }
            var ownerSecret: String?
            let hasAdmin = hasOwnerCredential || keys.contains { $0.granted.contains(.admin) && !$0.isExpired() }
            if !hasAdmin && !(permissions.contains(.admin) && expiresInDays == nil) {
                let secret = Self.newSecret()
                keys.append(record(secret, name: "Owner", permissions: Set(RemotePermission.allCases), workspaces: [], expiresAt: nil))
                ownerSecret = secret
            }
            let secret = Self.newSecret()
            let key = record(secret, name: name, permissions: permissions, workspaces: folders,
                             expiresAt: expiresInDays.map { Self.now + UInt64($0) * 86_400 })
            keys.append(key)
            try write(keys)
            return Created(key: key, secret: secret, ownerSecret: ownerSecret)
        }
    }

    @discardableResult
    public func revoke(_ id: String) throws -> Bool {
        try locked {
            var keys = try list()
            let count = keys.count
            keys.removeAll { $0.id == id }
            guard keys.count != count else { return false }
            try write(keys)
            return true
        }
    }

    private func record(_ secret: String, name: String, permissions: Set<RemotePermission>, workspaces: [String],
                        expiresAt: UInt64?) -> RemoteAccessKey {
        RemoteAccessKey(id: String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)), name: name,
                        hash: Self.hash(secret), hint: String(secret.prefix(9)),
                        permissions: RemotePermission.allCases.filter(permissions.contains).map(\.rawValue),
                        workspaces: workspaces, createdAt: Self.now, expiresAt: expiresAt)
    }

    static func newSecret() -> String {
        var generator = SystemRandomNumberGenerator()
        return "yeet_" + (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    private func write(_ keys: [RemoteAccessKey]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let temporary = path.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: try encoder.encode(Document(keys: keys)),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw RemoteAccessKeyError("\(temporary.path) cannot be written")
        }
        #if os(Windows)
        _ = try FileManager.default.replaceItemAt(path, withItemAt: temporary)
        #else
        guard rename(temporary.path, path.path) == 0 else { throw RemoteAccessKeyError("\(path.path) cannot be written") }
        #endif
    }

    /// One writer at a time across processes.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        #if !os(Windows)
        let descriptor = open(directory.appendingPathComponent("keys.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else { throw RemoteAccessKeyError("the key store cannot be locked") }
        defer { _ = flock(descriptor, LOCK_UN); close(descriptor) }
        #endif
        return try body()
    }
}
