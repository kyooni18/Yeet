import Foundation
import GenericAI
import XCTest
import YeetCore
@testable import YeetGateway

final class AccessScopeTests: XCTestCase {
    func testKeyPermissionsGateCommands() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.resolvingSymlinksInPath()
        let access = RemoteAccess(keyID: "k", name: "phone", permissions: [.prompt], workspaces: [workspace.path])
        let runtime = await ClientRuntime(clientID: "c", workspace: workspace, configDirectory: workspace, access: access)

        func refused(_ command: JSON) async -> Bool {
            do { try await runtime.authorize(command["type"]?.string ?? "", command); return false } catch { return true }
        }
        let allowedPrompt = await refused(["type": "submit"])
        XCTAssertFalse(allowedPrompt)
        let denial = await refused(["type": "resolve_permission", "granted": false])
        XCTAssertFalse(denial)
        for command: JSON in [["type": "resolve_permission", "granted": true], ["type": "update_sandbox"],
                              ["type": "set_theme"], ["type": "something_new"]] {
            let blocked = await refused(command)
            XCTAssertTrue(blocked, command.wireText)
        }
    }
}
