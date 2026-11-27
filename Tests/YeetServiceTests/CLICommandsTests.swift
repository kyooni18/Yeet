import Foundation
import Testing
import YeetCore
import YeetService

@Suite struct CLICommandsTests {
    /// `theme` prints the lines of `src/cli.rs`, and a mode name cannot stand in for a theme name.
    @Test func themeCommandsFollowRustOutput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = CLICommands(config: ConfigStore(directory: directory))

        #expect(try cli.run(["theme", "get"]) == ["appearance: auto", "dark: yeet", "light: adwaita"])
        #expect(try cli.run(["theme", "set", "dark", "nord"]) == ["dark: nord"])
        #expect(try cli.run(["theme", "get"]) == ["appearance: auto", "dark: nord", "light: adwaita"])
        #expect(try cli.run(["theme", "list"]).first == "dark\tquiet-night\tQuiet Night")
        #expect(throws: CLIError.self) { _ = try cli.run(["theme", "set", "dark", "light"]) }
    }

    /// `model context` reads, sets, and clears overrides, and reading a context with no model configured is refused.
    @Test func modelContextFollowsRustOutput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = CLICommands(config: ConfigStore(directory: directory))

        #expect(throws: CLIError.self) { _ = try cli.run(["model", "context", "get"]) }
        #expect(try cli.run(["model", "set", "openai/gpt-x"]) == ["openai/gpt-x"])
        #expect(try cli.run(["model", "context", "get"]) == ["openai/gpt-x\tunknown\tauto"])
        #expect(try cli.run(["model", "context", "set", "128k"]) == ["openai/gpt-x\t128000\tmanual"])
        #expect(try cli.run(["model", "context", "auto"]) == ["openai/gpt-x\tauto"])
    }

    /// Empty input prints help, `version` prints the crate version, and unported or unknown names are refused.
    @Test func dispatchRoutesHelpAndRefusesOthers() throws {
        let cli = CLICommands(config: ConfigStore(directory: FileManager.default.temporaryDirectory))
        #expect(try cli.run([]).first == "yeet \(CLICommands.version)")
        #expect(try cli.run(["version"]) == [CLICommands.version])
        #expect(throws: CLIError.self) { _ = try cli.run(["doctor"]) }
        #expect(throws: CLIError.self) { _ = try cli.run(["nope"]) }
    }
}
