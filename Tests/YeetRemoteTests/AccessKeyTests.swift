import Foundation
import NIOHTTP1
import YeetGateway
import XCTest
import YeetCore
@testable import YeetRemote

final class AccessKeyTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("project/sub"), withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    func testScopedKeySignsInWithItsScopeAndRevocationEndsIt() throws {
        let config = try temporary()
        defer { try? FileManager.default.removeItem(at: config) }
        let auth = try RemoteAuth(configDirectory: config, publicOrigin: nil)
        XCTAssertEqual(auth.access(cookie: nil), .owner)

        let project = config.appendingPathComponent("project").path
        let created = try auth.keyStore.create(name: "phone", permissions: [.prompt], workspaces: [project])
        XCTAssertNotNil(created.ownerSecret, "the first restricted key must not lock the owner out")
        XCTAssertNil(auth.access(cookie: nil))

        let token = try XCTUnwrap(auth.verifyAccessKey(created.secret))
        let cookie = "\(RemoteAuth.cookieName)=\(token)"
        let access = try XCTUnwrap(auth.access(cookie: cookie))
        XCTAssertEqual(access.permissions, [.prompt])
        XCTAssertTrue(access.allows(path: project + "/sub"))
        XCTAssertFalse(access.allows(path: project + "-other"))
        XCTAssertFalse(access.allows(path: project + "/sub/../.."))

        // A restarted server keeps the scope rather than widening the session.
        let restarted = try RemoteAuth(configDirectory: config, publicOrigin: nil)
        XCTAssertEqual(restarted.access(cookie: cookie), access)

        for key in try auth.keyStore.list() { try auth.keyStore.revoke(key.id) }
        XCTAssertNil(auth.access(cookie: cookie))
        XCTAssertNil(auth.verifyAccessKey(created.secret))
        XCTAssertTrue(auth.required, "revoking the last key must not open a running server")
    }

    func testOnlyASignedInAdminManagesKeys() async throws {
        let config = try temporary()
        defer { try? FileManager.default.removeItem(at: config) }
        let auth = try RemoteAuth(configDirectory: config, publicOrigin: nil)
        let server = RemoteServer(gateway: Gateway(configDirectory: config), auth: auth, webDirectory: nil)
        func status(_ token: String?) async -> UInt {
            var headers = HTTPHeaders()
            if let token { headers.add(name: "Cookie", value: "\(RemoteAuth.cookieName)=\(token)") }
            return await server.handle(.init(method: .GET, path: "/api/keys", query: [:], headers: headers, body: [])).status.code
        }
        let open = await status(nil)
        XCTAssertEqual(open, 403, "a server without authentication has no admin to act for")

        let admin = try auth.keyStore.create(name: "admin", permissions: [.admin], workspaces: [])
        let reader = try auth.keyStore.create(name: "reader", permissions: [.prompt, .approve, .manage], workspaces: [])
        let adminToken = try XCTUnwrap(auth.verifyAccessKey(admin.secret))
        let readerToken = try XCTUnwrap(auth.verifyAccessKey(reader.secret))
        let anonymous = await status(nil), other = await status(readerToken), allowed = await status(adminToken)
        XCTAssertEqual([anonymous, other, allowed], [401, 403, 200])
    }

    func testKeyRulesAndDamagedStore() throws {
        let config = try temporary()
        defer { try? FileManager.default.removeItem(at: config) }
        let store = RemoteAccessKeyStore(configDirectory: config)
        XCTAssertThrowsError(try store.create(name: "x", permissions: [.admin], workspaces: [config.path]))
        XCTAssertThrowsError(try store.create(name: "x", permissions: [], workspaces: [config.path + "/missing"]))
        _ = try store.create(name: "reader", permissions: [], workspaces: [])
        try Data("not json".utf8).write(to: store.path)
        XCTAssertThrowsError(try store.list())
        XCTAssertThrowsError(try RemoteAuth(configDirectory: config, publicOrigin: nil))
    }
}
