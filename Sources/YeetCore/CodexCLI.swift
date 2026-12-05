import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI

/// The ChatGPT subscription reached through the Codex CLI login (`codex login`), as provider `codex-cli`. It is separate
/// from `openai`, which uses an API key: both can be configured at once. The credential is the Codex CLI's own
/// `~/.codex/auth.json` (or `$CODEX_HOME/auth.json`); GenericAI's `CodexAuth` refreshes it and writes rotated tokens back,
/// so the Codex CLI keeps working. Ports the OAuth path of `OpenAIProvider` in `RuntimeSource/src/providers/openai.ts`.
public enum CodexCLI {
    public static let providerID = "codex-cli"
    static let baseURL = URL(string: "https://chatgpt.com/backend-api/codex")!

    /// `$CODEX_HOME/auth.json`, else `~/.codex/auth.json`.
    public static var authFileURL: URL {
        let env = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let home = env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return home.appendingPathComponent("auth.json")
    }

    /// Whether the Codex CLI has a ChatGPT login (tokens, not only an API key) on this machine.
    public static var isSignedIn: Bool {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String else { return false }
        return !access.isEmpty
    }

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

    /// Runs the `codex` executable (`YEET_CODEX_BIN`, else found on `PATH`). With `capture`, returns its standard output;
    /// otherwise it shares this terminal, for the interactive login, and throws on a non-zero exit.
    @discardableResult
    public static func runCodex(_ arguments: [String], capture: Bool = false) throws -> String {
        let process = Process()
        if let bin = ProcessInfo.processInfo.environment["YEET_CODEX_BIN"], !bin.isEmpty {
            process.executableURL = URL(fileURLWithPath: bin)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["codex"] + arguments
        }
        let pipe = Pipe()
        if capture { process.standardOutput = pipe; process.standardError = FileHandle.nullDevice }
        try process.run()
        let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CodexCLIError("codex \(arguments.joined(separator: " ")) exited with status \(process.terminationStatus)"
                                + (capture ? "" : ". Is the Codex CLI installed? (npm install -g @openai/codex)"))
        }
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
    let auth: CodexAuth
    let inner: HTTPProvider
    let session: URLSession

    init(session: URLSession) {
        auth = CodexAuth(fileURL: CodexCLI.authFileURL)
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
