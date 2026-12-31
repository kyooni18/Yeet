import Foundation
import YeetCore

/// One titled section of a tool call's details, as the Rust view builds them. A monospaced section is literal text, and the
/// others are read as Markdown.
public struct ToolDetail: Equatable, Sendable {
    public let title: String
    public let content: String
    public let monospaced: Bool
    public let isError: Bool

    public init(title: String, content: String, monospaced: Bool = false, isError: Bool = false) {
        self.title = title
        self.content = content
        self.monospaced = monospaced
        self.isError = isError
    }
}

/// How much of a read file's source was recorded, as the Rust `SourceAvailability` names it.
public enum SourceAvailability: Equatable, Sendable {
    case lines
    case preview
    case pending
    case failed
}

/// One numbered line of a read file's source.
public struct SourceLine: Equatable, Sendable {
    public let number: Int
    public let text: String
}

/// One file of a read, with the lines it recorded and the range they cover.
public struct SourceFile: Equatable, Sendable {
    public let path: String
    public let startLine: Int?
    public let endLine: Int?
    public let totalLines: Int?
    public let nextStartLine: Int?
    public let availability: SourceAvailability
    public let lines: [SourceLine]
    public let artifactId: String?
    public let error: String?
}

/// A rich body of a tool row, as the Rust `RichDetail` has it: a read's source, or a note such as the tool's error.
public enum RichDetail: Equatable, Sendable {
    case source([SourceFile])
    case notice(String, isError: Bool)
    /// An edit's diff or a search's matches.
    case lines([BodyLine])
    /// A command and what it printed. The command is drawn only when the row's title could not hold it.
    case command(String, [BodyLine])
}

/// One conversation entry as the session view reads it: who spoke or what ran, and the text to show. Reasoning and activity
/// entries are left out of the view.
public struct TranscriptEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case user
        case assistant
        case system
        /// A tool, skill, or MCP call, shown as one line with its label.
        case tool
    }

    public let kind: Kind
    public let text: String
    /// A tool call's status as the Rust view words it, such as "Completed" or "Failed". Nil for other entries.
    public let status: String?
    /// The Nerd Font glyph of a tool call's kind, as the Rust view draws it. Nil for other entries.
    public let icon: String?
    /// A tool call's row key, `tool:<id>`, which the Rust view keys its expansion by. Nil for other entries.
    public let id: String?
    /// The rich body of a tool call's expanded row, such as a read's source. Empty for other entries and tools.
    public let rich: [RichDetail]
    /// The sections a tool call shows when its row is expanded, in order. A rich body shows these behind its raw disclosure
    /// row. Empty for other entries.
    public let details: [ToolDetail]
    /// A tool call's duration as the Rust view words it, such as "120 ms" or "1.2 s". Nil when the call has none.
    public let duration: String?
    /// The model's id of a tool call, which a run's progress reports name. It is not the row key.
    public let callID: String?
    /// Whether the call is `ask_user`, which waits on the owner's answer while its status reads running.
    public let isQuestion: Bool
    /// The last lines of a shell call that failed or timed out, shown under its collapsed row. Empty for every other entry.
    public let outputTail: [String]

    /// Whether a tool row has details behind its chevron: detail sections, a rich body, or a duration, as the Rust view decides.
    public var expandable: Bool { !details.isEmpty || duration != nil || !rich.isEmpty }

    public init(_ kind: Kind, _ text: String, status: String? = nil, icon: String? = nil, id: String? = nil,
                rich: [RichDetail] = [], details: [ToolDetail] = [], duration: String? = nil, callID: String? = nil,
                isQuestion: Bool = false, outputTail: [String] = []) {
        self.kind = kind
        self.text = text
        self.status = status
        self.icon = icon
        self.id = id
        self.rich = rich
        self.details = details
        self.duration = duration
        self.callID = callID
        self.isQuestion = isQuestion
        self.outputTail = outputTail
    }

    /// The same entry with another status, such as a question's wait for the owner's answer.
    func withStatus(_ status: String) -> TranscriptEntry {
        TranscriptEntry(kind, text, status: status, icon: icon, id: id, rich: rich, details: details, duration: duration,
                        callID: callID, isQuestion: isQuestion, outputTail: outputTail)
    }

    /// The glyph for a tool name, as the Rust `icon_for_tool` picks it: a terminal for shell tools, a file for reads, and so
    /// on. A name outside those kinds, including an MCP or skill call, has the default gear.
    static func toolIcon(name: String?) -> String {
        let bare = (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
        switch bare {
        case "run_shell", "shell_job", "request_shell_permission", "Bash": return "\u{f120}"
        case "apply_file_edits", "Edit", "Write", "NotebookEdit": return "\u{f040}"
        case "read_file", "read_files", "view_image", "read_artifact", "outline", "read_document", "artifact_info", "Read": return "\u{f15c}"
        case "search_workspace", "find_symbol", "search_artifact", "Grep", "Glob": return "\u{f002}"
        case "list_files": return "\u{f07b}"
        case "web_search", "web_read", "WebSearch", "WebFetch": return "\u{f0ac}"
        case "computer_use", "computer_use_reset", "desktop_control": return "\u{f108}"
        default: return "\u{f013}"
        }
    }

    /// The row title the Rust view gives a tool call: the noun of its kind, such as "Read file" or "Command". A tool outside
    /// the built-in table, and not an MCP, skill, or worker call, keeps the provider's label, or its name read as words.
    static func toolTitle(name: String?, label: String?) -> String {
        let bare = (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
        switch bare {
        case "read_file", "read_files", "Read": return "Read file"
        case "Edit", "NotebookEdit": return "Edit file"
        case "Write": return "Write file"
        case "Glob": return "File search"
        case "Bash": return "Command"
        case "WebSearch": return "Web search"
        case "WebFetch": return "Web page"
        case "AskUserQuestion": return "Question"
        case "Agent", "Task": return "Agent"
        case "search_workspace", "Grep": return "Code search"
        case "apply_file_edits": return "Edit files"
        case "run_shell", "shell_job": return "Command"
        case "read_artifact": return "Read output"
        case "web_search": return "Web search"
        case "web_read": return "Web page"
        case "ask_user": return "Question"
        case "search_tools": return "Tool search"
        case "find_capabilities": return "Capability search"
        case "activate_capability": return "Capability"
        case "outline": return "Outline"
        case "find_symbol": return "Symbol search"
        case "read_document": return "Read document"
        case "analyze_data": return "Data analysis"
        case "artifact_info": return "Output info"
        case "search_artifact": return "Output search"
        case "request_shell_permission": return "Shell permission"
        case "memory_save", "memory_search", "memory_get", "memory_forget": return "Memory"
        case "computer_use", "computer_use_reset", "desktop_control": return "Screen control"
        case "context_status", "new_context": return "Context"
        case "context_history": return "Context history"
        case "list_files": return "File list"
        default:
            if bare.hasPrefix("mcp_") { return "MCP" }
            if bare.hasPrefix("skill_") { return "Skill" }
            if bare.hasPrefix("worker_") { return "Worker" }
            if let label = label?.trimmingCharacters(in: .whitespaces), !label.isEmpty { return label }
            return bare.isEmpty ? "Tool call" : bare.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// The label the Rust view shows for a stored tool call status. A status it does not know has no label.
    static func toolStatus(_ raw: String?) -> String? {
        switch raw {
        case "preparing": return "Preparing"
        case "awaiting_permission": return "Awaiting approval"
        case "running": return "running"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        case "interrupted": return "Interrupted"
        case "timed_out": return "Timed out"
        default: return nil
        }
    }

    /// The status a shell call's row shows. A command that ran is a completed tool call whatever it returned, so its result
    /// says how it ended: a failure with its exit code or signal, a timeout, a cancellation, or a job still running. An
    /// exit code of 1 that only answers a question (`grep`, `diff`, `test`) reads as that answer and is not a failure.
    static func toolOutcome(name: String?, status: String?, arguments: JSONValue?, result: String?, error: String?) -> String? {
        let bare = bareToolName(name)
        guard bare == "run_shell" || bare == "shell_job" else { return status }
        if status == "Failed" {
            // The shell approval gate saves this diagnostic before starting a process, including in existing sessions.
            if bare == "run_shell", let error,
               error.hasPrefix("Error: Command requires approval ("), error.hasSuffix(") and was not run.") {
                return unapprovedCommandStatus
            }
            return error?.prefix(40).contains("Shell command timed out") == true ? "Timed out" : status
        }
        guard status == "Completed", let output = toolArguments(result) else { return status }
        if flag(output["timedOut"]) { return "Timed out" }
        if string(output["status"]) == "cancelled" { return "Cancelled" }
        guard case .integer(let code)? = output["exitCode"] else {
            return string(output["state"]) == "running" ? "In background" : status
        }
        if code == 0 { return status }
        let silent = trimmed(output["stderr"]) == nil
        if code == 1, silent, let command = string(output["command"]) ?? argument(arguments, ["command"]),
           let answer = conventionalAnswer(command, printed: trimmed(output["stdout"]) != nil) {
            return answer
        }
        // The shell reports a command ended by a signal as 128 plus the signal's number.
        let signals: [Int64: String] = [129: "SIGHUP", 130: "SIGINT", 131: "SIGQUIT", 132: "SIGILL", 134: "SIGABRT",
                                        136: "SIGFPE", 137: "SIGKILL", 139: "SIGSEGV", 141: "SIGPIPE", 143: "SIGTERM"]
        return "Failed (\(signals[Int64(code)] ?? "exit \(code)"))"
    }

    static let unapprovedCommandStatus = "Not approved (not run)"

    /// What exit code 1 means for a single command or pipeline whose last program answers with it, or nil for any other.
    /// A list such as `a && b` could have failed anywhere, so it has no conventional answer.
    private static func conventionalAnswer(_ command: String, printed: Bool) -> String? {
        var quote: Character?, escaped = false, last = "", previous: Character = " "
        for character in command.trimmingCharacters(in: .whitespacesAndNewlines) {
            defer { previous = character }
            if escaped { escaped = false }
            else if character == "\\", quote != "'" { escaped = true }
            else if let open = quote { if character == open { quote = nil } }
            else if character == "'" || character == "\"" { quote = character }
            else if character == ";" || character == "\n" { return nil }
            else if character == "&", previous == "&" { return nil }
            else if character == "|" {
                if previous == "|" { return nil }
                last = ""
                continue
            }
            last.append(character)
        }
        let words = last.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let program = words.first?.split(separator: "/").last else { return nil }
        switch program {
        case "grep", "egrep", "fgrep", "rg": return printed ? nil : "No matches"
        case "git": return words.dropFirst().first == "grep" && !printed ? "No matches" : nil
        case "diff", "cmp": return "Differs"
        case "test", "[": return "False"
        default: return nil
        }
    }

    /// The arguments of a stored tool call, read from their JSON text. Arguments that are not an object have none.
    static func toolArguments(_ raw: String?) -> JSONValue? {
        guard let raw, let value = try? JSONValue(parsing: Data(raw.utf8)) else { return nil }
        guard case .object = value else { return nil }
        return value
    }

    /// The argument a tool row shows after its title, as the Rust view picks it for each tool: a shell command, the file a
    /// read names, a search query, or the URL a web read fetches. Nil when the call has none, or it is blank.
    static func toolSummary(name: String?, arguments: JSONValue?, result: String?, detail: String?) -> String? {
        guard let summary = rawToolSummary(name: name, arguments: arguments, result: result, detail: detail),
              !summary.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return summary
    }

    private static func rawToolSummary(name: String?, arguments: JSONValue?, result: String?, detail: String?) -> String? {
        func field(_ keys: [String]) -> String? { argument(arguments, keys) }
        let nonEmptyDetail = detail.flatMap { $0.isEmpty ? nil : $0 }
        let fallback: () -> String? = { field(["purpose"]) ?? nonEmptyDetail }
        let bare = (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
        switch bare {
        case "run_shell":
            return field(["command", "executable"]) ?? nonEmptyDetail
        case "apply_file_edits":
            let files = editedFiles(arguments: arguments, result: result)
            guard let first = files.first else { return fallback() }
            let text = [compactPath(first.path), delta(first)].compactMap { $0 }.joined(separator: " ")
            return files.count > 1 ? "\(text) · \(extraFiles(files.count - 1))" : text
        case "Bash":
            return field(["command"]) ?? nonEmptyDetail
        case "Read", "Edit", "Write", "NotebookEdit":
            return field(["file_path", "notebook_path"]).map(compactPath) ?? fallback()
        case "Grep", "Glob":
            return field(["pattern"]) ?? fallback()
        case "read_file", "read_files", "read_artifact", "read_document":
            let paths = readPaths(arguments)
            guard let first = paths.first else { return fallback() }
            return paths.count > 1 ? "\(compactPath(first)) · \(extraFiles(paths.count - 1))" : compactPath(first)
        case "web_search", "search_workspace", "search_artifact", "search_tools":
            return field(["query", "q", "search", "text", "pattern"]) ?? fallback()
        case "web_read":
            return field(["url", "href", "ref_id", "refId"]) ?? fallback()
        default:
            return fallback() ?? field(["query", "path", "url", "service", "name", "id", "action"])
        }
    }

    /// The files a read names: its `path`, then the `path` of each request in `requests`, without repeats.
    private static func readPaths(_ arguments: JSONValue?) -> [String] {
        var paths: [String] = []
        if let path = string(arguments?["path"]), !path.isEmpty {
            paths.append(path)
        }
        if case .array(let requests)? = arguments?["requests"] {
            for request in requests {
                if let path = string(request["path"]), !path.isEmpty, !paths.contains(path) {
                    paths.append(path)
                }
            }
        }
        return paths
    }

    /// A file an edit changed: its path, and the lines it added and removed when its result gives a diff.
    private struct EditedFile {
        var path: String
        var added: Int?
        var removed: Int?
    }

    /// The files an edit changed, as the Rust view reads them: the files its result lists, with the lines each added and
    /// removed, then the files its `changes` argument names that the result does not list.
    private static func editedFiles(arguments: JSONValue?, result: String?) -> [EditedFile] {
        var argumentFiles: [EditedFile] = []
        // A patch names its files in its headers, which a failed edit has no other record of.
        for line in (string(arguments?["patch"]) ?? "").split(whereSeparator: \.isNewline) {
            for header in ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "] where line.hasPrefix(header) {
                let path = line.dropFirst(header.count).trimmingCharacters(in: .whitespaces)
                if path.isEmpty { continue }
                if header == "*** Move to: ", !argumentFiles.isEmpty { argumentFiles[argumentFiles.count - 1].path = path }
                else { argumentFiles.append(EditedFile(path: path, added: nil, removed: nil)) }
            }
        }
        if case .array(let changes)? = arguments?["changes"] {
            for change in changes {
                guard let source = string(change["path"]), !source.isEmpty else { continue }
                let path = trimmed(change["fileOp"]?["destination"]) ?? source
                argumentFiles.append(EditedFile(path: path, added: nil, removed: nil))
            }
        }
        var files: [EditedFile] = []
        if case .array(let entries)? = toolArguments(result)?["files"] {
            for entry in entries {
                guard let path = trimmed(entry["destination"]) ?? trimmed(entry["path"]) else { continue }
                var file = EditedFile(path: path, added: nil, removed: nil)
                if case .integer(let added)? = entry["added"], case .integer(let removed)? = entry["removed"] {
                    file.added = Int(added)
                    file.removed = Int(removed)
                } else if case .array(let hunks)? = entry["diff"]?["hunks"] {
                    var added = 0
                    var removed = 0
                    for hunk in hunks {
                        guard case .array(let lines)? = hunk["lines"] else { continue }
                        for case .string(let line) in lines {
                            if line.hasPrefix("+") { added += 1 }
                            if line.hasPrefix("-") { removed += 1 }
                        }
                    }
                    file.added = added
                    file.removed = removed
                }
                files.append(file)
            }
        }
        if files.isEmpty { return argumentFiles }
        for file in argumentFiles where !files.contains(where: { $0.path == file.path }) {
            files.append(file)
        }
        return files
    }

    /// The line counts of an edit as the Rust view words them: "+3", "−1", or "+3 −1". Nil when nothing changed or the
    /// counts are unknown.
    private static func delta(_ file: EditedFile) -> String? {
        guard let added = file.added, let removed = file.removed else { return nil }
        switch (added, removed) {
        case (0, 0): return nil
        case (_, 0): return "+\(added)"
        case (0, _): return "−\(removed)"
        default: return "+\(added) −\(removed)"
        }
    }

    /// The trimmed text of a value, or nil when it is not text or is empty.
    static func trimmed(_ value: JSONValue?) -> String? {
        guard let text = string(value)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// The first of `keys` that holds text in the arguments, trimmed and not empty.
    static func argument(_ arguments: JSONValue?, _ keys: [String]) -> String? {
        for key in keys {
            if let text = string(arguments?[key])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    static func bareToolName(_ name: String?) -> String {
        (name ?? "").trimmingCharacters(in: .whitespaces).split(separator: ".").last.map(String.init) ?? ""
    }

    /// The rich body and the detail sections of a tool call. A read shows its source, an edit its diff, a search its matches
    /// and a command its output, each with the input and output behind the raw disclosure. Any other tool has no rich body
    /// and lists its sections.
    static func toolBody(name: String?, rawArguments: String?, arguments: JSONValue?, result: String?, rawResult: String?,
                         error: String?, duration: String? = nil) -> (rich: [RichDetail], details: [ToolDetail]) {
        let bare = bareToolName(name)
        var rich: [RichDetail] = []
        switch bare {
        case "read_file", "read_files":
            rich = readSource(arguments: arguments, result: result, rawResult: rawResult)
            if !rich.isEmpty, let message = trimmedText(error) {
                rich.append(.notice(message, isError: true))
            }
        case "apply_file_edits":
            let lines = editBody(arguments: arguments, result: result, rawResult: rawResult, error: error)
            if !lines.isEmpty { rich = [.lines(lines)] }
        case "search_workspace":
            if let lines = searchBody(result: result, error: error) { rich = [.lines(lines)] }
        case "run_shell", "shell_job":
            if let body = commandBody(arguments: arguments, result: result, error: error, duration: duration) {
                rich = [.command(body.command, body.lines)]
            }
        default:
            break
        }
        let isRead = bare == "read_file" || bare == "read_files"
        if rich.isEmpty, !isRead {
            return ([], toolDetails(rawArguments: rawArguments, result: result, rawResult: rawResult, error: error))
        }
        return (rich, rawSections(rawArguments: rawArguments, arguments: arguments, result: result, rawResult: rawResult))
    }

    /// The raw sections of a read, as the Rust `raw_sections` lists them: the input, the output, and the raw result.
    private static func rawSections(rawArguments: String?, arguments: JSONValue?, result: String?,
                                    rawResult: String?) -> [ToolDetail] {
        var sections: [ToolDetail] = []
        let input = (rawArguments ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !input.isEmpty, input != "{}" {
            let pretty = arguments.map { String(decoding: $0.prettyData(), as: UTF8.self) }
            sections.append(ToolDetail(title: "Input", content: pretty ?? input, monospaced: true))
        }
        if let output = trimmedText(result) {
            sections.append(ToolDetail(title: "Output", content: output, monospaced: true))
        }
        if let rawResult {
            sections.append(ToolDetail(title: "Raw result", content: prettyJSON(rawResult), monospaced: true))
        }
        return sections
    }

    /// The source of a read, as the Rust `source` projects it: each file of the structured result, else the files the call
    /// asked for when no result was recorded. A compact text result has no structure, so it projects nothing.
    private static func readSource(arguments: JSONValue?, result: String?, rawResult: String?) -> [RichDetail] {
        let structured = structuredPayload(rawResult: rawResult, result: result)
        if structured == nil, trimmedText(result) != nil {
            return []
        }
        var files: [SourceFile] = []
        switch structured {
        case .array(let items)?:
            files = items.compactMap(sourceFile)
        case let value?:
            files = sourceFile(value).map { [$0] } ?? []
        case nil:
            break
        }
        if files.isEmpty {
            // Requested files with no recorded result: say what was asked, and show no lines.
            var requests: [JSONValue] = arguments.map { [$0] } ?? []
            if case .array(let items)? = arguments?["requests"] {
                requests += items
            }
            files = requests.compactMap { item -> SourceFile? in
                guard let path = nonEmpty(item["path"]) else { return nil }
                return SourceFile(path: path, startLine: index(item["startLine"]), endLine: index(item["endLine"]),
                                  totalLines: nil, nextStartLine: nil, availability: .pending, lines: [], artifactId: nil,
                                  error: nil)
            }
        }
        return files.isEmpty ? [] : [.source(files)]
    }

    /// The structured result: the first of the raw result and the visible result that parses, when it is an object or array.
    private static func structuredPayload(rawResult: String?, result: String?) -> JSONValue? {
        for text in [rawResult, result].compactMap({ $0 }) {
            guard let value = try? JSONValue(parsing: Data(text.utf8)) else { continue }
            switch value {
            case .object, .array: return value
            default: return nil
            }
        }
        return nil
    }

    /// One file of a read's result, as the Rust `source_file` reads it. A file with no path and no error has no row.
    private static func sourceFile(_ item: JSONValue) -> SourceFile? {
        let path = nonEmpty(item["path"])
        if let error = nonEmpty(item["error"]) {
            return SourceFile(path: path ?? "", startLine: nil, endLine: nil, totalLines: nil, nextStartLine: nil,
                              availability: .failed, lines: [], artifactId: nil, error: error)
        }
        let startLine = index(item["startLine"])
        let content: String?
        var availability: SourceAvailability
        if let lines = nonEmpty(item["lines"]) {
            content = lines
            availability = .lines
        } else if flag(item["externalized"]) {
            content = nonEmpty(item["preview"])
            availability = .preview
        } else {
            content = nil
            availability = .pending
        }
        var lines = content.map { anchoredLines($0, start: startLine) } ?? []
        // A bounded preview may end mid-line, so only its complete lines are kept.
        if availability == .preview, lines.count > 1, content?.hasSuffix("\n") != true {
            lines.removeLast()
        }
        if lines.isEmpty, availability != .pending {
            availability = .pending
        }
        guard let path else { return nil }
        return SourceFile(path: path, startLine: startLine, endLine: index(item["endLine"]),
                          totalLines: index(item["totalLines"]), nextStartLine: index(item["nextStartLine"]),
                          availability: availability, lines: lines, artifactId: nonEmpty(item["artifactId"]), error: nil)
    }

    /// The numbered lines of a source text. A line with an edit anchor, `N:hash|text` or `N|text`, takes its number from the
    /// anchor, and any other line takes the next number. The hash is metadata and never part of the source.
    private static func anchoredLines(_ content: String, start: Int?) -> [SourceLine] {
        var next = start ?? 1
        return content.split(separator: "\n", omittingEmptySubsequences: false).map { piece in
            let line = String(piece)
            let (number, text) = parseAnchor(line) ?? (next, line)
            next = number + 1
            return SourceLine(number: number, text: text)
        }
    }

    /// The line number and text of an anchored line, or nil when the line has no anchor.
    private static func parseAnchor(_ line: String) -> (Int, String)? {
        guard let bar = line.firstIndex(of: "|") else { return nil }
        let head = line[..<bar]
        let text = String(line[line.index(after: bar)...])
        let number: Substring
        let hash: Substring
        if let colon = head.firstIndex(of: ":") {
            number = head[..<colon]
            hash = head[head.index(after: colon)...]
        } else {
            number = head
            hash = ""
        }
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }), hash.allSatisfy(\.isHexDigit),
              let value = Int(number) else { return nil }
        return (value, text)
    }

    /// The JSON text pretty-printed, or the text itself when it is not JSON.
    private static func prettyJSON(_ text: String) -> String {
        guard let value = try? JSONValue(parsing: Data(text.utf8)) else { return text }
        return String(decoding: value.prettyData(), as: UTF8.self)
    }

    /// A JSON number as a non-negative index, or nil.
    private static func index(_ value: JSONValue?) -> Int? {
        switch value {
        case .integer(let number)?: return number >= 0 ? Int(exactly: number) : nil
        case .unsignedInteger(let number)?: return Int(exactly: number)
        default: return nil
        }
    }

    static func flag(_ value: JSONValue?) -> Bool {
        if case .bool(true)? = value { return true }
        return false
    }

    /// A JSON string that is not empty, or nil.
    private static func nonEmpty(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value, !text.isEmpty else { return nil }
        return text
    }

    /// The sections a tool call without a rich body shows when its row is expanded, as the Rust view builds them: its
    /// input, its output, and its error as readable sections.
    static func toolDetails(rawArguments: String?, result: String?, rawResult: String?, error: String?) -> [ToolDetail] {
        var sections = readableSections("Input", rawArguments ?? "")
        // The Rust view shows the structured result when it parses as JSON, and the compact text otherwise.
        let output = rawResult.flatMap { isJSON($0) ? $0 : nil } ?? result
        if let output {
            sections += readableSections("Output", output)
        }
        if let error {
            sections.append(ToolDetail(title: "Error", content: error, isError: true))
        }
        return sections
    }

    /// The readable sections of a JSON text, as the Rust readable view walks it: each object's scalar fields form one section,
    /// and its nested objects and arrays form sections of their own. Text that is not JSON is one section.
    private static func readableSections(_ title: String, _ content: String) -> [ToolDetail] {
        var out: [ToolDetail] = []
        if let value = try? JSONValue(parsing: Data(content.utf8)) {
            walkReadable(value, title: title, depth: 0, into: &out)
        } else {
            pushReadable(&out, title, content.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }

    private static func walkReadable(_ value: JSONValue, title: String, depth: Int, into out: inout [ToolDetail]) {
        if out.count >= 79 || depth >= 8 {
            pushReadable(&out, "Preview limit", "More structured content is available in raw input and output.")
            return
        }
        if let decoded = encodedObject(value) {
            walkReadable(decoded, title: title, depth: depth + 1, into: &out)
            return
        }
        switch value {
        case .object(let members):
            let body = members.compactMap { member in
                readableScalar(member.value).map { "\(readableLabel(member.key)): \($0)" }
            }.joined(separator: "\n")
            pushReadable(&out, title, body)
            for member in members where isContainer(member.value) || encodedObject(member.value) != nil {
                walkReadable(member.value, title: "\(title) · \(readableLabel(member.key))", depth: depth + 1, into: &out)
                if out.count >= 80 { break }
            }
        case .array(let items):
            if items.isEmpty {
                pushReadable(&out, title, "No items")
            }
            for (index, item) in items.enumerated() {
                walkReadable(item, title: "\(title) · \(index + 1)", depth: depth + 1, into: &out)
                if out.count >= 80 { break }
            }
        default:
            pushReadable(&out, title, readableScalar(value) ?? "")
        }
    }

    private static func pushReadable(_ out: inout [ToolDetail], _ title: String, _ content: String) {
        guard !content.isEmpty, out.count < 80 else { return }
        out.append(ToolDetail(title: title, content: content))
    }

    private static func isContainer(_ value: JSONValue) -> Bool {
        switch value {
        case .object, .array: return true
        default: return false
        }
    }

    /// A string that holds a JSON object or array, decoded. Nil for any other value.
    private static func encodedObject(_ value: JSONValue) -> JSONValue? {
        guard case .string(let text) = value else { return nil }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasPrefix("{") || body.hasPrefix("[") else { return nil }
        guard let decoded = try? JSONValue(parsing: Data(body.utf8)), isContainer(decoded) else { return nil }
        return decoded
    }

    /// The text a readable field shows: a string as it is, a flag as Yes or No, a number as written, and null as "Not
    /// reported". Nil for an object, an array, or a string that holds one.
    private static func readableScalar(_ value: JSONValue) -> String? {
        if encodedObject(value) != nil { return nil }
        switch value {
        case .string(let text): return text
        case .bool(let flag): return flag ? "Yes" : "No"
        case .integer(let number): return String(number)
        case .unsignedInteger(let number): return String(number)
        case .double(let number): return String(number)
        case .null: return "Not reported"
        case .array, .object: return nil
        }
    }

    /// A JSON key as a label: underscores and hyphens become spaces, a capital starts a new word, and the first letter is
    /// capital.
    static func readableLabel(_ key: String) -> String {
        var out = ""
        for (index, character) in key.enumerated() {
            if character == "_" || character == "-" {
                out += " "
                continue
            }
            if character.isUppercase && index > 0 {
                out += " "
            }
            out += index == 0 ? character.uppercased() : String(character)
        }
        return out
    }

    private static func isJSON(_ text: String) -> Bool {
        (try? JSONValue(parsing: Data(text.utf8))) != nil
    }

    /// The trimmed text, or nil when it is missing or blank.
    private static func trimmedText(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// A call's duration as the Rust view words it: milliseconds under a second, then seconds to one decimal place. Nil
    /// when the call has no duration.
    static func toolDuration(_ value: JSONValue?) -> String? {
        let milliseconds: UInt64
        switch value {
        case .integer(let number)?:
            guard number >= 0 else { return nil }
            milliseconds = UInt64(number)
        case .unsignedInteger(let number)?:
            milliseconds = number
        default:
            return nil
        }
        return milliseconds < 1000 ? "\(milliseconds) ms" : String(format: "%.1f s", Double(milliseconds) / 1000)
    }

    /// The count of the other files in a grouped row, worded as the Rust view words it: "+1 file", "+2 files". The gateway
    /// keeps the same wording in `ConversationTools`.
    static func extraFiles(_ count: Int) -> String { "+\(count) \(count == 1 ? "file" : "files")" }

    /// The last two parts of a path, with backslashes read as slashes, as the Rust view shortens it. A short path stays whole.
    static func compactPath(_ value: String) -> String {
        let normalized = value.replacingOccurrences(of: "\\", with: "/")
        let pieces = normalized.split(separator: "/")
        return pieces.count > 2 ? pieces.suffix(2).joined(separator: "/") : normalized
    }

    /// The entries a stored conversation shows, in order. An entry the view does not know is skipped.
    public static func entries(from conversation: [JSONValue]) -> [TranscriptEntry] {
        conversation.compactMap(entry)
    }

    static func entry(_ stored: JSONValue) -> TranscriptEntry? {
        guard let kind = stored["kind"], let type = string(kind["type"]) else { return nil }
        switch type {
        case "user": return message(.user, kind)
        case "assistant": return message(.assistant, kind)
        case "system": return message(.system, kind)
        case "toolCall":
            guard let call = kind["toolCall"] else { return nil }
            return toolEntry(call)
        case "skill":
            return TranscriptEntry(.tool, "skill \(string(kind["name"]) ?? "")")
        case "mcp":
            return TranscriptEntry(.tool, "\(string(kind["server"]) ?? "") \(string(kind["name"]) ?? "")")
        default:
            return nil
        }
    }

    /// One tool call as the stored conversation holds it, whether it is its own entry or one of an assistant turn's calls.
    static func toolEntry(_ call: JSONValue) -> TranscriptEntry {
        let name = string(call["name"])
        let rawArguments = string(call["arguments"])
        let arguments = toolArguments(rawArguments)
        let title = toolTitle(name: name, label: string(call["label"]))
        let result = string(call["result"])
        let rawResult = string(call["rawResult"])
        let summary = toolSummary(name: name, arguments: arguments,
                                  result: bareToolName(name) == "apply_file_edits" ? rawResult ?? result : result,
                                  detail: string(call["detail"]))
        let duration = toolDuration(call["durationMs"])
        let body = toolBody(
            name: name, rawArguments: rawArguments, arguments: arguments, result: result,
            rawResult: rawResult, error: string(call["error"]), duration: duration)
        let status = toolOutcome(name: name, status: toolStatus(string(call["status"])), arguments: arguments,
                                 result: result, error: string(call["error"]))
        // A command that failed or timed out says why under its row. A convention answer such as "No matches" is not a failure.
        // A failed file edit says why too: its error is the only account of the failure.
        let bare = bareToolName(name)
        let failed = status?.hasPrefix("Failed") == true || status == "Timed out"
        let tail: [String]
        if bare == "run_shell" || bare == "shell_job" {
            tail = failed ? shellOutputTail(result: result, error: string(call["error"])) : []
        } else if bare == "apply_file_edits", status?.hasPrefix("Failed") == true {
            tail = editErrorHead(result: result, error: string(call["error"]))
        } else {
            tail = []
        }
        return TranscriptEntry(
            .tool, summary.map { "\(title) · \($0)" } ?? title,
            status: status,
            icon: toolIcon(name: name),
            id: string(call["id"]).map { "tool:\($0)" },
            rich: body.rich, details: body.details,
            duration: duration,
            callID: string(call["callID"]) ?? string(call["id"]),
            isQuestion: bare == "ask_user",
            outputTail: tail)
    }

    /// A message entry, or nil when its text is empty. An assistant turn that only called tools has no text to show.
    private static func message(_ kind: Kind, _ payload: JSONValue) -> TranscriptEntry? {
        guard let text = string(payload["content"]), !text.isEmpty else { return nil }
        return TranscriptEntry(kind, text)
    }

    static func string(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value else { return nil }
        return text
    }
}
