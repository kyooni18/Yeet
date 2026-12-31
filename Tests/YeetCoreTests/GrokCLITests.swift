import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI
import Testing
@testable import YeetCore

/// Answers xAI's token endpoint and records each request body.
private final class XAIStub: URLProtocol {
    nonisolated(unsafe) static var replies: [(Int, String)] = []
    nonisolated(unsafe) static var bodies: [String] = []
    nonisolated(unsafe) static var beforeReply: (() -> Void)?
    static let lock = NSLock()

    static func session(_ replies: [(Int, String)], beforeReply: (() -> Void)? = nil) -> URLSession {
        lock.withLock { self.replies = replies; bodies = []; self.beforeReply = beforeReply }
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [XAIStub.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let s = request.httpBodyStream {
            s.open(); defer { s.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = s.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer[0..<n]) }
        }
        let (reply, hook) = Self.lock.withLock {
            Self.bodies.append(String(decoding: body, as: UTF8.self))
            return (Self.replies.isEmpty ? (500, "{}") : Self.replies.removeFirst(), Self.beforeReply)
        }
        hook?()
        Thread.sleep(forTimeInterval: 0.05)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct GrokCLITests {
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private let expired = GrokLogin.Credential(accessToken: "old", refreshToken: "r1", expiresAt: Date(timeIntervalSinceNow: -5))
    private let rotated = #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#

    @Test func deviceSignInWaitsForApprovalAndSaves() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        try CodexLogin.updateCredentials(directory: dir) { $0["openrouter"] = ["type": "api-key", "value": "k"] }
        let session = XAIStub.session([
            (200, #"{"device_code":"d","user_code":"AB-12","verification_uri":"https://accounts.x.ai/device","expires_in":60,"interval":1}"#),
            (400, #"{"error":"authorization_pending"}"#), (200, rotated),
        ])
        try await GrokLogin.login(directory: dir, openBrowser: false, session: session) { #expect($0.code == "AB-12") }
        let saved = try #require(GrokLogin.load(directory: dir))
        #expect(saved.accessToken == "new" && saved.refreshToken == "r2" && saved.expiresAt.timeIntervalSinceNow > 3000)
        #expect(XAIStub.bodies.last?.contains("device_code=d") == true)
        let text = try String(contentsOf: dir.appendingPathComponent("credentials.json"), encoding: .utf8)
        #expect(text.contains("openrouter"))
    }

    @Test func signInAddressOutsideXAIIsRefused() {
        for address in ["https://x.ai.example.com/d", "http://accounts.x.ai/d", "https://evilx.ai/d"] {
            #expect(throws: CodexCLIError.self) {
                _ = try GrokLogin.parseDevice(["device_code": "d", "user_code": "A", "verification_uri": address])
            }
        }
    }

    @Test func concurrentRequestsShareOneRefresh() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        try GrokLogin.save(expired, directory: dir)
        let session = XAIStub.session([(200, rotated)])
        let headers = try await withThrowingTaskGroup(of: [String: String].self) { group in
            for _ in 0..<8 { group.addTask { try await YeetGrokAuth.shared.headers(directory: dir, session: session) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(headers.allSatisfy { $0["Authorization"] == "Bearer new" })
        #expect(XAIStub.bodies.count == 1)
        #expect(GrokLogin.load(directory: dir)?.refreshToken == "r2")
    }

    @Test func refreshLostToAnotherProcessUsesItsToken() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        try GrokLogin.save(expired, directory: dir)
        let other = GrokLogin.Credential(accessToken: "theirs", refreshToken: "r9", expiresAt: Date(timeIntervalSinceNow: 3600))
        let session = XAIStub.session([(400, #"{"error":"invalid_grant"}"#)]) { try? GrokLogin.save(other, directory: dir) }
        #expect(try await GrokLogin.validCredential(directory: dir, session: session)?.accessToken == "theirs")
    }

    @Test func rejectedRefreshAsksForANewSignIn() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        try GrokLogin.save(expired, directory: dir)
        let session = XAIStub.session([(400, #"{"error":"invalid_grant"}"#)])
        await #expect(throws: CodexCLIError.self) { _ = try await GrokLogin.validCredential(directory: dir, session: session) }
    }

    @Test func effortFollowsTheModel() {
        func effort(_ model: String, _ level: String?) -> String? {
            var r = ChatRequest(model: model, messages: [])
            ReasoningPolicy.apply(&r, provider: "grok-cli", model: model, level: level)
            return r.reasoning?.rawValue
        }
        #expect(effort("grok-4.6", "max") == "xhigh")
        #expect(effort("grok-4.5", "xhigh") == "high")
        #expect(effort("grok-4.6", nil) == nil)
        #expect(effort("grok-4.20-reasoning", "high") == nil)
        #expect(ReasoningPolicy.choices(for: "grok-cli/grok-4.6").last == "xhigh")
        #expect(ReasoningPolicy.choices(for: "grok-cli/grok-4.5").last == "high")
    }

    @Test func catalogKeepsVisibleChatModels() {
        let body = #"{"data":[{"id":"grok-4.7","context_window":256000},{"id":"grok-imagine-image"},{"id":"grok-old","hidden":true},{"id":"grok-4.7"}]}"#
        let models = GrokCLIProvider.parseModels(Data(body.utf8))
        #expect(models.map(\.id) == ["grok-4.7"])
        #expect(models.first?.contextWindow == 256_000)
    }
}
