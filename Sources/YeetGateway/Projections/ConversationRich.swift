import Foundation
import GenericAI

// Port of UI/conversation/rich.rs: semantic projection of tool arguments and results into specialized details. Only what
// the tool recorded at execution time is used. Details are produced directly in their wire shape (`RichDetail`, tagged by
// `type`: diff, terminal, source, diagnostics, notice).

enum ConversationRich {
    typealias Value = ConversationRawValue

    private static func text(_ value: Value?, _ key: String) -> String? {
        guard let s = value?[key]?.asString, !s.isEmpty else { return nil }
        return s
    }
    private static func number(_ value: Value?, _ key: String) -> UInt64? { value?[key]?.asU64 }
    private static func index(_ value: Value?, _ key: String) -> Int? {
        number(value, key).flatMap { $0 <= UInt64(Int.max) ? Int($0) : nil }
    }
    private static func flag(_ value: Value?, _ key: String) -> Bool { value?[key]?.asBool ?? false }

    private static func optInt(_ value: Int?) -> JSON { value.map { .int($0) } ?? .null }
    private static func optU64(_ value: UInt64?) -> JSON { value.map { .uint($0) } ?? .null }

    /// The structured result: the execution-time payload, else the visible result when it happens to be JSON.
    private static func payload(_ tool: ConversationToolCall) -> Value? {
        let first = [tool.rawResult, tool.result].compactMap { $0 }.lazy.compactMap(Value.parse).first
        guard let first, first.isObject || first.isArray else { return nil }
        return first
    }

    private static func hasTextResult(_ tool: ConversationToolCall) -> Bool {
        tool.result.map { !conversationTrim($0).isEmpty } ?? false
    }

    private static func externalized(_ value: Value) -> JSON? {
        guard flag(value, "externalized") else { return nil }
        return ["artifact_id": .optional(text(value, "artifactId")), "bytes": optU64(number(value, "bytes"))]
    }

    static func project(_ tool: ConversationToolCall, _ args: Value?) -> (rich: [JSON], raw: [ConversationDetailSection]) {
        var rich: [JSON]
        switch tool.name {
        case "apply_file_edits": rich = edit(tool, args)
        case "run_shell", "shell_job": rich = terminal(tool, args)
        case "read_file", "read_files": rich = source(tool, args)
        default: return ([], rawSections(tool, args))
        }
        if rich.isEmpty { return (rich, rawSections(tool, args)) }
        if let error = tool.error.map(conversationTrim), !error.isEmpty {
            rich.append(["type": "notice", "message": .string(error), "is_error": true])
        }
        return (rich, rawSections(tool, args))
    }

    private static func rawSections(_ tool: ConversationToolCall, _ args: Value?) -> [ConversationDetailSection] {
        func section(_ title: String, _ content: String) -> ConversationDetailSection {
            ConversationDetailSection(title: title, content: content, monospaced: true)
        }
        var sections: [ConversationDetailSection] = []
        let arguments = conversationTrim(tool.arguments)
        if !arguments.isEmpty && arguments != "{}" {
            sections.append(section("Input", args?.prettyText ?? arguments))
        }
        if let result = tool.result.map(conversationTrim), !result.isEmpty {
            sections.append(section("Output", result))
        }
        if let raw = tool.rawResult {
            sections.append(section("Raw result", Value.parse(raw)?.prettyText ?? raw))
        }
        return sections
    }

    // MARK: apply_file_edits

    private static let omittedMarker = " ... diff preview truncated ..."

    private static func first(_ line: String) -> Unicode.Scalar? { line.unicodeScalars.first }

    /// Lines with their numbering, plus the added/removed counts.
    private static func diffLines(_ hunk: Value, oldStart: Int, newStart: Int) -> (lines: [JSON], added: Int, removed: Int) {
        let raw = (hunk["lines"]?.asArray ?? []).compactMap(\.asString)
        let marker = flag(hunk, "truncated") ? raw.firstIndex(of: omittedMarker) : nil
        var old = oldStart, new = newStart
        var lines: [JSON] = []
        var added = 0, removed = 0
        for (position, line) in raw.enumerated() {
            if position == marker {
                // Lines after the dropped middle are numbered from the hunk's end.
                let tail = raw[(position + 1)...]
                let oldTail = tail.filter { first($0) != "+" }.count
                let newTail = tail.filter { first($0) != "-" }.count
                if let end = index(hunk, "oldEnd") { old = max(end + 1 - oldTail, 0) }
                if let end = index(hunk, "newEnd") { new = max(end + 1 - newTail, 0) }
                lines.append(["kind": "omitted", "old": .null, "new": .null, "text": ""])
                continue
            }
            let kind: String
            var body = line
            switch first(line) {
            case "+": kind = "added"; body.unicodeScalars.removeFirst()
            case "-": kind = "removed"; body.unicodeScalars.removeFirst()
            case " ": kind = "context"; body.unicodeScalars.removeFirst()
            default: kind = "context"
            }
            let oldNumber: JSON = kind == "added" ? .null : .int(old)
            let newNumber: JSON = kind == "removed" ? .null : .int(new)
            if kind != "added" { old += 1 }
            if kind != "removed" { new += 1 }
            if kind == "added" { added += 1 }
            if kind == "removed" { removed += 1 }
            lines.append(["kind": .string(kind), "old": oldNumber, "new": newNumber, "text": .string(body)])
        }
        return (lines, added, removed)
    }

    private static func unifiedHeader(oldStart: Int, oldEnd: Int?, newStart: Int, newEnd: Int?) -> String {
        func range(_ start: Int, _ end: Int?) -> String {
            guard let end else { return String(start) }
            return "\(start),\(max(end + 1 - start, 0))"
        }
        return "@@ -\(range(oldStart, oldEnd)) +\(range(newStart, newEnd)) @@"
    }

    private static func diffFileJSON(path: String, previousPath: String?, operation: String, hunks: [JSON] = [],
                                     warnings: [String] = [], hasDiff: Bool = false, truncated: Bool = false,
                                     added: Int = 0, removed: Int = 0) -> JSON {
        ["path": .string(path), "previous_path": .optional(previousPath), "operation": .string(operation),
         "hunks": .array(hunks), "warnings": .array(warnings.map { .string($0) }), "has_diff": .bool(hasDiff),
         "truncated": .bool(truncated), "added": .int(added), "removed": .int(removed)]
    }

    private static func diffFile(_ file: Value) -> (path: String, json: JSON)? {
        let source = text(file, "path")
        let destination = text(file, "destination")
        guard let path = destination ?? source else { return nil }
        let operation = text(file, "operation") ?? "update"
        let hunksJSON = file["diff"]?["hunks"]?.asArray
        var hunks: [JSON] = []
        var added = 0, removed = 0, truncated = false
        for hunk in hunksJSON ?? [] {
            let oldStart = index(hunk, "oldStart") ?? 1
            let newStart = index(hunk, "newStart") ?? 1
            let oldEnd = index(hunk, "oldEnd"), newEnd = index(hunk, "newEnd")
            let lines = diffLines(hunk, oldStart: oldStart, newStart: newStart)
            added += lines.added
            removed += lines.removed
            let hunkTruncated = flag(hunk, "truncated")
            truncated = truncated || hunkTruncated
            hunks.append(["old_start": .int(oldStart), "old_end": optInt(oldEnd), "new_start": .int(newStart),
                          "new_end": optInt(newEnd), "lines": .array(lines.lines), "truncated": .bool(hunkTruncated),
                          "header": .string(unifiedHeader(oldStart: oldStart, oldEnd: oldEnd, newStart: newStart,
                                                          newEnd: newEnd))])
        }
        let previous = destination != nil ? source.flatMap { $0 != path ? $0 : nil } : nil
        let warnings = (file["warnings"]?.asArray ?? []).compactMap(\.asString)
        return (path, diffFileJSON(path: path, previousPath: previous, operation: operation, hunks: hunks,
                                   warnings: warnings, hasDiff: hunksJSON != nil, truncated: truncated,
                                   added: added, removed: removed))
    }

    private static func edit(_ tool: ConversationToolCall, _ args: Value?) -> [JSON] {
        let result = payload(tool).flatMap { $0.isObject ? $0 : nil }
        if result == nil && hasTextResult(tool) { return [] }
        var externalizedJSON: JSON?
        var files: [(path: String, json: JSON)] = []
        if let result {
            externalizedJSON = externalized(result)
            files = (result["files"]?.asArray ?? []).compactMap(diffFile)
        }
        // Calls with no (or only externalized) result still show what they targeted.
        for change in args?["changes"]?.asArray ?? [] {
            guard let source = text(change, "path") else { continue }
            let fileOp = change["fileOp"]
            let destination = text(fileOp, "destination")
            let path = destination ?? source
            if files.contains(where: { $0.path == path }) { continue }
            files.append((path, diffFileJSON(path: path, previousPath: destination.map { _ in source },
                                             operation: text(fileOp, "kind") ?? "update")))
        }
        let diagnostics: [JSON] = (result?["diagnostics"]?.asArray ?? []).compactMap { item in
            guard let message = text(item, "message") else { return nil }
            return ["severity": .string(text(item, "severity") ?? "info"), "path": .optional(text(item, "path")),
                    "line": optInt(index(item, "line")), "column": optInt(index(item, "column")),
                    "message": .string(message)]
        }
        var rich: [JSON] = []
        if !files.isEmpty || externalizedJSON != nil {
            rich.append(["type": "diff", "files": .array(files.map(\.json)), "externalized": externalizedJSON ?? .null])
        }
        if !diagnostics.isEmpty { rich.append(["type": "diagnostics", "items": .array(diagnostics)]) }
        return rich
    }

    // MARK: run_shell / shell_job

    private static func stream(_ value: Value, _ name: String, _ tail: Value?) -> JSON? {
        let truncated = flag(value, "\(name)Truncated")
        let bytes = number(value, "\(name)Bytes")
        if let output = text(value, name) {
            return ["text": .string(output), "bytes": optU64(bytes), "truncated": .bool(truncated), "tail": false]
        }
        guard let tailText = text(tail, "\(name)Tail") else { return nil }
        return ["text": .string(tailText), "bytes": optU64(number(tail, "\(name)Bytes") ?? bytes),
                "truncated": .bool(truncated), "tail": true]
    }

    /// Sentence-case terminal state copy shared by every host.
    private static func stateLabel(_ state: String) -> String {
        switch state {
        case "waiting": return "Waiting for execution"
        case "running": return "Running"
        case "background_job": return "Running in background"
        case "succeeded": return "Finished"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        case "timed_out": return "Timed out"
        default: return "Interrupted"
        }
    }

    private static func terminal(_ tool: ConversationToolCall, _ args: Value?) -> [JSON] {
        let result = payload(tool).flatMap { $0.isObject ? $0 : nil }
        let value = result ?? .null
        let progress = value["progress"].flatMap { $0.isObject ? $0 : nil }
        let exitCode = value["exitCode"]?.asI64
        let status = text(value, "status")
        let handedOff = flag(value, "outputHandedOff")
            || ((status == "running" || status == "stopping") && value["exitCode"] == nil)
        let state: String
        switch tool.status {
        case .cancelled: state = "cancelled"
        case .interrupted: state = "interrupted"
        case .timedOut: state = "timed_out"
        case .awaitingPermission, .preparing: state = "waiting"
        case .running: state = flag(value, "outputHandedOff") ? "background_job" : "running"
        case .failed, .completed, .suppressed:
            if status == "cancelled" { state = "cancelled" }
            else if status == "interrupted" { state = "interrupted" }
            else if status == "timed_out" || status == "timeout" { state = "timed_out" }
            else if status == "failed" { state = "failed" }
            else if let code = exitCode, code != 0 { state = "failed" }
            else if value["succeeded"]?.asBool == false { state = "failed" }
            else if handedOff { state = "background_job" }
            else if tool.status == .failed { state = "failed" }
            else { state = "succeeded" }
        }
        let command = text(args, "command") ?? text(value, "command")
        let workingDirectory = text(value, "workingDirectory")
            ?? text(args, "workingDirectory") ?? text(args, "working_directory") ?? text(args, "cwd")
        let stdout = stream(value, "stdout", progress)
        let stderr = stream(value, "stderr", progress)
        // A text-only result carries no stream information; show it unlabelled.
        var combined: String?
        if result == nil && stdout == nil && stderr == nil, let output = tool.result.map(conversationTrimEnd),
           !output.isEmpty {
            combined = output
        }
        if command == nil && stdout == nil && stderr == nil && combined == nil && result == nil { return [] }
        let durationMs = number(value, "durationMilliseconds") ?? number(value, "elapsedMilliseconds") ?? tool.durationMs
        var caption = [stateLabel(state)]
        if let exitCode { caption.append("exit \(exitCode)") }
        if let durationMs { caption.append(conversationFormatDurationMs(durationMs)) }
        let detail: JSON = [
            "type": "terminal",
            "working_directory": .optional(workingDirectory),
            "command": .optional(command),
            "state": .string(state),
            "exit_code": exitCode.map { .number(Double($0)) } ?? .null,
            "duration_ms": optU64(durationMs),
            "stdout": stdout ?? .null,
            "stderr": stderr ?? .null,
            "combined": .optional(combined),
            "job_id": .optional(text(value, "jobId") ?? tool.jobId),
            "artifact_id": .optional(text(value, "artifactId")),
            "windowed": .bool(flag(value, "outputWindowed") || flag(value, "outputHandedOff")),
            "status": .string(caption.joined(separator: " · ")),
        ]
        return [detail]
    }

    // MARK: read_file / read_files

    /// Splits `N:hash|text` (or `N|text`) into the line number and the source text.
    private static func parseAnchor(_ line: String) -> (Int, String)? {
        guard let bar = line.unicodeScalars.firstIndex(of: "|") else { return nil }
        let head = String(line.unicodeScalars[..<bar])
        let rest = String(line.unicodeScalars[line.unicodeScalars.index(after: bar)...])
        var number = head, hash = ""
        if let colon = head.unicodeScalars.firstIndex(of: ":") {
            number = String(head.unicodeScalars[..<colon])
            hash = String(head.unicodeScalars[head.unicodeScalars.index(after: colon)...])
        }
        guard !number.isEmpty, number.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              hash.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }),
              let parsed = Int(number) else { return nil }
        return (parsed, rest)
    }

    private static func anchoredLines(_ content: String, _ start: Int?) -> [JSON] {
        var next = start ?? 1
        return conversationSplitNewlines(content).map { line in
            let (number, body) = parseAnchor(line) ?? (next, line)
            next = number + 1
            return ["number": .int(number), "text": .string(body)]
        }
    }

    private static func sourceFileJSON(path: String, startLine: Int?, endLine: Int?, totalLines: Int?,
                                       nextStartLine: Int?, availability: String, lines: [JSON], artifactId: String?,
                                       error: String?) -> JSON {
        ["path": .string(path), "start_line": optInt(startLine), "end_line": optInt(endLine),
         "total_lines": optInt(totalLines), "next_start_line": optInt(nextStartLine),
         "availability": .string(availability), "lines": .array(lines), "artifact_id": .optional(artifactId),
         "error": .optional(error)]
    }

    private static func sourceFile(_ item: Value) -> JSON? {
        let path = text(item, "path")
        if let error = text(item, "error") {
            return sourceFileJSON(path: path ?? "", startLine: nil, endLine: nil, totalLines: nil, nextStartLine: nil,
                                  availability: "failed", lines: [], artifactId: nil, error: error)
        }
        let startLine = index(item, "startLine")
        var content: String?
        var availability: String
        if let lines = text(item, "lines") {
            content = lines; availability = "lines"
        } else if externalized(item) != nil {
            content = text(item, "preview"); availability = "preview"
        } else {
            availability = "pending"
        }
        var lines = content.map { anchoredLines($0, startLine) } ?? []
        // A bounded preview may end mid-line; keep only complete lines.
        if availability == "preview" && lines.count > 1 && content?.unicodeScalars.last != "\n" {
            lines.removeLast()
        }
        if lines.isEmpty && availability != "pending" { availability = "pending" }
        guard let path else { return nil }
        return sourceFileJSON(path: path, startLine: startLine, endLine: index(item, "endLine"),
                              totalLines: index(item, "totalLines"), nextStartLine: index(item, "nextStartLine"),
                              availability: availability, lines: lines, artifactId: text(item, "artifactId"),
                              error: nil)
    }

    private static func source(_ tool: ConversationToolCall, _ args: Value?) -> [JSON] {
        let payload = payload(tool)
        if payload == nil && hasTextResult(tool) { return [] }
        var files: [JSON]
        switch payload {
        case .array(let items)?: files = items.compactMap(sourceFile)
        case let value?: files = sourceFile(value).map { [$0] } ?? []
        case nil: files = []
        }
        if files.isEmpty {
            // Requested files with no recorded result: say what was asked, show no lines.
            let requested = (args.map { [$0] } ?? []) + (args?["requests"]?.asArray ?? [])
            files = requested.compactMap { item in
                guard let path = text(item, "path") else { return nil }
                return sourceFileJSON(path: path, startLine: index(item, "startLine"), endLine: index(item, "endLine"),
                                      totalLines: nil, nextStartLine: nil, availability: "pending", lines: [],
                                      artifactId: nil, error: nil)
            }
        }
        return files.isEmpty ? [] : [["type": "source", "files": .array(files)]]
    }
}
