import Foundation
import Testing
@testable import YeetCore

@Suite struct GitSnapshotTests {
    /// The snapshot reads the branch and each changed file with its line counts. An untracked file counts its lines as
    /// added, including a last line without a newline, and the changes are sorted by path.
    @Test func changedFilesCarryTheirLineCounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "demo"], in: root)
        try "one\ntwo\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try git(["add", "tracked.txt"], in: root)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "-q", "-m", "init"], in: root)
        try "one\nthree\nfour\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try "a\nb".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let snapshot = GitSnapshot.load(workspace: root)

        #expect(snapshot.message == nil)
        #expect(snapshot.branch == "demo")
        #expect(snapshot.changes == [
            .init(path: "notes.txt", previousPath: nil, status: "??", stats: .init(added: 2, removed: 0)),
            .init(path: "tracked.txt", previousPath: nil, status: " M", stats: .init(added: 2, removed: 1)),
        ])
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
