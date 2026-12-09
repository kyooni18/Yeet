#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Windows)
import WinSDK
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import GenericAI

/// Bearer tokens for HTTP MCP servers in `<config>/mcp-credentials.json`, and the OAuth (PKCE, loopback redirect) sign-in
/// that obtains them, as `RuntimeSource/src/mcp-auth.ts`.
public struct MCPAuth: Sendable {
    public let file: URL

    public init(configDirectory: URL) {
        file = configDirectory.appendingPathComponent("mcp-credentials.json")
    }

    /// Only HTTPS, or HTTP to a loopback host, without user info.
    static func secureURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), url.user == nil, url.password == nil,
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host ?? "")) else {
            throw MCPError("MCP authentication requires HTTPS (or loopback HTTP)")
        }
        return url
    }

    func read() -> [String: JSON] {
        guard let data = try? Data(contentsOf: file), let json = JSON(parsing: String(decoding: data, as: UTF8.self)),
              case .object(let object) = json else { return [:] }
        return object
    }

    /// Stores `credential` under `name`, or forgets the server when it is nil.
    public func save(_ name: String, credential: JSON?) throws {
        var data = read()
        if let credential {
            _ = try Self.secureURL(credential["url"]?.string ?? "")
            data[name] = credential
        } else {
            data.removeValue(forKey: name)
        }
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent("mcp-credentials.json.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: Data(JSON.object(data).jsonString.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw MCPError("Could not write \(file.path)")
        }
        try replaceFile(file, with: temporary)
    }

    /// The token for `name` when it was issued for `url`, refreshed first when it expires within 30 seconds.
    public func bearer(_ name: String, url: String) async throws -> String? {
        guard var credential = read()[name], credential["url"]?.string == url, let token = credential["access_token"]?.string else { return nil }
        _ = try Self.secureURL(url)
        if let expires = credential["expires_at"]?.double, expires <= Date().timeIntervalSince1970 * 1000 + 30_000 {
            guard let refresh = credential["refresh_token"]?.string, let endpoint = credential["token_endpoint"]?.string,
                  let client = credential["client_id"]?.string else {
                throw MCPError("Run yeet mcp login \(name) again: token expired")
            }
            var refreshed = try await Self.token(endpoint, ["grant_type": "refresh_token", "refresh_token": refresh,
                                                            "client_id": client, "resource": url], url: url, clientID: client)
            if refreshed["refresh_token"] == nil { refreshed["refresh_token"] = .string(refresh) }
            credential = refreshed
            try save(name, credential: credential)
            return credential["access_token"]?.string
        }
        return token
    }

    /// Adds `Authorization: Bearer` to each HTTP server that has a stored token. A server whose token cannot be refreshed
    /// is left without it, so it reports the server's own authentication error.
    public func authorize(_ servers: [MCPServerConfiguration]) async -> [MCPServerConfiguration] {
        var output: [MCPServerConfiguration] = []
        for var server in servers {
            if case .http(let url, var headers) = server.transport,
               let token = try? await bearer(server.name, url: url.absoluteString) {
                headers["Authorization"] = "Bearer \(token)"
                server.transport = .http(url: url, headers: headers)
            }
            output.append(server)
        }
        return output
    }

    static func json(_ url: String, method: String = "GET", contentType: String? = nil, body: Data? = nil) async throws -> JSON {
        var request = URLRequest(url: try secureURL(url), timeoutInterval: 15)
        request.httpMethod = method
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw MCPError("MCP authentication endpoint returned HTTP \(status)") }
        guard let json = JSON(parsing: String(decoding: data, as: UTF8.self)), case .object = json else {
            throw MCPError("MCP authentication endpoint returned invalid JSON")
        }
        return json
    }

    static func form(_ values: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(values.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
    }

    static func token(_ endpoint: String, _ params: [String: String], url: String, clientID: String) async throws -> JSON {
        let data = try await json(endpoint, method: "POST", contentType: "application/x-www-form-urlencoded", body: form(params))
        guard let access = data["access_token"]?.string, data["token_type"]?.string?.lowercased() == "bearer" else {
            throw MCPError("OAuth server did not return a bearer token")
        }
        var credential: JSON = ["url": .string(url), "access_token": .string(access), "token_endpoint": .string(endpoint),
                                "client_id": .string(clientID)]
        if let refresh = data["refresh_token"]?.string { credential["refresh_token"] = .string(refresh) }
        if let expires = data["expires_in"]?.double {
            credential["expires_at"] = .number((Date().timeIntervalSince1970 * 1000 + expires * 1000).rounded())
        }
        return credential
    }

    static func base64URL(_ data: some Sequence<UInt8>) -> String {
        Data(data).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A sign-in in progress: open `url`, then `finish()` waits for the redirect and stores the token.
    public struct PendingLogin: Sendable {
        public let url: String
        let complete: @Sendable () async throws -> Void
        public func finish() async throws { try await complete() }
    }

    /// Discovers the server's authorization server, registers a client when no `clientID` is given, and listens on a
    /// loopback port for the redirect.
    public func start(_ name: String, resource: String, clientID: String?, scope: String?) async throws -> PendingLogin {
        let base = try Self.secureURL(resource)
        let path = base.path == "/" ? "" : base.path
        var origin = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        origin.path = ""; origin.query = nil; origin.fragment = nil
        let root = origin.string ?? resource
        let protected: JSON
        do { protected = try await Self.json(root + "/.well-known/oauth-protected-resource" + path) }
        catch { protected = try await Self.json(root + "/.well-known/oauth-protected-resource") }
        guard protected["resource"]?.string == resource, let first = protected["authorization_servers"]?.array?.first?.string else {
            throw MCPError("Invalid MCP protected-resource metadata")
        }
        let issuer = try Self.secureURL(first)
        var issuerOrigin = URLComponents(url: issuer, resolvingAgainstBaseURL: false)!
        let issuerPath = issuer.path == "/" ? "" : issuer.path
        issuerOrigin.path = ""; issuerOrigin.query = nil
        let metadata = try await Self.json((issuerOrigin.string ?? first) + "/.well-known/oauth-authorization-server" + issuerPath)
        let issuerString = issuer.absoluteString
        guard let declared = metadata["issuer"]?.string,
              declared == issuerString || declared == (issuerString.hasSuffix("/") ? String(issuerString.dropLast()) : issuerString)
                || declared + "/" == issuerString else { throw MCPError("OAuth issuer mismatch") }
        guard metadata["code_challenge_methods_supported"]?.array?.contains(.string("S256")) == true else {
            throw MCPError("OAuth server must support PKCE S256")
        }
        guard let authorizationEndpoint = metadata["authorization_endpoint"]?.string,
              let tokenEndpoint = metadata["token_endpoint"]?.string else { throw MCPError("MCP authentication requires HTTPS (or loopback HTTP)") }
        _ = try Self.secureURL(authorizationEndpoint)
        _ = try Self.secureURL(tokenEndpoint)

        let verifier = Self.base64URL((0..<32).map { _ in UInt8.random(in: 0...255) })
        let state = Self.base64URL((0..<32).map { _ in UInt8.random(in: 0...255) })
        let listener = try LoopbackListener(state: state)
        let redirect = "http://127.0.0.1:\(listener.port)/callback"
        do {
            var client = clientID
            if client == nil {
                guard let registration = metadata["registration_endpoint"]?.string else {
                    throw MCPError("OAuth server requires --client-id (dynamic registration unavailable)")
                }
                let body: JSON = ["client_name": "Yeet", "redirect_uris": [.string(redirect)],
                                  "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                                  "token_endpoint_auth_method": "none"]
                client = try await Self.json(registration, method: "POST", contentType: "application/json",
                                             body: Data(body.jsonString.utf8))["client_id"]?.string
            }
            guard let id = client else { throw MCPError("OAuth registration did not return a client ID") }
            var components = URLComponents(string: authorizationEndpoint)!
            var items = (components.queryItems ?? []).filter {
                !["response_type", "client_id", "redirect_uri", "state", "code_challenge", "code_challenge_method", "resource", "scope"].contains($0.name)
            }
            let challenge = Self.base64URL(SHA256.hash(data: Data(verifier.utf8)))
            items += [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: id),
                      URLQueryItem(name: "redirect_uri", value: redirect), URLQueryItem(name: "state", value: state),
                      URLQueryItem(name: "code_challenge", value: challenge),
                      URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "resource", value: resource)]
            let requested = scope ?? protected["scopes_supported"]?.array?.compactMap(\.string).joined(separator: " ")
            if let requested, !requested.isEmpty { items.append(URLQueryItem(name: "scope", value: requested)) }
            components.queryItems = items
            let authorization = components.url!.absoluteString
            let store = self
            return PendingLogin(url: authorization) {
                defer { listener.close() }
                let code = try await listener.waitForCode(timeout: 180)
                let credential = try await Self.token(tokenEndpoint, [
                    "grant_type": "authorization_code", "code": code, "client_id": id, "redirect_uri": redirect,
                    "code_verifier": verifier, "resource": resource,
                ], url: resource, clientID: id)
                try store.save(name, credential: credential)
            }
        } catch {
            listener.close()
            throw error
        }
    }
}

#if os(Windows)
/// A one-shot HTTP listener on `127.0.0.1` for the OAuth redirect, over Winsock.
final class LoopbackListener: @unchecked Sendable {
    private let listener: WinsockListener
    var port: Int { listener.port }
    let state: String

    init(state: String) throws {
        self.state = state
        guard let listener = WinsockListener.open(port: 0, backlog: 4) else { throw MCPError("Could not open the OAuth callback listener") }
        self.listener = listener
    }

    func close() { listener.close() }

    /// Accepts connections until one carries the code for this state, or the timeout passes.
    func waitForCode(timeout: TimeInterval) async throws -> String {
        let listener = listener, state = state
        return try await withCheckedThrowingContinuation { continuation in
            let deadline = Date().addingTimeInterval(timeout)
            Thread.detachNewThread {
                while true {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else { return continuation.resume(throwing: MCPError("MCP login timed out")) }
                    let client: SOCKET
                    switch listener.accept(waitingAtMost: remaining) {
                    case .timedOut: continue
                    case .closed: return continuation.resume(throwing: MCPError("MCP login closed"))
                    case .client(let accepted): client = accepted
                    }
                    let request = WinsockListener.receive(client, maxBody: 0)
                    guard let request, let line = WinsockListener.target(of: request.head), line.method == "GET",
                          let components = URLComponents(string: "http://127.0.0.1" + line.target), components.path == "/callback",
                          components.queryItems?.first(where: { $0.name == "state" })?.value == state else {
                        WinsockListener.reply(client, status: "400 Bad Request", body: "Invalid OAuth callback")
                        continue
                    }
                    let items = components.queryItems ?? []
                    guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
                          !items.contains(where: { $0.name == "error" }) else {
                        WinsockListener.reply(client, status: "400 Bad Request", body: "Authorization denied")
                        return continuation.resume(throwing: MCPError("MCP authorization denied"))
                    }
                    WinsockListener.reply(client, status: "200 OK", body: "Signed in to Yeet. You can close this window.")
                    return continuation.resume(returning: code)
                }
            }
        }
    }
}
#else
/// A one-shot HTTP listener on `127.0.0.1` for the OAuth redirect.
final class LoopbackListener: @unchecked Sendable {
    private let socket: Int32
    let port: Int
    let state: String

    init(state: String) throws {
        self.state = state
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw MCPError("Could not open the OAuth callback listener") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { _ = LoopbackListener.closeDescriptor(fd); throw MCPError("Could not open the OAuth callback listener") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        socket = fd
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() {
        shutdown(socket, Int32(SHUT_RDWR))
        _ = Self.closeDescriptor(socket)
    }

    static func closeDescriptor(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #else
        Glibc.close(fd)
        #endif
    }

    /// Accepts connections until one carries the code for this state, or the timeout passes.
    func waitForCode(timeout: TimeInterval) async throws -> String {
        let fd = socket, state = state
        return try await withCheckedThrowingContinuation { continuation in
            let deadline = Date().addingTimeInterval(timeout)
            Thread.detachNewThread {
                while true {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else { return continuation.resume(throwing: MCPError("MCP login timed out")) }
                    var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&poller, 1, Int32(min(remaining, 1) * 1000))
                    if ready < 0 { return continuation.resume(throwing: MCPError("MCP login closed")) }
                    if ready == 0 { continue }
                    let client = accept(fd, nil, nil)
                    if client < 0 { return continuation.resume(throwing: MCPError("MCP login closed")) }
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    let count = read(client, &buffer, buffer.count)
                    let request = String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
                    let line = request.split(separator: "\r\n").first.map(String.init) ?? ""
                    let parts = line.split(separator: " ")
                    func reply(_ status: String, _ body: String) {
                        let text = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                        _ = text.withCString { write(client, $0, strlen($0)) }
                        #if canImport(Darwin)
                        _ = Darwin.close(client)
                        #else
                        _ = Glibc.close(client)
                        #endif
                    }
                    guard parts.count >= 2, parts[0] == "GET",
                          let components = URLComponents(string: "http://127.0.0.1" + parts[1]), components.path == "/callback",
                          components.queryItems?.first(where: { $0.name == "state" })?.value == state else {
                        reply("400 Bad Request", "Invalid OAuth callback")
                        continue
                    }
                    let items = components.queryItems ?? []
                    guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
                          !items.contains(where: { $0.name == "error" }) else {
                        reply("400 Bad Request", "Authorization denied")
                        return continuation.resume(throwing: MCPError("MCP authorization denied"))
                    }
                    reply("200 OK", "Signed in to Yeet. You can close this window.")
                    return continuation.resume(returning: code)
                }
            }
        }
    }
}
#endif
