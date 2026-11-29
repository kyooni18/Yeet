import Foundation
import Testing
@testable import YeetCore

@Suite struct ProjectSettingsTests {
    @Test func disabledCapabilitiesGateTheirToolsOnly() {
        let disabled = ["builtin:memory", "builtin:shell"]
        #expect(!ProjectCapabilities.toolEnabled("memory_save", disabled: disabled))
        #expect(ProjectCapabilities.toolEnabled("read_document", disabled: disabled))
        #expect(ProjectCapabilities.toolEnabled("run_shell", disabled: disabled))
    }

    /// A new workspace writes exactly the bytes `serde_json::to_vec_pretty` writes for Rust's default settings.
    @Test func defaultFileMatchesSerdeBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try ProjectSettingsStore(workspaceRoot: root)
        try store.ensure()

        let expected = #"""
        {
          "version": 1,
          "capabilities": {
            "disabled": []
          },
          "openaiFlex": true,
          "web": {
            "backend": "builtin",
            "server": "web"
          },
          "context": {
            "unknownModelTokens": 32768,
            "warningPercent": 70,
            "rolloverPercent": 90,
            "repoMap": false
          }
        }
        """#
        #expect(try String(contentsOf: store.settingsURL, encoding: .utf8) == expected + "\n")
    }

    /// Legacy values normalize as in Rust. Retired capabilities, core disables and memory keys are dropped,
    /// `automatic` reads as builtin, unknown context keys are dropped, and a missing `openaiFlex` reads as false.
    @Test func legacySettingsNormalizeAndRewrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try ProjectSettingsStore(workspaceRoot: root)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let legacy = #"""
        {"version":1,"capabilities":{"attached":["skill:example","lead","builtin:artifacts","skill:example"],"disabled":["builtin:shell","mcp:docs","mcp:docs","builtin:computer-use"]},"web":{"backend":"automatic","server":"  "},"foundationMemory":{"enabled":true},"memory":{"x":1},"customFeature":{"enabled":true},"context":{"warningPercent":60,"unknownModelTokens":8192,"rolloverPercent":85,"repoMap":true,"dropped":1}}
        """#
        try Data(legacy.utf8).write(to: store.settingsURL)

        let loaded = try store.load()
        #expect(loaded.capabilities == ProjectCapabilities(attached: ["skill:example"], disabled: ["builtin:computer-use", "mcp:docs"]))
        #expect(!loaded.openaiFlex)
        #expect(loaded.web.backend == .builtin)
        #expect(Set(loaded.extra.keys) == ["customFeature"])

        // A warning threshold equal to the rollover threshold is rejected, as in Rust.
        var invalid = loaded
        invalid.context.warningPercent = invalid.context.rolloverPercent
        #expect(throws: ProjectSettingsError.self) {
            try store.save(invalid)
        }

        try store.saveWebBackend(.mcp, server: " web-external ")
        let expected = #"""
        {
          "version": 1,
          "capabilities": {
            "attached": [
              "skill:example"
            ],
            "disabled": [
              "builtin:computer-use",
              "mcp:docs"
            ]
          },
          "openaiFlex": false,
          "web": {
            "backend": "mcp",
            "server": "web-external"
          },
          "context": {
            "unknownModelTokens": 8192,
            "warningPercent": 60,
            "rolloverPercent": 85,
            "repoMap": true
          },
          "customFeature": {
            "enabled": true
          }
        }
        """#
        #expect(try String(contentsOf: store.settingsURL, encoding: .utf8) == expected + "\n")
    }
}
