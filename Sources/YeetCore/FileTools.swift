import Foundation
import GenericAI

/// Yeet-compatible workspace read / search / edit tools (spec Ch03 §8, §12), implemented without the edit daemon:
/// edits are validated against the file's current contents, computed in memory and written only if every change succeeds.
enum FileKit {
    static let ignoredDirs: Set<String> = [".git", ".yeet", ".transactions", ".build", ".swiftpm", ".cache", ".next", ".venv", ".astro", ".turbo", ".vite", "node_modules", "dist", "build", "built", "out", "coverage", "DerivedData", "Pods", "target", "vendor", "venv"]
    static let letters = Array("abcdefghijkmnpqrstuvwxyz")
    struct Err: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }

    static func normalize(_ d: Data) -> String {
        var s = String(decoding: d, as: UTF8.self)
        if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
        return s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
    static func lines(_ t: String) -> [String] {
        if t.isEmpty { return [] }
        var l = t.components(separatedBy: "\n"); if l.last == "" { l.removeLast() }; return l
    }
    static func sha(_ s: String) -> [UInt8] { Hashing.sha256(Data(s.utf8)) }
    static func snapshot(_ t: String) -> String { "r_" + sha(t).map { String(format: "%02x", $0) }.joined() }
    static func mark(_ line: String) -> String { let h = sha(line); return String([letters[Int(h[0]) % 24], letters[Int(h[1]) % 24]]) }
    static func daemonHash(_ line: String) -> String { sha(line).prefix(2).map { String(format: "%02x", $0) }.joined() }
    static func anchored(_ ls: [String], from: Int) -> String { ls.enumerated().map { "\(from + $0.offset)\(mark($0.element))|\($0.element)" }.joined(separator: "\n") }
    static func j(_ d: [String: Any]) -> JSON { BuiltinTools.result(d) }
    /// The path relative to the workspace. Foundation reports Korean folder names decomposed (jamo), which would reach
    /// the model and the screen as separate letters, so both sides are composed first.
    static func rel(_ ws: Workspace, _ u: URL) -> String {
        let root = ws.root.path.precomposedStringWithCanonicalMapping
        let path = u.path.precomposedStringWithCanonicalMapping
        return path == root ? "." : String(path.dropFirst(root.count + 1))
    }

    static func ignoredComponent(_ p: String) -> Bool { p.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains { ignoredDirs.contains(String($0)) } }

    /// Directory entries sorted by (priority, name): src/tests… first, then docs/examples, then the rest.
    static func entries(_ dir: URL) -> [URL] {
        func pri(_ n: String) -> Int { ["src", "source", "sources", "packages", "tests", "test", "runtimesource"].contains(n.lowercased()) ? 0 : ["docs", "examples"].contains(n.lowercased()) ? 1 : 2 }
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? [])
            .sorted { (pri($0.lastPathComponent), $0.lastPathComponent) < (pri($1.lastPathComponent), $1.lastPathComponent) }
    }
    static func isDir(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    static func isLink(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true }
}

extension BuiltinTools {
    // MARK: read_file

    static func readOne(_ ws: Workspace, _ a: JSON) async throws -> JSON {
        func pos(_ k: String) throws -> Int? {
            guard let v = a[k] else { return nil }
            guard let n = v.int, n >= 1 else { throw FileKit.Err("\(k) must be a positive integer") }
            return n
        }
        let start = try pos("startLine") ?? 1, endArg = try pos("endLine"), count = try pos("lineCount")
        if endArg != nil && count != nil { throw FileKit.Err("read_file accepts endLine or lineCount, not both") }
        if let e = endArg, e < start { throw FileKit.Err("endLine must be at least startLine; use lineCount to specify a count") }
        if let c = count, c > 480 { throw FileKit.Err("read_file line range is too large") }
        if let r = a["refresh"], r.bool == nil { throw FileKit.Err("refresh must be a boolean; reads always use current contents") }
        guard let path = a["path"]?.string else { throw FileKit.Err("missing string argument path") }
        let url = try await ws.resolveAccess(path, reason: "The model wants to read \(path), which is outside the workspace.")
        let data = try Data(contentsOf: url)
        if data.contains(0) { throw FileKit.Err("Binary file: \(url.lastPathComponent)") }
        ToolInstructions.current?.observe([url.deletingLastPathComponent()], in: ws.root)
        let text = FileKit.normalize(data), ls = FileKit.lines(text), n = ls.count
        let explicitEnd = endArg ?? count.map { start + $0 - 1 }
        let limit = explicitEnd != nil ? 480 : 160
        let maxEnd = start + limit - 1
        let reqEnd = min(explicitEnd ?? maxEnd, maxEnd)
        let rel = FileKit.rel(ws, url), snap = FileKit.snapshot(text)
        if n == 0 { return FileKit.j(["path": rel, "snapshot": snap, "startLine": 1, "endLine": 0, "totalLines": 0, "lines": "", "fileFullyRead": true, "nextStartLine": NSNull(), "firstUnreadLine": NSNull()]) }
        guard start <= n, reqEnd >= start else { throw FileKit.Err("Invalid read range \(start)..\(reqEnd); file has \(n) lines.") }
        var end = min(reqEnd, n)
        let threshold = explicitEnd != nil ? 16384 : 12288
        var body = FileKit.anchored(Array(ls[(start - 1)..<end]), from: start)
        while body.utf8.count > threshold, end > start {          // keep the response bounded; continue from nextStartLine
            end -= max(1, (end - start) / 4); body = FileKit.anchored(Array(ls[(start - 1)..<end]), from: start)
        }
        return FileKit.j(["path": rel, "snapshot": snap, "startLine": start, "endLine": end, "totalLines": n, "lines": body,
                          "fileFullyRead": start == 1 && end == n, "nextStartLine": end < n ? end + 1 : NSNull() as Any,
                          "firstUnreadLine": end < n ? end + 1 : NSNull() as Any, "refreshReplay": false])
    }

    public static func readFileTool(_ ws: Workspace) -> Tool {
        let schema = """
        {"type":"object","properties":{"path":{"type":"string"},"startLine":{"type":"integer","minimum":1},"endLine":{"type":"integer","minimum":1},"lineCount":{"type":"integer","minimum":1,"maximum":480},"requests":{"type":"array","minItems":1,"maxItems":8,"items":{"type":"object","properties":{"path":{"type":"string"},"startLine":{"type":"integer","minimum":1},"endLine":{"type":"integer","minimum":1},"lineCount":{"type":"integer","minimum":1,"maximum":480}},"required":["path"],"additionalProperties":false}}},"additionalProperties":false}
        """
        return Tool("read_file", "Read a text file with each line prefixed by its anchor (`57qk|code`: line number + two-letter mark). Returns up to 160 lines from startLine (default 1), or up to 480 with endLine/lineCount; continue from nextStartLine. Pass `requests` (max 8) to read several ranges or files at once. Use the anchors, or the text without them, in apply_file_edits.",
                    parameters: rawSchema(schema)) { (a: JSON) in
            if let reqs = a["requests"] {
                if ["path", "startLine", "endLine", "lineCount", "refresh"].contains(where: { a[$0] != nil }) { throw FileKit.Err("read_file accepts either path/range fields or requests, not both") }
                guard let arr = reqs.array, !arr.isEmpty else { throw FileKit.Err("read_file requires path or a non-empty requests array") }
                guard arr.count <= 8 else { throw FileKit.Err("read_file accepts 1 to 8 batch requests") }
                var out: [Any] = []
                for e in arr {
                    if e.string != nil || e.array != nil || e.int != nil || e.bool != nil { out.append(["error": "read_file requests must be objects"] as [String: Any]); continue }
                    if e["requests"] != nil { out.append(["error": "read_file batch entries must be individual file requests, not nested batches", "path": e["path"]?.string ?? NSNull()] as [String: Any]); continue }
                    do { out.append(try JSONSerialization.jsonObject(with: Data(try await readOne(ws, e).jsonString.utf8))) }
                    catch { out.append(["error": "\(error)", "path": e["path"]?.string ?? NSNull()] as [String: Any]) }
                }
                return JSON(parsing: String(decoding: (try? JSONSerialization.data(withJSONObject: out)) ?? Data("[]".utf8), as: UTF8.self)) ?? .string("[]")
            }
            return try await readOne(ws, a)
        }
    }

    // MARK: view_image

    /// The largest image `view_image` attaches: the same cap as `/image` and remote uploads.
    static let maxImageBytes = 20 * 1024 * 1024
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    /// Attaches an image file so the model can see it. The image itself goes to the model with the next message
    /// (`Harness` moves it out of the tool result); read_file cannot show images.
    public static func viewImageTool(_ ws: Workspace) -> Tool {
        Tool("view_image", "Attach an image file (png, jpg, gif or webp) so you can see it in the next message. `path` is absolute or relative to the working directory. read_file cannot show images; use this for screenshots, diagrams and photos.",
             parameters: .object(["path": .string("Image file path")])) { (a: JSON) in
            guard let path = a["path"]?.string else { throw FileKit.Err("missing string argument path") }
            let url = try await ws.resolveAccess(path, reason: "The model wants to view \(path), which is outside the workspace.")
            guard imageExtensions.contains(url.pathExtension.lowercased()) else {
                throw FileKit.Err("view_image needs a png, jpg, gif or webp file: \(path)")
            }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard bytes <= maxImageBytes else { throw FileKit.Err("image is larger than 20 MiB: \(path)") }
            let media = try Media(contentsOf: url)
            return [Part.text("Attached \(path) (\(bytes) bytes). It is in the next message."), Part.media(media)] as [Part]
        }
    }

    // MARK: list_files / search_workspace

    public static func listFilesTool(_ ws: Workspace) -> Tool {
        Tool("list_files", "List files and directories under `path` (default workspace root). Generated/internal directories (.git, node_modules, build, …) are skipped.",
             parameters: .object(["path": .optional(.string()), "maxResults": .optional(.integer("Default 50, max 500")), "maxDepth": .optional(.integer("Default 2, max 12"))])) { (a: JSON) in
            let p = a["path"]?.string ?? "."
            if FileKit.ignoredComponent(p) { throw FileKit.Err("List path points into generated or internal workspace state.") }
            let base = try await ws.resolveAccess(p, reason: "The model wants to list \(p), which is outside the workspace.")
            let maxResults = min(max(a["maxResults"]?.int ?? 50, 1), 500), maxDepth = min(max(a["maxDepth"]?.int ?? 2, 1), 12)
            var out: [[String: Any]] = [], limit = false, depthLimited = false
            func walk(_ dir: URL, _ depth: Int) {
                for u in FileKit.entries(dir) {
                    if limit { return }
                    if FileKit.isLink(u) { continue }
                    let dirKind = FileKit.isDir(u)
                    if dirKind && FileKit.ignoredDirs.contains(u.lastPathComponent) { continue }
                    if out.count >= maxResults { limit = true; return }
                    out.append(["path": FileKit.rel(ws, u), "kind": dirKind ? "directory" : "file"])
                    if dirKind { if depth < maxDepth { walk(u, depth + 1) } else if !FileKit.entries(u).isEmpty { depthLimited = true } }
                }
            }
            walk(base, 1)
            return FileKit.j(["entries": out, "truncated": limit, "resultLimitReached": limit, "depthLimited": depthLimited])
        }
    }

    public static func searchWorkspaceTool(_ ws: Workspace) -> Tool {
        Tool("search_workspace", "Search file contents under `path` (default workspace root) for `query` (literal text, or a regex when regex=true; case-insensitive unless caseSensitive). Returns matching lines with path and line number; skips generated/internal directories, binary and >2 MiB files.",
             parameters: .object(["query": .string(), "path": .optional(.string()), "maxResults": .optional(.integer("Default 20, max 100")),
                                  "caseSensitive": .optional(.boolean()), "regex": .optional(.boolean())])) { (a: JSON) in
            let query = (a["query"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw FileKit.Err("search_workspace requires query") }
            let p = a["path"]?.string ?? "."
            if FileKit.ignoredComponent(p) { throw FileKit.Err("Search path points into generated or internal workspace state.") }
            let maxResults = min(max(a["maxResults"]?.int ?? 20, 1), 100), isRegex = a["regex"]?.bool == true
            if isRegex && query.count > 1024 { throw FileKit.Err("Search regex is too long (maximum 1024 characters).") }
            var opts: NSRegularExpression.Options = [.anchorsMatchLines]
            if a["caseSensitive"]?.bool != true { opts.insert(.caseInsensitive) }
            let re: NSRegularExpression
            do { re = try NSRegularExpression(pattern: isRegex ? query : NSRegularExpression.escapedPattern(for: query), options: opts) }
            catch { throw FileKit.Err("Invalid search regex: \(error.localizedDescription)") }
            let base = try await ws.resolveAccess(p, reason: "The model wants to search \(p), which is outside the workspace.")
            var files: [URL] = []
            func collect(_ u: URL) {
                if FileKit.isLink(u) { return }
                if FileKit.isDir(u) { if files.count < 10_000 { for c in FileKit.entries(u) where !FileKit.ignoredDirs.contains(c.lastPathComponent) { collect(c) } } }
                else { files.append(u) }
            }
            if FileKit.isDir(base) { for c in FileKit.entries(base) where !FileKit.ignoredDirs.contains(c.lastPathComponent) { collect(c) } } else { files = [base] }
            var matches: [(String, Int, String)] = [], scanned = 0, truncated = false
            fileLoop: for f in files {
                if scanned >= 10_000 || matches.count >= maxResults { truncated = true; break }
                guard let d = try? Data(contentsOf: f), d.count <= 2_097_152 else { continue }
                scanned += 1
                if d.contains(0) { continue }
                let text = FileKit.normalize(d)
                if re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil { continue }
                for (i, line) in text.components(separatedBy: "\n").enumerated() where re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    matches.append((FileKit.rel(ws, f), i + 1, line.count <= 320 ? line : String(line.prefix(317)) + "..."))
                    if matches.count >= maxResults { truncated = true; break fileLoop }
                }
            }
            matches.sort { ($0.0, $0.1) < ($1.0, $1.1) }
            return FileKit.j(["matches": matches.map { ["path": $0.0, "line": $0.1, "text": $0.2] }, "filesScanned": scanned, "truncated": truncated])
        }
    }
}
