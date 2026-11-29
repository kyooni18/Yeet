import Foundation
import Testing
@testable import YeetCore

@Suite struct WorkspacePathsTests {
    /// Keys are workspace-relative under any symlink alias, "." for the root, absolute outside it, and bad input is refused.
    @Test func stableKeysResolveAliasesAndRefuseBadInput() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)

        #expect(try WorkspacePaths.stableKey(root: root, input: "src//./main.swift") == "src/main.swift")
        #expect(try WorkspacePaths.stableKey(root: alias, input: "src/main.swift") == "src/main.swift")
        #expect(try WorkspacePaths.stableKey(root: root, input: root.path) == ".")
        let outside = try WorkspacePaths.stableKey(root: root, input: "../outside.txt")
        #expect(outside.hasPrefix("/") && outside.hasSuffix("/outside.txt"))
        #expect(throws: Workspace.Denied.self) { _ = try WorkspacePaths.stableKey(root: root, input: "  ") }
        #expect(throws: Workspace.Denied.self) { _ = try WorkspacePaths.stableKey(root: root, input: "a\0b") }
    }

    /// The revision is HEAD while the worktree is clean, and changes with each local edit, including untracked files.
    @Test func revisionFollowsWorktreeEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git(["init", "-q"], in: root)
        try "one\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try git(["add", "tracked.txt"], in: root)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "-q", "-m", "init"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)

        #expect(WorkspacePaths.revision(root: root) == head)

        let untracked = root.appendingPathComponent("notes.txt")
        try "draft\n".write(to: untracked, atomically: true, encoding: .utf8)
        let dirty = try #require(WorkspacePaths.revision(root: root))
        #expect(dirty.hasPrefix(head + "+worktree:"))

        try "revised\n".write(to: untracked, atomically: true, encoding: .utf8)
        #expect(WorkspacePaths.revision(root: root) != dirty)
    }

    /// Runs git in `directory` and returns its stdout. Throws when git exits non-zero.
    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory.path] + arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Workspace.Denied(description: "git failed: \(arguments)") }
        return String(decoding: data, as: UTF8.self)
    }
}
