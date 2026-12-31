import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI

/// The Grok subscription signed in with `yeet auth login grok-cli`, as provider `grok-cli`. The credential is Yeet's own
/// OAuth record in `credentials.json` (see `GrokLogin`). Requests go to the subscription endpoint Grok Build uses: the public
/// `api.x.ai` bills API credits and answers a subscription sign-in with 403. That endpoint refuses a request without a Grok
/// CLI version, so one is declared; the `User-Agent` stays `yeet`.
public enum GrokCLI {
    public static let providerID = "grok-cli"
    static let baseURL = URL(string: "https://cli-chat-proxy.grok.com/v1")!

    /// The oldest Grok CLI version the endpoint accepts is raised from time to time (HTTP 426), so it can be overridden.
    static var headers: [String: String] {
        ["User-Agent": "yeet",
         "x-grok-client-version": ProcessInfo.processInfo.environment["YEET_GROK_CLIENT_VERSION"] ?? "1.0.13"]
    }

    /// Names `yeet auth` accepts for `grok-cli`.
    public static let aliases: Set<String> = ["grok", "grok-build"]

    /// Where the credential lives: the Yeet config directory.
    public static var directory: URL { ConfigStore.defaultDirectory() }

    /// Whether `yeet auth login grok-cli` has stored a sign-in.
    public static var isSignedIn: Bool { GrokLogin.load(directory: directory) != nil }

    /// The provider, or nil without a sign-in.
    public static func provider(session: URLSession = .shared) -> GrokCLIProvider? {
        isSignedIn ? GrokCLIProvider(directory: directory, session: session) : nil
    }

    /// `(major, minor)` of `grok-4.6` and the like; nil for other names, such as `grok-4` or `grok-code-fast-1`.
    static func version(_ model: String) -> (major: Int, minor: Int)? {
        guard let r = model.range(of: #"^grok-\d+\.\d+"#, options: .regularExpression) else { return nil }
        let p = model[r].dropFirst(5).split(separator: ".").compactMap { Int($0) }
        return p.count == 2 ? (p[0], p[1]) : nil
    }

    /// The effort to send, or nil to send none. Grok 4.6 and later take xhigh and 4.5 stops at high, as Grok Build's catalog
    /// lists them. The 4.20 variants fix reasoning by name and refuse the option; older names are left at their default.
    static func effort(_ model: String, _ level: String) -> String? {
        guard let v = version(model), v.major > 4 || (v.major == 4 && v.minor >= 3 && v.minor < 20) else { return nil }
        guard level == "xhigh" || level == "max" else { return level }
        return takesXHigh(model) ? "xhigh" : "high"
    }

    static func takesXHigh(_ model: String) -> Bool {
        guard let v = version(model) else { return false }
        return v.major > 4 || (v.major == 4 && v.minor >= 6 && v.minor < 20)
    }
}

public struct GrokCLIProvider: Provider {
    let inner: HTTPProvider
    let directory: URL
    let session: URLSession

    init(directory: URL, session: URLSession) {
        self.directory = directory
        self.session = session
        inner = HTTPProvider(name: GrokCLI.providerID, baseURL: GrokCLI.baseURL, format: .openAIResponses(.init(stateless: true)),
                             auth: .dynamic { try await YeetGrokAuth.shared.headers(directory: directory, session: session) },
                             headers: GrokCLI.headers, session: session)
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> { inner.stream(request) }
    public func countTokens(_ request: ChatRequest) async throws -> TokenCount { try await inner.countTokens(request) }

    public func models() async throws -> [ModelInfo] {
        var req = URLRequest(url: GrokCLI.baseURL.appendingPathComponent("models"))
        req.timeoutInterval = 15
        for (k, v) in GrokCLI.headers { req.setValue(v, forHTTPHeaderField: k) }
        for (k, v) in try await YeetGrokAuth.shared.headers(directory: directory, session: session) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GenericAIError.http(status: status, body: String(decoding: data, as: UTF8.self))
        }
        return Self.parseModels(data)
    }

    /// `{data: [{id, context_window, hidden, ...}]}`. Hidden entries and the image and video models are left out.
    static func parseModels(_ data: Data) -> [ModelInfo] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["data"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return entries.compactMap { e in
            guard let id = e["id"] as? String, !id.isEmpty, e["hidden"] as? Bool != true,
                  !["imagine", "image", "video"].contains(where: id.contains), seen.insert(id).inserted else { return nil }
            var info = ModelInfo(id: id)
            info.contextWindow = e["context_window"] as? Int
            return info
        }
    }
}

/// Request headers from the stored `grok-cli` sign-in. Callers that arrive during a refresh wait for it, since presenting
/// the same refresh token twice can revoke the sign-in.
actor YeetGrokAuth {
    static let shared = YeetGrokAuth()
    private var pending: [URL: Task<GrokLogin.Credential?, Error>] = [:]

    func headers(directory: URL, session: URLSession) async throws -> [String: String] {
        let task: Task<GrokLogin.Credential?, Error>
        if let running = pending[directory] {
            task = running
        } else {
            task = Task { try await GrokLogin.validCredential(directory: directory, session: session) }
            pending[directory] = task
            Task { _ = await task.result; pending[directory] = nil }
        }
        guard let c = try await task.value else {
            throw CodexCLIError("grok-cli is not signed in (run `yeet auth login grok-cli`)")
        }
        return ["Authorization": "Bearer \(c.accessToken)"]
    }
}
