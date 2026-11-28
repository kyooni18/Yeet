import Foundation
import Testing
@testable import YeetCore

@Suite struct ProviderConfigurationsTests {
    /// Saved endpoints are listed sorted by id. A save without `excludedModels` keeps the list already saved, and removing an
    /// endpoint reports whether it existed.
    @Test func savedEndpointsRoundTripAndKeepExcludedModels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)

        _ = try store.setProviderConfiguration(ProviderConfiguration(
            id: "zeta", baseUrl: "https://z.example.com/v1/", excludedModels: [" b ", "a", "a"]))
        let saved = try store.setProviderConfiguration(ProviderConfiguration(
            id: "alpha", baseUrl: "http://localhost:8080", headers: ["X-Team": "core"], requireApiKey: true))
        #expect(saved.baseUrl == "http://localhost:8080")
        _ = try store.setProviderConfiguration(ProviderConfiguration(id: "zeta", baseUrl: "https://z.example.com/v2"))

        let listed = try store.providerConfigurations()
        #expect(listed.map(\.id) == ["alpha", "zeta"])
        #expect(listed[1].baseUrl == "https://z.example.com/v2")
        #expect(listed[1].excludedModels == ["a", "b"])
        #expect(listed[0].headers == ["X-Team": "core"])
        #expect(try store.removeProviderConfiguration(id: "zeta"))
        #expect(try !store.removeProviderConfiguration(id: "zeta"))
        #expect(try store.providerConfigurations().map(\.id) == ["alpha"])
    }

    /// A built-in id, a URL with a query, and a non-HTTP scheme are refused with the harness's messages.
    @Test func invalidEndpointsAreRefused() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)

        #expect(throws: ConfigError("Provider id openai is reserved by a built-in provider")) {
            _ = try store.setProviderConfiguration(ProviderConfiguration(id: "openai", baseUrl: "https://example.com"))
        }
        #expect(throws: ConfigError("Provider base URL must not include a query or fragment")) {
            _ = try store.setProviderConfiguration(ProviderConfiguration(id: "ep", baseUrl: "https://example.com/?k=1"))
        }
        #expect(throws: ConfigError("Provider base URL must use http:// or https://")) {
            _ = try store.setProviderConfiguration(ProviderConfiguration(id: "ep", baseUrl: "ftp://example.com"))
        }
    }

    /// Removing an endpoint also drops its key from `credentials.json` and keeps the other keys.
    @Test func removingEndpointDropsItsCredentialRecord() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ConfigStore(directory: directory)
        _ = try store.setProviderConfiguration(ProviderConfiguration(id: "mine", baseUrl: "https://example.com"))
        _ = try store.setProviderConfiguration(ProviderConfiguration(id: "other", baseUrl: "https://other.example.com"))
        let credentials = directory.appendingPathComponent("credentials.json")
        try Data(#"{"providers":{"mine":{"type":"api-key","key":"k1"},"other":{"type":"api-key","key":"k2"}}}"#.utf8)
            .write(to: credentials)

        #expect(try store.removeProviderConfiguration(id: "mine"))

        let text = try String(contentsOf: credentials, encoding: .utf8)
        #expect(!text.contains("k1"))
        #expect(text.contains("k2"))
    }
}
