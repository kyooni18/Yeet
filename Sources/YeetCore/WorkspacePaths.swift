import Foundation

// Workspace path keys and revision fingerprints. Port of Harness/tools/paths.rs.
// Lexical rules live in PathRules. This file adds the filesystem parts: realpath of the existing prefix, git, and lstat.

enum WorkspacePaths {
    /// Stable display and cache key for `input` under `root`. Paths inside the workspace become forward-slash relative
    /// keys, with "." for the root. Paths outside stay canonical absolute paths. Aliases through symlinks share one key.
    static func stableKey(root: URL, input: String) throws -> String {
        if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || input.contains("\0") {
            throw Workspace.Denied(description: "invalid file path")
        }
        let joined = PathRules.isAbsolute(input, style: PathRules.native) ? input : join(root.path, input)
        let resolved = try canonicalizeExistingAncestor(joined)
        let resolvedRoot = Workspace.canonical(root).path
        guard let inside = componentsBelow(resolvedRoot, resolved) else { return resolved }
        return inside.isEmpty ? "." : inside.joined(separator: "/")
    }

    /// Committed revision (`HEAD`) plus a fingerprint of local changes, so an edit invalidates evidence keyed by revision.
    /// Nil when `root` has no readable HEAD. Only the modification time is approximate on Windows; see `entryInfo`.
    static func revision(root: URL) -> String? {
        let repo = Workspace.canonical(root).path
        guard let headOutput = Git.run(["rev-parse", "HEAD"], in: repo), headOutput.status == 0,
              let headText = String(data: headOutput.stdout, encoding: .utf8) else { return nil }
        let head = headText.trimmingCharacters(in: .whitespacesAndNewlines)
        if head.isEmpty { return nil }

        guard let diff = Git.run(["diff", "--binary", "HEAD", "--", "."], in: repo),
              let status = Git.run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: repo) else { return nil }
        if diff.status != 0 || status.status != 0 { return head }
        if diff.stdout.isEmpty && status.stdout.isEmpty { return head }

        var hasher = Hashing.Stream()
        hasher.update(Data(head.utf8))
        hasher.update(Data("\0tracked-diff\0".utf8))
        hasher.update(diff.stdout)
        hasher.update(Data("\0status\0".utf8))
        hasher.update(status.stdout)
        for entry in [UInt8](status.stdout).split(separator: 0, omittingEmptySubsequences: false) {
            guard entry.starts(with: untrackedPrefix) else { continue }
            let relative = String(decoding: entry.dropFirst(untrackedPrefix.count), as: UTF8.self)
            let path = join(repo, relative)
            guard let info = entryInfo(path) else { continue }
            hasher.update(Data("\0untracked\0".utf8))
            hasher.update(Data(relative.utf8))
            hasher.update(littleEndian(info.size))
            if let nanos = info.modifiedNanos {
                // Rust hashes the nanosecond count as a u128. Real timestamps fit in 64 bits, so the high word is zero.
                hasher.update(littleEndian(nanos))
                hasher.update(littleEndian(UInt64(0)))
            }
            if info.isRegular, info.size <= 1024 * 1024, let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                hasher.update(bytes)
            }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "\(head)+worktree:\(hex)"
    }

    /// Canonicalizes the existing prefix of `path` (realpath) and keeps a non-existing tail as written.
    static func canonicalizeExistingAncestor(_ path: String) throws -> String {
        guard PathRules.isAbsolute(path, style: PathRules.native) else {
            throw Workspace.Denied(description: "path normalization requires an absolute path")
        }
        var ancestor = PathRules.lexicalNormalize(path, style: PathRules.native)
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor) {
            guard let name = splitComponents(ancestor).last else { break }
            tail.append(String(name))
            ancestor = parent(of: ancestor, leaf: name)
        }
        var resolved = Workspace.canonical(URL(fileURLWithPath: ancestor)).path
        for name in tail.reversed() {
            resolved = join(resolved, name)
        }
        return resolved
    }

    private static let untrackedPrefix: [UInt8] = Array("?? ".utf8)

    private static func join(_ base: String, _ tail: String) -> String {
        base.hasSuffix("/") ? base + tail : base + "/" + tail
    }

    private static func splitComponents(_ path: String) -> [Substring] {
        path.split(whereSeparator: { $0 == "/" || (Platform.isWindows && $0 == "\\") })
    }

    /// `path` without its last component `leaf`, keeping a root separator.
    private static func parent(of path: String, leaf name: Substring) -> String {
        var parent = String(path.dropLast(name.count))
        if parent.count > 1, parent.hasSuffix("/"), !parent.hasSuffix(":/") { parent.removeLast() }
        return parent
    }

    /// Components of `path` below `root`, compared case-sensitively as Rust `strip_prefix` does. Nil when outside.
    private static func componentsBelow(_ root: String, _ path: String) -> [Substring]? {
        let rootParts = splitComponents(root), parts = splitComponents(path)
        guard parts.starts(with: rootParts) else { return nil }
        return Array(parts.dropFirst(rootParts.count))
    }

    private static func littleEndian(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    /// Type, size and modification time of a path. The final symlink is not followed, like Rust `symlink_metadata`.
    private struct EntryInfo {
        let isRegular: Bool
        let size: UInt64
        /// Nanoseconds since the Unix epoch. Nil before the epoch, as `duration_since(UNIX_EPOCH)` fails there.
        let modifiedNanos: UInt64?
    }

    private static func entryInfo(_ path: String) -> EntryInfo? {
        #if os(Windows)
        // Foundation reports a Date, so Windows nanoseconds are approximate and not byte-identical to Rust.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let isRegular = (attributes[.type] as? FileAttributeType) == .typeRegular
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let seconds = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970
        let modifiedNanos = seconds.flatMap { $0 >= 0 ? UInt64(($0 * 1_000_000_000).rounded()) : nil }
        return EntryInfo(isRegular: isRegular, size: size, modifiedNanos: modifiedNanos)
        #else
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        let isRegular = (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        let modifiedNanos: UInt64? = modified.tv_sec >= 0
            ? UInt64(modified.tv_sec) * 1_000_000_000 + UInt64(modified.tv_nsec)
            : nil
        return EntryInfo(isRegular: isRegular, size: UInt64(max(info.st_size, 0)), modifiedNanos: modifiedNanos)
        #endif
    }

    /// Runs `git` for fingerprints. Nil when no `git` executable is found on `PATH` or it cannot start.
    private enum Git {
        struct Output {
            let status: Int32
            let stdout: Data
        }

        static func run(_ arguments: [String], in directory: String) -> Output? {
            guard let executable = locate() else { return nil }
            let process = Process()
            let pipe = Pipe()
            process.executableURL = executable
            process.arguments = ["-C", directory] + arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            // Read stdout before waiting, so a large diff cannot fill the pipe and stall git.
            let stdout = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Output(status: process.terminationStatus, stdout: stdout)
        }

        private static func locate() -> URL? {
            let name = "git" + Platform.executableSuffix
            let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            return path.components(separatedBy: Platform.pathListSeparator)
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
    }
}
