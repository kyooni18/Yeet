import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The OpenCode account sign-in behind `opencode-go`, saved in `credentials.json` under `providers["opencode-go"]`
/// (`type: "oauth"`). It is the device-code flow (RFC 8628) against the OpenCode Console with OpenCode's public CLI
/// client, ported from OpenCode's `plugin/provider/opencode.ts`. The token belongs to one workspace, whose id is sent
/// as `x-org-id` with each request.
public enum OpenCodeGoLogin {
    static let server = "https://opencode.ai/console"
    static let clientID = "opencode-cli"
    static let deviceGrant = "urn:ietf:params:oauth:grant-type:device_code"

    public struct Credential: Sendable, Equatable {
        public var accessToken: String
        public var refreshToken: String
        public var expiresAt: Date
        public var orgID: String?
        public var orgName: String?
    }

    /// What the user needs to approve the sign-in. `url` carries the code.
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
              let r = (o["providers"] as? [String: Any])?[OpenCodeGo.providerID] as? [String: Any], r["type"] as? String == "oauth",
              let access = r["accessToken"] as? String, let refresh = r["refreshToken"] as? String else { return nil }
        // A record without a readable expiry is refreshed on first use.
        return Credential(accessToken: access, refreshToken: refresh,
                          expiresAt: (r["expiresAt"] as? String).flatMap(CodexLogin.parseISO) ?? .distantPast,
                          orgID: r["orgId"] as? String, orgName: r["orgName"] as? String)
    }

    static func save(_ c: Credential, directory: URL) throws {
        try CodexLogin.updateCredentials(directory: directory) { providers in
            var record: [String: Any] = [
                "type": "oauth", "accessToken": c.accessToken, "refreshToken": c.refreshToken, "source": "browser",
                "expiresAt": CodexLogin.iso(c.expiresAt),
                "createdAt": (providers[OpenCodeGo.providerID]?["createdAt"] as? String) ?? CodexLogin.iso(Date()),
            ]
            if let id = c.orgID { record["orgId"] = id }
            if let name = c.orgName { record["orgName"] = name }
            providers[OpenCodeGo.providerID] = record
        }
    }

    // MARK: Sign-in

    /// Runs the device-code sign-in and saves the credential. `show` receives the page and code to approve; with
    /// `openBrowser` the system browser is opened too.
    public static func login(directory: URL, openBrowser: Bool, session: URLSession = .shared,
                             show: @Sendable (Prompt) -> Void) async throws {
        let (status, body) = try await post("auth/device/code", ["client_id": clientID, "supports_org_scope": true], session)
        guard (200..<300).contains(status) else { throw failure("device code request", status, body) }
        let device = try parseDevice(body)
        show(device.prompt)
        if openBrowser { CodexLogin.openSystemBrowser(device.prompt.url) }
        var credential = try await poll(device, session: session)
        try await chooseWorkspace(&credential, session: session)
        try save(credential, directory: directory)
    }

    static func parseDevice(_ o: [String: Any]) throws -> Device {
        guard let deviceCode = o["device_code"] as? String, let code = o["user_code"] as? String,
              let page = o["verification_uri_complete"] as? String,
              let url = URL(string: page, relativeTo: URL(string: server + "/"))?.absoluteURL else {
            throw CodexCLIError("OpenCode device code response is incomplete")
        }
        // The link is handed to the system browser and the code is printed to the terminal, so both are checked.
        guard url.scheme == "https", let host = url.host, host == "opencode.ai" || host.hasSuffix(".opencode.ai") else {
            throw CodexCLIError("OpenCode returned an unexpected sign-in address")
        }
        guard code.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0 == "-" || ("0"..."9").contains($0)) }) else {
            throw CodexCLIError("OpenCode returned a malformed sign-in code")
        }
        return Device(deviceCode: deviceCode, prompt: Prompt(url: url, code: code),
                      interval: max(1, seconds(o["interval"]) ?? 5), expiresIn: seconds(o["expires_in"]) ?? 600)
    }

    static func poll(_ device: Device, session: URLSession) async throws -> Credential {
        let deadline = Date().addingTimeInterval(device.expiresIn)
        var interval = device.interval
        while Date() < deadline {
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            let (status, body) = try await post("auth/device/token", ["grant_type": deviceGrant, "client_id": clientID,
                                                                      "device_code": device.deviceCode], session)
            if (200..<300).contains(status), body["access_token"] != nil { return try credential(body, previous: nil) }
            // A busy or failing server is asked again until the code expires.
            if status == 408 || status == 429 || status >= 500 { interval = min(interval + 5, 60); continue }
            switch body["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval = min(interval + 5, 60)
            case "access_denied": throw CodexCLIError("The OpenCode sign-in was denied")
            case "expired_token": throw CodexCLIError("The OpenCode sign-in code expired; start the login again")
            default: throw failure("sign-in", status, body)
            }
        }
        throw CodexCLIError("The OpenCode sign-in code expired; start the login again")
    }

    /// Records the workspace the sign-in chose. A token that names none takes the first by name, as OpenCode does.
    static func chooseWorkspace(_ c: inout Credential, session: URLSession) async throws {
        var req = request("api/orgs")
        req.setValue("Bearer \(c.accessToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CodexCLIError("OpenCode workspace lookup failed (\(status))")
        }
        let orgs = list.compactMap { o -> (id: String, name: String)? in
            guard let id = o["id"] as? String, let name = o["name"] as? String else { return nil }
            return (id, name)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let chosen = c.orgID.map { id in orgs.first { $0.id == id } } ?? orgs.first
        if c.orgID != nil, chosen == nil { throw CodexCLIError("The OpenCode workspace of this sign-in was not found") }
        c.orgID = chosen?.id
        c.orgName = chosen?.name
    }

    // MARK: Tokens

    /// The stored credential, refreshed and saved when it expires within a minute.
    static func validCredential(directory: URL, session: URLSession) async throws -> Credential? {
        guard let stored = load(directory: directory) else { return nil }
        guard stored.expiresAt.timeIntervalSinceNow < 60 else { return stored }
        let (status, body) = try await post("auth/device/token", ["grant_type": "refresh_token",
                                                                  "refresh_token": stored.refreshToken, "client_id": clientID], session)
        guard (200..<300).contains(status) else {
            // Another Yeet process may have rotated the token first. Its result is on disk by now.
            if let newer = load(directory: directory), newer.refreshToken != stored.refreshToken,
               newer.expiresAt.timeIntervalSinceNow > 0 { return newer }
            if body["error"] as? String == "invalid_grant" {
                throw CodexCLIError("The OpenCode sign-in has expired (run `yeet auth login opencode-go`)")
            }
            throw failure("token refresh", status, body)
        }
        let fresh = try credential(body, previous: stored)
        // A sign-out during the refresh stands.
        guard load(directory: directory) != nil else { return nil }
        try save(fresh, directory: directory)
        return fresh
    }

    /// Ends the sign-in on the server, so its refresh token stops working. Failure is ignored: the local record is
    /// removed either way, and an unused token expires.
    public static func revoke(directory: URL, session: URLSession = .shared) async {
        guard let stored = load(directory: directory) else { return }
        var req = request("auth/oauth/revoke")
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = [URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "token", value: stored.refreshToken),
                        URLQueryItem(name: "token_type_hint", value: "refresh_token")]
        req.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        _ = try? await session.data(for: req)
    }

    static func credential(_ o: [String: Any], previous: Credential?) throws -> Credential {
        guard let access = o["access_token"] as? String, !access.isEmpty,
              let refresh = (o["refresh_token"] as? String) ?? previous?.refreshToken else {
            throw CodexCLIError("OpenCode did not return access and refresh tokens")
        }
        let expiry = seconds(o["expires_in"]).map { Date().addingTimeInterval($0) }
            ?? CodexLogin.expiry(ofJWT: access) ?? Date().addingTimeInterval(3600)
        let orgID = o["org_id"] as? String
        return Credential(accessToken: access, refreshToken: refresh, expiresAt: expiry, orgID: orgID ?? previous?.orgID,
                          orgName: orgID == nil || orgID == previous?.orgID ? previous?.orgName : nil)
    }

    // MARK: Helpers

    private static func seconds(_ value: Any?) -> TimeInterval? {
        (value as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && $0 > 0 ? min($0, 31_536_000) : nil }
    }

    /// The server's own error text, never the request or the raw body, which can hold tokens.
    private static func failure(_ what: String, _ status: Int, _ body: [String: Any]) -> CodexCLIError {
        let detail = (body["error_description"] as? String) ?? (body["error"] as? String)
        return CodexCLIError("OpenCode \(what) failed (\(status))\(detail.map { ": \($0)" } ?? "")")
    }

    private static func request(_ path: String) -> URLRequest {
        var req = URLRequest(url: URL(string: "\(server)/\(path)")!)
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("yeet", forHTTPHeaderField: "User-Agent")
        return req
    }

    private static func post(_ path: String, _ json: [String: Any], _ session: URLSession) async throws -> (Int, [String: Any]) {
        var req = request(path)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let (data, resp) = try await session.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0,
                (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
    }
}
