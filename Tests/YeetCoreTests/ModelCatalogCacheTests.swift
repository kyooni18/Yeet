import Foundation
import Testing
@testable import YeetCore

@Suite struct ModelCatalogCacheTests {
    /// Invalid entries drop out, the lowercased sort decides order, a repeated id keeps its first entry,
    /// and a malformed document reads as empty.
    @Test func catalogFollowsRustRules() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"""
        {"version": 0, "models": [
          {"id": "b/x", "provider": "b", "model": "x", "context_length": 8192, "extra": true},
          {"id": "A/z", "provider": "A", "model": "z", "context_length": null},
          {"id": "b/x", "provider": "b", "model": "x"},
          {"id": "c/q", "provider": "c", "model": "y"},
          {"id": "", "provider": "", "model": ""}
        ]}
        """#.utf8).write(to: store.modelCatalogURL)

        #expect(try store.modelCatalogCache() == [
            ModelCatalogItem(id: "A/z", provider: "A", model: "z", contextLength: nil),
            ModelCatalogItem(id: "b/x", provider: "b", model: "x", contextLength: 8192),
        ])

        try Data(#"{"models": [{"id": "a/b"}]}"#.utf8).write(to: store.modelCatalogURL)
        #expect(try store.modelCatalogCache().isEmpty)
    }

    /// Written bytes match `serde_json::to_vec_pretty` plus a newline, with snake_case `context_length`.
    @Test func catalogWriteMatchesSerdeJSON() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)
        try store.setModelCatalogCache([
            ModelCatalogItem(id: "a/z", provider: "a", model: "z", contextLength: nil),
            ModelCatalogItem(id: "b/x", provider: "b", model: "x", contextLength: 8192),
        ])

        let expected = #"""
        {
          "version": 1,
          "models": [
            {
              "id": "a/z",
              "provider": "a",
              "model": "z",
              "context_length": null
            },
            {
              "id": "b/x",
              "provider": "b",
              "model": "x",
              "context_length": 8192
            }
          ]
        }
        """#
        #expect(try String(contentsOf: store.modelCatalogURL, encoding: .utf8) == expected + "\n")
    }
}
