import Foundation
import YeetCore
import YeetService

/// Yeet's MCP protocol, independent of HTTP: checks one JSON-RPC message against its headers and answers it. Serves the
/// stateless 2026-07-28 protocol and the `initialize`-based versions before it, chosen per request.
final class MCPService: Sendable {
    static let modernVersion = "2026-07-28"
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let toolListTTLMilliseconds: Int64 = 300_000
    static let maxNesting = 64
    static let versionKey = "io.modelcontextprotocol/protocolVersion"
    static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"

    let tools: MCPTools

    init(tools: MCPTools) { self.tools = tools }

    /// The headers the 2026-07-28 transport repeats from the body.
    struct Headers {
        var version: String?
        var method: String?
        var name: String?
    }

    struct Failure: Error {
        var code: Int64
        var message: String
        var status = 400
        var data: JSONValue?
        var id: JSONValue = .null

        var body: JSONValue {
            var error = obj(("code", .integer(code)), ("message", .string(message)))
            if let data { error.set("data", data) }
            return obj(("jsonrpc", .string("2.0")), ("id", id), ("error", error))
        }
    }

    /// One message that passed validation.
    struct Message {
        /// Nil for a notification or a client's response, which get no answer.
        var id: JSONValue?
        var method: String
        var params: JSONValue?
        var modern: Bool
    }

    // MARK: Validation

    static func parse(_ body: [UInt8]) throws(Failure) -> JSONValue {
        let value: JSONValue
        do { value = try JSONValue(parsing: Data(body)) } catch { throw Failure(code: -32700, message: "Parse error: \(error)") }
        guard nestingWithinLimit(value) else { throw Failure(code: -32600, message: "Request nesting exceeds \(maxNesting) levels") }
        return value
    }

    static func validate(_ request: JSONValue, _ headers: Headers) throws(Failure) -> Message {
        guard case .object = request, request["jsonrpc"] == .string("2.0") else { throw Failure(code: -32600, message: "Invalid Request") }
        let id = request["id"]
        switch id {
        case nil, .string?, .integer?, .unsignedInteger?: break
        default: throw Failure(code: -32600, message: "Request id must be a string or an integer")
        }
        func fail(_ code: Int64, _ message: String, data: JSONValue? = nil) -> Failure {
            Failure(code: code, message: message, data: data, id: id ?? .null)
        }
        guard let method = request["method"]?.stringValue else {
            // A client's response to a server request: this server sends none, so there is nothing to match it with.
            if request["method"] == nil, request["result"] != nil || request["error"] != nil {
                return Message(id: nil, method: "", params: nil, modern: false)
            }
            throw fail(-32600, "Invalid Request")
        }
        let params = request["params"]
        switch params {
        case nil, .object?: break
        default: throw fail(-32602, "params must be an object")
        }
        let meta = params?["_meta"]
        let bodyVersion = meta?[versionKey]?.stringValue
        let modern = method != "initialize"
            && (bodyVersion != nil || method == "server/discover" || headers.version == modernVersion)
        guard modern else {
            if method != "initialize", let version = headers.version, !legacyVersions.contains(version) { throw unsupported(version, id) }
            return Message(id: id, method: method, params: params, modern: false)
        }
        // Notifications carry no required metadata.
        if id == nil { return Message(id: nil, method: method, params: params, modern: true) }
        guard let bodyVersion else { throw fail(-32602, "params._meta is missing \(versionKey)") }
        guard let headerVersion = headers.version else { throw fail(-32020, "The MCP-Protocol-Version header is required") }
        guard headerVersion == bodyVersion else {
            throw fail(-32020, "MCP-Protocol-Version is \(headerVersion) but params._meta says \(bodyVersion)")
        }
        guard bodyVersion == modernVersion else { throw unsupported(bodyVersion, id) }
        guard case .object? = meta?[capabilitiesKey] else { throw fail(-32602, "params._meta is missing \(capabilitiesKey)") }
        guard headers.method == method else {
            throw fail(-32020, headers.method.map { "Mcp-Method is \($0) but the body calls \(method)" } ?? "The Mcp-Method header is required")
        }
        if let key = ["tools/call": "name", "prompts/get": "name", "resources/read": "uri"][method] {
            let expected = params?[key]?.stringValue
            guard let given = headers.name.flatMap(decodeHeaderValue) else { throw fail(-32020, "The Mcp-Name header is required for \(method)") }
            guard given == expected else { throw fail(-32020, "Mcp-Name is \(given) but params.\(key) is \(expected ?? "missing")") }
        }
        return Message(id: id, method: method, params: params, modern: true)
    }

    private static func unsupported(_ version: String, _ id: JSONValue?) -> Failure {
        Failure(code: -32022, message: "Unsupported protocol version: \(version)",
                data: obj(("supported", .array(([modernVersion] + legacyVersions).map(JSONValue.string))), ("requested", .string(version))),
                id: id ?? .null)
    }

    /// Names outside visible ASCII arrive as `=?base64?...?=`.
    static func decodeHeaderValue(_ value: String) -> String? {
        guard value.hasPrefix("=?base64?"), value.hasSuffix("?="), value.count >= 11 else { return value }
        return Data(base64Encoded: String(value.dropFirst(9).dropLast(2))).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Tool arguments are walked recursively later; a deeply nested body must not reach that code.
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

    // MARK: Answers

    /// Whether answering can take long enough that the connection needs keeping alive.
    func isToolCall(_ message: Message) -> Bool { message.id != nil && message.method == "tools/call" }

    func answer(_ message: Message, caller: String) async throws(Failure) -> JSONValue {
        let id = message.id ?? .null
        var result: JSONValue
        switch message.method {
        case "server/discover": result = discoverResult()
        case "initialize" where !message.modern: result = initializeResult(message.params)
        case "ping" where !message.modern: result = .object([])
        case "tools/list":
            result = obj(("tools", .array(tools.definitions)))
            if message.modern { Self.setCaching(&result) }
        case "tools/call":
            guard let name = message.params?["name"]?.stringValue else { throw Failure(code: -32602, message: "tools/call requires a tool name", id: id) }
            guard tools.names.contains(name) else { throw Failure(code: -32602, message: "Unknown tool: \(name)", id: id) }
            switch message.params?["arguments"] {
            case nil, .null?: result = await tools.call(name, [], caller: caller)
            case .object(let members)?: result = await tools.call(name, members, caller: caller)
            default: throw Failure(code: -32602, message: "arguments must be an object", id: id)
            }
        default: throw Failure(code: -32601, message: "Method not found: \(message.method)", status: 404, id: id)
        }
        if message.modern {
            result.set("resultType", .string("complete"))
            result.set("_meta", obj(("io.modelcontextprotocol/serverInfo", Self.serverInfo)))
        }
        return obj(("jsonrpc", .string("2.0")), ("id", id), ("result", result))
    }

    static let serverInfo = obj(("name", .string("yeet")), ("title", .string("Yeet")), ("version", .string(CLICommands.version)))

    private static func setCaching(_ result: inout JSONValue) {
        result.set("ttlMs", .integer(toolListTTLMilliseconds))
        result.set("cacheScope", .string("private"))
    }

    private var instructions: JSONValue {
        let place = tools.restrictWorkspace
            ? "Every tool works in \(tools.defaultWorkspace.path)."
            : "Tools work in \(tools.defaultWorkspace.path) unless a call names another project directory with `workspace`."
        return .string("Yeet reads and edits files, runs shell commands and searches the web on its owner's computer. \(place) Read a file before editing it: edits refer to the line anchors read_file returns.")
    }

    private func discoverResult() -> JSONValue {
        var result = obj(("supportedVersions", .array(([Self.modernVersion] + Self.legacyVersions).map(JSONValue.string))),
                         ("capabilities", obj(("tools", .object([])))), ("instructions", instructions))
        Self.setCaching(&result)
        return result
    }

    private func initializeResult(_ params: JSONValue?) -> JSONValue {
        let requested = params?["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.legacyVersions.contains($0) ? $0 : nil } ?? Self.legacyVersions[0]
        return obj(("protocolVersion", .string(version)), ("capabilities", obj(("tools", .object([])))),
                   ("serverInfo", Self.serverInfo), ("instructions", instructions))
    }
}
