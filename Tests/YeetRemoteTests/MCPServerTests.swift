#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GenericAI
import NIOHTTP1
import NIOPosix
import Testing
import YeetCore
@testable import YeetRemote

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = 1_800_000_000.0
    var now: Double { lock.withLock { time } }
    func advance(_ seconds: Double) { lock.withLock { time += seconds } }
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// A client and the owner's browser, talking to the OAuth endpoints without a socket.
private struct SignIn {
    let origin = "https://yeet.example.com"
    let redirect = "http://127.0.0.1:9999/callback"
    let verifier = String(repeating: "v", count: 50)
    let clock = Clock()
    let folder: URL
    let store: MCPAuthStore
    let oauth: MCPOAuth
    let key: String

    init() throws {
        folder = try temporaryFolder()
        let clock = clock
        store = try MCPAuthStore(configDirectory: folder, now: { clock.now })
        key = try store.setKey(nil)
        oauth = MCPOAuth(store: store, publicOrigin: origin, port: 7332, access: { .init(reaches: []) }, now: { clock.now })
    }

    func post(_ path: String, _ form: [String: String]) async throws -> (status: UInt, json: [String: Any], headers: HTTPHeaders) {
        var parts = URLComponents()
        parts.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        return try await send(path, "application/x-www-form-urlencoded", Array((parts.percentEncodedQuery ?? "").utf8))
    }

    func send(_ path: String, _ type: String, _ body: [UInt8]) async throws -> (status: UInt, json: [String: Any], headers: HTTPHeaders) {
        let request = RemoteServer.Request(method: .POST, path: path, query: [:],
                                           headers: ["host": "yeet.example.com", "origin": origin, "content-type": type], body: body)
        let response = try #require(await oauth.handle(request))
        return (response.status.code, (try? JSONSerialization.jsonObject(with: Data(response.body))) as? [String: Any] ?? [:], response.headers)
    }

    func register() async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["client_name": "Test", "redirect_uris": [redirect], "token_endpoint_auth_method": "none"])
        return try #require(try await send("/oauth/register", "application/json", Array(body)).json["client_id"] as? String)
    }

    /// Fills in the consent page. The code is nil when the page did not send the browser back with one.
    func approve(_ client: String, key: String) async throws -> (status: UInt, code: String?) {
        let challenge = Base64URL.encode(Array(SHA256.hash(data: Data(verifier.utf8))))
        let answer = try await post("/oauth/authorize", [
            "response_type": "code", "client_id": client, "redirect_uri": redirect, "code_challenge": challenge, "code_challenge_method": "S256",
            "state": "s", "resource": origin + "/mcp", "key": key, "decision": "allow",
        ])
        let location = answer.headers.first(name: "location").flatMap { URLComponents(string: $0) }
        return (answer.status, location?.queryItems?.first { $0.name == "code" }?.value)
    }

    func exchange(_ client: String, code: String, verifier: String? = nil) async throws -> (status: UInt, json: [String: Any], headers: HTTPHeaders) {
        try await post("/oauth/token", ["grant_type": "authorization_code", "code": code, "client_id": client, "redirect_uri": redirect,
                                        "code_verifier": verifier ?? self.verifier])
    }

    func refresh(_ client: String, _ token: String) async throws -> (status: UInt, json: [String: Any], headers: HTTPHeaders) {
        try await post("/oauth/token", ["grant_type": "refresh_token", "refresh_token": token, "client_id": client])
    }

    func connect() async throws -> (client: String, access: String, refresh: String) {
        let client = try await register()
        let code = try #require(try await approve(client, key: key).code)
        let tokens = try await exchange(client, code: code).json
        return (client, try #require(tokens["access_token"] as? String), try #require(tokens["refresh_token"] as? String))
    }
}

@Suite struct MCPServerTests {
    @Test func onlyTheKeyAndTheRightVerifierGiveATokenAndACodeWorksOnce() async throws {
        let s = try SignIn()
        defer { try? FileManager.default.removeItem(at: s.folder) }
        let client = try await s.register()
        let wrong = try await s.approve(client, key: "not the key")
        #expect(wrong.status == 403 && wrong.code == nil)

        let stolen = try #require(try await s.approve(client, key: s.key).code)
        #expect(try await s.exchange(client, code: stolen, verifier: String(repeating: "x", count: 50)).status == 400)

        let code = try #require(try await s.approve(client, key: s.key).code)
        let access = try #require(try await s.exchange(client, code: code).json["access_token"] as? String)
        #expect(try s.store.grant(accessToken: access) != nil)
        // A second use means the code leaked, so what it gave out is taken back too.
        #expect(try await s.exchange(client, code: code).status == 400)
        #expect(try s.store.grant(accessToken: access) == nil)
    }

    @Test func aReplacedRefreshTokenEndsTheGrantOnceTheGraceIsOver() async throws {
        let s = try SignIn()
        defer { try? FileManager.default.removeItem(at: s.folder) }
        let (client, _, first) = try await s.connect()
        #expect(try await s.refresh(client, first).status == 200)
        s.clock.advance(MCPAuthStore.refreshGrace - 1)
        let latest = try await s.refresh(client, first)
        #expect(latest.status == 200)
        s.clock.advance(MCPAuthStore.refreshGrace + 1)
        #expect(try await s.refresh(client, first).status == 400)
        let access = try #require(latest.json["access_token"] as? String)
        #expect(try s.store.grant(accessToken: access) == nil)
    }

    @Test func accessEndsWithItsLifetimeAndWithANewKey() async throws {
        let s = try SignIn()
        defer { try? FileManager.default.removeItem(at: s.folder) }
        let (client, old, refresh) = try await s.connect()
        s.clock.advance(MCPAuthStore.accessLifetime + 1)
        #expect(try s.store.grant(accessToken: old) == nil)
        let renewed = try #require(try await s.refresh(client, refresh).json["access_token"] as? String)
        #expect(try s.store.grant(accessToken: renewed) != nil)
        _ = try s.store.setKey(nil)
        #expect(try s.store.grant(accessToken: renewed) == nil)
    }

    /// An auto-approving policy lets Yeet's own file tools leave the workspace. A restricted MCP client must stay inside.
    @Test func aRestrictedClientCannotLeaveTheWorkspaceOrChangeItsPolicy() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = folder.appendingPathComponent("ws")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: folder.appendingPathComponent("outside.txt"))
        try Data("fine".utf8).write(to: workspace.appendingPathComponent("inside.txt"))
        var policy = SandboxPolicy()
        policy.autoApprove = true
        try SandboxPolicyStore(workspaceRoot: workspace).save(policy)

        let tools = try MCPTools(defaultWorkspace: Workspace(root: workspace).root, restrictWorkspace: true)
        func refused(_ name: String, _ arguments: [JSONMember]) async -> Bool { await tools.call(name, arguments, caller: "key")["isError"] == .bool(true) }
        #expect(await !refused("read_file", [.init("path", .string("inside.txt"))]))
        #expect(await refused("read_file", [.init("path", .string("../outside.txt"))]))
        #expect(await refused("read_file", [.init("path", .string("outside.txt")), .init("workspace", .string(folder.path))]))
        #expect(await refused("apply_file_edits", [.init("patch", .string("*** Begin Patch\n*** Delete File: .yeet/sandbox.json\n*** End Patch"))]))
        #expect(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".yeet/sandbox.json").path))
    }

    /// One guesser must not lock the owner out, and the key that already works is never slowed down.
    @Test func guessingTheKeyOnlyStopsTheGuesser() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = Clock()
        let store = try MCPAuthStore(configDirectory: folder, now: { clock.now })
        let chosen = "a key the owner chose"
        _ = try store.setKey(chosen)
        for number in 0 ..< 10 { #expect(try store.checkKey("a wrong guess \(number)", from: "guesser") == .wrong) }
        #expect(try store.checkKey("another wrong guess", from: "guesser") == .throttled)
        #expect(try store.checkKey(chosen, from: "owner") == .accepted)
        #expect(try store.checkKey(chosen, from: "guesser") == .accepted)
        clock.advance(61)
        #expect(try store.checkKey("another wrong guess", from: "guesser") == .wrong)
    }

    @Test(arguments: [
        ("https://claude.ai/api/mcp/auth_callback", true), ("http://127.0.0.1:9999/callback", true), ("http://[::1]:9999/callback", true),
        ("cursor://anysphere.cursor-mcp/oauth/callback", true), ("com.example.app:/callback", true),
        ("http://example.com/callback", false), ("https://user@example.com/", false), ("https://evil.example%2Fgood.example/", false),
        ("https://example.com/#fragment", false), ("javascript:alert(1)", false), ("data:text/html,x", false),
        ("x-safari-https://evil.example/", false), ("anyapp://open?url=https://evil.example/", false),
    ])
    func aCodeOnlyGoesWhereTheConsentPageCanSay(_ address: String, allowed: Bool) {
        #expect((MCPRedirect(address) != nil) == allowed)
    }

    #if !os(Windows)
    /// After a restart another program can have the pid in the file. It must not be reported as the server, or stopped.
    @Test func aPidThatNowBelongsToAnotherProgramIsNotTheServer() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = BackgroundService.mcpServer
        try FileManager.default.createDirectory(at: service.directory(folder), withIntermediateDirectories: true)
        let pid = getpid(), started = try #require(BackgroundService.startTime(pid))
        try "\(pid) \(started)\n".write(to: service.pidFile(folder), atomically: true, encoding: .utf8)
        #expect(service.runningPID(folder) == pid)
        try "\(pid) 1\n".write(to: service.pidFile(folder), atomically: true, encoding: .utf8)
        #expect(service.runningPID(folder) == nil)
    }
    #endif

    @Test func onlyOpenAIsOwnSitesMayCallFromABrowser() {
        for origin in ["https://chatgpt.com", "https://openai.com", "https://platform.openai.com"] {
            #expect(MCPHTTPServer.isWebApp(origin), "\(origin)")
        }
        for origin in ["http://chatgpt.com", "https://evilchatgpt.com", "https://chatgpt.com.evil.example", "https://evil.example/.chatgpt.com",
                       "https://evil.example?.openai.com", "https://chatgpt.com:8443", "null"] {
            #expect(!MCPHTTPServer.isWebApp(origin), "\(origin)")
        }
    }

    /// Clients start OAuth on a 401. A large first request must get one, and with the key it must go through.
    @Test func aLargeRequestIsToldToSignInRatherThanThatItIsTooLarge() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try MCPAuthStore(configDirectory: folder.appendingPathComponent("config"))
        let chosen = "a key the owner chose"
        _ = try store.setKey(chosen)
        let oauth = MCPOAuth(store: store, publicOrigin: nil, port: 0, access: { .init(reaches: []) })
        let tools = try MCPTools(defaultWorkspace: Workspace(root: folder).root, restrictWorkspace: false)
        let channel = try await MCPHTTPServer(service: MCPService(tools: tools), store: store, oauth: oauth)
            .start(host: "127.0.0.1", port: 0, group: MultiThreadedEventLoopGroup.singleton)
        let url = URL(string: "http://127.0.0.1:\(channel.localAddress!.port!)/mcp")!
        func status(_ key: String?, size: Int) async throws -> Int? {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            let padding = String(repeating: "x", count: size)
            request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":{"padding":"\#(padding)"}}}"#.utf8)
            return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
        }
        let large = MCPHTTPServer.maxAnonymousBody * 4
        #expect(try await status(nil, size: large) == 401)
        #expect(try await status("a wrong guess", size: large) == 401)
        // The key has not been checked yet, so this request is the one that waits for the slow check.
        #expect(try await status(chosen, size: large) == 200)
        #expect(try await status(chosen, size: MCPHTTPServer.maxBody) == 413)
        try await channel.close()
    }

    #if os(macOS)
    /// In the 2026-07-28 protocol a client cancels by hanging up, and the command it started must end with it.
    @Test func hangingUpEndsTheCommand() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tools = try MCPTools(defaultWorkspace: Workspace(root: folder).root, restrictWorkspace: false)
        defer { tools.shutdown() }
        let store = try MCPAuthStore(configDirectory: folder.appendingPathComponent("config"))
        let key = try store.setKey(nil)
        let oauth = MCPOAuth(store: store, publicOrigin: nil, port: 0, access: { .init(reaches: []) })
        let channel = try await MCPHTTPServer(service: MCPService(tools: tools), store: store, oauth: oauth)
            .start(host: "127.0.0.1", port: 0, group: MultiThreadedEventLoopGroup.singleton)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(channel.localAddress!.port!)/mcp")!)
        request.httpMethod = "POST"
        for (name, value) in ["Authorization": "Bearer \(key)", "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                              "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": "run_shell"] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run_shell","arguments":{"command":"echo a > started; sleep 6; echo b > finished"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"t","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}}"#.utf8)
        let sent = request
        let call = Task { try await URLSession.shared.data(for: sent) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
        for _ in 0..<50 where !exists("started") { try await Task.sleep(for: .milliseconds(100)) }
        #expect(exists("started"))
        call.cancel()
        try await Task.sleep(for: .seconds(7))
        #expect(!exists("finished"))
        try await channel.close()
    }
    #endif
}
