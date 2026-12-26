import Foundation
import GenericAI
import YeetCore

/// The tools Yeet's MCP server exports: read_file, apply_file_edits, run_shell (with shell job operations folded in) and
/// web. Every tool takes an optional `workspace`, so one server can work in several projects.
final class MCPTools: @unchecked Sendable {
    let defaultWorkspace: URL
    /// Only the default workspace itself: a subfolder without its own `.yeet/sandbox.json` would run unsandboxed.
    let restrictWorkspace: Bool
    /// The policy as it was at the start when one workspace is all clients get. They can edit files there, the saved policy
    /// included, and must not be able to free themselves that way.
    private let fixedPolicy: SandboxPolicy?
    let definitions: [JSONValue]
    let names: Set<String>

    private struct Runtime { var tools: [String: Tool]; var jobs: ShellJobs }
    /// Whose tools, and for which workspace: shell commands keep their working directory and jobs, which are that client's alone.
    private struct Place: Hashable { var caller: String; var workspace: String }
    private var runtimes: [Place: Runtime] = [:]
    private let lock = NSLock()

    init(defaultWorkspace: URL, restrictWorkspace: Bool) throws {
        fixedPolicy = restrictWorkspace ? try SandboxPolicyStore(workspaceRoot: defaultWorkspace).load() : nil
        self.defaultWorkspace = defaultWorkspace
        self.restrictWorkspace = restrictWorkspace
        definitions = Self.makeDefinitions(restrictWorkspace: restrictWorkspace)
        names = Set(definitions.compactMap { $0["name"]?.stringValue })
    }

    /// Whether commands run under a sandbox policy the clients cannot change or step around.
    var isConfined: Bool { fixedPolicy?.mode == .sandboxed }

    /// Ends every shell job the clients started.
    func shutdown() {
        for runtime in lock.withLock({ Array(runtimes.values) }) { runtime.jobs.shutdown() }
    }

    /// Runs one `tools/call`. Problems a model can fix come back as a tool result with `isError`.
    func call(_ name: String, _ arguments: [JSONMember], caller: String) async -> JSONValue {
        do { return Self.result(try await run(name, arguments, caller), isError: false) }
        catch { return Self.result("\(error)", isError: true) }
    }

    private func run(_ name: String, _ given: [JSONMember], _ caller: String) async throws -> String {
        var arguments = given
        let workspace = try workspaceFromArguments(&arguments)
        func has(_ key: String) -> Bool { arguments.contains { $0.key == key } }
        func take(_ key: String) -> JSONValue? {
            guard let index = arguments.firstIndex(where: { $0.key == key }) else { return nil }
            return arguments.remove(at: index).value
        }
        var executionName = name
        switch name {
        case "read_file":
            if has("requests") { throw MCPError("read_file accepts exactly one file per MCP call; use path with an optional line range") }
        case "run_shell":
            if ["command", "executable", "job"].filter(has).count != 1 {
                throw MCPError("run_shell requires exactly one of command, executable, or job")
            }
            if let job = take("job") {
                guard case .object(let members) = job else { throw MCPError("run_shell job must be an object") }
                if !arguments.isEmpty { throw MCPError("run_shell job cannot be combined with execution options") }
                arguments = members
                executionName = "shell_job"
            }
        case "web":
            switch take("action") {
            case .string("search")?: executionName = "web_search"
            case .string("read")?: executionName = "web_read"
            default: throw MCPError("web action must be search or read")
            }
        default: break
        }
        guard let tool = runtime(workspace, caller).tools[executionName] else { throw MCPError("\(name) is not available in this workspace") }
        let output = await tool(ToolCall(id: UUID().uuidString, name: executionName, arguments: JSON.from(.object(arguments))))
        guard output.isError else { return Self.compactOutput(executionName, output.text) }
        let text = output.text.hasPrefix("Error: ") ? String(output.text.dropFirst(7)) : output.text
        if text.contains("User denied") || text.contains("denied") && text.contains("approval") {
            throw MCPError("This needs an approval, and the MCP server has no one to ask. Allow it in the workspace's sandbox policy (autoApprove or unlimited)\(restrictWorkspace ? ", restart the server" : "") and retry. Original error: \(text)")
        }
        // Other mentions could be the command's own output, which stays as it is.
        let advice = "Read retained output with shell_job action=output"
        throw MCPError(text.hasPrefix("shell_job ") ? Self.asExported(text) : text.replacingOccurrences(of: advice, with: Self.asExported(advice)))
    }

    /// Yeet's own agent has a `shell_job` tool; here it is the `job` of `run_shell`, so advice has to say that.
    private static func asExported(_ advice: String) -> String { advice.replacingOccurrences(of: "shell_job", with: "run_shell job") }

    /// One client's tools for one workspace, built once. The permission broker is never answered, so a request that needs an
    /// interactive approval is refused.
    private func runtime(_ workspace: URL, _ caller: String) -> Runtime {
        let place = Place(caller: caller, workspace: workspace.path)
        lock.lock(); defer { lock.unlock() }
        if let existing = runtimes[place] { return existing }
        var ws = Workspace(root: workspace)
        ws.fixedPolicy = fixedPolicy
        ws.guardGitConfig = restrictWorkspace
        // Without a broker, paths outside the workspace are refused. With one, an auto-approving or unlimited policy lets the
        // file tools leave it, which `--restrict-workspace` rules out.
        ws.permissions = restrictWorkspace ? nil : PermissionBroker()
        let jobs = ShellJobs(workspace: ws)
        let settings = try? ProjectSettingsStore(workspaceRoot: workspace).load()
        let searxng = settings?.web.searxngURL.flatMap { URL(string: $0) }.map { SearXNGSearch(baseURL: $0) }
        let backend: any WebSearchBackend
        switch settings?.web.backend {
        case .searxng: backend = searxng ?? ExaSearch()
        case .agentReach: backend = ExaSearch()
        default: backend = searxng.map { ChainedSearch([ExaSearch(), $0]) } ?? ExaSearch()
        }
        let tools = BuiltinTools.all(ws, jobs: jobs) + WebTools(backend: backend).tools
        let runtime = Runtime(tools: Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }), jobs: jobs)
        runtimes[place] = runtime
        return runtime
    }

    func workspaceFromArguments(_ arguments: inout [JSONMember]) throws -> URL {
        let value = arguments.firstIndex { $0.key == "workspace" }.map { arguments.remove(at: $0).value }
        let workspace: URL
        switch value {
        case nil, .null?: return defaultWorkspace
        case .string(let text)? where !text.trimmingCharacters(in: .whitespaces).isEmpty:
            workspace = try Self.resolveWorkspacePath(base: defaultWorkspace, text.trimmingCharacters(in: .whitespaces))
        default: throw MCPError("workspace must be a non-empty path string")
        }
        if restrictWorkspace, workspace.path != defaultWorkspace.path {
            throw MCPError("this server only works in \(defaultWorkspace.path)")
        }
        return workspace
    }

    // MARK: Definitions

    /// `run_shell` is exported only where commands can run: without a sandbox to enforce a policy they are refused.
    private static func makeDefinitions(restrictWorkspace: Bool) -> [JSONValue] {
        let ws = Workspace(root: FileManager.default.temporaryDirectory)
        let base = Dictionary(BuiltinTools.all(ws, jobs: ShellJobs(workspace: ws)).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var definitions: [(name: String, title: String, description: String, schema: JSONValue)] = []
        definitions.append(("read_file", "Read file", readFileDescription, readFileSchema))
        if let edit = base["apply_file_edits"] {
            definitions.append(("apply_file_edits", "Edit files", edit.description, JSONValue.from(edit.parameters)))
        }
        if let run = base["run_shell"], let job = base["shell_job"] {
            var schema = JSONValue.from(run.parameters)
            var properties = schema["properties"] ?? .object([])
            properties.set("job", JSONValue.from(job.parameters))
            schema.set("properties", properties)
            definitions.append(("run_shell", "Run command", runShellDescription, schema))
        } else {
            // No shell to look around with, so export the listing and search tools too.
            for (name, title) in [("list_files", "List files"), ("search_workspace", "Search files")] {
                if let tool = base[name] { definitions.append((name, title, tool.description, JSONValue.from(tool.parameters))) }
            }
        }
        definitions.append(("web", "Web", webDescription, webSchema))
        return definitions.map { name, title, description, given in
            var schema = given
            if !restrictWorkspace {
                var properties = schema["properties"] ?? .object([])
                properties.set("workspace", obj(("type", .string("string")), ("minLength", .integer(1)),
                                                ("description", .string("Project directory for this call. Relative paths resolve from the server's default workspace; omit to use the default."))))
                schema.set("properties", properties)
            }
            let writes = name == "apply_file_edits" || name == "run_shell"
            return obj(("name", .string(name)), ("title", .string(title)), ("description", .string(description)), ("inputSchema", schema),
                       ("annotations", obj(("readOnlyHint", .bool(!writes)), ("destructiveHint", .bool(writes)),
                                           ("idempotentHint", .bool(!writes)),
                                           ("openWorldHint", .bool(name == "run_shell" || name == "web")))))
        }
    }

    static let readFileDescription = "Read one UTF-8 file range with line/hash edit anchors and a snapshot. MCP permits one file per call. Use inclusive startLine/endLine or startLine/lineCount; reversed bounds are errors. nextStartLine continues after this page; firstUnreadLine identifies the earliest unread gap. Reads always use current contents; refresh is a compatibility option. Relative paths resolve from the selected workspace."
    static let runShellDescription = "Run exactly one shell command, executable with literal args, or existing job operation. Shell defaults to clean non-interactive initialization; loadConfig/login are opt-ins. Direct execution retains sandbox checks. Only cwd persists between commands. yieldSeconds (default 120) ends the foreground wait while the process keeps running; timeoutSeconds is a hard deadline. Completed and running output is retained under jobId: use job:{action:output,jobId,...} to page it, or job:{action:wait,jobId} for event-driven completion. Capture limits and retention expiry can make output unavailable; inspect completeness fields. MCP does not export read_artifact. Job operations cannot be combined with execution options."
    static let webDescription = "Search the live web or read one source through one MCP tool. Use action=search with query or queries. Use action=read with a URL returned by a prior search in the same research task."
    static let readFileSchema: JSONValue = try! JSONValue(parsing: Data("""
    {"type":"object","properties":{"path":{"type":"string","minLength":1},"startLine":{"type":"integer","minimum":1},"endLine":{"type":"integer","minimum":1},"lineCount":{"type":"integer","minimum":1,"maximum":480},"refresh":{"type":"boolean"}},"required":["path"],"additionalProperties":false}
    """.utf8))
    static let webSchema: JSONValue = try! JSONValue(parsing: Data("""
    {"type":"object","properties":{"action":{"type":"string","enum":["search","read"]},"query":{"type":"string"},"queries":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":4},"maxResults":{"type":"integer","minimum":1,"maximum":8},"backend":{"type":"string","enum":["auto","agent-reach","searxng"]},"language":{"type":"string"},"category":{"type":"string"},"timeRange":{"type":"string","enum":["day","month","year"]},"safeSearch":{"type":"integer","minimum":0,"maximum":2},"page":{"type":"integer","minimum":1,"maximum":10},"url":{"type":"string","minLength":1},"maxChars":{"type":"integer","minimum":2000,"maximum":4000}},"required":["action"],"additionalProperties":false}
    """.utf8))

    // MARK: Results

    static func result(_ text: String, isError: Bool) -> JSONValue {
        obj(("content", .array([obj(("type", .string("text")), ("text", .string(text)))])), ("isError", .bool(isError)))
    }

    /// Drops runtime bookkeeping from a tool's JSON output (Rust `compact_mcp_tool_output`).
    static func compactOutput(_ tool: String, _ output: String) -> String {
        guard let value = try? JSONValue(parsing: Data(output.utf8)) else { return output }
        let compact = compactValue(tool, value) ?? .null
        if case .string(let text) = compact { return text }
        return String(decoding: compact.compactData(), as: UTF8.self)
    }

    static func compactValue(_ tool: String, _ value: JSONValue) -> JSONValue? {
        switch value {
        case .null: return nil
        case .array(let items): return .array(items.compactMap { compactValue(tool, $0) })
        case .object(let members):
            let synchronousShell = tool == "run_shell" && members.contains { $0.key == "exitCode" }
            var out: [JSONMember] = []
            for member in members {
                let key = member.key
                if ["_meta", "resultType", "route", "durationMilliseconds", "stdoutBytes", "stderrBytes", "duplicateReadBytesAvoided", "contentAlreadyReturned"].contains(key)
                    || (tool == "read_file" && ["snapshot", "requestedStartLine", "requestedEndLine", "refreshReplay"].contains(key))
                    || (synchronousShell && ["command", "workingDirectory", "succeeded"].contains(key))
                    || (["stdoutTruncated", "stderrTruncated"].contains(key) && member.value == .bool(false)) { continue }
                guard let inner = compactValue(tool, member.value) else { continue }
                if case .array(let a) = inner, a.isEmpty { continue }
                if case .object(let o) = inner, o.isEmpty { continue }
                if ["hint", "outputHint"].contains(key), ["run_shell", "shell_job"].contains(tool), case .string(let advice) = inner {
                    out.append(JSONMember(key, .string(asExported(advice))))
                    continue
                }
                out.append(JSONMember(key, inner))
            }
            return .object(out)
        default: return value
        }
    }

    // MARK: Paths

    static func resolveWorkspacePath(base: URL, _ value: String) throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var path: URL
        if value == "~" { path = home }
        else if value.hasPrefix("~/") { path = home.appendingPathComponent(String(value.dropFirst(2))) }
        else if (value as NSString).isAbsolutePath { path = URL(fileURLWithPath: value) }
        else { path = base.appendingPathComponent(value) }
        path = path.standardizedFileURL
        #if os(Windows)
        let resolved = path.resolvingSymlinksInPath()
        #else
        guard let real = realpath(path.path, nil) else { throw MCPError("workspace does not exist: \(path.path)") }
        defer { free(real) }
        let resolved = URL(fileURLWithPath: String(cString: real))
        #endif
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MCPError("workspace is not a directory: \(resolved.path)")
        }
        return resolved
    }
}

// MARK: JSON helpers

func obj(_ members: (String, JSONValue)...) -> JSONValue { .object(members.map { JSONMember($0.0, $0.1) }) }

extension JSONValue {
    mutating func set(_ key: String, _ value: JSONValue) {
        guard case .object(var members) = self else { return }
        if let index = members.firstIndex(where: { $0.key == key }) { members[index].value = value }
        else { members.append(JSONMember(key, value)) }
        self = .object(members)
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }

    static func from(_ json: JSON) -> JSONValue {
        (try? JSONValue(parsing: Data(json.jsonString.utf8))) ?? .null
    }
}

extension JSON {
    static func from(_ value: JSONValue) -> JSON {
        JSON(parsing: String(decoding: value.compactData(), as: UTF8.self)) ?? .null
    }
}
