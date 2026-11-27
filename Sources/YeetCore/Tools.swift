import Foundation
import GenericAI

/// Where built-in tools may operate and how shell commands are confined.
public struct Workspace: Sendable {
    public var root: URL
    /// false ⇒ write/edit tools are not offered and the shell sandbox is read-only.
    public var allowWrites = true
    /// Run shell commands under macOS Seatbelt: writes only inside the workspace (+tmp), `.git`/`.yeet` read-only, no network.
    public var sandboxShell = true
    public var shellTimeout: TimeInterval = 120
    public var maxOutputBytes = 64 * 1024
    public var maxReadBytes = 256 * 1024
    public init(root: URL) { self.root = Self.canonical(root) }

    /// `realpath(3)` (Foundation's `resolvingSymlinksInPath` maps `/private/var` back to `/var`, which Seatbelt rejects).
    static func canonical(_ url: URL) -> URL {
        guard let p = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(p) }
        return URL(fileURLWithPath: String(cString: p))
    }
    public init(path: String) { self.init(root: URL(fileURLWithPath: path)) }

    struct Denied: Error, CustomStringConvertible { let description: String }

    /// Resolves a model-supplied path (absolute or workspace-relative); symlinks are resolved so they cannot escape.
    func resolve(_ path: String, forWrite: Bool = false) throws -> URL {
        let raw = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
        var existing = raw.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0); existing = existing.deletingLastPathComponent()
        }
        let url = tail.reduce(Self.canonical(existing)) { $0.appendingPathComponent($1) }
        guard url.path == root.path || url.path.hasPrefix(root.path + "/") else { throw Denied(description: "Path escapes workspace root: \(path)") }
        if forWrite {
            let rel = url.path.dropFirst(root.path.count).split(separator: "/")
            if rel.contains(".git") || rel.contains(".yeet") { throw Denied(description: "Path is read-only (.git/.yeet): \(path)") }
        }
        return url
    }
}

public enum BuiltinTools {
    /// read_file, list_dir, grep, shell — plus write_file and edit_file when `allowWrites`.
    public static func all(_ ws: Workspace) -> [Tool] {
        [readFile(ws), listDir(ws), grep(ws), shell(ws)] + (ws.allowWrites ? [writeFile(ws), editFile(ws)] : [])
    }

    static func str(_ a: JSON, _ k: String) -> String? { a[k]?.string }

    public static func readFile(_ ws: Workspace) -> Tool {
        Tool("read_file", "Read a UTF-8 text file in the workspace. Optional 1-based `offset` line and `limit` lines.",
             parameters: .object(["path": .string("File path"), "offset": .optional(.integer("First line (1-based)")),
                                  "limit": .optional(.integer("Max lines"))])) { (a: JSON) in
            let url = try ws.resolve(str(a, "path") ?? "")
            let data = try Data(contentsOf: url)
            if data.contains(0) { throw Workspace.Denied(description: "Binary file: \(url.lastPathComponent)") }
            var text = String(decoding: data.prefix(ws.maxReadBytes), as: UTF8.self)
            let cut = data.count > ws.maxReadBytes
            if let off = a["offset"]?.int, off > 1 || a["limit"]?.int != nil {
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                let start = max(0, (a["offset"]?.int ?? 1) - 1)
                text = lines.dropFirst(start).prefix(a["limit"]?.int ?? Int.max).joined(separator: "\n")
            } else if let lim = a["limit"]?.int {
                text = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(lim).joined(separator: "\n")
            }
            return cut ? text + "\n[truncated at \(ws.maxReadBytes) bytes]" : text
        }
    }

    public static func writeFile(_ ws: Workspace) -> Tool {
        Tool("write_file", "Create or overwrite a text file in the workspace (parent directories are created).",
             parameters: .object(["path": .string("File path"), "content": .string("Full file content")])) { (a: JSON) in
            let url = try ws.resolve(str(a, "path") ?? "", forWrite: true)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((str(a, "content") ?? "").utf8).write(to: url, options: .atomic)
            return "Wrote \(url.path.dropFirst(ws.root.path.count + 1))"
        }
    }

    public static func editFile(_ ws: Workspace) -> Tool {
        Tool("edit_file", "Replace exact text in a file. `old_string` must match once unless `replace_all` is true.",
             parameters: .object(["path": .string("File path"), "old_string": .string("Exact text to replace"),
                                  "new_string": .string("Replacement"), "replace_all": .optional(.boolean("Replace every match"))])) { (a: JSON) in
            let url = try ws.resolve(str(a, "path") ?? "", forWrite: true)
            let old = str(a, "old_string") ?? "", new = str(a, "new_string") ?? ""
            guard !old.isEmpty else { throw Workspace.Denied(description: "old_string must not be empty") }
            let text = try String(contentsOf: url, encoding: .utf8)
            let n = text.components(separatedBy: old).count - 1
            guard n > 0 else { throw Workspace.Denied(description: "old_string not found") }
            guard n == 1 || a["replace_all"]?.bool == true else {
                throw Workspace.Denied(description: "old_string matches \(n) times; add context or set replace_all")
            }
            try Data(text.replacingOccurrences(of: old, with: new).utf8).write(to: url, options: .atomic)
            return "Edited \(n) occurrence(s)"
        }
    }

    public static func listDir(_ ws: Workspace) -> Tool {
        Tool("list_dir", "List a directory (directories end with /). Optional recursive `depth` (default 1, max 4); max 500 entries.",
             parameters: .object(["path": .optional(.string("Directory, default workspace root")), "depth": .optional(.integer("Depth"))])) { (a: JSON) in
            let base = try ws.resolve(str(a, "path") ?? ".")
            let depth = min(max(a["depth"]?.int ?? 1, 1), 4)
            var out: [String] = []
            func walk(_ dir: URL, _ d: Int) {
                let items = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                for u in items where out.count < 500 {
                    let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                    out.append(String(u.path.dropFirst(base.path.count + 1)) + (isDir ? "/" : ""))
                    if isDir, d < depth, u.lastPathComponent != ".git" { walk(u, d + 1) }
                }
            }
            walk(base, 1)
            return out.joined(separator: "\n") + (out.count >= 500 ? "\n[truncated at 500 entries]" : "")
        }
    }

    public static func grep(_ ws: Workspace) -> Tool {
        Tool("grep", "Search file contents with an extended regex; returns `path:line:text` (max 200 lines).",
             parameters: .object(["pattern": .string("Regex"), "path": .optional(.string("Directory or file")),
                                  "glob": .optional(.string("Filename glob, e.g. *.swift"))])) { (a: JSON) in
            let target = try ws.resolve(str(a, "path") ?? ".")
            var args = ["-rnIE", "--exclude-dir=.git", "--exclude-dir=.yeet", "--exclude-dir=node_modules", "--exclude-dir=.build"]
            if let g = str(a, "glob") { args.append("--include=\(g)") }
            args += ["-e", str(a, "pattern") ?? "", target.path]
            let r = await Proc.run("/usr/bin/grep", args, cwd: ws.root, timeout: 30, maxBytes: ws.maxOutputBytes)
            if r.status == 1 { return "No matches" }
            let lines = r.output.split(separator: "\n", omittingEmptySubsequences: true).prefix(200)
                .map { $0.replacingOccurrences(of: ws.root.path + "/", with: "") }
            return lines.joined(separator: "\n")
        }
    }

    public static func shell(_ ws: Workspace) -> Tool {
        Tool("shell", "Run a shell command (zsh) in the workspace root. Output is combined stdout/stderr, truncated; the exit code is appended."
             + (ws.sandboxShell ? " Runs sandboxed: writes only inside the workspace, no network." : ""),
             parameters: .object(["command": .string("Command line"), "timeout_seconds": .optional(.integer("Timeout, default \(Int(ws.shellTimeout))"))])) { (a: JSON) in
            let cmd = str(a, "command") ?? ""
            let timeout = min(Double(a["timeout_seconds"]?.int ?? Int(ws.shellTimeout)), 600)
            var exe = "/bin/zsh", args = ["-c", cmd]
            if ws.sandboxShell { exe = "/usr/bin/sandbox-exec"; args = ["-p", seatbelt(ws), "/bin/zsh", "-c", cmd] }
            let r = await Proc.run(exe, args, cwd: ws.root, timeout: timeout, maxBytes: ws.maxOutputBytes)
            return r.output + (r.truncated ? "\n[output truncated]" : "")
                + (r.timedOut ? "\n[timed out after \(Int(timeout))s]" : "") + "\n[exit \(r.status)]"
        }
    }

    /// Seatbelt profile (last matching rule wins): all writes denied, then the workspace/tmp allowed, then `.git`/`.yeet` denied again.
    static func seatbelt(_ ws: Workspace) -> String {
        let q = { (s: String) in "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        var p = "(version 1)\n(allow default)\n(deny network*)\n(deny file-write*)\n(allow file-write* (subpath \"/dev\") (subpath \"/private/tmp\") (subpath \"/private/var/folders\"))\n"
        if ws.allowWrites {
            p += "(allow file-write* (subpath \(q(ws.root.path))))\n"
            p += "(deny file-write* (subpath \(q(ws.root.path + "/.git"))) (subpath \(q(ws.root.path + "/.yeet"))))\n"
        }
        return p
    }
}

/// Subprocess runner: combined output capped, timeout and task-cancellation both terminate the process.
enum Proc {
    struct Result: Sendable { var output: String; var status: Int32; var truncated: Bool; var timedOut: Bool }

    final class State: @unchecked Sendable {
        let lock = NSLock(); var data = Data(); var truncated = false; var timedOut = false
    }

    static func run(_ exe: String, _ args: [String], cwd: URL, timeout: TimeInterval, maxBytes: Int) async -> Result {
        let p = Process(), pipe = Pipe(), st = State()
        p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; p.currentDirectoryURL = cwd
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            st.lock.withLock {
                let room = maxBytes - st.data.count
                if d.count > room { st.truncated = true }
                if room > 0 { st.data.append(d.prefix(room)) }
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Result, Never>) in
                p.terminationHandler = { proc in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let rest = pipe.fileHandleForReading.availableData
                    let out: Data = st.lock.withLock {
                        let room = maxBytes - st.data.count
                        if rest.count > room { st.truncated = true }
                        if room > 0 { st.data.append(rest.prefix(room)) }
                        return st.data
                    }
                    c.resume(returning: Result(output: String(decoding: out, as: UTF8.self), status: proc.terminationStatus,
                                               truncated: st.lock.withLock { st.truncated }, timedOut: st.lock.withLock { st.timedOut }))
                }
                do { try p.run() } catch {
                    c.resume(returning: Result(output: "Failed to start: \(error)", status: 127, truncated: false, timedOut: false)); return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if p.isRunning { st.lock.withLock { st.timedOut = true }; p.terminate() }
                }
            }
        } onCancel: { if p.isRunning { p.terminate() } }
    }
}

extension Harness {
    /// Adds the built-in tools (`read_file`, `list_dir`, `grep`, `shell`, `write_file`, `edit_file`) for `workspace`.
    public func useBuiltinTools(_ workspace: Workspace) {
        let names = Set(BuiltinTools.all(workspace).map(\.name))
        tools = tools.filter { !names.contains($0.name) } + BuiltinTools.all(workspace)
    }
}
