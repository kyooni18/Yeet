#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Yeet's own ChatGPT sign-in for `codex-cli`, saved in `credentials.json` under `providers["codex-cli"]`
/// (`type: "oauth"`). Ports `#loginOpenAI` / `#refreshOpenAI` in `RuntimeSource/src/auth.ts`, which the Rust
/// `yeet auth login codex` drove: PKCE against auth.openai.com with a loopback callback on 127.0.0.1:1455 (1457 if busy).
public enum CodexLogin {
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let issuer = "https://auth.openai.com"
    static let scopes = "openid profile email offline_access api.connectors.read api.connectors.invoke"
    static let callbackPath = "/auth/callback"

    public struct Credential: Sendable {
        public var accessToken: String
        public var refreshToken: String
        public var idToken: String?
        public var accountId: String
        public var expiresAt: Date?
    }

    static var effectiveClientID: String {
        ProcessInfo.processInfo.environment["CODEX_APP_SERVER_LOGIN_CLIENT_ID"].flatMap { $0.isEmpty ? nil : $0 } ?? clientID
    }

    // MARK: Stored credential

    /// The `codex-cli` OAuth record in `directory/credentials.json`. The legacy `openai` OAuth slot is read too, as the
    /// TypeScript runtime migrated it.
    public static func load(directory: URL) -> Credential? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("credentials.json")),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = o["providers"] as? [String: [String: Any]] else { return nil }
        for id in [CodexCLI.providerID, "openai"] {
            guard let r = providers[id], r["type"] as? String == "oauth",
                  let access = r["accessToken"] as? String, let refresh = r["refreshToken"] as? String,
                  let account = r["accountId"] as? String else { continue }
            return Credential(accessToken: access, refreshToken: refresh, idToken: r["idToken"] as? String,
                              accountId: account, expiresAt: (r["expiresAt"] as? String).flatMap(parseISO))
        }
        return nil
    }

    static func save(_ c: Credential, directory: URL) throws {
        try updateCredentials(directory: directory) { providers in
            var record: [String: Any] = ["type": "oauth", "accessToken": c.accessToken, "refreshToken": c.refreshToken,
                                         "accountId": c.accountId, "source": "browser",
                                         "createdAt": (providers[CodexCLI.providerID]?["createdAt"] as? String) ?? iso(Date())]
            if let t = c.idToken { record["idToken"] = t }
            if let e = c.expiresAt { record["expiresAt"] = iso(e) }
            providers[CodexCLI.providerID] = record
            if providers["openai"]?["type"] as? String == "oauth" { providers["openai"] = nil }
        }
    }

    /// Removes the `codex-cli` sign-in. Returns whether there was one.
    @discardableResult
    public static func logout(directory: URL) throws -> Bool {
        var removed = false
        try updateCredentials(directory: directory) { providers in
            removed = providers[CodexCLI.providerID] != nil
            providers[CodexCLI.providerID] = nil
            if providers["openai"]?["type"] as? String == "oauth" { providers["openai"] = nil; removed = true }
        }
        return removed
    }

    static func updateCredentials(directory: URL, _ change: (inout [String: [String: Any]]) -> Void) throws {
        try PrivateFiles.prepareDirectory(directory)
        let url = directory.appendingPathComponent("credentials.json")
        var root = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            ?? ["version": 1, "providers": [String: Any](), "oauthClients": [String: Any]()]
        var providers = root["providers"] as? [String: [String: Any]] ?? [:]
        change(&providers)
        root["providers"] = providers
        var data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(UInt8(ascii: "\n"))
        try PrivateFiles.replace(data, at: url, tempName: ".credentials.json.\(ProcessInfo.processInfo.processIdentifier).tmp")
    }

    // MARK: Tokens

    /// The stored credential with a fresh access token, refreshed and saved when it expires within a minute.
    public static func validCredential(directory: URL, session: URLSession = .shared) async throws -> Credential? {
        guard var c = load(directory: directory) else { return nil }
        if let e = c.expiresAt, e.timeIntervalSinceNow < 60 {
            let p = try await tokenRequest(json: ["client_id": effectiveClientID, "grant_type": "refresh_token",
                                                  "refresh_token": c.refreshToken], session: session, what: "refresh")
            guard let access = p["access_token"] as? String else { throw CodexCLIError("OpenAI OAuth refresh did not return an access token") }
            c.accessToken = access
            if let r = p["refresh_token"] as? String { c.refreshToken = r }
            if let i = p["id_token"] as? String { c.idToken = i; if let a = accountID(fromJWT: i) { c.accountId = a } }
            c.expiresAt = expiry(ofJWT: access)
            try save(c, directory: directory)
        }
        return c
    }

    private static func tokenRequest(json: [String: String]? = nil, form: [String: String]? = nil,
                                     session: URLSession, what: String) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "\(issuer)/oauth/token")!)
        req.httpMethod = "POST"
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let form {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var c = URLComponents(); c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
            req.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexCLIError("OpenAI OAuth \(what) failed (\(status)): \(String(decoding: data, as: UTF8.self))")
        }
        return o
    }

    // MARK: Browser login

    /// Runs the browser sign-in and saves the credential. `showURL` receives the authorize URL; with `openBrowser` the
    /// system browser is opened too.
    public static func login(directory: URL, openBrowser: Bool, timeout: TimeInterval = 180,
                             session: URLSession = .shared, showURL: (URL) -> Void) async throws {
        let listener = try Loopback.listen(preferred: 1455, fallback: 1457)
        defer { listener.shutdown() }
        let redirect = "http://localhost:\(listener.port)\(callbackPath)"
        let verifier = base64URL(randomBytes(32)), state = base64URL(randomBytes(32))
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var c = URLComponents(string: "\(issuer)/oauth/authorize")!
        c.queryItems = [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: effectiveClientID),
            .init(name: "redirect_uri", value: redirect), .init(name: "scope", value: scopes),
            .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "id_token_add_organizations", value: "true"), .init(name: "codex_cli_simplified_flow", value: "true"),
            .init(name: "state", value: state), .init(name: "originator", value: "codex_cli_rs"),
        ]
        let authorize = c.url!
        showURL(authorize)
        if openBrowser { openSystemBrowser(authorize) }

        let callback = try await Task.detached { try listener.waitForCallback(path: callbackPath, timeout: timeout) }.value
        let query = Dictionary(URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?
            .map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { a, _ in a })
        guard query["state"] == state else { throw CodexCLIError("OpenAI OAuth callback state mismatch") }
        if let e = query["error"] { throw CodexCLIError("OpenAI authorization failed: \(e)") }
        guard let code = query["code"], !code.isEmpty else { throw CodexCLIError("OpenAI callback did not include an authorization code") }

        let p = try await tokenRequest(form: ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
                                              "client_id": effectiveClientID, "code_verifier": verifier],
                                       session: session, what: "exchange")
        guard let access = p["access_token"] as? String, let refresh = p["refresh_token"] as? String else {
            throw CodexCLIError("OpenAI OAuth exchange did not return access and refresh tokens")
        }
        let id = p["id_token"] as? String
        guard let account = id.flatMap(accountID(fromJWT:)) ?? accountID(fromJWT: access) else {
            throw CodexCLIError("OpenAI OAuth exchange did not include a ChatGPT account id")
        }
        try save(Credential(accessToken: access, refreshToken: refresh, idToken: id, accountId: account,
                            expiresAt: expiry(ofJWT: access)), directory: directory)
    }

    static func openSystemBrowser(_ url: URL) {
        #if os(macOS)
        let candidates = [("/usr/bin/open", [url.absoluteString])]
        #elseif os(Windows)
        // rundll32 hands the URL to the default browser without cmd.exe, whose `start` would reparse `&` in the query.
        let system = (ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows") + "\\System32\\rundll32.exe"
        let candidates = [(system, ["url.dll,FileProtocolHandler", url.absoluteString])]
        #else
        let candidates = [("/usr/bin/env", ["xdg-open", url.absoluteString]), ("/usr/bin/env", ["gio", "open", url.absoluteString])]
        #endif
        for (bin, args) in candidates {
            let p = Process(); p.executableURL = URL(fileURLWithPath: bin); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil { return }
        }
    }

    // MARK: Helpers

    static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let seg = jwt.split(separator: ".")
        guard seg.count >= 2 else { return nil }
        var s = seg[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    static func accountID(fromJWT jwt: String) -> String? {
        (jwtPayload(jwt)?["https://api.openai.com/auth"] as? [String: Any])?["chatgpt_account_id"] as? String
    }
    static func expiry(ofJWT jwt: String) -> Date? {
        (jwtPayload(jwt)?["exp"] as? Double).map { Date(timeIntervalSince1970: $0) }
    }
    static func randomBytes(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }
    static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.string(from: d)
    }
    static func parseISO(_ s: String) -> Date? {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
}

#if !os(Windows)
/// A one-shot HTTP listener on 127.0.0.1 for the OAuth redirect.
final class Loopback: @unchecked Sendable {
    let fd: Int32
    let port: Int

    private init(fd: Int32, port: Int) { self.fd = fd; self.port = port }

    static func listen(preferred: Int, fallback: Int) throws -> Loopback {
        do { return try bind(preferred) } catch { return try bind(fallback) }
    }

    private static func bind(_ port: Int) throws -> Loopback {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw CodexCLIError("Could not open the OAuth callback socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Glibc)
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard ok == 0, Foundation.listen(fd, 8) == 0 else {
            _ = sysClose(fd)
            throw CodexCLIError("Port \(port) on 127.0.0.1 is busy; the OAuth callback cannot listen there")
        }
        return Loopback(fd: fd, port: port)
    }

    /// Accepts connections until one requests `path`, answers it, and returns its URL.
    func waitForCallback(path: String, timeout: TimeInterval) throws -> URL {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw CodexCLIError("Browser authentication timed out") }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(min(left, 1) * 1000))
            if ready <= 0 { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            defer { _ = sysClose(client) }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let n = read(client, &buffer, buffer.count)
            guard n > 0 else { continue }
            let head = String(decoding: buffer[0..<n], as: UTF8.self)
            let target = head.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            guard let url = URL(string: "http://127.0.0.1:\(port)\(target)"), url.path == path else {
                respond(client, status: "404 Not Found", body: "Not found"); continue
            }
            respond(client, status: "200 OK", body: "Authentication complete. You can close this window.")
            return url
        }
    }

    private func respond(_ client: Int32, status: String, body: String) {
        let text = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        _ = text.withCString { write(client, $0, strlen($0)) }
    }

    func shutdown() { _ = sysClose(fd) }
}

private func sysClose(_ fd: Int32) -> Int32 {
    #if canImport(Glibc)
    Glibc.close(fd)
    #else
    Darwin.close(fd)
    #endif
}
#else
/// The OAuth redirect listener on Windows, over Winsock.
final class Loopback: @unchecked Sendable {
    private let listener: WinsockListener
    var port: Int { listener.port }

    private init(_ listener: WinsockListener) { self.listener = listener }

    static func listen(preferred: Int, fallback: Int) throws -> Loopback {
        guard let listener = WinsockListener.open(port: preferred) ?? WinsockListener.open(port: fallback) else {
            throw CodexCLIError("Port \(preferred) on 127.0.0.1 is busy; the OAuth callback cannot listen there")
        }
        return Loopback(listener)
    }

    /// Accepts connections until one requests `path`, answers it, and returns its URL.
    func waitForCallback(path: String, timeout: TimeInterval) throws -> URL {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw CodexCLIError("Browser authentication timed out") }
            switch listener.accept(waitingAtMost: left) {
            case .timedOut: continue
            case .closed: throw CodexCLIError("Browser authentication was cancelled")
            case .client(let client):
                guard let request = WinsockListener.receive(client, maxBody: 0),
                      let target = WinsockListener.target(of: request.head)?.target else {
                    WinsockListener.closeClient(client); continue
                }
                guard let url = URL(string: "http://127.0.0.1:\(port)\(target)"), url.path == path else {
                    WinsockListener.reply(client, status: "404 Not Found", body: "Not found"); continue
                }
                WinsockListener.reply(client, status: "200 OK", body: "Authentication complete. You can close this window.")
                return url
            }
        }
    }

    func shutdown() { listener.close() }
}
#endif
