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

/// A hostile or buggy peer must not be able to trap the server with numbers that do not fit.
/// `JSON.int` used to call `Int(v)` unconditionally, which crashes on non-finite or out-of-range
/// doubles; tool arguments and gateway messages are model/peer controlled, so this is reachable.
@Test func jsonIntRejectsNonFiniteAndOutOfRange() {
    #expect(JSON.number(.nan).exactInt == nil)
    #expect(JSON.number(.infinity).exactInt == nil)
    #expect(JSON.number(-.infinity).exactInt == nil)
    #expect(JSON.number(1e300).exactInt == nil)
    #expect(JSON.number(-1e300).exactInt == nil)
    // Fractional values are not integers; previously Int(v) silently truncated them.
    #expect(JSON.number(1.5).exactInt == nil)
    #expect(JSON.number(42.0).exactInt == 42)
    #expect(JSON.number(-7.0).exactInt == -7)
    #expect(JSON.number(Double(Int.max)).exactInt == nil)
    #expect(JSON.string("42").exactInt == nil)
}


/// The Files preview must stay bounded: it reads at most `previewBytes` instead of loading the
/// whole selected file, reports `truncated` once that prefix is full, and still decodes text
/// whose cut lands inside a multi-byte scalar instead of misreporting it as binary.
@Test func workspacePreviewIsBoundedAndTolerant() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    func preview(_ name: String, _ contents: String) throws -> (json: JSON, lines: Int?) {
        let file = directory.appendingPathComponent(name)
        try contents.write(to: file, atomically: true, encoding: .utf8)
        let result = WorkspaceViews.preview(file)
        return (result.0, result.1)
    }

    // Small text file: exact lines and count, not truncated.
    let small = try preview("small.txt", "one\ntwo\nthree\n")
    #expect(small.json["truncated"] == .bool(false))
    #expect(small.lines == 3)
    #expect(small.json["lines"]?.array?.count == 3)

    // Binary content (NUL within the sniff window) reports the Binary message and no lines.
    let binary = directory.appendingPathComponent("blob.bin")
    try Data([0x41, 0x00, 0x42]).write(to: binary)
    let binPreview = WorkspaceViews.preview(binary)
    #expect(binPreview.0["message"] == .string("Binary file"))
    #expect(binPreview.1 == nil)

    // A file larger than the 64 KiB prefix is truncated, and the reported count is the count
    // within the prefix (a lower bound), never more lines than the prefix contains.
    let manyLines = (0..<(WorkspaceViews.previewBytes)).map { _ in "x" }.joined(separator: "\n")
    let large = try preview("large.txt", manyLines)
    #expect(large.json["truncated"] == .bool(true))
    #expect((large.lines ?? 0) > 0)
    #expect((large.lines ?? 0) <= WorkspaceViews.previewBytes)
    #expect(large.json["lines"]?.array?.count == WorkspaceViews.previewLines)

    // Multi-byte scalars straddling the cut: pad so the prefix ends mid-scalar, still text.
    let padded = String(repeating: "a", count: WorkspaceViews.previewBytes - 1) + "é" + "tail"
    let split = try preview("split.txt", padded)
    #expect(split.json["message"] == .null)
    #expect(split.json["truncated"] == .bool(true))
}


/// Uploaded non-image files used to be dropped silently at submit, so the model never saw them.
@Test func attachmentsInlineTextAndRejectUnusable() throws {
    let png = Media(.data(Data([0x89, 0x50])), mimeType: "image/png", filename: "a.png")
    let txt = Media(.data(Data("hello".utf8)), mimeType: "text/plain", filename: "notes.txt")
    let result = try ClientRuntime.resolveAttachments([("1", png), ("2", txt)])
    #expect(result.images.count == 1)
    #expect(result.inlineText.contains("<attachment name=\"notes.txt\">\nhello\n</attachment>"))
    #expect(throws: CommandError.self) { try ClientRuntime.resolveAttachments([("3", nil)]) }
    let bin = Media(.data(Data([0xff, 0xfe, 0x00])), mimeType: "application/octet-stream", filename: "x.bin")
    #expect(throws: CommandError.self) { try ClientRuntime.resolveAttachments([("4", bin)]) }
}
