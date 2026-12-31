import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GenericAI
import Testing
@testable import YeetCore

/// Answers the Console's sign-in endpoints and records each request.
private final class ConsoleStub: URLProtocol {
    nonisolated(unsafe) static var replies: [(Int, String)] = []
    nonisolated(unsafe) static var requests: [(path: String, authorization: String?)] = []
    static let lock = NSLock()

    static func session(_ replies: [(Int, String)]) -> URLSession {
        lock.withLock { self.replies = replies; requests = [] }
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [ConsoleStub.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.requests.append((request.url!.path, request.value(forHTTPHeaderField: "Authorization")))
            return Self.replies.isEmpty ? (500, "{}") : Self.replies.removeFirst()
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct OpenCodeGoTests {
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @Test func accountSignInSavesTokensAndWorkspace() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let session = ConsoleStub.session([
            (200, #"{"device_code":"d","user_code":"AB-12","verification_uri_complete":"/console/device?user_code=AB-12","expires_in":60,"interval":1}"#),
            (400, #"{"error":"authorization_pending"}"#),
            (200, #"{"access_token":"a1","refresh_token":"r1","expires_in":3600}"#),
            (200, #"[{"id":"org_z","name":"Zed"},{"id":"org_a","name":"Acme"}]"#),
        ])
        try await OpenCodeGoLogin.login(directory: dir, openBrowser: false, session: session) {
            #expect($0.url.absoluteString == "https://opencode.ai/console/device?user_code=AB-12")
        }
        let saved = try #require(OpenCodeGoLogin.load(directory: dir))
        #expect(saved.accessToken == "a1" && saved.refreshToken == "r1" && saved.orgID == "org_a")
        #expect(ConsoleStub.requests.last?.authorization == "Bearer a1")
    }

    @Test func expiredTokenIsRefreshedAndKeepsItsWorkspace() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        try OpenCodeGoLogin.save(.init(accessToken: "old", refreshToken: "r1", expiresAt: Date(timeIntervalSinceNow: -5),
                                       orgID: "org_a", orgName: "Acme"), directory: dir)
        let session = ConsoleStub.session([(200, #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#)])
        let headers = try await YeetOpenCodeGoAuth().headers(directory: dir, session: session)
        #expect(headers == ["Authorization": "Bearer new", "x-org-id": "org_a"])
        #expect(OpenCodeGoLogin.load(directory: dir)?.refreshToken == "r2")
    }

    @Test func signInAddressOutsideOpenCodeIsRefused() {
        #expect(throws: CodexCLIError.self) {
            try OpenCodeGoLogin.parseDevice(["device_code": "d", "user_code": "AB", "verification_uri_complete": "https://evil.example/x"])
        }
    }

    @Test func catalogPicksEachModelsProtocolAndKeepsCredentialsOnOpenCode() {
        let models = OpenCodeGo.parseCatalog(Data(#"""
        {"data":[
          {"id":"glm","type":"chat","api":{"chat-completions":{"base_url":"https://opencode.ai/inference/go/openai/v1"}}},
          {"id":"qwen","type":"chat","api":{"messages":{"base_url":"https://elsewhere.example/v1"}}},
          {"id":"embed","type":"embedding","api":{}}
        ]}
        """#.utf8))
        #expect(models.map(\.info.id) == ["glm", "qwen"])
        #expect(models.map(\.wire) == [.chat, .messages])
        #expect(models[1].baseURL == "https://opencode.ai/inference/go/anthropic/v1")
    }
}
