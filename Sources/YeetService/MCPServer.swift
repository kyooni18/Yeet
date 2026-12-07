import Foundation
import GenericAI
import YeetCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Yeet's own MCP server (Rust `src/mcp_server.rs`): a minimal native tool surface — read_file, apply_file_edits,
/// run_shell (with job operations folded in) and web — exported over JSON-RPC, on stdio or HTTP. Every native tool takes
/// an optional `workspace`, so one server can work in several projects. Tools from MCP servers attached to the HTTP daemon
/// are proxied under namespaced names.
public final class YeetMCPServer: @unchecked Sendable {
    static let modernProtocolVersion = "2026-07-28"
    static let legacyProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let toolListTTLMilliseconds: Int64 = 1_000
    static let maxNesting = 64

    static func protocolSupported(_ version: String) -> Bool {
        version == modernProtocolVersion || legacyProtocolVersions.contains(version)
    }

    let defaultWorkspace: URL
    let restrictWorkspace: Bool
    let configDirectory: URL
    /// Attached external servers (the daemon's registry); nil on stdio.
    let attachments: MCPAttachmentRegistry?
    private var runtimes: [String: [String: Tool]] = [:]
    private let lock = NSLock()
    private let external = MCPConnections()
    private var attachedGeneration: UInt64?
    private var attachedTools: [String: (server: String, tool: String)] = [:]
    private var attachedDefinitions: [JSONValue] = []
    private var attachedToolObjects: [String: Tool] = [:]

    public init(defaultWorkspace: URL, restrictWorkspace: Bool, configDirectory: URL, attachments: MCPAttachmentRegistry? = nil) {
        self.defaultWorkspace = defaultWorkspace
        self.restrictWorkspace = restrictWorkspace
        self.configDirectory = configDirectory
        self.attachments = attachments
    }

    // MARK: JSON-RPC

    /// One line of input (stdio) or one HTTP body. Nil when nothing should be written back (a notification).
    public func handleText(_ text: String) async -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let request: JSONValue
        do { request = try JSONValue(parsing: Data(trimmed.utf8)) }
        catch { return Self.rpcError(.null, -32700, "Parse error: \(error)") }
        if !Self.nestingWithinLimit(request) {
            return Self.rpcError(request["id"] ?? .null, -32600, "MCP request nesting exceeds \(Self.maxNesting) levels")
        }
        return await handlePayload(request)
    }

    public func handlePayload(_ request: JSONValue) async -> JSONValue? {
        if case .array(let items) = request {
            var responses: [JSONValue] = []
            for item in items { if let response = await handle(item) { responses.append(response) } }
            return responses.isEmpty ? nil : .array(responses)
        }
        return await handle(request)
    }

    func handle(_ request: JSONValue) async -> JSONValue? {
        guard case .object = request, request["jsonrpc"] == .string("2.0") else {
            return Self.rpcError(.null, -32600, "Invalid Request")
        }
        let id = request["id"]
        guard case .string(let method)? = request["method"] else {
            return id.map { Self.rpcError($0, -32600, "Invalid Request") }
        }
        guard let id else { return nil }
        let params = request["params"]
        let requested = Self.requestProtocol(params)
        if method != "initialize", method != "server/discover", let requested, !Self.protocolSupported(requested) {
            return Self.unsupportedProtocolError(id, requested)
        }
        let modern = method == "server/discover" || requested == Self.modernProtocolVersion
        let result: Result<JSONValue, Error>
        switch method {
        case "server/discover": result = .success(Self.discoverResult())
        case "initialize": result = .success(Self.initializeResult(params))
        case "ping" where !modern: result = .success(.object([]))
        case "tools/list": result = await Result(catching: { try await self.toolsListResult(modern: modern) })
        case "tools/call": result = await Result(catching: { try await self.callTool(params, modern: modern) })
        default: return Self.rpcError(id, -32601, "Method not found: \(method)")
        }
        switch result {
        case .success(let value): return obj(("jsonrpc", .string("2.0")), ("id", id), ("result", value))
        case .failure(let error): return Self.rpcError(id, -32602, "\(error)")
        }
    }

    // MARK: Tools

    func toolsListResult(modern: Bool) async throws -> JSONValue {
        await syncAttachedTools()
        var result = obj(("tools", .array(Self.toolDefinitions() + attachedDefinitions)), ("_meta", Self.serverMeta()))
        if modern {
            Self.modernize(&result)
            result.set("ttlMs", .integer(Self.toolListTTLMilliseconds))
            result.set("cacheScope", .string("session"))
        }
        return result
    }

    func callTool(_ params: JSONValue?, modern: Bool) async throws -> JSONValue {
        guard let params, case .object = params else { throw MCPError("tools/call params must be an object") }
        guard case .string(let name)? = params["name"] else { throw MCPError("tools/call requires a tool name") }
        var arguments: [JSONMember]
        switch params["arguments"] {
        case nil, .null?: arguments = []
        case .object(let members)?: arguments = members
        default: return Self.toolError("tool arguments must be an object", modern: modern)
        }
        guard Self.directToolNames.contains(name) else {
            await syncAttachedTools()
            guard let target = attachedTools[name] else {
                return Self.toolError("unknown Yeet or attached MCP tool: \(name)", modern: modern)
            }
            do {
                guard let tool = attachedToolObjects[name] else { throw MCPError("not connected") }
                let output = await tool(ToolCall(id: UUID().uuidString, name: tool.name, arguments: JSON.from(.object(arguments))))
                if output.isError { throw MCPError(output.text.hasPrefix("Error: ") ? String(output.text.dropFirst(7)) : output.text) }
                var result = obj(("content", .array([obj(("type", .string("text")), ("text", .string(output.text)))])),
                                 ("isError", .bool(output.isError)))
                if modern { Self.modernize(&result) }
                return result
            } catch {
                return Self.toolError("attached MCP tool \(target.server)/\(target.tool) failed: \(error)", modern: modern)
            }
        }
        let workspace: URL
        do { workspace = try workspaceFromArguments(&arguments) }
        catch { return Self.toolError("\(error)", modern: modern) }
        func has(_ key: String) -> Bool { arguments.contains { $0.key == key } }
        func take(_ key: String) -> JSONValue? {
            guard let index = arguments.firstIndex(where: { $0.key == key }) else { return nil }
            return arguments.remove(at: index).value
        }
        if name == "read_file", has("requests") {
            return Self.toolError("read_file accepts exactly one file per MCP call; use path with an optional line range", modern: modern)
        }
        var executionName = name
        if name == "run_shell" {
            let variants = ["command", "executable", "job"].filter(has).count
            if variants != 1 { return Self.toolError("run_shell requires exactly one of command, executable, or job", modern: modern) }
            if let job = take("job") {
                guard case .object(let members) = job else { return Self.toolError("run_shell job must be an object", modern: modern) }
                if !arguments.isEmpty { return Self.toolError("run_shell job cannot be combined with execution options", modern: modern) }
                arguments = members
                executionName = "shell_job"
            }
        } else if name == "web" {
            switch take("action") {
            case .string("search")?: executionName = "web_search"
            case .string("read")?: executionName = "web_read"
            default: return Self.toolError("web action must be search or read", modern: modern)
            }
        }
        let tools = runtime(workspace)
        guard let tool = tools[executionName] else {
            return Self.toolError("\(executionName) is not available in this workspace", modern: modern)
        }
        let output = await tool(ToolCall(id: UUID().uuidString, name: executionName, arguments: JSON.from(.object(arguments))))
        var text = output.text
        if output.isError {
            if text.hasPrefix("Error: ") { text.removeFirst(7) }
            if text.contains("User denied") || text.contains("denied") && text.contains("approval") {
                text = "Yeet direct MCP tools cannot open an interactive approval prompt. Allow this operation through the workspace sandbox policy (autoApprove or unlimited) and retry. Original error: \(text)"
            }
            return Self.toolError(text, modern: modern)
        }
        var result = obj(("content", .array([obj(("type", .string("text")), ("text", .string(Self.compactOutput(executionName, text))))])),
                         ("isError", .bool(false)))
        if modern { Self.modernize(&result) }
        return result
    }

    /// The tools for one workspace, built once. The permission broker is never answerable, so a request that needs an
    /// interactive approval is refused (Rust's direct MCP has no approval prompt either).
    private func runtime(_ workspace: URL) -> [String: Tool] {
        lock.lock(); defer { lock.unlock() }
        if let existing = runtimes[workspace.path] { return existing }
        var ws = Workspace(root: workspace)
        ws.permissions = PermissionBroker()
        var tools = BuiltinTools.all(ws, jobs: ShellJobs(workspace: ws))
        let settings = try? ProjectSettingsStore(workspaceRoot: workspace).load()
        let searxng = settings?.web.searxngURL.flatMap { URL(string: $0) }.map { SearXNGSearch(baseURL: $0) }
        let backend: any WebSearchBackend
        if let searxng {
            backend = settings?.web.backend == .searxng ? searxng : ChainedSearch([ExaSearch(), searxng])
        } else {
            backend = ExaSearch()
        }
        tools += WebTools(backend: backend).tools
        let map = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        runtimes[workspace.path] = map
        return map
    }

    func workspaceFromArguments(_ arguments: inout [JSONMember]) throws -> URL {
        let value = arguments.firstIndex { $0.key == "workspace" }.map { arguments.remove(at: $0).value }
        let workspace: URL
        switch value {
        case nil, .null?: workspace = defaultWorkspace
        case .string(let text)? where !text.trimmingCharacters(in: .whitespaces).isEmpty:
            workspace = try Self.resolveWorkspacePath(base: defaultWorkspace, text.trimmingCharacters(in: .whitespaces))
        default: throw MCPError("workspace must be a non-empty path string")
        }
        if restrictWorkspace, workspace.path != defaultWorkspace.path, !workspace.path.hasPrefix(defaultWorkspace.path + "/") {
            throw MCPError("MCP workspace access is restricted to \(defaultWorkspace.path) and its descendants; requested \(workspace.path)")
        }
        return workspace
    }

    /// Connects the attached servers again when the registry changed since the last sync.
    func syncAttachedTools() async {
        guard let attachments else { return }
        let snapshot = attachments.snapshot()
        if attachedGeneration == snapshot.generation { return }
        let tools = await external.connect(snapshot.servers)
        let servers = await external.toolServers
        var definitions: [JSONValue] = []
        var targets: [String: (server: String, tool: String)] = [:]
        var objects: [String: Tool] = [:]
        for tool in tools {
            guard let target = servers[tool.name] else { continue }
            let proxy = Self.attachedProxyToolName(server: target.server, tool: target.tool)
            targets[proxy] = target
            objects[proxy] = tool
            let original = tool.description.hasPrefix("[MCP \(target.server)] ") ? String(tool.description.dropFirst("[MCP \(target.server)] ".count)) : tool.description
            let description = original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Tool \(target.tool) from attached MCP server \(target.server)."
                : "[Attached MCP: \(target.server)] \(original)"
            definitions.append(obj(("name", .string(proxy)), ("description", .string(description)),
                                   ("inputSchema", JSONValue.from(tool.parameters)), ("annotations", .object([]))))
        }
        for status in await external.statuses where !status.connected {
            FileHandle.standardError.write(Data("yeet mcpserver: attached MCP \(status.name) is unavailable: \(status.error ?? "unknown error")\n".utf8))
        }
        definitions.sort { ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "") }
        attachedTools = targets
        attachedToolObjects = objects
        attachedDefinitions = definitions
        attachedGeneration = await external.statuses.allSatisfy(\.connected) ? snapshot.generation : nil
    }

    // MARK: Static surface

    static let directToolNames: Set<String> = ["read_file", "apply_file_edits", "run_shell", "web"]

    /// The exported native tool definitions, in Rust's order (computer_use is not ported).
    static func toolDefinitions() -> [JSONValue] {
        let ws = Workspace(root: FileManager.default.temporaryDirectory)
        let jobs = ShellJobs(workspace: ws)
        let base = Dictionary((BuiltinTools.all(ws, jobs: jobs) + [BuiltinTools.runShell(ws, jobs), BuiltinTools.shellJob(jobs)]).map { ($0.name, $0) },
                              uniquingKeysWith: { a, _ in a })
        var definitions: [(String, String, JSONValue)] = []
        definitions.append(("read_file", readFileDescription, readFileSchema))
        if let edit = base["apply_file_edits"] { definitions.append(("apply_file_edits", edit.description, JSONValue.from(edit.parameters))) }
        var shell = base["run_shell"].map { JSONValue.from($0.parameters) } ?? .object([])
        if let job = base["shell_job"] {
            var properties = shell["properties"] ?? .object([])
            properties.set("job", JSONValue.from(job.parameters))
            shell.set("properties", properties)
        }
        definitions.append(("run_shell", runShellDescription, shell))
        definitions.append(("web", webDescription, webSchema))
        return definitions.map { name, description, schema in
            var schema = schema
            var properties = schema["properties"] ?? .object([])
            properties.set("workspace", obj(("type", .string("string")), ("minLength", .integer(1)),
                                            ("description", .string("Workspace directory for this call. Relative paths are resolved from the server default workspace. Omit to use the server default."))))
            schema.set("properties", properties)
            let readOnly = name == "read_file" || name == "web"
            return obj(("name", .string(name)),
                       ("description", .string("\(description) Workspace can be selected per call with the workspace argument.")),
                       ("inputSchema", schema),
                       ("annotations", obj(("readOnlyHint", .bool(readOnly)),
                                           ("destructiveHint", .bool(name == "apply_file_edits" || name == "run_shell")),
                                           ("idempotentHint", .bool(readOnly)),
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

    static func serverMeta() -> JSONValue {
        let fingerprint = SHA256.hash(data: JSONValue.array(toolDefinitions()).compactData()).map { String(format: "%02x", $0) }.joined()
        return obj(("io.modelcontextprotocol/serverInfo", obj(("name", .string("yeet")), ("version", .string(CLICommands.version)))),
                   ("com.yeet/harness", obj(("buildRevision", .string("swift")), ("schemaFingerprint", .string("sha256:\(fingerprint)")))))
    }

    static func discoverResult() -> JSONValue {
        obj(("resultType", .string("complete")),
            ("supportedVersions", .array([.string(modernProtocolVersion)])),
            ("capabilities", obj(("tools", obj(("listChanged", .bool(true)))))),
            ("_meta", serverMeta()),
            ("instructions", .string("Yeet exposes its native work surface plus tools from MCP servers attached to the live daemon. Attached MCP tools are namespaced and proxied through the same Yeet MCP endpoint, so they do not need their own public tunnel. Every native Yeet tool accepts workspace to select the project directory for that call; attached tools retain their original schema.")),
            ("ttlMs", .integer(toolListTTLMilliseconds)),
            ("cacheScope", .string("session")))
    }

    static func initializeResult(_ params: JSONValue?) -> JSONValue {
        var version = legacyProtocolVersions[0]
        if case .string(let requested)? = params?["protocolVersion"], protocolSupported(requested) { version = requested }
        return obj(("protocolVersion", .string(version)),
                   ("capabilities", obj(("tools", obj(("listChanged", .bool(true)))))),
                   ("serverInfo", obj(("name", .string("yeet")), ("version", .string(CLICommands.version)))),
                   ("_meta", serverMeta()),
                   ("instructions", .string("Yeet exposes four native tools and may additionally expose tools from MCP servers attached to the running daemon. Attached servers are proxied through this same MCP endpoint and can be added or removed without restarting Yeet.")))
    }

    static func requestProtocol(_ params: JSONValue?) -> String? {
        if case .string(let version)? = params?["_meta"]?["io.modelcontextprotocol/protocolVersion"] { return version }
        return nil
    }

    static func modernize(_ result: inout JSONValue) {
        guard case .object = result else { return }
        if result["resultType"] == nil { result.set("resultType", .string("complete")) }
        var meta = result["_meta"] ?? .object([])
        if case .object(let members) = serverMeta() { for member in members { meta.set(member.key, member.value) } }
        result.set("_meta", meta)
    }

    static func toolError(_ message: String, modern: Bool) -> JSONValue {
        var result = obj(("content", .array([obj(("type", .string("text")), ("text", .string(message)))])), ("isError", .bool(true)))
        if modern { modernize(&result) }
        return result
    }

    static func rpcError(_ id: JSONValue, _ code: Int64, _ message: String) -> JSONValue {
        obj(("jsonrpc", .string("2.0")), ("id", id), ("error", obj(("code", .integer(code)), ("message", .string(message)))))
    }

    static func unsupportedProtocolError(_ id: JSONValue, _ requested: String) -> JSONValue {
        let supported = ([modernProtocolVersion] + legacyProtocolVersions).map(JSONValue.string)
        return obj(("jsonrpc", .string("2.0")), ("id", id),
                   ("error", obj(("code", .integer(-32022)), ("message", .string("Unsupported protocol version: \(requested)")),
                                 ("data", obj(("supported", .array(supported)), ("requested", .string(requested)))))))
    }

    static func nestingWithinLimit(_ value: JSONValue) -> Bool {
        var pending: [(JSONValue, Int)] = [(value, 0)]
        while let (value, depth) = pending.popLast() {
            switch value {
            case .array(let items):
                if depth >= maxNesting, !items.isEmpty { return false }
                pending += items.map { ($0, depth + 1) }
            case .object(let members):
                if depth >= maxNesting, !members.isEmpty { return false }
                pending += members.map { ($0.value, depth + 1) }
            default: break
            }
        }
        return true
    }

    static func attachedProxyToolName(server: String, tool: String) -> String {
        func part(_ value: String, _ limit: Int) -> String {
            var output = String(value.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? Character($0.lowercased()) : "_" })
            while output.contains("__") { output = output.replacingOccurrences(of: "__", with: "_") }
            output = String(output.trimmingCharacters(in: CharacterSet(charactersIn: "_")).prefix(limit))
            return output.isEmpty ? "tool" : output
        }
        let digest = SHA256.hash(data: Data("\(server)/\(tool)".utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "mcp_\(part(server, 16))_\(part(tool, 28))_\(digest)"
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
                out.append(JSONMember(key, inner))
            }
            return .object(out)
        default: return value
        }
    }

    // MARK: Workspace options

    static func resolveWorkspacePath(base: URL, _ value: String) throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var path: URL
        if value == "~" { path = home }
        else if value.hasPrefix("~/") { path = home.appendingPathComponent(String(value.dropFirst(2))) }
        else if value.hasPrefix("/") { path = URL(fileURLWithPath: value) }
        else { path = base.appendingPathComponent(value) }
        path = path.standardizedFileURL
        guard let real = realpath(path.path, nil) else {
            throw MCPError("resolve MCP workspace \(path.path): No such file or directory (os error 2)")
        }
        defer { free(real) }
        let resolved = URL(fileURLWithPath: String(cString: real))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MCPError("MCP workspace is not a directory: \(resolved.path)")
        }
        return resolved
    }

    static func parseWorkspaceOptions(_ args: [String], base: URL) throws -> (URL?, Bool) {
        var workspace: URL?
        var restrict = false
        var index = 0
        while index < args.count {
            let value = args[index]
            switch value {
            case "--workspace":
                index += 1
                guard index < args.count else { throw MCPError("--workspace requires a path") }
                if workspace != nil { throw MCPError("workspace was specified more than once") }
                workspace = try resolveWorkspacePath(base: base, args[index])
            case "--restrict-workspace":
                if restrict { throw MCPError("--restrict-workspace was specified more than once") }
                restrict = true
            default:
                if !value.hasPrefix("-"), workspace == nil { workspace = try resolveWorkspacePath(base: base, value) }
                else { throw MCPError("unknown MCP server option: \(value)") }
            }
            index += 1
        }
        return (workspace, restrict)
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

extension Result where Failure == Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
