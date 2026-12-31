import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI

/// The OpenCode Go subscription, as provider `opencode-go`. It signs in with an OpenCode account
/// (`yeet auth login opencode-go`, see `OpenCodeGoLogin`) or with a Console API key (`yeet auth set-key opencode-go`
/// or `OPENCODE_API_KEY`). Go serves its models over four wire protocols; the public model catalog says which one each
/// model speaks.
public enum OpenCodeGo {
    public static let providerID = "opencode-go"
    static let root = "https://opencode.ai/inference/go"
    /// Go asks each client to name itself.
    static let userAgent = "yeet/0.3.0"

    /// The conversation the requests belong to. Go refuses a model request without one, and routes and caches by it.
    @TaskLocal public static var conversation: String?
    /// For a run that names no conversation, such as `yeet run`.
    static let processConversation = UUID().uuidString.lowercased()

    /// Where the sign-in lives: the Yeet config directory.
    public static var directory: URL { ConfigStore.defaultDirectory() }

    /// Whether `yeet auth login opencode-go` has stored a sign-in.
    public static var isSignedIn: Bool { OpenCodeGoLogin.load(directory: directory) != nil }

    /// The provider for the account sign-in, else for `apiKey`; nil with neither.
    public static func provider(apiKey: String?, session: URLSession = .shared) -> OpenCodeGoProvider? {
        if isSignedIn { return OpenCodeGoProvider(credential: .account(directory), session: session) }
        return apiKey.map { OpenCodeGoProvider(credential: .key($0), session: session) }
    }

    enum Wire: String {
        case chat = "chat-completions", responses, messages, gemini = "generate-content"

        var base: String {
            switch self {
            case .chat, .responses: root + "/openai/v1"
            case .messages: root + "/anthropic/v1"
            case .gemini: root + "/google/v1beta"
            }
        }

        /// For a model the catalog does not describe.
        static func guess(_ model: String) -> Wire {
            if model.hasPrefix("claude-") || model.hasPrefix("qwen") { return .messages }
            if model.hasPrefix("gemini-") { return .gemini }
            if ["gpt-", "grok-", "muse-", "subq-"].contains(where: model.hasPrefix) { return .responses }
            return .chat
        }
    }

    struct Model {
        var info: ModelInfo
        var wire: Wire
        var baseURL: String
        var echoesReasoning: Bool
    }

    /// The chat models of `{data: [{id, type, api: {<protocol>: {base_url}}, limit, capabilities, modalities}]}`.
    static func parseCatalog(_ data: Data) -> [Model] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["data"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return entries.compactMap { e -> Model? in
            guard let id = e["id"] as? String, !id.isEmpty, (e["type"] as? String ?? "chat") == "chat",
                  seen.insert(id).inserted else { return nil }
            // The protocols can sit at the top level or under `cost`.
            let api = (e["api"] ?? (e["cost"] as? [String: Any])?["api"]) as? [String: Any] ?? [:]
            // A model can offer two protocols; the first of these it has is used.
            let offered = [Wire.responses, .chat, .messages, .gemini].first { api[$0.rawValue] != nil }
            let wire = offered ?? Wire.guess(id)
            let entry = api[wire.rawValue] as? [String: Any]
            // The credential goes to this address, so only OpenCode's own is accepted.
            let listed = (entry?["base_url"] as? String).flatMap { url in
                URL(string: url).flatMap { $0.scheme == "https" && $0.host == "opencode.ai" ? url : nil }
            }
            let capabilities = e["capabilities"] as? [String: Any]
            let limit = e["limit"] as? [String: Any]
            var info = ModelInfo(id: id, displayName: e["name"] as? String)
            info.contextWindow = limit?["context"] as? Int
            info.maxOutputTokens = limit?["output"] as? Int
            info.reasoningEfforts = ((capabilities?["reasoning"] as? [String: Any])?["effort"] as? [String])?
                .map { ReasoningEffort($0) }
            info.supportsImages = ((e["modalities"] as? [String: Any])?["input"] as? [String])
                .map { $0.contains { $0 == "image" || $0.hasPrefix("image/") } }
            let compatibility = entry?["compatibility"] as? [String: Any]
            return Model(info: info, wire: wire, baseURL: listed ?? wire.base,
                         echoesReasoning: compatibility?["reasoning_field"] as? String == "reasoning_content")
        }
    }
}

/// The model list, fetched once per process. It is public, so no credential goes with the request.
actor OpenCodeGoCatalog {
    static let shared = OpenCodeGoCatalog()
    private var cached: [OpenCodeGo.Model] = []

    func models(session: URLSession, refresh: Bool = false) async throws -> [OpenCodeGo.Model] {
        if !refresh, !cached.isEmpty { return cached }
        var req = URLRequest(url: URL(string: OpenCodeGo.root + "/v1/models")!)
        req.timeoutInterval = 15
        req.setValue(OpenCodeGo.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GenericAIError.http(status: status, body: String(decoding: data, as: UTF8.self))
        }
        cached = OpenCodeGo.parseCatalog(data)
        return cached
    }
}

public struct OpenCodeGoProvider: Provider {
    enum Credential: Sendable {
        case account(URL)
        case key(String)
    }

    let credential: Credential
    let session: URLSession

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (inner, request) = await route(request)
                    for try await event in inner.stream(request) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func countTokens(_ request: ChatRequest) async throws -> TokenCount {
        let (inner, request) = await route(request)
        return try await inner.countTokens(request)
    }

    public func models() async throws -> [ModelInfo] {
        // The list is public, so an expired or revoked sign-in is reported here rather than on the first run.
        _ = try await headers()
        return try await OpenCodeGoCatalog.shared.models(session: session, refresh: true).map(\.info)
    }

    /// The backend for the request's model, and the request with its effort fitted to what the model accepts.
    func route(_ request: ChatRequest) async -> (HTTPProvider, ChatRequest) {
        // A model the catalog cannot describe is still sent, over the protocol its name suggests.
        let model = try? await OpenCodeGoCatalog.shared.models(session: session).first { $0.info.id == request.model }
        let wire = model?.wire ?? OpenCodeGo.Wire.guess(request.model)
        var request = request
        if let effort = request.reasoning, let supported = model?.info.reasoningEfforts, !supported.isEmpty {
            request.reasoning = effort.clamped(to: supported)
        }
        let format: APIFormat = switch wire {
        case .chat: .openAIChat(.init(reasoningField: "reasoning_effort", echoReasoning: model?.echoesReasoning ?? false,
                                      imageDetail: false))
        case .responses: .openAIResponses(.init(stateless: true))
        case .messages: .anthropic(.init())
        case .gemini: .gemini
        }
        let inner = HTTPProvider(name: OpenCodeGo.providerID, baseURL: URL(string: model?.baseURL ?? wire.base)!,
                                 format: format, auth: .dynamic { try await headers() },
                                 headers: ["User-Agent": OpenCodeGo.userAgent,
                                           "x-opencode-session": OpenCodeGo.conversation ?? OpenCodeGo.processConversation],
                                 session: session)
        return (inner, request)
    }

    func headers() async throws -> [String: String] {
        switch credential {
        case .key(let key): return ["Authorization": "Bearer \(key)"]
        case .account(let directory):
            return try await YeetOpenCodeGoAuth.shared.headers(directory: directory, session: session)
        }
    }
}

/// Request headers from the stored account sign-in. Callers that arrive during a refresh wait for it, since the refresh
/// token is rotated by each use.
actor YeetOpenCodeGoAuth {
    static let shared = YeetOpenCodeGoAuth()
    private var pending: [URL: Task<OpenCodeGoLogin.Credential?, Error>] = [:]

    func headers(directory: URL, session: URLSession) async throws -> [String: String] {
        let task: Task<OpenCodeGoLogin.Credential?, Error>
        if let running = pending[directory] {
            task = running
        } else {
            task = Task { try await OpenCodeGoLogin.validCredential(directory: directory, session: session) }
            pending[directory] = task
            Task { _ = await task.result; pending[directory] = nil }
        }
        guard let c = try await task.value else {
            throw CodexCLIError("opencode-go is not signed in (run `yeet auth login opencode-go`)")
        }
        var headers = ["Authorization": "Bearer \(c.accessToken)"]
        if let org = c.orgID { headers["x-org-id"] = org }
        return headers
    }
}
