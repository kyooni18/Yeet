import Foundation
import Testing
import YeetCore
import YeetService

@Suite struct CLICommandsTests {
    /// `theme` prints the lines of `src/cli.rs`, and a mode name cannot stand in for a theme name.
    @Test func themeCommandsFollowRustOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = CLICommands(config: ConfigStore(directory: directory))

        #expect(try await cli.run(["theme", "get"]) == ["appearance: auto", "dark: yeet", "light: adwaita"])
        #expect(try await cli.run(["theme", "set", "dark", "nord"]) == ["dark: nord"])
        #expect(try await cli.run(["theme", "get"]) == ["appearance: auto", "dark: nord", "light: adwaita"])
        #expect(try await cli.run(["theme", "list"]).first == "dark\tquiet-night\tQuiet Night")
        await #expect(throws: CLIError.self) { _ = try await cli.run(["theme", "set", "dark", "light"]) }
    }

    /// `model context` reads, sets, and clears overrides, and reading a context with no model configured is refused.
    @Test func modelContextFollowsRustOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = CLICommands(config: ConfigStore(directory: directory))

        await #expect(throws: CLIError.self) { _ = try await cli.run(["model", "context", "get"]) }
        #expect(try await cli.run(["model", "set", "openai/gpt-x"]) == ["openai/gpt-x"])
        #expect(try await cli.run(["model", "context", "get"]) == ["openai/gpt-x\tunknown\tauto"])
        #expect(try await cli.run(["model", "context", "set", "128k"]) == ["openai/gpt-x\t128000\tmanual"])
        #expect(try await cli.run(["model", "context", "auto"]) == ["openai/gpt-x\tauto"])
    }

    /// Empty input prints help, `version` prints the crate version, `memory` with no arguments prints its usage, and unported
    /// or unknown names are refused.
    @Test func dispatchRoutesHelpAndRefusesOthers() async throws {
        let cli = CLICommands(config: ConfigStore(directory: FileManager.default.temporaryDirectory))
        #expect(try await cli.run([]).first == "yeet \(CLICommands.version)")
        #expect(try await cli.run(["version"]) == [CLICommands.version])
        #expect(try await cli.run(["memory", "help"]).first == "Native memory management (JSON output; current workspace):")
        #expect(try await cli.run(["memory"]) == (try await cli.run(["memory", "--help"])))
        await #expect(throws: CLIError.self) { _ = try await cli.run(["doctor"]) }
        await #expect(throws: CLIError.self) { _ = try await cli.run(["nope"]) }
    }

    #if !os(Windows)
    /// `cache` reports the attempts of the newest session in this workspace and names that session. Session locking is
    /// not implemented on Windows yet, so the test is skipped there.
    @Test func cacheReportsNewestWorkspaceSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let store = SessionStore(configDirectory: root)
        let stamp = SessionTimestamp.now()
        try await store.save(StoredSession(
            id: "cache-1", title: "Cached", createdAt: stamp, updatedAt: stamp, workspaceRoot: "/", model: "openai/gpt-x"))
        try await store.moveToWorkspace("cache-1", to: workspace)
        _ = try await store.appendEvent(sessionId: "cache-1", runId: "run-1", event: .object([
            JSONMember("type", .string("agent-model-attempt-finished")),
            JSONMember("cacheDiagnostics", .object([
                JSONMember("inputTokens", .integer(100)),
                JSONMember("cachedInputTokens", .integer(80)),
                JSONMember("cacheStatus", .string("hit")),
                JSONMember("toolRound", .integer(0)),
            ])),
        ]))

        let cli = CLICommands(config: ConfigStore(directory: root), workspace: workspace)
        let output = try await cli.run(["cache", "latest"])
        let report = try JSONValue(parsing: Data(output.joined(separator: "\n").utf8))
        #expect(report["sessionId"] == .string("cache-1"))
        #expect(report["attempts"] == .integer(1))
    }

    /// `memory reconcile` prints the Rust report shape. With default settings nothing is captured and nothing is
    /// backfilled.
    @Test func memoryReconcileReportsRustShape() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let cli = CLICommands(config: ConfigStore(directory: root), workspace: workspace)
        let output = try await cli.run(["memory", "reconcile"])
        let report = try JSONValue(parsing: Data(output.joined(separator: "\n").utf8))
        #expect(report["captured"] == .integer(0))
        #expect(report["historicalBackfill"] == .bool(false))
    }

    /// Memory edits are revision-guarded and stored text round-trips through save, search and delete.
    @Test func memorySaveSearchDelete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("note.txt")
        try Data("deploy with blue-green".utf8).write(to: file)
        let cli = CLICommands(config: ConfigStore(directory: root), workspace: workspace)

        let enable = root.appendingPathComponent("settings.json")
        try Data(#"{"revision":0,"explicit":{"enabled":true,"localOnly":false,"sharedProfileId":null,"localProfileId":null},"wholeSession":{"enabled":false,"localOnly":false,"sharedProfileId":null,"localProfileId":null}}"#.utf8).write(to: enable)
        _ = try await cli.run(["memory", "settings", enable.path])
        let saved = try JSONValue(parsing: Data(try await cli.run(["memory", "save", file.path]).joined(separator: "\n").utf8))
        guard case .string(let id)? = saved["id"] else { Issue.record("no id"); return }
        let found = try JSONValue(parsing: Data(try await cli.run(["memory", "search", "blue"]).joined(separator: "\n").utf8))
        guard case .array(let records)? = found["records"] else { Issue.record("no records"); return }
        #expect(records.count == 1)
        await #expect(throws: (any Error).self) { try await cli.run(["memory", "delete", id, "9", "--confirm"]) }
        _ = try await cli.run(["memory", "delete", id, "1", "--confirm"])
    }
    #endif

    /// Sandbox edits persist and reject a port grant shadowed by a whole-host wildcard, as Rust does.
    @Test func sandboxNetworkWildcardShadowsPorts() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let cli = CLICommands(config: ConfigStore(directory: workspace.appendingPathComponent("cfg")), workspace: workspace)
        _ = try await cli.run(["sandbox", "network", "add", "Example.com", "443"])
        let output = try await cli.run(["sandbox", "network", "add", "example.com", "*"])
        let policy = try JSONValue(parsing: Data(output.joined(separator: "\n").utf8))
        #expect(policy["networkAllow"] == .array([.object([JSONMember("host", .string("example.com")), JSONMember("port", .null)])]))
        do {
            _ = try await cli.run(["sandbox", "network", "remove", "example.com", "443"])
            Issue.record("expected the wildcard grant to block removing one port")
        } catch let error as CLIError {
            #expect(error.message == "example.com is still allowed on all ports. Remove the '*' grant first.")
        }
    }
}
