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
    /// Commands `ShellPolicy.restrictedOperation` flags (rm, git push, npm install, …) are not run unless this returns true.
    /// nil ⇒ restricted commands are refused. Set `enforceShellPolicy = false` to disable the classifier.
    public var approveRestricted: (@Sendable (_ command: String, _ operation: String) async -> Bool)?
    public var enforceShellPolicy = true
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
        Tool("shell", "Run one command (bash syntax) in the workspace root. Output is combined stdout/stderr, head+tail truncated; the exit code is appended. "
             + "The shell starts clean and non-interactive; only the working directory (always the workspace root) is fixed, so never prefix `cd <dir> &&`. "
             + "Commands run without pagers or prompts (PAGER=cat, GIT_EDITOR=true, GIT_TERMINAL_PROMPT=0)."
             + (ws.sandboxShell ? " Runs sandboxed: writes only inside the workspace (never .git/.yeet), no network." : ""),
             parameters: .object(["command": .string("Command line"), "timeout_seconds": .optional(.integer("Hard timeout, default \(Int(ws.shellTimeout)), max 600"))])) { (a: JSON) in
            let cmd = str(a, "command") ?? ""
            if ws.enforceShellPolicy, let op = ShellPolicy.restrictedOperation(cmd) {
                guard let approve = ws.approveRestricted, await approve(cmd, op) else {
                    throw Workspace.Denied(description: "Command requires approval (\(op)) and was not run.")
                }
            }
            let timeout = min(Double(a["timeout_seconds"]?.int ?? Int(ws.shellTimeout)), 600)
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("yeet-scratch-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let sandboxScratch = Workspace.canonical(scratch)
            var exe = "/bin/bash", args = ["--noprofile", "--norc", "-c", cmd]
            var env = nonInteractiveEnv(pty: false)
            if ws.sandboxShell {
                exe = "/usr/bin/sandbox-exec"; args = ["-p", seatbelt(ws, scratch: sandboxScratch), "/bin/bash", "--noprofile", "--norc", "-c", cmd]
                env = sandboxEnv(ws, scratch: sandboxScratch).merging(env) { $1 }
            } else { env = ProcessInfo.processInfo.environment.merging(env) { $1 } }
            let r = await Proc.run(exe, args, cwd: ws.root, env: env, timeout: timeout, maxBytes: ws.maxOutputBytes)
            if r.timedOut {
                return "Shell command timed out after \(Int(timeout)) seconds. Partial output (tail; \(r.total) bytes):\n\(r.output)\nFor long-running work, run it in the background with output redirected to a file."
            }
            return r.output + "\n[exit \(r.status)]"
        }
    }

    // MARK: Sandbox (spec Ch06 §2.3, §2.7, §2.9)

    static func trustedRoots() -> [String] {
        let home = NSHomeDirectory()
        var roots = ["/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/libexec", "/usr/local", "/opt/homebrew", "/Applications/Xcode.app", "/Library/Developer"]
        roots += [".cargo/bin", ".cargo/registry", ".cargo/git", ".rustup", ".rustup/toolchains", ".local/bin", ".bun/bin", "Library/pnpm"].map { home + "/" + $0 }
        if let d = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { roots.append(d) }
        return roots.filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Yeet's macOS profile: deny default + system.sb; read-only trusted tool roots; writable scratch;
    /// workspace read, and write except any `.git`/`.yeet` path component.
    static func seatbelt(_ ws: Workspace, scratch: URL) -> String {
        func e(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        var p = ["(version 1)", "(deny default)", "(import \"system.sb\")", "(allow process-exec)", "(allow process-fork)",
                 "(allow signal (target self))", "(allow file-read-metadata file-test-existence)"]
        for r in trustedRoots() { p.append("(allow file-read* file-test-existence file-map-executable (subpath \"\(e(r))\"))") }
        let sp = e(scratch.path)
        p.append("(allow file-read-metadata file-test-existence (path-ancestors \"\(sp)\"))")
        p.append("(allow file-read* file-write* file-test-existence (subpath \"\(sp)\"))")
        let root = e(ws.root.path)
        p.append("(allow file-read-metadata file-test-existence (path-ancestors \"\(root)\"))")
        p.append("(allow file-read* file-test-existence file-map-executable (subpath \"\(root)\"))")
        if ws.allowWrites {
            p.append("(allow file-write* (require-all (subpath \"\(root)\") (require-not (regex #\"/\\.(git|yeet)(/|$)\"))))")
        }
        return p.joined(separator: "\n")
    }

    static func nonInteractiveEnv(pty: Bool) -> [String: String] {
        var e = ["PAGER": "cat", "GIT_PAGER": "cat", "GH_PAGER": "cat", "MANPAGER": "cat", "NO_COLOR": "1", "PIP_PROGRESS_BAR": "off", "TQDM_DISABLE": "1", "YEET_AGENT": "1"]
        if !pty { e["TERM"] = "dumb"; e["GIT_TERMINAL_PROMPT"] = "0"; e["GIT_EDITOR"] = "true" }
        return e
    }

    /// Sandboxed runs get ONLY this environment (HOME is the scratch dir).
    static func sandboxEnv(_ ws: Workspace, scratch: URL) -> [String: String] {
        var path: [String] = []
        for r in trustedRoots() {
            if r.hasSuffix("bin") || r.hasSuffix("sbin") { path.append(r) }
            else if r == "/opt/homebrew" || r == "/usr/local" { path += [r + "/bin", r + "/sbin"] }
        }
        var e = ["HOME": scratch.path, "TMPDIR": scratch.path + "/", "PATH": path.joined(separator: ":"), "LANG": "en_US.UTF-8",
                 "TERM": "dumb", "YEET_SANDBOX": "1", "PWD": ws.root.path]
        for (k, d) in [("CARGO_HOME", ".cargo"), ("RUSTUP_HOME", ".rustup")] where FileManager.default.fileExists(atPath: NSHomeDirectory() + "/" + d) {
            e[k] = NSHomeDirectory() + "/" + d
        }
        return e
    }
}

/// Subprocess runner: combined output kept as head (limit/2) + tail ring (limit/2) like Yeet's BoundedOutput;
/// timeout and task cancellation both terminate the process.
enum Proc {
    struct Result: Sendable { var output: String; var status: Int32; var truncated: Bool; var timedOut: Bool; var total: Int }

    final class State: @unchecked Sendable {
        let lock = NSLock(); var head = Data(), tail = Data(), total = 0, timedOut = false
        let headLimit: Int, tailLimit: Int
        init(_ limit: Int) { headLimit = limit / 2; tailLimit = limit - limit / 2 }
        func push(_ d: Data) {
            lock.withLock {
                total += d.count
                var rest = d
                if head.count < headLimit { let n = min(headLimit - head.count, rest.count); head.append(rest.prefix(n)); rest = rest.dropFirst(n) }
                if !rest.isEmpty { tail.append(rest); if tail.count > tailLimit { tail = tail.suffix(tailLimit) } }
            }
        }
        func text() -> (String, Bool) {
            lock.withLock {
                let truncated = total > headLimit + tailLimit
                guard truncated else { return (String(decoding: head + tail, as: UTF8.self), false) }
                var h = head; var t = tail
                var n = 0; while n < 3, let f = t.first, f & 0xC0 == 0x80 { t = t.dropFirst(); n += 1 }
                while let l = h.last, l & 0xC0 == 0x80 || l >= 0xC0 { h = h.dropLast(); if l >= 0xC0 { break } }   // drop an incomplete trailing scalar
                let omitted = total - h.count - t.count
                return (String(decoding: h, as: UTF8.self) + "\n... [\(omitted) bytes omitted] ...\n" + String(decoding: t, as: UTF8.self), true)
            }
        }
    }

    static func run(_ exe: String, _ args: [String], cwd: URL, env: [String: String]? = nil, timeout: TimeInterval, maxBytes: Int) async -> Result {
        let p = Process(), pipe = Pipe(), st = State(maxBytes)
        p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; p.currentDirectoryURL = cwd
        if let env { p.environment = env }
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { h in st.push(h.availableData) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Result, Never>) in
                p.terminationHandler = { proc in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    st.push(pipe.fileHandleForReading.availableData)
                    let (text, trunc) = st.text()
                    c.resume(returning: Result(output: text, status: proc.terminationStatus, truncated: trunc,
                                               timedOut: st.lock.withLock { st.timedOut }, total: st.lock.withLock { st.total }))
                }
                do { try p.run() } catch {
                    c.resume(returning: Result(output: "Failed to start: \(error)", status: 127, truncated: false, timedOut: false, total: 0)); return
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
