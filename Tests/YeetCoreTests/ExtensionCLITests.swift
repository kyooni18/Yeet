import Foundation
import Testing
@testable import YeetCore

@Suite struct ExtensionCLITests {
    /// A manifest reads with serde's defaults, and the checks refuse a bad schema, id, or duplicate command.
    @Test func manifestDefaultsAndChecksFollowRustRules() throws {
        let minimal = Data(#"{"id":"hello","name":"Hello","version":"1.0.0","entry":{"command":"node"}}"#.utf8)
        let manifest = try ExtensionManifest.decode(minimal)
        try manifest.validate()
        #expect(manifest.events == ["state"] && !manifest.autoStart && manifest.supportsCurrentPlatform)

        let badSchema = Data(#"{"schemaVersion":2,"id":"hello","name":"n","version":"1","entry":{"command":"x"}}"#.utf8)
        #expect(throws: CLIError.self) { try ExtensionManifest.decode(badSchema).validate() }
        let badID = Data(#"{"id":"bad id","name":"n","version":"1","entry":{"command":"x"}}"#.utf8)
        #expect(throws: CLIError.self) { try ExtensionManifest.decode(badID).validate() }
        let duplicate = Data(#"""
        {"id":"hello","name":"n","version":"1","entry":{"command":"x"},
         "commands":[{"name":"Run"},{"name":"run"}]}
        """#.utf8)
        #expect(throws: CLIError.self) { try ExtensionManifest.decode(duplicate).validate() }
        #expect(throws: CLIError.self) { try ExtensionManifest.decode(Data(#"{"id":"hello"}"#.utf8)) }
    }

    /// Install copies the folder into the global scope, a second install needs `--force`, and remove deletes it.
    @Test func installListAndRemoveRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source/hello")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"id":"hello","name":"Hello","version":"1.0.0","entry":{"command":"node"}}"#.utf8)
            .write(to: source.appendingPathComponent("extension.json"))
        let configDirectory = root.appendingPathComponent("config")
        let cli = CLICommands(
            config: ConfigStore(directory: configDirectory),
            workspace: root.appendingPathComponent("work")
        )

        let installed = configDirectory.appendingPathComponent("extensions/hello").path
        #expect(try cli.run(["extension", "install", source.path]) == ["Installed Hello 1.0.0 to \(installed)"])
        #expect(try cli.run(["extensions", "list"]) == ["hello\t1.0.0\tglobal\tmanual\tcompatible"])
        #expect(throws: CLIError.self) { _ = try cli.run(["extension", "install", source.path]) }
        #expect(try cli.run(["extension", "install", source.path, "--force"]).count == 1)
        #expect(try cli.run(["extension", "remove", "hello"]) == ["Removed extension hello"])
        #expect(try cli.run(["extension", "list"]) == ["No Yeet extensions installed."])
    }
}
