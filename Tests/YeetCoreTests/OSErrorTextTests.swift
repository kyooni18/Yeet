import Foundation
import Testing
@testable import YeetCore

@Suite struct OSErrorTextTests {
    /// A missing file reads as Rust's `io::Error` text, whether the error is a raw POSIX error or the Cocoa wrapper
    /// that `String(contentsOf:)` throws.
    @Test func missingFileReadsAsRustIOText() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let expected = "No such file or directory (os error 2)"
        #expect(OSErrorText.describe(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))) == expected)
        #expect(throws: Error.self) { try String(contentsOf: missing, encoding: .utf8) }
        do {
            _ = try String(contentsOf: missing, encoding: .utf8)
        } catch {
            #expect(OSErrorText.describe(error) == expected)
        }
    }
}
