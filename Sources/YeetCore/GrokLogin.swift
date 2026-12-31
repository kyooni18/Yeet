import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Yeet's own Grok subscription sign-in for `grok-cli`, saved in `credentials.json` under `providers["grok-cli"]`
/// (`type: "oauth"`). It is the device-code flow (RFC 8628) against auth.x.ai with Grok Build's public client, as OpenCode
/// signs in. `~/.grok/auth.json` is not read: xAI rotates refresh tokens and revokes a reused one, so sharing that record
/// with the `grok` command would sign one of the two out.
public enum GrokLogin {
    static let clientID = "b1a00492-073a-47ea-816f-4c329264a828"
    static let issuer = "https://auth.x.ai/oauth2"
    static let scopes = "openid profile email offline_access grok-cli:access api:access"
    static let deviceGrant = "urn:ietf:params:oauth:grant-type:device_code"

    public struct Credential: Sendable, Equatable {
        public var accessToken: String
        public var refreshToken: String
        public var expiresAt: Date
    }

    /// What the user needs to approve the sign-in. `url` carries the code when the server supplies such a link.
    public struct Prompt: Sendable {
        public var url: URL
        public var code: String
    }

    struct Device {
        var deviceCode: String
        var prompt: Prompt
        var interval: TimeInterval
        var expiresIn: TimeInterval
    }

    // MARK: Stored credential

    public static func load(directory: URL) -> Credential? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("credentials.json")),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let r = (o["providers"] as? [String: Any])?[GrokCLI.providerID] as? [String: Any], r["type"] as? String == "oauth",
              let access = r["accessToken"] as? String, let refresh = r["refreshToken"] as? String else { return nil }
        // A record without a readable expiry is refreshed on first use.
        return Credential(accessToken: access, refreshToken: refresh,
                          expiresAt: (r["expiresAt"] as? String).flatMap(CodexLogin.parseISO) ?? .distantPast)
    }

    static func save(_ c: Credential, directory: URL) throws {
        try CodexLogin.updateCredentials(directory: directory) { providers in
            providers[GrokCLI.providerID] = [
                "type": "oauth", "accessToken": c.accessToken, "refreshToken": c.refreshToken, "source": "browser",
                "expiresAt": CodexLogin.iso(c.expiresAt),
                "createdAt": (providers[GrokCLI.providerID]?["createdAt"] as? String) ?? CodexLogin.iso(Date()),
            ]
        }
    }

    // MARK: Sign-in

    /// Runs the device-code sign-in and saves the credential. `show` receives the page and code to approve; with
    /// `openBrowser` the system browser is opened too.
    public static func login(directory: URL, openBrowser: Bool, session: URLSession = .shared,
                             show: @Sendable (Prompt) -> Void) async throws {
        let (status, body) = try await post("device/code", ["client_id": clientID, "scope": scopes, "referrer": "yeet"], session)
        guard (200..<300).contains(status) else { throw failure("device code request", status, body) }
        let device = try parseDevice(body)
        show(device.prompt)
        if openBrowser { CodexLogin.openSystemBrowser(device.prompt.url) }
        try save(try await poll(device, session: session), directory: directory)
    }

    static func parseDevice(_ o: [String: Any]) throws -> Device {
        guard let deviceCode = o["device_code"] as? String, let code = o["user_code"] as? String,
              let page = o["verification_uri"] as? String,
              let url = URL(string: (o["verification_uri_complete"] as? String) ?? page) else {
            throw CodexCLIError("xAI device code response is incomplete")
        }
        // The link is handed to the system browser and the code is printed to the terminal, so both are checked.
        guard url.scheme == "https", let host = url.host, host == "x.ai" || host.hasSuffix(".x.ai") else {
            throw CodexCLIError("xAI returned an unexpected sign-in address")
        }
        guard code.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0 == "-" || ("0"..."9").contains($0)) }) else {
            throw CodexCLIError("xAI returned a malformed sign-in code")
        }
        return Device(deviceCode: deviceCode, prompt: Prompt(url: url, code: code),
                      interval: max(1, seconds(o["interval"]) ?? 5), expiresIn: seconds(o["expires_in"]) ?? 600)
    }

    static func poll(_ device: Device, session: URLSession) async throws -> Credential {
        let deadline = Date().addingTimeInterval(device.expiresIn)
        var interval = device.interval
        while Date() < deadline {
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            let (status, body) = try await post("token", ["grant_type": deviceGrant, "client_id": clientID,
                                                          "device_code": device.deviceCode], session)
            if (200..<300).contains(status) { return try credential(body, previousRefresh: nil) }
            switch body["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "access_denied", "authorization_denied": throw CodexCLIError("The Grok sign-in was denied")
            case "expired_token": throw CodexCLIError("The Grok sign-in code expired; start the login again")
            default: throw failure("sign-in", status, body)
            }
        }
        throw CodexCLIError("The Grok sign-in code expired; start the login again")
    }

    // MARK: Tokens

    /// The stored credential, refreshed and saved when it expires within a minute.
    static func validCredential(directory: URL, session: URLSession) async throws -> Credential? {
        guard let stored = load(directory: directory) else { return nil }
        guard stored.expiresAt.timeIntervalSinceNow < 60 else { return stored }
        let (status, body) = try await post("token", ["grant_type": "refresh_token", "refresh_token": stored.refreshToken,
                                                      "client_id": clientID], session)
        guard (200..<300).contains(status) else {
            // Another Yeet process may have rotated the token first. Its result is on disk by now.
            if let newer = load(directory: directory), newer.refreshToken != stored.refreshToken,
               newer.expiresAt.timeIntervalSinceNow > 0 { return newer }
            if body["error"] as? String == "invalid_grant" {
                throw CodexCLIError("The Grok sign-in has expired (run `yeet auth login grok-cli`)")
            }
            throw failure("token refresh", status, body)
        }
        let fresh = try credential(body, previousRefresh: stored.refreshToken)
        // A sign-out during the refresh stands.
        guard load(directory: directory) != nil else { return nil }
        try save(fresh, directory: directory)
        return fresh
    }

    static func credential(_ o: [String: Any], previousRefresh: String?) throws -> Credential {
        guard let access = o["access_token"] as? String, !access.isEmpty,
              let refresh = (o["refresh_token"] as? String) ?? previousRefresh else {
            throw CodexCLIError("xAI did not return access and refresh tokens")
        }
        let expiry = seconds(o["expires_in"]).map { Date().addingTimeInterval($0) }
            ?? CodexLogin.expiry(ofJWT: access) ?? Date().addingTimeInterval(3600)
        return Credential(accessToken: access, refreshToken: refresh, expiresAt: expiry)
    }

    // MARK: Helpers

    private static func seconds(_ value: Any?) -> TimeInterval? {
        (value as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && $0 > 0 ? min($0, 31_536_000) : nil }
    }

    /// The server's own error text, never the request or the raw body, which can hold tokens.
    private static func failure(_ what: String, _ status: Int, _ body: [String: Any]) -> CodexCLIError {
        let detail = (body["error_description"] as? String) ?? (body["error"] as? String)
        return CodexCLIError("xAI \(what) failed (\(status))\(detail.map { ": \($0)" } ?? "")")
    }

    private static func post(_ path: String, _ form: [String: String], _ session: URLSession) async throws -> (Int, [String: Any]) {
        var req = URLRequest(url: URL(string: "\(issuer)/\(path)")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("yeet", forHTTPHeaderField: "User-Agent")
        var c = URLComponents()
        c.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, resp) = try await session.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0,
                (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
    }
}
