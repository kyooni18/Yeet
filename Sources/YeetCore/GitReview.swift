import Foundation

/// The git reads behind the diff view, with the Rust harness's commands: the branch and base of a workspace, and the patch
/// of one changed file.
public enum GitReview {
    /// The message git gave for a failed read, or that git is not available.
    public struct Failure: Error, Equatable, Sendable {
        public let message: String
    }

    /// The branch and the short commit of HEAD. Each is empty when git cannot read it.
    public static func identity(root: String) -> (branch: String, base: String) {
        let branch = text(["branch", "--show-current"], in: root) ?? ""
        let base = text(["rev-parse", "--short", "HEAD"], in: root) ?? ""
        return (branch, base)
    }

    /// The patch lines of one changed file. `full` keeps the whole file as context, and otherwise three lines are kept.
    /// An untracked file is compared with `/dev/null`, where git exits 1 when the files differ. A tracked file is compared
    /// with HEAD, or with the empty tree before the first commit, and a rename includes its previous path.
    public static func patch(
        root: String, path: String, previousPath: String?, untracked: Bool, hasBase: Bool, full: Bool
    ) throws(Failure) -> [String] {
        let common = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", full ? "--unified=1000000" : "--unified=3"]
        if untracked {
            let output = try run(common + ["--no-index", "--", "/dev/null", path], in: root, succeeding: [0, 1])
            return lines(output.stdout)
        }
        let base = hasBase ? "HEAD" : try emptyTree(in: root)
        let renamed = previousPath.map { [$0] } ?? []
        let output = try run(common + [base, "--", path] + renamed, in: root)
        return lines(output.stdout)
    }

    /// Runs git and returns its output. A status outside `succeeding` throws git's own message, trimmed.
    private static func run(
        _ arguments: [String], in root: String, succeeding: Set<Int32> = [0]
    ) throws(Failure) -> GitProcess.Output {
        guard let output = GitProcess.run(arguments, in: root) else {
            throw Failure(message: "git is not available")
        }
        guard succeeding.contains(output.status) else {
            throw Failure(message: decode(output.stderr).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }

    /// The trimmed stdout of a successful command, or nil when it fails.
    private static func text(_ arguments: [String], in root: String) -> String? {
        guard let output = try? run(arguments, in: root) else { return nil }
        return decode(output.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The object id of the empty tree, which the diff compares against before the first commit.
    private static func emptyTree(in root: String) throws(Failure) -> String {
        let output = try run(["hash-object", "-t", "tree", "--stdin"], in: root)
        return decode(output.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The lines of the output, each without a trailing carriage return, split the way Rust's `lines` splits them: a final
    /// newline ends the last line and adds no empty one.
    private static func lines(_ data: Data) -> [String] {
        var parts = [UInt8](data).split(separator: 10, omittingEmptySubsequences: false).map { line in
            decode(line.last == 13 ? line.dropLast() : line[...])
        }
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    private static func decode<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        String(decoding: bytes, as: UTF8.self)
    }
}
