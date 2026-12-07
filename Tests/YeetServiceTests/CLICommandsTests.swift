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
        #expect(try await cli.run(["doctor"]).first == "yeet \(CLICommands.version)")
        await #expect(throws: CLIError.self) { _ = try await cli.run(["update", "nope"]) }
        await #expect(throws: CLIError.self) { _ = try await cli.run(["nope"]) }
    }

    /// `sandbox` edits `.yeet/sandbox.json`: a whole-host grant absorbs port grants and blocks removing one port.
    @Test func sandboxNetworkGrantsNormalize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let cli = CLICommands(config: ConfigStore(directory: root), workspace: root)
        _ = try await cli.run(["sandbox", "network", "add", "Example.com", "443"])
        let output = try await cli.run(["sandbox", "network", "add", "example.com", "*"])
        let policy = try JSONValue(parsing: Data(output.joined(separator: "\n").utf8))
        #expect(policy["networkAllow"] == .array([.object([JSONMember("host", .string("example.com"))])])
            || policy["networkAllow"] == .array([.object([JSONMember("host", .string("example.com")), JSONMember("port", .null)])]))
        await #expect(throws: CLIError.self) { _ = try await cli.run(["sandbox", "network", "remove", "example.com", "443"]) }
    }

    /// `skill install` copies a local skill into the user root, `show` prints its body, `remove` deletes it.
    @Test func skillInstallShowRemove() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "---\nname: demo\ndescription: A demo\n---\nDo the thing.\n".write(
            to: source.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let cli = CLICommands(config: ConfigStore(directory: root.appendingPathComponent("cfg")), workspace: root)
        #expect(try await cli.run(["skill", "install", source.path]) == ["installed\tdemo"])
        #expect(try await cli.run(["skill", "show", "demo"]).first == "Do the thing.")
        #expect(try await cli.run(["skill", "remove", "demo"]) == ["removed"])
        #expect(try await cli.run(["skill", "remove", "demo"]) == ["not found"])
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
    #endif
}
