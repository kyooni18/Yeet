#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GenericAI

/// Sign-in for HTTP MCP servers. A bearer token, given directly or obtained through the MCP OAuth flow (protected-resource
/// metadata, authorization-server metadata, dynamic client registration, PKCE with a loopback redirect), is saved as the
/// server's `Authorization` header in `mcp.json`, so every client of the config uses it.
public enum MCPAuth {
    public struct Options: Sendable {
        public var token: String?
        public var clientID: String?
        public var scope: String?
        public var openBrowser = true
        public init() {}
    }

    static let callbackPath = "/callback"

    public static func login(_ name: String, store: MCPConfigStore, options: Options,
                             session: URLSession = .shared, showURL: (URL) -> Void) async throws {
        guard var server = store.load().first(where: { $0.name == name }) else { throw MCPError("Unknown MCP server: \(name)") }
        guard case .http(let url, var headers) = server.transport else {
            throw MCPError("MCP server \(name) uses stdio; only HTTP servers support login")
        }
        let token: String
        if let given = options.token {
            guard !given.isEmpty else { throw MCPError("MCP bearer token cannot be empty") }
            token = given
        } else {
            token = try await oauth(resource: url, options: options, session: session, showURL: showURL)
        }
        headers = headers.filter { $0.key.lowercased() != "authorization" }
        headers["Authorization"] = "Bearer \(token)"
        server.transport = .http(url: url, headers: headers)
        try store.set(server)
    }

    public static func logout(_ name: String, store: MCPConfigStore) throws {
        guard var server = store.load().first(where: { $0.name == name }) else { throw MCPError("Unknown MCP server: \(name)") }
        if case .http(let url, let headers) = server.transport {
            server.transport = .http(url: url, headers: headers.filter { $0.key.lowercased() != "authorization" })
            try store.set(server)
        }
    }

    private static func json(_ url: URL, session: URLSession) async -> [String: Any]? {
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func oauth(resource: URL, options: Options, session: URLSession, showURL: (URL) -> Void) async throws -> String {
        var origin = URLComponents(url: resource, resolvingAgainstBaseURL: false)!
        origin.path = ""; origin.query = nil; origin.fragment = nil
        let base = origin.url!
        // RFC 9728 protected-resource metadata names the authorization server; without it the server's origin is used.
        var issuer = base
        let resourcePath = resource.path == "/" ? "" : resource.path
        for path in ["/.well-known/oauth-protected-resource\(resourcePath)", "/.well-known/oauth-protected-resource"] {
            if let meta = await json(URL(string: path, relativeTo: base)!.absoluteURL, session: session),
               let first = (meta["authorization_servers"] as? [String])?.first, let url = URL(string: first) {
                issuer = url; break
            }
        }
        let issuerPath = issuer.path == "/" ? "" : issuer.path
        var issuerOrigin = URLComponents(url: issuer, resolvingAgainstBaseURL: false)!
        issuerOrigin.path = ""
        let root = issuerOrigin.url!
        var metadata: [String: Any] = [:]
        for path in ["/.well-known/oauth-authorization-server\(issuerPath)", "/.well-known/openid-configuration\(issuerPath)"] {
            if let meta = await json(URL(string: path, relativeTo: root)!.absoluteURL, session: session) { metadata = meta; break }
        }
        let authorize = (metadata["authorization_endpoint"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "/authorize", relativeTo: root)!.absoluteURL
        let tokenURL = (metadata["token_endpoint"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "/token", relativeTo: root)!.absoluteURL

        let listener = try Loopback.listen(preferred: 33418, fallback: 33419)
        defer { listener.shutdown() }
        let redirect = "http://127.0.0.1:\(listener.port)\(callbackPath)"
        var clientID = options.clientID
        if clientID == nil {
            guard let registration = (metadata["registration_endpoint"] as? String).flatMap(URL.init(string:)) else {
                throw MCPError("MCP server offers no dynamic client registration; pass --client-id or --token")
            }
            var request = URLRequest(url: registration)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "client_name": "Yeet", "redirect_uris": [redirect], "grant_types": ["authorization_code", "refresh_token"],
                "response_types": ["code"], "token_endpoint_auth_method": "none",
            ])
            let (data, response) = try await session.data(for: request)
            guard (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0),
                  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = body["client_id"] as? String else {
                throw MCPError("MCP client registration failed: \(String(decoding: data, as: UTF8.self))")
            }
            clientID = id
        }
        let verifier = CodexLogin.base64URL(CodexLogin.randomBytes(32))
        let state = CodexLogin.base64URL(CodexLogin.randomBytes(24))
        let challenge = CodexLogin.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var components = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!
        components.queryItems = (components.queryItems ?? []) + [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect), .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "state", value: state),
            .init(name: "resource", value: resource.absoluteString),
        ] + (options.scope.map { [URLQueryItem(name: "scope", value: $0)] } ?? [])
        let url = components.url!
        showURL(url)
        if options.openBrowser { CodexLogin.openSystemBrowser(url) }
        let callback = try await Task.detached { try listener.waitForCallback(path: callbackPath, timeout: 300) }.value
        let query = Dictionary(URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?
            .map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { a, _ in a })
        guard query["state"] == state else { throw MCPError("MCP OAuth callback state mismatch") }
        if let error = query["error"] { throw MCPError("MCP authorization failed: \(error)") }
        guard let code = query["code"], !code.isEmpty else { throw MCPError("MCP callback did not include an authorization code") }

        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
                           "client_id": clientID!, "code_verifier": verifier, "resource": resource.absoluteString]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, response) = try await session.data(for: request)
        guard (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0),
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = body["access_token"] as? String else {
            throw MCPError("MCP token exchange failed: \(String(decoding: data, as: UTF8.self))")
        }
        return token
    }
}

extension MCPConnections {
    /// Connects one configured server for a single CLI request, with the usual 20-second limit.
    public static func client(_ server: MCPServerConfiguration) async throws -> MCPClient {
        try await open(server).get().0
    }
}
