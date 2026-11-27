import Foundation
import Testing
@testable import YeetCore

@Suite struct PathRulesTests {
    /// Escapes must be refused on every OS: string rules for both path styles, then the real `Workspace.resolve`.
    @Test func escapesAreRefusedOnEveryPlatform() throws {
        #expect(PathRules.isInside("/ws/a/b", root: "/ws", style: .posix))
        #expect(!PathRules.isInside("/ws/../etc/passwd", root: "/ws", style: .posix))
        #expect(!PathRules.isInside("/wsx/a", root: "/ws", style: .posix))
        #expect(PathRules.isInside("c:\\WS\\src\\main.swift", root: "C:\\ws", style: .windows))
        #expect(!PathRules.isInside("C:\\ws\\..\\secret", root: "C:\\ws", style: .windows))
        #expect(!PathRules.isInside("D:\\ws\\a", root: "C:\\ws", style: .windows))
        #expect(!PathRules.isInside("\\\\server\\share\\x", root: "C:\\ws", style: .windows))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pathrules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ws = Workspace(path: dir.path)
        #expect(throws: Workspace.Denied.self) { try ws.resolve("../escape.txt") }
        #expect(throws: Workspace.Denied.self) { try ws.resolve(dir.deletingLastPathComponent().path + "/elsewhere.txt") }
        #expect(throws: Workspace.Denied.self) { try ws.resolve("sub/../../escape.txt", forWrite: true) }
        #expect(throws: Workspace.Denied.self) { try ws.resolve(".git/config", forWrite: true) }
    }
}
