import Foundation
import GenericAI
import Testing
@testable import YeetGateway

/// Projection fixtures captured from the Rust Remote gateway (Scripts/gateway-fixtures.py): each pairs the BridgeState in
/// effect with the ui_* message Rust sent for it.
struct RustFixture {
    let state: JSON
    let message: JSON

    var type: String { message["type"]?.string ?? "" }

    static func load(_ name: String) throws -> [RustFixture] {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let array = try JSONDecoder().decode([JSON].self, from: data)
        return array.map { RustFixture(state: $0["state"]!, message: $0["message"]!) }
    }

    static func all(_ type: String) throws -> [RustFixture] {
        try (load("rust-run") + load("rust-s1")).filter { $0.type == type }
    }
}
