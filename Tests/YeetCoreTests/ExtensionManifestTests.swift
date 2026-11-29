import Foundation
import Testing
@testable import YeetCore

@Suite struct ExtensionManifestTests {
    /// Defaults and checks follow `src/extensions.rs`: events default to `state`, an empty platform list is compatible
    /// everywhere, and a bad schema version, id, duplicate command or missing entry is refused.
    @Test func manifestDefaultsAndChecksFollowRustRules() throws {
        func load(_ text: String) throws -> ExtensionManifest {
            let manifest = try ExtensionManifest.decode(Data(text.utf8))
            try manifest.validate()
            return manifest
        }
        func text(schema: Int = 1, id: String = "hello", extra: String = "") -> String {
            #"{"schemaVersion":\#(schema),"id":"\#(id)","name":"Hello","version":"1.0.0","entry":{"command":"hello"}\#(extra)}"#
        }

        let defaults = try load(text())
        #expect(defaults.events == ["state"])
        #expect(defaults.autoStart == false)
        #expect(defaults.supportsCurrentPlatform)

        let rejected = [
            text(schema: 2),
            text(id: "bad id"),
            text(extra: #","commands":[{"name":"Run"},{"name":"run"}]"#),
            #"{"schemaVersion":1,"id":"hello","name":"Hello","version":"1.0.0"}"#,
        ]
        for source in rejected {
            #expect(throws: ExtensionError.self) { _ = try load(source) }
        }
    }
}
