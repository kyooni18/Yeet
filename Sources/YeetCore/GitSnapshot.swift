import Foundation

/// The git state of a workspace, read with the Rust harness's commands: the repository root, the branch, and each changed
/// file with its line counts. `message` is git's own error when the workspace is not a repository or a read failed, and the
/// Files tab shows it in place of the changed files.
public struct GitSnapshot: Equatable, Sendable {
    /// The added and removed lines of one file.
    public struct Stats: Equatable, Sendable {
        public let added: Int
        public let removed: Int
    }

    /// One changed file. `status` is the porcelain pair: the index column, then the working-tree column.
    public struct Change: Equatable, Sendable {
        public let path: String
        public let previousPath: String?
        public let status: String
        /// Nil for a binary file or one whose counts are unavailable, which is different from no changes.
        public let stats: Stats?

        public init(path: String, previousPath: String?, status: String, stats: Stats?) {
            self.path = path
            self.previousPath = previousPath
            self.status = status
            self.stats = stats
        }
    }

    public let workspace: String
    public let root: String
    public let branch: String
    /// The short hash of HEAD, as the Rust reader shows it. Empty before the first commit or outside a repository.
    public let commit: String
    /// The changed files, sorted by path the way the Rust reader sorts them: component by component.
    public let changes: [Change]
    public let message: String?

    /// Reads the git state of `workspace`. It runs git synchronously, so the caller decides when to read.
    public static func load(workspace: URL) -> GitSnapshot {
        let directory = workspace.path
        var root = directory
        var branch = ""
        var commit = ""
        do {
            root = try line(["rev-parse", "--show-toplevel"], in: directory)
            branch = (try? line(["symbolic-ref", "--short", "HEAD"], in: root))
                ?? (try? line(["rev-parse", "--short", "HEAD"], in: root)) ?? ""
            commit = (try? line(["rev-parse", "--short", "HEAD"], in: root)) ?? ""
            let status = try bytes(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: root)
            // Before the first commit there is no HEAD, so the diff compares against the empty tree.
            let base: String
            if (try? bytes(["rev-parse", "--verify", "HEAD"], in: root)) != nil {
                base = "HEAD"
            } else {
                base = decode(try bytes(["hash-object", "-t", "tree", "--stdin"], in: root))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let numstat = parseNumstat(
                try bytes(["diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", base], in: root))
            let changes = parseStatus(status, root: root, numstat: numstat)
            return GitSnapshot(
                workspace: directory, root: root, branch: branch, commit: commit, changes: changes, message: nil)
        } catch {
            let message = (error as? GitFailure)?.message ?? String(describing: error)
            return GitSnapshot(
                workspace: directory, root: root, branch: branch, commit: commit, changes: [], message: message)
        }
    }

    init(
        workspace: String, root: String, branch: String, commit: String = "", changes: [Change], message: String?
    ) {
        self.workspace = workspace
        self.root = root
        self.branch = branch
        self.commit = commit
        self.changes = changes
        self.message = message
    }

    private struct GitFailure: Error {
        let message: String
    }

    /// The status records, NUL-separated: `XY path`, then the old path after a rename or copy.
    private static func parseStatus(_ data: Data, root: String, numstat: [String: Stats?]) -> [Change] {
        let records = [UInt8](data).split(separator: 0)
        var changes: [Change] = []
        var index = 0
        while index < records.count {
            let entry = records[index]
            index += 1
            guard entry.count >= 4 else { continue }
            let codes = Array(entry.prefix(2))
            let path = decode(entry.dropFirst(3))
            let renamed = codes.contains(UInt8(ascii: "R")) || codes.contains(UInt8(ascii: "C"))
            var previousPath: String?
            if renamed, index < records.count {
                previousPath = decode(records[index])
                index += 1
            }
            var stats: Stats?
            if codes == Array("??".utf8) {
                stats = countUntracked(root + "/" + path)
            } else if let known = numstat[path] {
                stats = known
            } else {
                stats = Stats(added: 0, removed: 0)
            }
            // A rename can keep an index rename whose combined diff is too dissimilar to pair. The old path's deletion is then
            // added, so the change is not lost.
            if let previousPath, let old = numstat[previousPath] {
                stats = stats.flatMap { current in
                    old.map { Stats(added: current.added + $0.added, removed: current.removed + $0.removed) }
                }
            }
            changes.append(
                Change(path: path, previousPath: previousPath, status: decode(codes), stats: stats))
        }
        return changes.sorted { $0.path.split(separator: "/").lexicographicallyPrecedes($1.path.split(separator: "/")) }
    }

    /// The `--numstat -z` records: `added<TAB>removed<TAB>path`. A rename writes an empty path, and the old and new paths
    /// follow as the next two records. Binary files have `-` counts, which are nil. Keys are paths.
    private static func parseNumstat(_ data: Data) -> [String: Stats?] {
        let records = [UInt8](data).split(separator: 0, omittingEmptySubsequences: false)
        var counts: [String: Stats?] = [:]
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            let fields = record.split(separator: UInt8(ascii: "\t"), maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            let stats = count(fields[0]).flatMap { added in
                count(fields[1]).map { Stats(added: added, removed: $0) }
            }
            var path = fields[2]
            if path.isEmpty {
                // The old path is skipped, and the next record is the new one.
                index += 1
                path = index < records.count ? records[index] : []
                index += 1
            }
            counts.updateValue(stats, forKey: decode(path))
        }
        return counts
    }

    private static func count(_ field: ArraySlice<UInt8>) -> Int? {
        Int(decode(field))
    }

    /// The line count of an untracked file, counted as a new file's added lines. Nil for a file over 2 MiB, one with a NUL
    /// byte, or one that cannot be read.
    private static func countUntracked(_ path: String) -> Stats? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= 2 * 1024 * 1024,
              let data = FileManager.default.contents(atPath: path), !data.contains(0)
        else { return nil }
        let newlines = data.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        let unterminated = !data.isEmpty && data.last != 10
        return Stats(added: newlines + (unterminated ? 1 : 0), removed: 0)
    }

    /// The output of `git` in `directory`. A failed command throws git's own message, trimmed.
    private static func bytes(_ arguments: [String], in directory: String) throws -> Data {
        guard let output = GitProcess.run(arguments, in: directory) else {
            throw GitFailure(message: "git is not available")
        }
        guard output.status == 0 else {
            throw GitFailure(message: decode(output.stderr).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output.stdout
    }

    /// The output of `git` with one trailing newline removed.
    private static func line(_ arguments: [String], in directory: String) throws -> String {
        var text = decode(try bytes(arguments, in: directory))
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    private static func decode<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        String(decoding: bytes, as: UTF8.self)
    }
}
