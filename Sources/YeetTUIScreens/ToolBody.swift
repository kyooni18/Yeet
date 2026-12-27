import Foundation
import YeetCore

/// The colour of a line in a tool row's body.
public enum BodyRole: Equatable, Sendable {
    case plain, muted, heading, location, added, removed, error
}

/// One line of a tool row's body: a fixed lead, such as a line number or a `path:line`, and the text behind it. A line too
/// wide for the window wraps under its text, or, when the lead takes over half the width, below the lead.
public struct BodyLine: Equatable, Sendable {
    public let lead: String
    public let text: String
    public let role: BodyRole
    /// The lead's colour, when it differs from the text's.
    public let leadRole: BodyRole

    public init(_ text: String, _ role: BodyRole = .plain, lead: String = "", leadRole: BodyRole? = nil) {
        self.lead = lead
        self.text = text
        self.role = role
        self.leadRole = leadRole ?? role
    }
}

/// What an edit, a search and a command show when their row is opened.
extension TranscriptEntry {
    /// The most lines of output or matches an opened row draws. The raw output holds the rest.
    static let bodyLineLimit = 200

    // MARK: apply_file_edits

    /// Each changed file's path and counts, then its diff. The diff comes from the call's record, and for a call without one
    /// (a failed edit, or a session saved before records) from what the call asked for.
    static func editBody(arguments: JSONValue?, result: String?, rawResult: String?, error: String?) -> [BodyLine] {
        var lines: [BodyLine] = []
        if let message = trimmed(error.map { .string($0) }) {
            lines += message.split(separator: "\n").map { BodyLine(String($0), .error) }
        }
        var files: [(header: String, lines: [BodyLine])] = []
        if let record = toolArguments(rawResult), case .array(let entries)? = record["files"] {
            files = entries.compactMap(recordedFile)
        }
        if files.isEmpty {
            files = requestedFiles(arguments: arguments)
            if !files.isEmpty, !lines.isEmpty { lines.append(BodyLine("Requested change:", .muted)) }
        }
        for file in files {
            if !lines.isEmpty { lines.append(BodyLine("")) }
            lines.append(BodyLine(file.header, .heading))
            lines += file.lines
        }
        return lines
    }

    private static func fileHeader(path: String, from source: String?, operation: String, added: Int, removed: Int) -> String {
        var header = path
        if let source, source != path { header = "\(source) → \(path)" }
        switch operation {
        case "create": header += "  new"
        case "delete": header += "  deleted"
        case "move": header += "  moved"
        default: break
        }
        if added > 0 { header += "  +\(added)" }
        if removed > 0 { header += "  −\(removed)" }
        return header
    }

    private static func recordedFile(_ entry: JSONValue) -> (header: String, lines: [BodyLine])? {
        guard let source = string(entry["path"]) else { return nil }
        let path = string(entry["destination"]) ?? source
        var hunks: [JSONValue] = []
        if case .array(let values)? = entry["diff"]?["hunks"] { hunks = values }
        let last = hunks.map { max(number($0["oldEnd"]) ?? 0, number($0["newEnd"]) ?? 0) }.max() ?? 0
        let digits = String(max(last, 1)).count
        var lines: [BodyLine] = []
        var shown = 0
        for (index, hunk) in hunks.enumerated() {
            if index > 0 { lines.append(BodyLine("⋯", .muted)) }
            var old = number(hunk["oldStart"]) ?? 1, new = number(hunk["newStart"]) ?? 1
            guard case .array(let rows)? = hunk["lines"] else { continue }
            for case .string(let row) in rows {
                let sign = row.first ?? " "
                // An added or kept line reads by its new number, a removed one by its old number.
                let line = sign == "-" ? old : new
                if sign != "+" { old += 1 }
                if sign != "-" { new += 1 }
                if sign != " " { shown += 1 }
                let pad = String(repeating: " ", count: max(0, digits - String(line).count))
                let role: BodyRole = sign == "+" ? .added : sign == "-" ? .removed : .plain
                lines.append(BodyLine(String(row.dropFirst()), role, lead: "\(pad)\(line) \(sign) ",
                                      leadRole: role == .plain ? .muted : role))
            }
        }
        let added = number(entry["added"]) ?? 0, removed = number(entry["removed"]) ?? 0
        if added + removed > shown { lines.append(BodyLine("⋯ \(added + removed - shown) more changed lines", .muted)) }
        let header = fileHeader(path: path, from: source, operation: string(entry["operation"]) ?? "edit",
                                added: added, removed: removed)
        return (header, lines)
    }

    /// The change a call asked for, without line numbers: a patch's own lines, or each replacement's old and new text.
    private static func requestedFiles(arguments: JSONValue?) -> [(header: String, lines: [BodyLine])] {
        var files: [(header: String, lines: [BodyLine])] = []
        func row(_ sign: String, _ text: Substring) -> BodyLine {
            let role: BodyRole = sign == "+" ? .added : sign == "-" ? .removed : .plain
            return BodyLine(String(text), role, lead: "\(sign) ", leadRole: role == .plain ? .muted : role)
        }
        func rows(_ sign: String, _ text: String?) -> [BodyLine] {
            guard var text, !text.isEmpty else { return [] }
            if text.hasSuffix("\n") { text.removeLast() }
            return text.split(separator: "\n", omittingEmptySubsequences: false).map { row(sign, $0) }
        }
        let patch = (string(arguments?["patch"]) ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        for line in patch {
            let operations = [("*** Update File: ", "edit"), ("*** Add File: ", "create"), ("*** Delete File: ", "delete")]
            if let (prefix, operation) = operations.first(where: { line.hasPrefix($0.0) }) {
                files.append((fileHeader(path: String(line.dropFirst(prefix.count)), from: nil, operation: operation,
                                         added: 0, removed: 0), []))
            } else if files.isEmpty || line.hasPrefix("*** ") {
                continue
            } else if line.hasPrefix("@@") {
                if !files[files.count - 1].lines.isEmpty || line.count > 2 {
                    files[files.count - 1].lines.append(BodyLine(String(line), .muted))
                }
            } else if let sign = line.first, "+- ".contains(sign) {
                files[files.count - 1].lines.append(row(String(sign), line.dropFirst()))
            }
        }
        guard case .array(let changes)? = arguments?["changes"] else { return files }
        for change in changes {
            guard let path = string(change["path"]) else { continue }
            var lines: [BodyLine] = []
            let fileOp = change["fileOp"]
            let operation = string(fileOp?["kind"]) ?? "edit"
            lines += rows("+", string(fileOp?["text"]))
            if case .array(let edits)? = change["edits"] {
                for edit in edits {
                    if !lines.isEmpty { lines.append(BodyLine("⋯", .muted)) }
                    lines += rows("-", string(edit["oldText"]))
                    lines += rows("+", string(edit["newText"]) ?? string(edit["text"]))
                }
            }
            files.append((fileHeader(path: string(fileOp?["destination"]) ?? path, from: path, operation: operation,
                                     added: 0, removed: 0), lines))
        }
        return files
    }

    // MARK: search_workspace

    /// Each match as `path:line  text`, or nil when the result is not a search's.
    static func searchBody(result: String?, error: String?) -> [BodyLine]? {
        if let message = trimmed(error.map { .string($0) }) {
            return message.split(separator: "\n").map { BodyLine(String($0), .error) }
        }
        guard let output = toolArguments(result), case .array(let matches)? = output["matches"] else { return nil }
        var lines = matches.prefix(bodyLineLimit).map { match in
            let location = "\(string(match["path"]) ?? ""):\(number(match["line"]) ?? 0)"
            let text = (string(match["text"]) ?? "").trimmingCharacters(in: .whitespaces)
            return BodyLine(text, lead: location + "  ", leadRole: .location)
        }
        if matches.isEmpty { lines.append(BodyLine("No matches", .muted)) }
        if flag(output["truncated"]) { lines.append(BodyLine("⋯ more matches than were returned", .muted)) }
        return lines
    }

    // MARK: run_shell and shell_job

    /// A command's output, then how it ended. Nil when the result is not one of a command, such as a job list.
    static func commandBody(arguments: JSONValue?, result: String?, error: String?, duration: String?)
        -> (command: String, lines: [BodyLine])? {
        let output = toolArguments(result)
        let command = string(output?["command"]) ?? string(arguments?["command"]) ?? string(arguments?["executable"]) ?? ""
        var lines: [BodyLine] = []
        func text(_ value: String, _ role: BodyRole) {
            var rows = terminalRows(value)
            // The end of a long output is where a command says what went wrong.
            if rows.count > bodyLineLimit {
                lines.append(BodyLine("⋯ \(rows.count - bodyLineLimit) earlier lines", .muted))
                rows.removeFirst(rows.count - bodyLineLimit)
            }
            lines += rows.map { BodyLine($0, role) }
        }
        if let message = trimmed(error.map { .string($0) }) {
            text(message, .error)
            return (command, lines)
        }
        guard let output else {
            // Output that is not the structured result, such as a result shortened for a saved session.
            guard let result, !result.isEmpty else { return arguments == nil ? nil : (command, []) }
            text(result, .plain)
            return (command, lines)
        }
        let streams = outputStreams(output)
        let recognised = ["stdout", "stderr", "chunks", "exitCode", "state", "status"].contains { output[$0] != nil }
        guard recognised else { return nil }
        for stream in streams {
            if streams.count > 1, stream.name == "stderr" { lines.append(BodyLine("stderr", .muted)) }
            text(stream.text, .plain)
        }
        var footer: [String] = []
        var failed = false
        if case .integer(let code)? = output["exitCode"] {
            footer.append("exit \(code)")
            failed = code != 0 && !flag(output["noMatches"])
            if streams.isEmpty { lines.append(BodyLine("No output", .muted)) }
        } else if string(output["state"]) == "running" {
            footer.append("still running")
            if let job = string(output["jobId"]) { footer.append("job \(job)") }
        }
        if let duration { footer.append(duration) }
        if flag(output["stdoutTruncated"]) || flag(output["stderrTruncated"]) || flag(output["outputWindowed"]) {
            footer.append("output shortened")
        }
        if !footer.isEmpty { lines.append(BodyLine(footer.joined(separator: " · "), failed ? .error : .muted)) }
        return (command, lines)
    }

    /// The non-blank streams a command printed, stdout then stderr. Streamed chunks count as stdout.
    static func outputStreams(_ output: JSONValue) -> [(name: String, text: String)] {
        var streams: [(name: String, text: String)] = []
        for name in ["stdout", "stderr"] {
            if let value = string(output[name]), trimmed(.string(value)) != nil { streams.append((name, value)) }
        }
        if case .array(let chunks)? = output["chunks"] {
            let joined = chunks.compactMap { string($0["content"]) }.joined()
            if !joined.isEmpty { streams.append(("stdout", joined)) }
        }
        return streams
    }

    /// The lines a failed or timed-out command shows under its collapsed row: the last lines it printed, where a command says
    /// what went wrong. A call that printed nothing shows the first line of its error, which names the cause; the rest of an
    /// error can repeat partial output.
    static func shellOutputTail(result: String?, error: String?, limit: Int = 2) -> [String] {
        func content(_ rows: [String]) -> [String] { rows.filter { !$0.allSatisfy(\.isWhitespace) } }
        let printed: [String]
        if let output = toolArguments(result) {
            printed = content(outputStreams(output).flatMap { terminalRows($0.text) })
        } else {
            printed = content(result.map(terminalRows) ?? [])
        }
        if !printed.isEmpty { return Array(printed.suffix(limit)) }
        return Array(content(error.map(terminalRows) ?? []).prefix(1))
    }

    /// The lines a failed file edit shows under its collapsed row: the first lines of its error, which say what was wrong
    /// with the edit, such as a missing file. A plain-text result is the error when the call has no error of its own.
    static func editErrorHead(result: String?, error: String?, limit: Int = 2) -> [String] {
        let text = error ?? (toolArguments(result) == nil ? result : nil)
        return Array((text.map(terminalRows) ?? []).filter { !$0.allSatisfy(\.isWhitespace) }.prefix(limit))
    }

    /// The lines of a terminal's output as they would be left on the screen: a carriage return starts a line over, and
    /// escape sequences and other control characters are dropped.
    static func terminalRows(_ output: String) -> [String] {
        var rows = output.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                var shown = String.UnicodeScalarView()
                var scalars = (line.split(separator: "\r").last ?? "").unicodeScalars.makeIterator()
                while let scalar = scalars.next() {
                    if scalar == "\u{1b}" {
                        // A colour or cursor sequence runs to its final byte.
                        if scalars.next() == "[" {
                            while let next = scalars.next(), !(0x40...0x7e).contains(next.value) {}
                        }
                    } else if scalar == "\t" {
                        shown.append(contentsOf: "    ".unicodeScalars)
                    } else if scalar.value >= 0x20, !(0x7f...0x9f).contains(scalar.value) {
                        shown.append(scalar)
                    }
                }
                return String(shown)
            }
        while rows.last?.isEmpty == true { rows.removeLast() }
        return rows
    }

    private static func number(_ value: JSONValue?) -> Int? {
        switch value {
        case .integer(let number)?: return Int(exactly: number)
        case .unsignedInteger(let number)?: return Int(exactly: number)
        default: return nil
        }
    }
}
