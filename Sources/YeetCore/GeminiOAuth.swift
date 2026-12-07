import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The stored `gemini-web` Google sign-in (`credentials.json` `providers["gemini-web"]`, `type: "oauth"`) and its refresh,
/// as `resolve("gemini-web")` / `refreshGeminiOAuth` in `RuntimeSource/src/auth.ts` and `gemini-oauth.ts`. Only what
/// reading and refreshing the saved credential needs; the browser login itself is not part of this.
public enum GeminiOAuth {
    public static let providerID = "gemini-web"
    static let clientID = "681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com"

    public struct Credential: Sendable {
        public var accessToken: String
        public var expiresAt: Date?
        public var projectId: String?
    }

    public struct ExpiredError: Error, CustomStringConvertible {
        public var description: String {
            "gemini-web OAuth session expired. Sign in again to continue using your subscription."
        }
    }

    /// The saved credential with a usable access token, refreshed and saved when it expires within a minute.
    /// `nil` when there is no OAuth sign-in; throws when it expired and cannot be refreshed.
    public static func validCredential(directory: URL, session: URLSession = .shared) async throws -> Credential? {
        let url = directory.appendingPathComponent("credentials.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let providers = root["providers"] as? [String: [String: Any]] ?? [:]
        // The TypeScript runtime migrated an OAuth record under the old `gemini` id.
        let id = providers[providerID] != nil ? providerID : "gemini"
        let clients = root["oauthClients"] as? [String: [String: Any]] ?? [:]
        let client = clients[id] ?? clients[providerID]
        guard var record = providers[id], record["type"] as? String == "oauth",
              var access = record["accessToken"] as? String else { return nil }
        var expiry = (record["expiresAt"] as? String).flatMap(CodexLogin.parseISO)
        if let e = expiry, e.timeIntervalSinceNow < 60, let refresh = record["refreshToken"] as? String, !refresh.isEmpty {
            let p = try await refreshRequest(refresh, client: client, session: session)
            access = p.accessToken
            expiry = Date().addingTimeInterval(p.expiresIn)
            record["accessToken"] = access
            record["expiresAt"] = CodexLogin.iso(expiry!)
            if let r = p.refreshToken { record["refreshToken"] = r }
            if let t = p.tokenType { record["tokenType"] = t }
            if let s = p.scope { record["scope"] = s }
            let saved = record
            try CodexLogin.updateCredentials(directory: directory) { $0[providerID] = saved; if id != providerID { $0[id] = nil } }
        }
        if let e = expiry, e <= Date() { throw ExpiredError() }
        let project = (client?["projectId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Credential(accessToken: access, expiresAt: expiry, projectId: project)
    }

    private static func refreshRequest(_ refreshToken: String, client: [String: Any]?, session: URLSession) async throws
        -> (accessToken: String, refreshToken: String?, tokenType: String?, scope: String?, expiresIn: TimeInterval) {
        let configured = (client?["clientId"] as? String).map { $0.trimmingCharacters(in: .whitespaces) }
        let id = configured.flatMap { $0.isEmpty || $0 == "gemini-cli-core" ? nil : $0 } ?? clientID
        var form = ["client_id": id, "refresh_token": refreshToken, "grant_type": "refresh_token"]
        if let secret = client?["clientSecret"] as? String, !secret.isEmpty, id != clientID { form["client_secret"] = secret }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CodexCLIError("Gemini OAuth refresh failed (\(status)): \(String(decoding: data, as: UTF8.self))")
        }
        let p = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard let access = p["access_token"] as? String else {
            throw CodexCLIError("Gemini OAuth refresh did not return an access token")
        }
        let expires = (p["expires_in"] as? NSNumber)?.doubleValue ?? (p["expires_in"] as? String).flatMap(Double.init) ?? 3600
        return (access, p["refresh_token"] as? String, p["token_type"] as? String, p["scope"] as? String,
                expires.isFinite ? expires : 3600)
    }
}

/// EXAONE reports rate limits only as `x-{second,minute,day}-rate-limit[-remaining]` headers on its API responses
/// (`RuntimeSource/src/providers/exaone.ts`). An EXAONE client records each response here; `yeet usage exaone` reads the
/// latest snapshot seen in this process.
public enum ExaoneRateLimits {
    public struct Window: Sendable, Equatable { public var window: String; public var limit: Double; public var remaining: Double }
    public struct Snapshot: Sendable { public var observedAt: Date; public var windows: [Window] }

    nonisolated(unsafe) private static var latestSnapshot: Snapshot?
    private static let lock = NSLock()

    public static var latest: Snapshot? { lock.withLock { latestSnapshot } }

    /// Parses the headers (header lookup is case-insensitive) and keeps the snapshot when it has any window.
    @discardableResult
    public static func record(_ header: (String) -> String?, at date: Date = Date()) -> Snapshot? {
        guard let snapshot = parse(header, at: date) else { return nil }
        lock.withLock { latestSnapshot = snapshot }
        return snapshot
    }

    public static func parse(_ header: (String) -> String?, at date: Date = Date()) -> Snapshot? {
        let windows = ["second", "minute", "day"].compactMap { window -> Window? in
            guard let rawLimit = header("x-\(window)-rate-limit"), let limit = Double(rawLimit.trimmingCharacters(in: .whitespaces)),
                  limit.isFinite, limit > 0,
                  let remaining = header("x-\(window)-rate-limit-remaining").flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  remaining.isFinite else { return nil }
            return Window(window: window, limit: limit, remaining: max(0, min(limit, remaining)))
        }
        return windows.isEmpty ? nil : Snapshot(observedAt: date, windows: windows)
    }
}
