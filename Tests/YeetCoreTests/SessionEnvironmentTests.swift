import Testing
import Foundation
@testable import YeetCore

@Suite struct SessionEnvironmentTests {
    /// Relative paths start at the session's working directory, and a context root is usable without asking.
    @Test func relativePathsAndContextRoots() throws {
        let base = Workspace.canonical(FileManager.default.temporaryDirectory).appendingPathComponent("yc-" + UUID().uuidString)
        let root = base.appendingPathComponent("repo"), other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        var ws = Workspace(root: root)
        #expect(throws: (any Error).self) { try ws.resolve(other.path) }
        let environment = SessionEnvironment()
        environment.set(workingDirectory: root.appendingPathComponent("sub").path, contextRoots: [other.path])
        ws.environment = environment
        #expect(try ws.resolve("a.txt").path == root.appendingPathComponent("sub/a.txt").path)
        #expect(try ws.resolve(other.appendingPathComponent("b").path).path == other.appendingPathComponent("b").path)
    }
}
