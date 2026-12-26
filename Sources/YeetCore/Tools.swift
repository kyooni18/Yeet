import Foundation
import GenericAI

/// Where built-in tools may operate and how shell commands are confined.
/// A session's working directory and extra context roots (Rust `session_environment`), shared by the built-in tools and
/// read on every call. The host sets it from the session before each run.
public final class SessionEnvironment: @unchecked Sendable {
    private let lock = NSLock()
    private var cwd: URL?
    private var roots: [URL] = []

    public init() {}

    public var workingDirectory: URL? { lock.lock(); defer { lock.unlock() }; return cwd }
    public var contextRoots: [URL] { lock.lock(); defer { lock.unlock() }; return roots }

    public func set(workingDirectory: String?, contextRoots: [String]) {
        lock.lock(); defer { lock.unlock() }
        cwd = workingDirectory.map { Workspace.canonical(URL(fileURLWithPath: $0)) }
        roots = contextRoots.map { Workspace.canonical(URL(fileURLWithPath: $0)) }
    }
}

public struct Workspace: Sendable {
    public var root: URL
    /// The session's working directory and extra roots. Relative paths resolve from its working directory, and paths in
    /// its roots are used without asking, as paths in the workspace are.
    public var environment: SessionEnvironment?
    /// Where relative paths and the shell start: the session's working directory, or the root.
    var base: URL { environment?.workingDirectory ?? root }
    /// The workspace root followed by the session's context roots.
    var accessRoots: [URL] { [root] + (environment?.contextRoots ?? []).filter { $0.path != root.path } }
    func isAccessible(_ url: URL) -> Bool {
        accessRoots.contains { PathRules.isInside(url.path, root: $0.path, style: PathRules.native) }
    }
    /// false ⇒ write/edit tools are not offered and the shell sandbox is read-only.
    public var allowWrites = true
    /// Run shell commands under macOS Seatbelt: writes only inside the workspace (+tmp), `.git`/`.yeet` read-only, no network.
    public var sandboxShell = true
    /// Shell tools are offered only when a sandbox exists here, or the caller opted out with `sandboxShell = false`.
    var shellRunnable: Bool { (!sandboxShell || Platform.hasSeatbelt) }
    public var shellTimeout: TimeInterval = 120
    /// Commands `ShellPolicy.restrictedOperation` flags (rm, git push, npm install, …) are not run unless this returns true.
    /// nil ⇒ restricted commands are refused. Set `enforceShellPolicy = false` to disable the classifier.
    public var approveRestricted: (@Sendable (_ command: String, _ operation: String) async -> Bool)?
    public var enforceShellPolicy = true
    /// Keeps auto-approved commands out of git's hooks and config, which git itself would run outside the sandbox. For a
    /// workspace whose commands come from someone the sandbox must hold, such as a remote client.
    public var guardGitConfig = false
    /// Asks the user about paths outside the workspace and restricted commands when `approveRestricted` is nil. nil refuses them.
    public var permissions: PermissionBroker?
    /// `.allowlist` ⇒ approval for anything not recognised as read-only inspection (stricter than Yeet's denylist).
    public var shellPolicyMode: ShellPolicy.Mode = .denylist
    func requiresApproval(_ command: String) -> String? {
        if let op = ShellPolicy.restrictedOperation(command) { return op }
        return shellPolicyMode == .allowlist && !ShellPolicy.isReadOnlyInspection(command) ? "command not recognised as read-only" : nil
    }
    public var maxOutputBytes = 64 * 1024
    public var maxReadBytes = 256 * 1024
    public init(root: URL) { self.root = Self.canonical(root) }

    /// The saved sandbox policy, read on every shell call so an edit to `.yeet/sandbox.json` applies to the next command.
    /// A malformed file throws, so the call fails closed.
    func shellPolicy() throws -> SandboxPolicy { try fixedPolicy ?? SandboxPolicyStore(workspaceRoot: root).load() }
    /// Used instead of the saved policy, so whoever calls the tools cannot loosen it by editing that file.
    public var fixedPolicy: SandboxPolicy?

    /// `realpath(3)` (Foundation's `resolvingSymlinksInPath` maps `/private/var` back to `/var`, which Seatbelt rejects).
    static func canonical(_ url: URL) -> URL {
        #if os(Windows)
        // GetFinalPathNameByHandleW resolves links and 8.3 short names (C:\Users\RUNNER~1), so the workspace root and
        // a directory the shell reports compare in one form. A path that does not exist yet keeps its lexical form.
        guard let real = try? SessionFiles.canonicalPath(url) else { return url.standardizedFileURL }
        return URL(fileURLWithPath: real)
        #else
        guard let p = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(p) }
        return URL(fileURLWithPath: String(cString: p))
        #endif
    }
    public init(path: String) { self.init(root: URL(fileURLWithPath: path)) }

    struct Denied: Error, CustomStringConvertible { let description: String }

    /// Resolves a model-supplied path (absolute or workspace-relative); symlinks are resolved so they cannot escape.
    func resolve(_ path: String, forWrite: Bool = false) throws -> URL {
        let url = resolvedLocation(path)
        guard isAccessible(url) else { throw Denied(description: "Path escapes workspace root: \(path)") }
        try checkWritable(url, path: path, forWrite: forWrite)
        return url
    }

    /// Like `resolve`, but a path outside the workspace is allowed once the user approves it, as Yeet asks before an
    /// outside-context access. An unlimited or auto-approving sandbox policy allows it without asking.
    func resolveAccess(_ path: String, forWrite: Bool = false, reason: String = "The model requested access outside the workspace.") async throws -> URL {
        let url = resolvedLocation(path)
        if isAccessible(url) {
            try checkWritable(url, path: path, forWrite: forWrite)
            return url
        }
        guard let broker = permissions else { throw Denied(description: "Path escapes workspace root: \(path)") }
        let policy = try shellPolicy()
        if policy.mode == .unlimited || policy.autoApprove { return url }
        let operation = forWrite ? "outside-context file write" : "outside-context file read"
        guard await broker.request(kind: "file", target: path, operation: operation, reason: reason) else {
            throw Denied(description: "User denied \(operation): \(path)")
        }
        return url
    }

    /// The path as the filesystem names it, with symlinks resolved on the existing part; no containment check.
    private func resolvedLocation(_ path: String) -> URL {
        let raw = PathRules.isAbsolute(path, style: PathRules.native) ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
        var existing = raw.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0); existing = existing.deletingLastPathComponent()
        }
        return tail.reduce(Self.canonical(existing)) { $0.appendingPathComponent($1) }
    }

    private func checkWritable(_ url: URL, path: String, forWrite: Bool) throws {
        if forWrite, let rel = PathRules.components(below: root.path, url.path, style: PathRules.native),
           rel.contains(where: { [".git", ".yeet"].contains($0.lowercased()) }) {   // `.GIT` is the same folder on most Macs
            throw Denied(description: "Path is read-only (.git/.yeet): \(path)")
        }
    }
}

/// What a sandboxed command may write inside `.git` and `.yeet` folders.
enum MetadataAccess {
    /// Neither.
    case protected
    /// What commits, merges and fetches change in `.git` (objects, refs, the index), but nothing git runs or obeys: no
    /// hooks, no config. `git` started outside the sandbox would execute those.
    case gitData
    /// All of `.git`.
    case git
    /// Both: a person approved this command.
    case open

    /// The Seatbelt filters that a write must all pass. Seatbelt sees a new file's name as the command spelled it, and
    /// `.GIT` is `.git` on a case-insensitive volume, so both spellings are matched.
    var filters: [String] {
        let git = "[gG][iI][tT]", yeet = "[yY][eE][eE][tT]"
        func not(_ regex: String) -> String { "(require-not (regex #\"\(regex)\"))" }
        switch self {
        case .open: return []
        case .git: return [not("/\\.\(yeet)(/|$)")]
        case .protected: return [not("/\\.(\(git)|\(yeet))(/|$)")]
        case .gitData:
            // A list of what is safe, so that a spelling nobody thought of is refused.
            let folders = "(objects|refs|logs|rr-cache|rebase-merge|rebase-apply|sequencer|lfs)(/.*)?"
            let files = "(index|index\\.stash\\.[0-9]+|next-index-[0-9]+|sharedindex\\.[^/]+|HEAD|[A-Z]+_(HEAD|MSG|EDITMSG|MODE|RR|MERGE|AUTOSTASH)"
                + "|BISECT_[A-Z_]+|packed-refs|packed-refs\\.new|shallow|gc\\.pid|gc\\.log)(\\.lock)?"
            return [not("/\\.\(yeet)(/|$)"), not("/\\.\(git)/.*/\\.\(git)(/|$)"),
                    "(require-any \(not("/\\.\(git)(/|$)")) (regex #\"/\\.git/(\(folders)|\(files))$\"))"]
        }
    }
}

public enum BuiltinTools {
    /// read_file, list_files, search_workspace, run_shell, shell_job — plus apply_file_edits when `allowWrites`.
    /// run_shell and shell_job are omitted when no sandbox is available (fail closed; see `Workspace.shellRunnable`).
    /// Pass the same `jobs` registry you keep (e.g. `Harness.shellJobs`) so background jobs are tracked and cleaned up.
    public static func all(_ ws: Workspace, jobs: ShellJobs? = nil) -> [Tool] {
        let j = jobs ?? ShellJobs(workspace: ws)
        var tools: [Tool] = [readFileTool(ws), viewImageTool(ws), listFilesTool(ws), searchWorkspaceTool(ws), outlineTool(ws), findSymbolTool(ws)]
        if ws.shellRunnable { tools += [runShell(ws, j), shellJob(j)] }
        if ws.allowWrites { tools.append(applyFileEditsTool(ws)) }
        return tools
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
    /// workspace read, and write except what `metadata` keeps in `.git` and `.yeet` (an approved classified operation such
    /// as `git commit` needs `.git`, as in Yeet).
    static func seatbelt(_ ws: Workspace, scratch: URL, allowWrite: Bool? = nil, read: SandboxPolicy.WorkspaceRead = .all,
                         metadata: MetadataAccess = .protected) -> String {
        func e(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        var p = ["(version 1)", "(deny default)", "(import \"system.sb\")", "(allow process-exec)", "(allow process-fork)",
                 "(allow signal (target self))", "(allow file-read-metadata file-test-existence)"]
        for r in trustedRoots() { p.append("(allow file-read* file-test-existence file-map-executable (subpath \"\(e(r))\"))") }
        // Where Xcode records that its license was accepted. Its git, clang and make refuse to run when they cannot read it.
        p.append("(allow file-read* (literal \"/Library/Preferences/com.apple.dt.Xcode.plist\"))")
        let sp = e(scratch.path)
        p.append("(allow file-read-metadata file-test-existence (path-ancestors \"\(sp)\"))")
        p.append("(allow file-read* file-write* file-test-existence (subpath \"\(sp)\"))")
        let root = e(ws.root.path)
for extra in ws.accessRoots { p.append("(allow file-read-metadata file-test-existence (path-ancestors \"\(e(extra.path))\"))") }
        // The policy's workspace access: `none` reads and writes nothing, `all` the whole root, `paths` only those paths.
        let scopes: [String]
        switch read {
        case .none: scopes = []
        case .all: scopes = ws.accessRoots.map { e($0.path) }
        case .paths(let paths): scopes = paths.sorted().map { e(ws.root.appendingPathComponent($0).path) }
        }
        for scope in scopes {
            p.append("(allow file-read* file-test-existence file-map-executable (subpath \"\(scope)\"))")
        }
        if allowWrite ?? ws.allowWrites {
            for scope in scopes {
                let filters = ["(subpath \"\(scope)\")"] + metadata.filters
                p.append("(allow file-write* (require-all \(filters.joined(separator: " "))))")
            }
        }
        return p.joined(separator: "\n")
    }

    static func nonInteractiveEnv(pty: Bool) -> [String: String] {
        var e = ["PAGER": "cat", "GIT_PAGER": "cat", "GH_PAGER": "cat", "MANPAGER": "cat", "NO_COLOR": "1", "PIP_PROGRESS_BAR": "off", "TQDM_DISABLE": "1", "YEET_AGENT": "1"]
        if !pty { e["TERM"] = "dumb"; e["GIT_TERMINAL_PROMPT"] = "0"; e["GIT_EDITOR"] = "true" }
        return e
    }

    /// Sandboxed runs get ONLY this environment (HOME is the scratch dir).
    static func sandboxEnv(_ ws: Workspace, scratch: URL, cwd: URL? = nil) -> [String: String] {
        var path: [String] = []
        for r in trustedRoots() {
            if r.hasSuffix("bin") || r.hasSuffix("sbin") { path.append(r) }
            else if r == "/opt/homebrew" || r == "/usr/local" { path += [r + "/bin", r + "/sbin"] }
        }
        var e = ["HOME": scratch.path, "TMPDIR": scratch.path + "/", "PATH": path.joined(separator: Platform.pathListSeparator), "LANG": "en_US.UTF-8",
                 "TERM": "dumb", "YEET_SANDBOX": "1", "PWD": (cwd ?? ws.base).path]
        for (k, d) in [("CARGO_HOME", ".cargo"), ("RUSTUP_HOME", ".rustup")] where FileManager.default.fileExists(atPath: NSHomeDirectory() + "/" + d) {
            e[k] = NSHomeDirectory() + "/" + d
        }
        return e
    }
}

/// Bounded output capture for shell jobs: head (limit/2) + tail ring (limit/2), like Yeet's BoundedOutput.
enum Proc {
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
}

extension Harness {
    /// Adds the built-in tools for `workspace`. Background shell jobs are tracked in `shellJobs` and killed
    /// (whole process groups) when the harness is deallocated or `shutdownShellJobs()` is called.
    public func useBuiltinTools(_ workspace: Workspace) {
        shellJobs?.shutdown()
        var workspace = workspace
        workspace.permissions = workspace.permissions ?? permissions
        workspace.environment = workspace.environment ?? environment
        let jobs = ShellJobs(workspace: workspace)
        shellJobs = jobs
        let built = BuiltinTools.all(workspace, jobs: jobs)
        let names = Set(built.map(\.name))
        tools = tools.filter { !names.contains($0.name) } + built
    }
    public func shutdownShellJobs() { shellJobs?.shutdown() }

    /// Points the built-in tools at a session's working directory and context roots. A change also resets the directory the
    /// shell kept from earlier commands, so the next command starts in the new working directory.
    public func setSessionEnvironment(workingDirectory: String?, contextRoots: [String]) {
        let before = (environment.workingDirectory, environment.contextRoots)
        environment.set(workingDirectory: workingDirectory, contextRoots: contextRoots)
        if before.0 != environment.workingDirectory || before.1 != environment.contextRoots { shellJobs?.setCwd(nil) }
    }
}
