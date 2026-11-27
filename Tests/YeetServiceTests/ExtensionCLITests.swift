import Foundation
import Testing
import YeetCore
import YeetService

@Suite struct ExtensionCLITests {
    /// Install, list, reinstall with `--force`, and remove all print the lines of `src/extensions.rs`, and a second
    /// install without `--force` is refused with the core error.
    @Test func installListAndRemoveRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ConfigStore(directory: root.appendingPathComponent("config"))
        let cli = ExtensionCLI(config: config, workspace: root.appendingPathComponent("workspace"))

        let source = root.appendingPathComponent("hello")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let manifest = #"{"schemaVersion":1,"id":"hello","name":"Hello","version":"1.0.0","entry":{"command":"hello"}}"#
        try Data(manifest.utf8).write(to: source.appendingPathComponent(ExtensionManifest.fileName))
        let destination = config.directory.appendingPathComponent("extensions").appendingPathComponent("hello").path

        #expect(try cli.run(["install", source.path]) == ["Installed Hello 1.0.0 to \(destination)"])
        #expect(try cli.run(["list"]) == ["hello\t1.0.0\tglobal\tmanual\tcompatible"])
        #expect(throws: ExtensionError.self) { _ = try cli.run(["install", source.path]) }
        #expect(try cli.run(["install", source.path, "--force"]) == ["Installed Hello 1.0.0 to \(destination)"])
        #expect(try cli.run(["remove", "hello"]) == ["Removed extension hello"])
        #expect(try cli.run(["list"]) == ["No Yeet extensions installed."])
    }
}
