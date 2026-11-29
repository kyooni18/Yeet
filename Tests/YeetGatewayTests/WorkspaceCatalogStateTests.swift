import Foundation
import GenericAI
import Testing
import YeetCore
@testable import YeetGateway

struct WorkspaceCatalogStateTests {
    /// A client in one workspace must see every workspace that shares its config directory, not only its own, and the
    /// sessions of the current workspace must still be listed as `saved_sessions`.
    @Test func knownWorkspacesListEveryWorkspaceInTheConfigDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config", isDirectory: true)
        let alpha = root.appendingPathComponent("alpha", isDirectory: true)
        let beta = root.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)

        let store = SessionStore(configDirectory: config)
        try await store.save(Self.session(id: "one"))
        try await store.moveToWorkspace("one", to: alpha)
        try await store.save(Self.session(id: "two"))
        try await store.moveToWorkspace("two", to: beta)

        let runtime = await ClientRuntime(clientID: "test", workspace: beta, configDirectory: config)
        await runtime.refreshSessions(publish: false)
        let state = await runtime.fullState

        let known = try #require(state["known_workspaces"]?.array)
        #expect(known.count == 2)
        // The current workspace comes first.
        #expect(known.first?["display_name"] == .string("beta"))
        #expect(known.first?["is_current"] == .bool(true))
        #expect(known.first?["session_count"] == .int(1))
        #expect(known.last?["display_name"] == .string("alpha"))
        #expect(known.last?["is_current"] == .bool(false))
        #expect(known.last?["session_count"] == .int(1))

        let groups = try #require(state["workspace_session_groups"]?.array)
        #expect(groups.count == 2)

        #expect(state["saved_sessions"]?.array?.map { $0["id"] } == [.string("two")])
    }

    /// Servers from mcp.json must appear as `mcp` capabilities, so remote clients can see them and turn them off.
    @Test func mcpServersAreListedAsCapabilities() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let servers = #"{"version":1,"servers":{"docs":{"name":"docs","transport":"stdio","command":"/nonexistent/yeet-test-mcp","args":[]}}}"#
        try servers.write(to: config.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)

        let runtime = await ClientRuntime(clientID: "test", workspace: workspace, configDirectory: config)
        try await runtime.handle(["type": "request_capabilities"], requestID: nil)
        let listed = await runtime.fullState
        let items = try #require(listed["available_capabilities"]?.array)
        let server = try #require(items.first { $0["kind"]?.string == "mcp" })
        #expect(server["id"] == .string("mcp:docs"))
        #expect(server["name"] == .string("docs"))
        #expect(server["enabled"] == .bool(true))

        try await runtime.handle(["type": "toggle_capability", "id": "mcp:docs"], requestID: nil)
        let toggled = await runtime.fullState
        let after = try #require(toggled["available_capabilities"]?.array?.first { $0["id"]?.string == "mcp:docs" })
        #expect(after["enabled"] == .bool(false))
    }

    private static func session(id: String) -> StoredSession {
        let stamp = SessionTimestamp(unixSeconds: 1_700_000_000, nanoseconds: 0)
        return StoredSession(
            id: id,
            title: "Original",
            createdAt: stamp,
            updatedAt: stamp,
            workspaceRoot: "/workspace/yeet",
            model: "test-model",
            conversation: [.object([JSONMember("role", .string("user")), JSONMember("content", .string("hello"))])]
        )
    }
}
