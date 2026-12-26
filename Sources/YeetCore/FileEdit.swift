import Foundation
import GenericAI

/// `apply_file_edits`: patch documents and structured `changes` (spec Ch03 §12), minus semantic/tree-sitter edits.
/// Every change is validated and computed in memory first; files are written only if all changes succeed.
enum FileEdit {
    struct LineEdit { var start: Int; var end: Int; var text: String?; var insertAfter = false; var isInsert = false; var drops = false }
    struct Span { var range: Range<String.Index>; var text: String; var drops: Bool }
    enum Tier { case exact, trailing, indent }

    // MARK: Patch parser (§12.3)

    static func parsePatch(_ patch: String) throws -> [[String: Any]] {
        let rows = patch.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < rows.count, rows[i].trimmingCharacters(in: .whitespaces) != "*** Begin Patch" { i += 1 }
        guard i < rows.count else { throw FileKit.Err("patch must start with `*** Begin Patch`") }
        i += 1
        var changes: [[String: Any]] = []
        func trimR(_ s: String) -> String { s.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) }
        while i < rows.count {
            let row = trimR(rows[i])
            if row == "*** End Patch" {
                if changes.isEmpty { throw FileKit.Err("patch contains no file sections") }
                return changes
            }
            if row.hasPrefix("*** Add File:") {
                let path = String(row.dropFirst(13)).trimmingCharacters(in: .whitespaces); i += 1
                var text = ""
                while i < rows.count, !rows[i].hasPrefix("*** ") {
                    guard rows[i].hasPrefix("+") else { throw FileKit.Err("Add File lines for \(path) must start with `+`: `\(rows[i])`") }
                    text += String(rows[i].dropFirst()) + "\n"; i += 1
                }
                changes.append(["path": path, "fileOp": ["kind": "create", "text": text]])
            } else if row.hasPrefix("*** Delete File:") {
                changes.append(["path": String(row.dropFirst(16)).trimmingCharacters(in: .whitespaces), "fileOp": ["kind": "delete"]]); i += 1
            } else if row.hasPrefix("*** Update File:") {
                let path = String(row.dropFirst(16)).trimmingCharacters(in: .whitespaces); i += 1
                var change: [String: Any] = ["path": path], move = false
                if i < rows.count, trimR(rows[i]).hasPrefix("*** Move to:") {
                    change["fileOp"] = ["kind": "move", "destination": String(trimR(rows[i]).dropFirst(12)).trimmingCharacters(in: .whitespaces)]; move = true; i += 1
                }
                var hunks: [[String: Any]] = [], old: [String] = [], new: [String] = [], anchor: String?, eof = false, open = false
                func flush() {
                    if open && (anchor != nil || !old.isEmpty || !new.isEmpty || eof) {
                        var h: [String: Any] = ["kind": "patchHunk", "oldLines": old, "newLines": new]
                        if let anchor { h["anchor"] = anchor }; if eof { h["endOfFile"] = true }
                        hunks.append(h)
                    }
                    old = []; new = []; anchor = nil; eof = false; open = false
                }
                while i < rows.count, !(rows[i].hasPrefix("*** ") && rows[i] != "*** End of File") {
                    let r = rows[i]
                    if r == "*** End of File" { eof = true; flush() }
                    else if r.hasPrefix("@@") { flush(); open = true; let t = String(r.dropFirst(2)).trimmingCharacters(in: .whitespaces); anchor = t.isEmpty ? nil : t }
                    else {
                        open = true
                        if r.isEmpty { old.append(""); new.append("") }
                        else if r.first == "-" { old.append(String(r.dropFirst())) }
                        else if r.first == "+" { new.append(String(r.dropFirst())) }
                        else if r.first == " " { old.append(String(r.dropFirst())); new.append(String(r.dropFirst())) }
                        else { throw FileKit.Err("Patch line for \(path) must start with ` `, `-`, `+`, or `@@`: `\(r)`") }
                    }
                    i += 1
                }
                flush()
                if hunks.isEmpty && !move { throw FileKit.Err("Update File: \(path) has no hunks") }
                if !hunks.isEmpty { change["edits"] = hunks }
                changes.append(change)
            } else if row.isEmpty { i += 1 }
            else { throw FileKit.Err("Unexpected patch line: `\(row)`") }
        }
        throw FileKit.Err("patch must end with `*** End Patch`")
    }

    // MARK: Anchors (§12.4)

    static func isMark(_ s: String) -> Bool { s.count == 2 && s.allSatisfy { FileKit.letters.contains($0) } }

    static func resolveAnchor(_ raw: JSON, _ ls: [String], _ path: String) throws -> Int {
        if let n = raw.int { return n }
        guard let a = raw.string?.trimmingCharacters(in: .whitespaces) else { throw FileKit.Err("Line anchor must be a number or string") }
        var head = a, content: String?
        if let bar = a.firstIndex(of: "|") { head = String(a[..<bar]); content = String(a[a.index(after: bar)...]) }
        let digits = head.prefix(while: \.isASCII).prefix(while: \.isNumber)
        let number = Int(digits)
        var mk = String(head.dropFirst(digits.count)).trimmingCharacters(in: .whitespaces)
        while let f = mk.first, f == ":" || f == "#" { mk.removeFirst(); mk = mk.trimmingCharacters(in: .whitespaces) }
        if mk.isEmpty, let c = content?.trimmingCharacters(in: .whitespaces), isMark(c) { mk = c; content = nil }
        let cont = content?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        if mk.isEmpty && cont == nil {
            guard let number else { throw FileKit.Err("Line anchor `\(a)` has no line number.") }
            return number
        }
        let legacy = mk.count == 4 && mk.allSatisfy(\.isHexDigit)
        if !mk.isEmpty && !isMark(mk) && !legacy {
            throw FileKit.Err("Line anchor `\(a)` is not in read_file form: the line number followed by its two-letter mark, e.g. `57qk`.")
        }
        func matches(_ l: String) -> Bool {
            (mk.isEmpty || (legacy ? FileKit.daemonHash(l).lowercased() == mk.lowercased() : FileKit.mark(l) == mk)) && (cont == nil || l.trimmingCharacters(in: .whitespaces) == cont)
        }
        var cands: [Int] = []
        if let n = number { if n >= 1 && n <= ls.count && matches(ls[n - 1]) { cands = [n] } }
        else { cands = ls.indices.filter { matches(ls[$0]) }.map { $0 + 1 } }
        if cands.count == 1 { return cands[0] }
        if cands.isEmpty {
            var m = "Line anchor `\(a)` does not match the current file \(path)."
            if let n = number, n >= 1, n <= ls.count { m += " Line \(n) is now `\(n)\(FileKit.mark(ls[n - 1]))|\(ls[n - 1])`." }
            throw FileKit.Err(m)
        }
        throw FileKit.Err("Line anchor `\(a)` matches \(cands.count) lines in \(path); include the line number, e.g. `\(cands[0])\(FileKit.mark(ls[cands[0] - 1]))`.")
    }

    // MARK: Text matching (§12.7)

    static func lineEq(_ a: String, _ b: String, _ t: Tier) -> Bool {
        switch t { case .exact: a == b; case .trailing: a.trimmingTrailing() == b.trimmingTrailing(); case .indent: a.trimmingCharacters(in: .whitespaces) == b.trimmingCharacters(in: .whitespaces) }
    }
    static func indent(_ s: String) -> String { String(s.prefix(while: { $0 == " " || $0 == "\t" })) }

    static func blockMatches(_ file: [String], _ wanted: [String], _ at: Int, _ t: Tier) -> Bool {
        guard at + wanted.count <= file.count else { return false }
        if t == .indent, let fi = wanted.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let exp = indent(wanted[fi]), act = indent(file[at + fi])
            for (k, w) in wanted.enumerated() {
                let f = file[at + k]
                if w.trimmingCharacters(in: .whitespaces).isEmpty { if !f.trimmingCharacters(in: .whitespaces).isEmpty { return false }; continue }
                guard w.hasPrefix(exp), f.hasPrefix(act), String(w.dropFirst(exp.count)).trimmingTrailing() == String(f.dropFirst(act.count)).trimmingTrailing() else { return false }
            }
            return true
        }
        return wanted.indices.allSatisfy { lineEq(file[at + $0], wanted[$0], t) }
    }

    static func reindent(_ t: Tier, _ old: [String], _ matched: [String], _ new: [String]) -> String {
        if t == .indent, let fi = old.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let wantedI = indent(old[fi]), actualI = indent(matched[fi])
            if wantedI != actualI {
                return new.map { l in l.trimmingCharacters(in: .whitespaces).isEmpty ? l : (l.hasPrefix(wantedI) ? actualI + l.dropFirst(wantedI.count) : l) }.joined(separator: "\n")
            }
        }
        return new.joined(separator: "\n")
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a.prefix(200)), y = Array(b.prefix(200))
        if x.isEmpty && y.isEmpty { return 1 }
        var prev = Array(0...y.count)
        for i in 1...max(x.count, 1) where !x.isEmpty {
            var cur = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...max(y.count, 1) where !y.isEmpty { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)) }
            prev = cur
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }
    static func nearestHint(_ file: [String], _ wanted: [String]) -> String {
        guard let target = wanted.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.trimmingCharacters(in: .whitespaces) else { return "" }
        let scored = file.enumerated().compactMap { (i, l) -> (Double, Int, String)? in
            let t = l.trimmingCharacters(in: .whitespaces); guard !t.isEmpty else { return nil }
            let s = similarity(target, t); return s >= 0.5 ? (s, i + 1, l) : nil
        }.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.prefix(2)
        return scored.isEmpty ? "" : " Closest lines:" + scored.map { "\n  line \($0.1): \($0.2.trimmingTrailing())" }.joined()
    }

    static func lineStarts(_ s: String) -> [String.Index] {
        var r = [s.startIndex]; var i = s.startIndex
        while i < s.endIndex { if s[i] == "\n" { r.append(s.index(after: i)) }; i = s.index(after: i) }
        return r
    }
    static func lineNumber(_ s: String, _ idx: String.Index) -> Int { s[..<idx].reduce(1) { $0 + ($1 == "\n" ? 1 : 0) } }

    static func replaceSpans(_ path: String, _ source: String, _ e: JSON) throws -> ([Span], String) {
        guard let old0 = e["oldText"]?.string, !old0.isEmpty else { throw FileKit.Err("replaceText requires a non-empty oldText") }
        guard let new0 = e["newText"]?.string else { throw FileKit.Err("replaceText requires newText") }
        let old = old0.replacingOccurrences(of: "\r\n", with: "\n"), new = new0.replacingOccurrences(of: "\r\n", with: "\n")
        let all = e["replaceAll"]?.bool == true
        let policy = e["matchPolicy"]?.string ?? "exact"
        guard policy == "exact" || policy == "relaxed" else { throw FileKit.Err("replaceText matchPolicy must be exact or relaxed") }
        var found: [Range<String.Index>] = [], from = source.startIndex
        while let r = source.range(of: old, range: from..<source.endIndex) { found.append(r); from = r.upperBound }
        if found.isEmpty {
            guard policy == "relaxed", !all else {
                throw FileKit.Err("replaceText oldText was not found exactly in \(path). Copy it from read_file output without line numbers or hashes. Relaxed matching requires matchPolicy:\"relaxed\" and cannot be used with replaceAll:true.")
            }
            return try replaceFallback(path, source, old, new)
        }
        if found.count > 1 && !all {
            let ls = found.map { String(lineNumber(source, $0.lowerBound)) }.joined(separator: ", ")
            throw FileKit.Err("replaceText oldText matches \(found.count) places in \(path) (lines \(ls)). Include more surrounding text to make it unique, or set replaceAll:true.")
        }
        return (found.map { Span(range: $0, text: new, drops: new.isEmpty && old.hasSuffix("\n")) }, "exact")
    }

    static func replaceFallback(_ path: String, _ source: String, _ old: String, _ new: String) throws -> ([Span], String) {
        let whole = old.hasSuffix("\n")
        let oldBody = whole ? String(old.dropLast()) : old, newBody = whole && new.hasSuffix("\n") ? String(new.dropLast()) : new
        let oldLines = oldBody.components(separatedBy: "\n"), fileLines = source.components(separatedBy: "\n")
        for (tier, name) in [(Tier.trailing, "trailing_whitespace"), (Tier.indent, "indentation")] {
            let cands = fileLines.indices.filter { blockMatches(fileLines, oldLines, $0, tier) }
            if cands.isEmpty { continue }
            guard cands.count == 1 else {
                throw FileKit.Err("replaceText oldText was not found exactly in \(path); ignoring whitespace it matches \(cands.count) places (lines \(cands.map { String($0 + 1) }.joined(separator: ", "))). Include more surrounding text to make it unique.")
            }
            let at = cands[0], matched = Array(fileLines[at..<(at + oldLines.count)])
            let starts = lineStarts(source)
            let s = starts[at], endLine = at + oldLines.count - 1
            let e = endLine + 1 < starts.count ? source.index(before: starts[endLine + 1]) : source.endIndex
            let text = reindent(tier, oldLines, matched, newBody.components(separatedBy: "\n"))
            return ([Span(range: s..<e, text: text, drops: whole && text.isEmpty)], name)
        }
        throw FileKit.Err("replaceText oldText was not found in \(path), even ignoring whitespace. Copy it exactly from read_file output (without line numbers or hashes)." + nearestHint(fileLines, oldBody.components(separatedBy: "\n")))
    }

    /// Resolves a patch hunk to a span (or an append when it has no old lines).
    static func hunkSpan(_ path: String, _ source: String, _ e: JSON, cursor: inout Int) throws -> (Span?, String?, String) {
        let strs = { (k: String) -> [String] in (e[k]?.array ?? []).compactMap(\.string) }
        let old = strs("oldLines"), new = strs("newLines")
        let file = FileKit.lines(source)
        if let anchor = e["anchor"]?.string?.trimmingCharacters(in: .whitespaces), !anchor.isEmpty {
            let tail = Array(file.enumerated()).filter { $0.offset >= cursor }
            var hits = tail.filter { $0.element.trimmingCharacters(in: .whitespaces) == anchor }
            if hits.isEmpty { hits = tail.filter { $0.element.contains(anchor) } }
            guard !hits.isEmpty else { throw FileKit.Err("Patch context `@@ \(anchor)` was not found in \(path).\(nearestHint(file, [anchor]))") }
            guard hits.count == 1 else {
                throw FileKit.Err("Patch context `@@ \(anchor)` is not an exact line in \(path) and appears in \(hits.count) lines (\(hits.prefix(2).map { String($0.offset + 1) }.joined(separator: ", "))). Use the full line text.")
            }
            cursor = hits[0].offset + 1
        }
        if old.isEmpty { return (nil, new.joined(separator: "\n"), "exact") }
        let last = file.count - old.count
        let range: [Int] = last < cursor ? [] : e["endOfFile"]?.bool == true ? [last] : Array(cursor...last)
        for tier in [Tier.exact, .trailing, .indent] {
            if let at = range.first(where: { blockMatches(file, old, $0, tier) }) {
                cursor = at + old.count
                let starts = lineStarts(source), endLine = at + old.count - 1
                let s = starts[at], en = endLine + 1 < starts.count ? source.index(before: starts[endLine + 1]) : source.endIndex
                let text = reindent(tier, old, Array(file[at..<(at + old.count)]), new)
                return (Span(range: s..<en, text: text, drops: new.isEmpty), nil, tier == .exact ? "exact" : tier == .trailing ? "trailing_whitespace" : "indentation")
            }
        }
        throw FileKit.Err("Patch hunk for \(path) did not match the file (first expected line: `\(old[0])`). Re-read the file and regenerate the hunk with exact context lines.\(nearestHint(file, old))")
    }

    // MARK: Applying line edits

    /// Expands byte spans to whole-line edits against the original (§12.7 `line_edits`).
    static func lineEdits(_ source: String, _ spans: [Span]) -> [LineEdit] {
        var out: [LineEdit] = []
        let sorted = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
        func lineStart(_ i: String.Index) -> String.Index { source[..<i].lastIndex(of: "\n").map { source.index(after: $0) } ?? source.startIndex }
        func lineEnd(_ i: String.Index) -> String.Index { source[i...].firstIndex(of: "\n") ?? source.endIndex }
        var k = 0
        while k < sorted.count {
            var group = [sorted[k]]
            var end = lineEnd(sorted[k].range.upperBound)
            while k + 1 < sorted.count, sorted[k + 1].range.lowerBound <= end { k += 1; group.append(sorted[k]); end = lineEnd(sorted[k].range.upperBound) }
            let first = group[0], ls = lineStart(first.range.lowerBound)
            var text = String(source[ls..<first.range.lowerBound])
            for (n, g) in group.enumerated() {
                text += g.text
                text += String(source[g.range.upperBound..<(n + 1 < group.count ? group[n + 1].range.lowerBound : end)])
            }
            let startLine = lineNumber(source, ls)
            let probe = max(source.distance(from: source.startIndex, to: end) - 1, source.distance(from: source.startIndex, to: ls))
            let endIdx = source.index(source.startIndex, offsetBy: min(probe, max(source.count - 1, 0)))
            let endLine = max(startLine, lineNumber(source, endIdx))
            let drops = group.contains { $0.drops }
            out.append(LineEdit(start: startLine, end: endLine, text: text.isEmpty && drops ? nil : text, drops: drops))
            k += 1
        }
        return out
    }

    static func applyLineEdits(_ path: String, _ ls: [String], _ edits: [LineEdit]) throws -> [String] {
        for e in edits where !e.isInsert {
            guard e.start >= 1, e.end >= e.start, e.end <= ls.count else { throw FileKit.Err("Edit range \(e.start)-\(e.end) is outside \(path) (\(ls.count) lines).") }
        }
        let ranges = edits.filter { !$0.isInsert }.sorted { $0.start < $1.start }
        for (a, b) in zip(ranges, ranges.dropFirst()) where b.start <= a.end { throw FileKit.Err("Edits in \(path) overlap (lines \(a.start)-\(a.end) and \(b.start)-\(b.end)); combine them.") }
        var out = ls
        // Apply bottom-up so earlier line numbers stay valid; inserts at the same line keep request order.
        let order = edits.enumerated().sorted { (a, b) in
            let ka = a.element.isInsert ? (a.element.insertAfter ? a.element.start + 1 : a.element.start) : a.element.start
            let kb = b.element.isInsert ? (b.element.insertAfter ? b.element.start + 1 : b.element.start) : b.element.start
            return ka != kb ? ka > kb : a.offset > b.offset
        }
        for (_, e) in order {
            let new = e.text.map { $0.isEmpty ? [""] : $0.components(separatedBy: "\n") } ?? []
            if e.isInsert {
                let at = e.start < 0 ? out.count : min(max(e.insertAfter ? e.start : e.start - 1, 0), out.count)
                out.insert(contentsOf: new, at: at)
            } else { out.replaceSubrange((e.start - 1)..<e.end, with: new) }
        }
        return out
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
    func trimmingTrailing() -> String { var s = self; while let l = s.last, l == " " || l == "\t" || l == "\r" { s.removeLast() }; return s }
}

extension BuiltinTools {
    public static func applyFileEditsTool(_ ws: Workspace) -> Tool {
        let schema = """
        {"type":"object","properties":{"patch":{"type":"string","description":"Patch document: `*** Begin Patch`, then `*** Add File: PATH` (every line prefixed `+`), `*** Delete File: PATH`, or `*** Update File: PATH` (optional `*** Move to: NEW_PATH`) with hunks introduced by `@@` or `@@ <line near the change>`; ` ` context, `-` removed, `+` added lines; end with `*** End Patch`."},"changes":{"type":"array","minItems":1,"items":{"type":"object","properties":{"path":{"type":"string"},"snapshot":{"type":"string","description":"Optional `snapshot` from read_file; the edit is rejected if the file changed since."},"fileOp":{"type":"object","properties":{"kind":{"type":"string","enum":["create","delete","move"]},"text":{"type":"string"},"destination":{"type":"string"}},"required":["kind"],"additionalProperties":false},"edits":{"type":"array","items":{"type":"object","properties":{"kind":{"type":"string","enum":["replaceText","replace","delete","insert"]},"oldText":{"type":"string"},"newText":{"type":"string"},"replaceAll":{"type":"boolean"},"matchPolicy":{"type":"string","enum":["exact","relaxed"]},"range":{"type":"object","properties":{"start":{"anyOf":[{"type":"integer","minimum":1},{"type":"string"}]},"end":{"anyOf":[{"type":"integer","minimum":1},{"type":"string"}]}},"required":["start","end"]},"at":{"type":"object","properties":{"kind":{"type":"string","enum":["start","end","before","after"]},"line":{"anyOf":[{"type":"integer","minimum":1},{"type":"string"}]}},"required":["kind"]},"text":{"type":"string"}},"required":["kind"]}}},"required":["path"],"additionalProperties":false}}},"additionalProperties":false}
        """
        return Tool("apply_file_edits", "Create, edit, move, or delete files. Pass either `patch` or `changes`. `patch` takes a patch document: `*** Begin Patch`, then file sections `*** Add File: PATH` (every line prefixed `+`), `*** Delete File: PATH`, or `*** Update File: PATH` (optionally followed by `*** Move to: NEW_PATH`) with hunks introduced by `@@` or `@@ <line near the change>`, where ` ` lines are unchanged context, `-` lines are removed and `+` lines are added; include about 3 context lines around each change; end with `*** End Patch`. In `changes`, replaceText defaults to exact matching (oldText must match once unless replaceAll). Explicit matchPolicy=relaxed permits only unique whole-line whitespace fallback; replaceAll uses exact matches. Text and patch edits match against the file's current contents, so they need no prior read_file. Line-range edits (replace/delete/insert) take each line's anchor exactly as read_file shows it before `|` (e.g. `\"start\":\"57qk\"`); a matching anchor proves the line is current. Plain line numbers also work. New files: fileOp:{kind:\"create\",text:\"...\"}. All changes are validated first and applied together: if one fails, nothing is written.",
                    parameters: rawSchema(schema)) { (a: JSON) in
            var changes: [JSON]
            if let p = a["patch"]?.string {
                if a["changes"] != nil { throw FileKit.Err("apply_file_edits takes either patch or changes, not both") }
                let parsed = try FileEdit.parsePatch(p)
                changes = parsed.compactMap { JSON(parsing: String(decoding: (try? JSONSerialization.data(withJSONObject: $0)) ?? Data(), as: UTF8.self)) }
            } else {
                guard let c = a["changes"] else { throw FileKit.Err("apply_file_edits requires `patch` or `changes`: [{path:\"FILE\",edits:[...]}]") }
                if c.string != nil { throw FileKit.Err("`changes` arrived as a string that is not valid JSON. Send `changes` as an array of objects, not a JSON-encoded string. For large code edits prefer `patch`, which needs no JSON escaping inside the code.") }
                guard let arr = c.array, !arr.isEmpty else { throw FileKit.Err("apply_file_edits requires at least one change") }
                changes = arr
            }
            // Phase 1: compute every result in memory.
            struct Pending { var target: URL? = nil; var text: String? = nil; var remove: URL? = nil; var info: [String: Any]; var old: [String] = []; var new: [String] = [] }
            var pending: [Pending] = [], touched = Set<String>()
            for ch in changes {
                guard let reqPath = ch["path"]?.string else { throw FileKit.Err("Each change needs its own path: changes:[{path:\"FILE\",edits:[...]}]") }
                let url = try await ws.resolveAccess(reqPath, forWrite: true, reason: "The model wants to change \(reqPath), which is outside the workspace.")
                let rel = FileKit.rel(ws, url)
                guard touched.insert(url.path).inserted else { throw FileKit.Err("\(rel) appears in more than one change; combine them into one change.") }
                let op = ch["fileOp"]?.string == nil ? ch["fileOp"]?["kind"]?.string : nil
                let edits = ch["edits"]?.array ?? []
                if op == nil && edits.isEmpty {
                    throw FileKit.Err("File change for \(rel) has no operation. For an existing file use edits:[{kind:\"replaceText\",oldText:\"...\",newText:\"...\"}] (or a line-range edit); for a new file use fileOp:{kind:\"create\",text:\"...\"}.")
                }
                if op == "create" {
                    if FileManager.default.fileExists(atPath: url.path) { throw FileKit.Err("\(rel) already exists; edit it with edits or delete it first.") }
                    let text = ch["fileOp"]?["text"]?.string ?? ""
                    pending.append(.init(target: url, text: text, info: ["path": rel, "operation": "create", "snapshot": FileKit.snapshot(FileKit.normalize(Data(text.utf8))), "lines": FileKit.lines(text).count], new: FileKit.lines(FileKit.normalize(Data(text.utf8))))); continue
                }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw FileKit.Err("\(rel) does not exist. Relative paths resolve from the workspace root; to make a new file use fileOp:{kind:\"create\",text:\"...\"}.")
                }
                var isDirectory: ObjCBool = false
                if url.path == ws.root.path || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue && (op == "delete" || op == "move")) {
                    throw FileKit.Err("\(rel) is a directory (or the workspace root); delete and move only apply to regular files.")
                }
                if FileKit.isLink(url) && (op == "delete" || op == "move") { throw FileKit.Err("\(rel) is a symbolic link; delete and move only apply to regular files.") }
                if op == "delete" {
                    let data = (try? Data(contentsOf: url)) ?? Data()
                    let old = data.count <= 2_097_152 && !data.contains(0) ? FileKit.lines(FileKit.normalize(data)) : []
                    pending.append(.init(remove: url, info: ["path": rel, "operation": "delete"], old: old)); continue
                }
                var dest = url
                if op == "move" {
                    guard let d = ch["fileOp"]?["destination"]?.string else { throw FileKit.Err("move requires fileOp.destination") }
                    dest = try await ws.resolveAccess(d, forWrite: true, reason: "The model wants to move a file to \(d), which is outside the workspace.")
                    if FileManager.default.fileExists(atPath: dest.path) { throw FileKit.Err("\(FileKit.rel(ws, dest)) already exists; move needs a free destination.") }
                }
                if edits.isEmpty { pending.append(.init(target: dest, remove: url, info: ["path": rel, "operation": "move", "destination": FileKit.rel(ws, dest)])); continue }
                let raw = try Data(contentsOf: url)
                if raw.contains(0) { throw FileKit.Err("Binary file: \(rel)") }
                let source = FileKit.normalize(raw)
                if let snap = ch["snapshot"]?.string, snap != FileKit.snapshot(source) {
                    throw FileKit.Err("Snapshot \(snap) is not the current revision of \(rel) (changed after it was read); call read_file again before editing.")
                }
                let ls = FileKit.lines(source)
                var spans: [FileEdit.Span] = [], appends: [String] = [], lineEdits: [FileEdit.LineEdit] = [], modes: [[String: Any]] = [], cursor = 0
                var allReplace = true
                for (idx, e) in edits.enumerated() {
                    switch e["kind"]?.string {
                    case "replaceText":
                        let (s, m) = try FileEdit.replaceSpans(rel, source, e); spans += s; modes.append(["editIndex": idx, "mode": m])
                    case "patchHunk":
                        allReplace = false
                        let (s, ap, m) = try FileEdit.hunkSpan(rel, source, e, cursor: &cursor)
                        if let s { spans.append(s) }
                        if let ap { appends.append(ap) }
                        modes.append(["editIndex": idx, "mode": m])
                    case "replace":
                        allReplace = false
                        let r = e["range"]
                        guard let rs = r?["start"], let re = r?["end"] else { throw FileKit.Err("replace requires range.start and range.end") }
                        lineEdits.append(.init(start: try FileEdit.resolveAnchor(rs, ls, rel), end: try FileEdit.resolveAnchor(re, ls, rel), text: e["text"]?.string ?? ""))
                    case "delete":
                        allReplace = false
                        guard let rs = e["range"]?["start"], let re = e["range"]?["end"] else { throw FileKit.Err("delete requires range.start and range.end") }
                        lineEdits.append(.init(start: try FileEdit.resolveAnchor(rs, ls, rel), end: try FileEdit.resolveAnchor(re, ls, rel), text: nil))
                    case "insert":
                        allReplace = false
                        let kind = e["at"]?["kind"]?.string ?? "end", text = e["text"]?.string ?? ""
                        switch kind {
                        case "start": lineEdits.append(.init(start: 1, end: 0, text: text, isInsert: true))
                        case "end": lineEdits.append(.init(start: -1, end: 0, text: text, isInsert: true))
                        case "before", "after":
                            guard let ln = e["at"]?["line"] else { throw FileKit.Err("insert before/after requires at.line") }
                            lineEdits.append(.init(start: try FileEdit.resolveAnchor(ln, ls, rel), end: 0, text: text, insertAfter: kind == "after", isInsert: true))
                        default: throw FileKit.Err("insert at.kind must be start, end, before, or after")
                        }
                    default: throw FileKit.Err("Unsupported edit kind `\(e["kind"]?.string ?? "?")` for \(rel) (supported: replaceText, patchHunk via patch, replace, delete, insert).")
                    }
                }
                // Overlapping text spans: all replaceText ⇒ re-apply sequentially, otherwise reject.
                let sortedSpans = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
                var result: [String]
                if zip(sortedSpans, sortedSpans.dropFirst()).contains(where: { $1.range.lowerBound < $0.range.upperBound }) {
                    guard allReplace, lineEdits.isEmpty, appends.isEmpty else { throw FileKit.Err("Text edits in \(rel) overlap; combine them into one replacement.") }
                    var text = source
                    for (i, e) in edits.enumerated() {
                        do { let (s, _) = try FileEdit.replaceSpans(rel, text, e); for sp in s.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) { text.replaceSubrange(sp.range, with: sp.text) } }
                        catch let err as FileKit.Err { throw FileKit.Err("\(err.description) (replaceText edits overlap, so edit \(i) was matched against the result of the edits before it)") }
                    }
                    result = FileKit.lines(text)
                } else {
                    var all = lineEdits + FileEdit.lineEdits(source, spans)
                    for t in appends { all.append(.init(start: -1, end: 0, text: t, isInsert: true)) }
                    result = try FileEdit.applyLineEdits(rel, ls, all)
                }
                if result == ls { throw FileKit.Err("Text edits to \(rel) produce no change.") }
                let crlf = String(decoding: raw, as: UTF8.self).contains("\r\n")
                var out = result.joined(separator: "\n") + (source.hasSuffix("\n") || result.isEmpty ? (result.isEmpty ? "" : "\n") : "")
                let normalized = out
                if crlf { out = out.replacingOccurrences(of: "\n", with: "\r\n") }
                pending.append(.init(target: dest, text: out, remove: dest == url ? nil : url,
                                     info: ["path": rel, "operation": op == "move" ? "move" : "edit", "destination": FileKit.rel(ws, dest), "snapshot": FileKit.snapshot(normalized),
                                            "lines": result.count, "matchModes": modes], old: ls, new: result))
            }
            // Phase 2: write everything.
            try ToolInstructions.current?.require(pending.flatMap {
                [$0.target, $0.remove].compactMap { $0?.deletingLastPathComponent() }
            }, in: ws.root)
            var files: [[String: Any]] = []
            for p in pending {
                if let t = p.target {
                    try FileManager.default.createDirectory(at: t.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if let text = p.text { try Data(text.utf8).write(to: t, options: .atomic); if let r = p.remove { try FileManager.default.removeItem(at: r) } }
                    else if let r = p.remove { try FileManager.default.moveItem(at: r, to: t) }
                } else if let r = p.remove { try FileManager.default.removeItem(at: r) }
                files.append(p.info)
            }
            EditRecord.report(pending.map { EditRecord.file($0.info, old: $0.old, new: $0.new) })
            return FileKit.j(["files": files, "applied": files.count])
        }
    }
}
