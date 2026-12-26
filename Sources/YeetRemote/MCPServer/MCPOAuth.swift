import Foundation
import NIOHTTP1
import YeetCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The MCP server's own OAuth 2.1 authorization server: metadata, client registration, the consent page and tokens. The
/// owner approves each client by typing the access key, so there is no signed-in browser session to attack.
final class MCPOAuth: @unchecked Sendable {
    typealias Response = RemoteServer.Response
    typealias Request = RemoteServer.Request

    static let endpoint = "/mcp"
    static let scope = "mcp"
    /// Scopes some clients insist on: refresh tokens, and the names Gemini asks every MCP server for. They grant nothing more.
    static let extraScopes: Set<String> = ["offline_access", "ACCESS_VIEW_MANAGE_MCP_CONTENT", "SHARE_THROUGH_MCP_CONVERSATION_INFO", "TRIGGER_TOOLS_AND_FUNCTION"]
    static let codeLifetime = 300.0

    let store: MCPAuthStore
    let publicOrigin: String?
    let port: Int
    /// What approving gives, read at each request because the sandbox policy can change.
    let access: @Sendable () -> MCPConsentPage.Access
    private let documents: MCPClientDocuments
    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var codes: [String: Code] = [:]

    private struct Code {
        var clientID: String
        var clientName: String
        var redirectURI: String
        var challenge: String
        var scope: String
        var resource: String
        /// The access key that approved it; a changed key voids the code.
        var key: MCPAuthStore.Key?
        var expiresAt: Double
        var used = false
        var grant: String?
    }

    init(store: MCPAuthStore, publicOrigin: String?, port: Int, access: @escaping @Sendable () -> MCPConsentPage.Access,
         documents: MCPClientDocuments = MCPClientDocuments(), now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.store = store
        self.publicOrigin = publicOrigin
        self.port = port
        self.access = access
        self.documents = documents
        self.now = now
    }

    // MARK: Addresses

    private var localOrigins: [String] { ["127.0.0.1", "localhost", "[::1]"].map { "http://\($0):\(port)" } }

    /// The origin clients should use: the public one when there is one, otherwise the loopback name this request came to.
    func origin(_ request: Request) -> String {
        if let publicOrigin { return publicOrigin }
        let host = request.headers.first(name: "host")?.lowercased() ?? ""
        return localOrigins.first { $0 == "http://\(host)" } ?? localOrigins[0]
    }

    /// Whether an access token issued for `resource` is meant for this server.
    func isAudience(_ resource: String) -> Bool {
        ((publicOrigin.map { [$0] } ?? []) + localOrigins).contains { $0 + Self.endpoint == resource }
    }

    /// The resource a client named, in its canonical form. Nil when it names another server.
    private func resource(_ given: String?, _ origin: String) -> String? {
        let canonical = origin + Self.endpoint
        guard let given else { return canonical }
        return [canonical, canonical + "/", origin, origin + "/"].contains(given) ? canonical : nil
    }

    func challenge(_ request: Request, error: String? = nil) -> String {
        "Bearer " + (error.map { "error=\"\($0)\", " } ?? "")
            + "resource_metadata=\"\(origin(request))/.well-known/oauth-protected-resource\(Self.endpoint)\", scope=\"\(Self.scope)\""
    }

    // MARK: Routes

    /// Nil when the path is not one of OAuth's.
    func handle(_ request: Request) async -> Response? {
        let origin = origin(request)
        switch (request.method, request.path) {
        case (.GET, "/.well-known/oauth-protected-resource"), (.GET, "/.well-known/oauth-protected-resource\(Self.endpoint)"):
            return .json(.ok, ["resource": origin + Self.endpoint, "authorization_servers": [origin], "scopes_supported": [Self.scope],
                               "bearer_methods_supported": ["header"], "resource_name": "Yeet"])
        case (.GET, "/.well-known/oauth-authorization-server"):
            return .json(.ok, [
                "issuer": origin,
                "authorization_endpoint": origin + "/oauth/authorize",
                "token_endpoint": origin + "/oauth/token",
                "registration_endpoint": origin + "/oauth/register",
                "revocation_endpoint": origin + "/oauth/revoke",
                "response_types_supported": ["code"],
                "response_modes_supported": ["query"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "token_endpoint_auth_methods_supported": ["none"],
                "revocation_endpoint_auth_methods_supported": ["none"],
                "code_challenge_methods_supported": ["S256"],
                "scopes_supported": [Self.scope, "offline_access"],
                "authorization_response_iss_parameter_supported": true,
                "client_id_metadata_document_supported": true,
            ])
        case (.POST, "/oauth/register"): return register(request)
        case (.GET, "/oauth/authorize"): return await authorize(request, form: nil)
        case (.POST, "/oauth/authorize"):
            return await authorize(request, form: Self.form(String(decoding: request.body, as: UTF8.self)) ?? [:])
        case (.POST, "/oauth/token"): return token(request)
        case (.POST, "/oauth/revoke"):
            // An unknown token is as good as revoked (RFC 7009).
            guard let form = Self.form(String(decoding: request.body, as: UTF8.self)), let token = form["token"] else {
                return Self.error(.badRequest, "invalid_request", "token is required")
            }
            do { try store.revoke(token: token) } catch { return Self.error(.serviceUnavailable, "server_error", "\(error)") }
            return .json(.ok, [String: String]())
        case (_, "/oauth/register"), (_, "/oauth/authorize"), (_, "/oauth/token"), (_, "/oauth/revoke"):
            return Self.error(.methodNotAllowed, "invalid_request", "method not allowed")
        default: return nil
        }
    }

    static func error(_ status: HTTPResponseStatus, _ code: String, _ description: String) -> Response {
        .json(status, ["error": code, "error_description": description])
    }

    /// Decodes `application/x-www-form-urlencoded` text. Nil when a parameter is repeated, which OAuth forbids.
    static func form(_ text: String) -> [String: String]? {
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map {
                $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0)
            }
            guard result.updateValue(parts.count > 1 ? parts[1] : "", forKey: parts[0]) == nil else { return nil }
        }
        return result
    }

    // MARK: Registration

    private func register(_ request: Request) -> Response {
        guard request.body.count <= 8192 else { return Self.error(.payloadTooLarge, "invalid_client_metadata", "client metadata is limited to 8 KB") }
        guard let body = (try? JSONSerialization.jsonObject(with: Data(request.body))) as? [String: Any] else {
            return Self.error(.badRequest, "invalid_client_metadata", "the body must be a JSON object")
        }
        guard let uris = body["redirect_uris"] as? [String], (1 ... 10).contains(uris.count), uris.allSatisfy({ MCPRedirect($0) != nil }) else {
            return Self.error(.badRequest, "invalid_redirect_uri", "redirect_uris must list 1 to 10 https, loopback http or app URIs without a fragment")
        }
        let name = Self.cleanName(body["client_name"] as? String) ?? MCPRedirect(uris[0])!.place
        do {
            let created = now()
            guard let id = try store.register(.init(name: name, redirectURIs: uris, createdAt: created), from: request.source) else {
                var response = Self.error(.tooManyRequests, "temporarily_unavailable", "too many clients registered; try again in 15 minutes")
                response.headers.add(name: "Retry-After", value: "900")
                return response
            }
            return .json(.created, ["client_id": id, "client_id_issued_at": Int(created), "client_name": name, "redirect_uris": uris,
                                    "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                                    "token_endpoint_auth_method": "none"])
        } catch { return Self.error(.serviceUnavailable, "server_error", "\(error)") }
    }

    /// A client's own name for itself, on one line and short enough to show. Direction marks could disguise the rest.
    static func cleanName(_ name: String?) -> String? {
        guard let name else { return nil }
        let scalars = name.unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
        let clean = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean.count > 60 ? clean.prefix(59) + "…" : clean
    }

    // MARK: Authorization

    private func authorize(_ request: Request, form: [String: String]?) async -> Response {
        let origin = origin(request)
        guard (try? store.hasKey) == true else { return MCPConsentPage.problem(.serviceUnavailable, "This server has no access key", "Run yeet mcpserver --set-key on the computer it runs on.") }
        func refuse(_ message: String) -> Response { MCPConsentPage.problem(.badRequest, "This sign-in link does not work", message) }
        let values = form ?? request.query
        guard !values.isEmpty else { return refuse("It has no parameters, or repeats one. Start again from the app you want to connect.") }
        // Until the client and its redirect address are known to belong together, nothing is sent there.
        guard let clientID = values["client_id"] else { return refuse("It does not say which app is asking.") }
        let client: MCPAuthStore.Client
        do {
            if clientID.hasPrefix("https://") { client = try await documents.client(clientID, from: request.source) }
            else if let known = try store.state().clients[clientID] { client = known }
            else { return refuse("The app is not registered here any more. Remove the connection in the app and add it again.") }
        } catch { return refuse("\(error)") }
        guard let redirectURI = values["redirect_uri"], let redirect = MCPRedirect(redirectURI),
              client.redirectURIs.contains(where: { redirect.matches($0) }) else {
            return refuse("It leads back to an address that \(client.name) did not register.")
        }
        func answer(_ parameters: [(String, String)]) -> Response {
            let all = parameters + (values["state"].map { [("state", $0)] } ?? []) + [("iss", origin)]
            var response = Response(status: .seeOther)
            response.headers.add(name: "Location", value: redirect.adding(all))
            response.secure(api: true)
            return response
        }
        // Anyone can register a client, so a link that only had to be opened must not lead off to its address: that would lend
        // this server's name to any site. The owner sees what is wrong here instead.
        func fail(_ code: String, _ description: String) -> Response {
            redirect.kind == .loopback ? answer([("error", code), ("error_description", description)])
                : refuse("\(client.name) sent a request this server cannot accept: \(description).")
        }
        guard values["response_type"] == "code" else { return fail("unsupported_response_type", "response_type must be code") }
        guard let challenge = values["code_challenge"], values["code_challenge_method"] == "S256",
              Base64URL.decode(challenge)?.count == 32 else { return fail("invalid_request", "PKCE with S256 is required") }
        guard let resource = resource(values["resource"], origin) else { return fail("invalid_target", "this server is \(origin)\(Self.endpoint)") }
        let asked = (values["scope"] ?? "").split(separator: " ").map(String.init).filter(Self.extraScopes.contains)
        let scope = ([Self.scope] + asked).joined(separator: " ")

        func page(_ status: HTTPResponseStatus, error: String? = nil) -> Response {
            let kept = ["client_id", "redirect_uri", "response_type", "code_challenge", "code_challenge_method", "resource", "scope", "state"]
            return MCPConsentPage.consent(status, client: client.name, redirect: redirect, access: access(),
                                          fields: kept.compactMap { key in values[key].map { (key, $0) } }, error: error)
        }
        guard let form else { return page(.ok) }
        if form["decision"] == "deny" { return answer([("error", "access_denied"), ("error_description", "the owner declined")]) }
        // Pasted keys often bring a space or line break along.
        let key = (form["key"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return page(.badRequest, error: "Enter the access key.") }
        let approving = try? store.state().key
        switch try? store.checkKey(key, from: request.source) {
        case .accepted?: break
        case .wrong?: return page(.forbidden, error: "That is not the access key.")
        case .throttled?:
            var response = page(.tooManyRequests, error: "Too many wrong keys. Wait a minute, then try again.")
            response.headers.add(name: "Retry-After", value: "60")
            return response
        case nil: return MCPConsentPage.problem(.serviceUnavailable, "The access key could not be checked", "Look at the MCP server's log on the computer it runs on.")
        }
        let code = RemoteAuth.randomToken(MCPAuthStore.codePrefix)
        lock.withLock {
            codes = codes.filter { $0.value.expiresAt > now() }
            codes[RemoteAuth.sessionKey(code)] = Code(clientID: clientID, clientName: client.name, redirectURI: redirectURI, challenge: challenge,
                                                      scope: scope, resource: resource, key: approving, expiresAt: now() + Self.codeLifetime)
        }
        return answer([("code", code)])
    }

    // MARK: Tokens

    private func token(_ request: Request) -> Response {
        guard let form = Self.form(String(decoding: request.body, as: UTF8.self)) else {
            return Self.error(.badRequest, "invalid_request", "a parameter is repeated")
        }
        guard let clientID = form["client_id"] else { return Self.error(.badRequest, "invalid_request", "client_id is required") }
        let resource = form["resource"].map { self.resource($0, origin(request)) }
        if case .some(.none) = resource { return Self.error(.badRequest, "invalid_target", "that is not this server") }
        do {
            let issued: MCPAuthStore.Issued?
            switch form["grant_type"] {
            case "authorization_code"?:
                guard let code = form["code"], let verifier = form["code_verifier"], let redirectURI = form["redirect_uri"] else {
                    return Self.error(.badRequest, "invalid_request", "code, code_verifier and redirect_uri are required")
                }
                issued = try exchange(code, verifier: verifier, clientID: clientID, redirectURI: redirectURI, resource: resource ?? nil)
            case "refresh_token"?:
                guard let token = form["refresh_token"] else { return Self.error(.badRequest, "invalid_request", "refresh_token is required") }
                issued = try store.refresh(token, clientID: clientID, resource: resource ?? nil)
            default: return Self.error(.badRequest, "unsupported_grant_type", "use authorization_code or refresh_token")
            }
            guard let issued else { return Self.error(.badRequest, "invalid_grant", "it is expired, used, revoked or was issued to another client") }
            return .json(.ok, ["access_token": issued.access, "token_type": "Bearer", "expires_in": Int(MCPAuthStore.accessLifetime),
                               "refresh_token": issued.refresh, "scope": issued.scope])
        } catch { return Self.error(.serviceUnavailable, "server_error", "\(error)") }
    }

    /// Exchanges a code once. A code that comes back was copied, so the tokens it gave are revoked too.
    private func exchange(_ code: String, verifier: String, clientID: String, redirectURI: String, resource: String?) throws -> MCPAuthStore.Issued? {
        lock.lock(); defer { lock.unlock() }
        let hash = RemoteAuth.sessionKey(code)
        guard var found = codes[hash], found.expiresAt > now(), found.clientID == clientID,
              try store.state().key == found.key else { return nil }
        if found.used {
            if let grant = found.grant { _ = try store.revoke(grant: grant) }
            codes[hash] = nil
            return nil
        }
        found.used = true
        codes[hash] = found
        let digest = Base64URL.encode(SHA256.hash(data: Data(verifier.utf8)))
        guard (43 ... 128).contains(verifier.utf8.count), MCPAuthStore.same(digest, found.challenge), found.redirectURI == redirectURI,
              resource == nil || resource == found.resource else { return nil }
        let (grant, tokens) = try store.grant(clientID: clientID, clientName: found.clientName, redirectHost: MCPRedirect(redirectURI)?.place ?? "",
                                              resource: found.resource, scope: found.scope)
        found.grant = grant
        codes[hash] = found
        return tokens
    }
}

/// An address a client may have the authorization code sent to: https, http on this computer, or an app's own scheme
/// (`cursor://…`), which desktop clients register although the MCP specification only names the first two.
struct MCPRedirect {
    enum Kind: Equatable { case web, loopback, app }

    let kind: Kind
    let text: String
    private let parts: URLComponents

    init?(_ text: String) {
        guard text.utf8.count <= 2048, text.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f && $0 != 0x5c }), let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), parts.fragment == nil, parts.user == nil, parts.password == nil else { return nil }
        // As written, before decoding: `evil.example%2Fgood.example` must not read as another place on the consent page.
        let host = parts.percentEncodedHost?.lowercased() ?? ""
        let plain = host.utf8.allSatisfy { (0x61 ... 0x7a).contains($0) || (0x30 ... 0x39).contains($0) || $0 == 0x2d || $0 == 0x2e }
        switch scheme {
        case "https":
            guard !host.isEmpty, plain || Self.isLoopback(host) else { return nil }
            kind = Self.isLoopback(host) ? .loopback : .web
        case "http":
            guard Self.isLoopback(host) else { return nil }
            kind = .loopback
        case _ where Self.isSystemScheme(scheme): return nil
        default:
            // An app that opens a web address inside its own would hand the code to that site.
            guard text.lowercased().hasPrefix(scheme + ":/"), !text.dropFirst(scheme.count + 3).contains("://") else { return nil }
            kind = .app
        }
        self.text = text
        self.parts = parts
    }

    /// Schemes that a browser or the system handles itself: they run script, open another address, or reach a network share.
    private static func isSystemScheme(_ scheme: String) -> Bool {
        ["javascript", "data", "vbscript", "file", "blob", "about", "ws", "wss", "ftp", "ftps", "sftp", "view-source", "filesystem", "smb", "afp",
         "nfs", "cifs", "dav", "davs", "webdav", "ssh", "telnet", "vnc", "rdp", "intent", "mailto", "tel", "sms", "facetime", "search", "search-ms",
         "shortcuts", "itms-services"].contains(scheme)
            || ["http", "x-safari-", "x-web-search", "googlechrome", "chrome", "firefox", "microsoft-edge", "opera", "brave", "ms-"]
                .contains { scheme.hasPrefix($0) }
    }

    static func isLoopback(_ host: String) -> Bool { ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host.lowercased()) }

    /// Where the code goes, for people: a host, or an app's scheme.
    var place: String {
        if kind == .app { return parts.scheme! + "://" }
        return parts.host!.lowercased() + (parts.port.map { ":\($0)" } ?? "")
    }

    /// Exact, except that a loopback address may use any port (RFC 8252): the app picks a free one each time.
    func matches(_ registered: String) -> Bool {
        if text == registered { return true }
        guard kind == .loopback, var other = MCPRedirect(registered)?.parts, MCPRedirect(registered)?.kind == .loopback else { return false }
        other.port = parts.port
        return other == parts
    }

    func adding(_ parameters: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let query = parameters.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
        return text + (text.contains("?") ? "&" : "?") + query
    }
}
