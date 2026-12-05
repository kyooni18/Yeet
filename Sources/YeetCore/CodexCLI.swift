import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI

/// The ChatGPT subscription signed in with `yeet auth login codex-cli`, as provider `codex-cli`. It is separate from
/// `openai`, which uses an API key: both can be configured at once. The credential is Yeet's own OAuth record in
/// `credentials.json` (see `CodexLogin`), refreshed and saved back as it expires. Ports the OAuth path of `OpenAIProvider`
/// in `RuntimeSource/src/providers/openai.ts`.
public enum CodexCLI {
    public static let providerID = "codex-cli"
    static let baseURL = URL(string: "https://chatgpt.com/backend-api/codex")!

    /// Where the credential lives: the Yeet config directory.
    public static var directory: URL { ConfigStore.defaultDirectory() }

    /// Whether `yeet auth login codex-cli` has stored a ChatGPT sign-in.
    public static var isSignedIn: Bool { CodexLogin.load(directory: directory) != nil }

    /// The Codex protocol version the models endpoint requires: `YEET_CODEX_CLIENT_VERSION`, else `codex --version`,
    /// else the version the TypeScript runtime pinned.
    static let clientVersion: String = {
        let pattern = #"(\d+\.\d+\.\d+)"#
        func parse(_ s: String) -> String? {
            s.range(of: pattern, options: .regularExpression).map { String(s[$0]) }
        }
        if let v = ProcessInfo.processInfo.environment["YEET_CODEX_CLIENT_VERSION"].flatMap(parse) { return v }
        if let out = try? runCodex(["--version"], capture: true), let v = parse(out) { return v }
        return "0.151.0"
    }()

    static func runCodex(_ arguments: [String], capture: Bool) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["codex"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The provider, or nil when the Codex CLI is not signed in.
    public static func provider(session: URLSession = .shared) -> CodexCLIProvider? {
        isSignedIn ? CodexCLIProvider(session: session) : nil
    }
}

public struct CodexCLIError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

/// GenericAI's Codex `HTTPProvider` with the ChatGPT model catalog, which needs `client_version` and names models by `slug`.
public struct CodexCLIProvider: Provider {
    let auth: YeetCodexAuth
    let inner: HTTPProvider
    let session: URLSession

    init(session: URLSession) {
        auth = YeetCodexAuth(directory: CodexCLI.directory, session: session)
        self.session = session
        inner = HTTPProvider(name: CodexCLI.providerID, baseURL: CodexCLI.baseURL,
                             format: .openAIResponses(.init(stateless: true, codex: true)),
                             auth: .dynamic { [auth] in try await auth.headers() },
                             headers: ["originator": "codex_cli_rs"], session: session)
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> { inner.stream(request) }
    public func countTokens(_ request: ChatRequest) async throws -> TokenCount { try await inner.countTokens(request) }

    public func models() async throws -> [ModelInfo] {
        var c = URLComponents(url: CodexCLI.baseURL.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "client_version", value: CodexCLI.clientVersion)]
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = 15
        req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
        for (k, v) in try await auth.headers() { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GenericAIError.http(status: status, body: String(decoding: data, as: UTF8.self))
        }
        return Self.parseModels(data)
    }

    /// `{models: [{slug, visibility, context_window, ...}]}`; hidden models are left out. `{data: [{id}]}` is accepted too.
    static func parseModels(_ data: Data) -> [ModelInfo] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let entries = (json["models"] as? [[String: Any]]) ?? (json["data"] as? [[String: Any]]) ?? []
        var seen = Set<String>()
        return entries.compactMap { e in
            guard let id = (e["slug"] as? String) ?? (e["id"] as? String), !id.isEmpty,
                  (e["visibility"] as? String) != "hide", seen.insert(id).inserted else { return nil }
            var info = ModelInfo(id: id)
            info.contextWindow = (e["context_window"] as? Int) ?? (e["max_context_window"] as? Int)
            return info
        }
    }
}

/// Request headers from the stored `codex-cli` sign-in, refreshing it once at a time.
actor YeetCodexAuth {
    let directory: URL
    let session: URLSession
    init(directory: URL, session: URLSession) { self.directory = directory; self.session = session }

    func headers() async throws -> [String: String] {
        guard let c = try await CodexLogin.validCredential(directory: directory, session: session) else {
            throw CodexCLIError("codex-cli is not signed in (run `yeet auth login codex-cli`)")
        }
        return ["Authorization": "Bearer \(c.accessToken)", "ChatGPT-Account-ID": c.accountId]
    }
}
