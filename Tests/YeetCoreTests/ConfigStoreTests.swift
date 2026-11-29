import Foundation
import Testing
@testable import YeetCore

@Suite struct ConfigStoreTests {
    /// Output must match `serde_json::to_vec_pretty` with `preserve_order`, byte for byte.
    @Test func prettyWriterMatchesSerdeJSON() throws {
        let value = try JSONValue(parsing: Data(#"{"b":1,"a":[true,null,-2,0.5,"q\"\\\n\u0001/é"],"c":{},"d":[]}"#.utf8))
        let expected = #"""
        {
          "b": 1,
          "a": [
            true,
            null,
            -2,
            0.5,
            "q\"\\\n\u0001/é"
          ],
          "c": {},
          "d": []
        }
        """#
        #expect(String(decoding: value.prettyData(), as: UTF8.self) == expected)
    }

    /// Legacy `swarm` and `agentMode` are read, then written as `agentGroup` in declared order, with extras sorted.
    @Test func legacyConfigIsRewrittenInDeclaredOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ConfigStore(directory: directory)
        try Data(#"{"providers":{"x":{"a":1}},"agentMode":"code","swarm":{"autoDeploy":true},"zeta":1,"alpha":2}"#.utf8)
            .write(to: store.configURL)

        try store.setModel("openai/gpt-5")
        try store.setContextLength(model: "openai/gpt-5", length: 128_000)

        let expected = #"""
        {
          "version": 1,
          "model": "openai/gpt-5",
          "contextLengths": {
            "openai/gpt-5": 128000
          },
          "agentGroup": {
            "autoDeploy": true
          },
          "alpha": 2,
          "providers": {
            "x": {
              "a": 1
            }
          },
          "zeta": 1
        }
        """#
        #expect(try String(contentsOf: store.configURL, encoding: .utf8) == expected + "\n")
    }

    /// A malformed file fails closed: the write throws and the file keeps its original bytes.
    @Test func malformedConfigIsNotOverwritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ConfigStore(directory: directory)
        let original = Data(#"{"model": "openai/gpt-5""#.utf8)
        try original.write(to: store.configURL)

        #expect(throws: ConfigError.self) {
            try store.setModel("openai/gpt-5")
        }
        #expect(try Data(contentsOf: store.configURL) == original)
    }

    /// The shell sandbox is on by default, the opt-out persists, and `auto` is no longer a reasoning level.
    @Test func sandboxToggleAndReasoningLevels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)
        #expect(try store.sandboxShell())
        try store.setSandboxShell(false)
        #expect(try !store.sandboxShell())
        #expect(throws: ConfigError.self) {
            try store.setReasoningLevel("auto")
        }
    }
}
