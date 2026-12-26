import Foundation
import GenericAI

/// Multi-language code symbols for `outline` / `find_symbol` (spec Ch03 §11 output formats).
/// Yeet uses tree-sitter for Rust/TS/JS only; this engine uses a language-table lexer so any listed language works
/// without native grammars: comments/strings are masked, declarations matched per language, nesting tracked by
/// braces (C-family) or indentation (Python/Ruby). Heuristic: unusual formatting can miss or misclassify a declaration.
public enum Symbols {
    public struct Symbol: Sendable, Equatable { public var kind: String, name: String, signature: String; public var line: Int, depth: Int; public var isPublic: Bool }

    enum Style { case braces, indent }
    struct Lang { var style: Style; var line: [String]; var block: (String, String)? = ("/*", "*/"); var decls: [(String, String)]; var members: [(String, String)] = []
                  var containers: Set<String>; var transparent: Set<String> = [] }

    static let mods = #"(?:(?:public|private|protected|internal|fileprivate|open|static|final|override|abstract|async|export|default|pub(?:\([^)]*\))?|unsafe|extern|const|inline|virtual|sealed|partial|data|suspend|actor|nonisolated|mutating|lazy|required|convenience|declare|readonly|get|set|@\w+(?:\([^)]*\))?)\s+)*"#
    static let jsKeywords: Set<String> = ["if", "for", "while", "switch", "catch", "return", "function", "with", "else", "do", "try", "new", "typeof", "await", "super", "constructor_"]

    static let langs: [String: Lang] = {
        let rust = Lang(style: .braces, line: ["//"], decls: [
            (#"^\#(mods)fn\s+(\w+)"#, "function"), (#"^\#(mods)struct\s+(\w+)"#, "struct"), (#"^\#(mods)enum\s+(\w+)"#, "enum"), (#"^\#(mods)trait\s+(\w+)"#, "trait"),
            (#"^\#(mods)impl\b(?:<[^>]*>)?\s+(.+?)\s*(?:where\b.*)?\{?\s*$"#, "impl"), (#"^\#(mods)type\s+(\w+)"#, "type"), (#"^\#(mods)(?:const|static)\s+(?:mut\s+)?(\w+)"#, "const"),
            (#"^\#(mods)mod\s+(\w+)"#, "module"), (#"^macro_rules!\s+(\w+)"#, "macro")],
                        members: [(#"^\#(mods)fn\s+(\w+)"#, "method"), (#"^\#(mods)type\s+(\w+)"#, "type"), (#"^\#(mods)const\s+(\w+)"#, "const")], containers: ["impl", "trait"], transparent: [])
        let swift = Lang(style: .braces, line: ["//"], decls: [
            (#"^\#(mods)func\s+(\w+)"#, "function"), (#"^\#(mods)class\s+(\w+)"#, "class"), (#"^\#(mods)struct\s+(\w+)"#, "struct"), (#"^\#(mods)enum\s+(\w+)"#, "enum"),
            (#"^\#(mods)protocol\s+(\w+)"#, "protocol"), (#"^\#(mods)extension\s+([\w.]+)"#, "extension"), (#"^\#(mods)actor\s+(\w+)"#, "class"),
            (#"^\#(mods)typealias\s+(\w+)"#, "type"), (#"^\#(mods)(?:let|var)\s+(\w+)"#, "const"), (#"^\#(mods)(init)\b"#, "method")],
            members: [(#"^\#(mods)func\s+(\w+)"#, "method"), (#"^\#(mods)(init)\b"#, "method"), (#"^\#(mods)(?:case)\s+(\w+)"#, "case"), (#"^\#(mods)(?:let|var)\s+(\w+)"#, "property")],
            containers: ["class", "struct", "enum", "protocol", "extension"])
        let ts = Lang(style: .braces, line: ["//"], decls: [
            (#"^\#(mods)function\*?\s+(\w+)"#, "function"), (#"^\#(mods)class\s+(\w+)"#, "class"), (#"^\#(mods)interface\s+(\w+)"#, "interface"), (#"^\#(mods)enum\s+(\w+)"#, "enum"),
            (#"^\#(mods)type\s+(\w+)\s*(?:<[^>]*>)?\s*="#, "type"), (#"^\#(mods)(?:namespace|module)\s+([\w.]+)"#, "module"),
            (#"^\#(mods)(?:const|let|var)\s+(\w+)\s*(?::[^=]+)?=\s*(?:async\s+)?(?:\([^)]*\)|\w+)\s*(?::[^=]+)?=>"#, "function"),
            (#"^\#(mods)(?:const|let|var)\s+(\w+)\s*(?::[^=]+)?=\s*(?:async\s+)?function"#, "function"), (#"^\#(mods)(?:const|let|var)\s+(\w+)"#, "const")],
            members: [(#"^\#(mods)(\w+)\s*(?:<[^>]*>)?\s*\("#, "method"), (#"^\#(mods)(\w+)\s*[?!]?\s*(?::|=)"#, "property")], containers: ["class", "interface"], transparent: ["module"])
        let py = Lang(style: .indent, line: ["#"], block: nil, decls: [(#"^(?:async\s+)?def\s+(\w+)"#, "function"), (#"^class\s+(\w+)"#, "class")],
                      members: [(#"^(?:async\s+)?def\s+(\w+)"#, "method"), (#"^class\s+(\w+)"#, "class")], containers: ["class"])
        let go = Lang(style: .braces, line: ["//"], decls: [
            (#"^func\s+\([^)]*\)\s*(\w+)"#, "method"), (#"^func\s+(\w+)"#, "function"), (#"^type\s+(\w+)\s+(?:struct|interface)"#, "type"), (#"^type\s+(\w+)"#, "type"),
            (#"^(?:const|var)\s+(\w+)"#, "const")], containers: [])
        let java = Lang(style: .braces, line: ["//"], decls: [
            (#"^\#(mods)(?:class|record)\s+(\w+)"#, "class"), (#"^\#(mods)interface\s+(\w+)"#, "interface"), (#"^\#(mods)enum\s+(\w+)"#, "enum"), (#"^\#(mods)@interface\s+(\w+)"#, "annotation"),
            (#"^\#(mods)(?:object|trait)\s+(\w+)"#, "class"), (#"^\#(mods)fun\s+(?:<[^>]*>\s*)?(?:[\w.]+\.)?(\w+)\s*\("#, "function"), (#"^namespace\s+([\w.]+)"#, "module"),
            (#"^\#(mods)struct\s+(\w+)"#, "struct")],
            members: [(#"^\#(mods)fun\s+(?:<[^>]*>\s*)?(?:[\w.]+\.)?(\w+)\s*\("#, "method"), (#"^\#(mods)(?:[\w<>\[\],.?]+\s+)+(\w+)\s*\([^;]*$"#, "method"), (#"^\#(mods)(?:class|record|enum|interface)\s+(\w+)"#, "class")],
            containers: ["class", "interface", "enum", "struct"], transparent: ["module"])
        let c = Lang(style: .braces, line: ["//"], decls: [
            (#"^\#(mods)(?:class|struct)\s+(\w+)"#, "class"), (#"^\#(mods)enum\s+(?:class\s+)?(\w+)"#, "enum"), (#"^namespace\s+(\w+)"#, "module"),
            (#"^#define\s+(\w+)"#, "macro"), (#"^typedef\s+.*?(\w+)\s*;"#, "type"),
            (#"^\#(mods)(?:[\w:<>*&~]+\s+)+[*&]*([\w:~]+)\s*\([^;]*$"#, "function")],
            members: [(#"^\#(mods)(?:[\w:<>*&~]+\s+)*[*&]*([\w:~]+)\s*\([^;]*$"#, "method")], containers: ["class"], transparent: ["module"])
        let rb = Lang(style: .indent, line: ["#"], block: nil, decls: [(#"^def\s+(?:self\.)?(\w+[?!=]?)"#, "function"), (#"^class\s+(\w+)"#, "class"), (#"^module\s+(\w+)"#, "module")],
                      members: [(#"^def\s+(?:self\.)?(\w+[?!=]?)"#, "method"), (#"^class\s+(\w+)"#, "class")], containers: ["class", "module"])
        let php = Lang(style: .braces, line: ["//", "#"], decls: [
            (#"^\#(mods)function\s+&?(\w+)"#, "function"), (#"^\#(mods)(?:class)\s+(\w+)"#, "class"), (#"^\#(mods)interface\s+(\w+)"#, "interface"), (#"^\#(mods)trait\s+(\w+)"#, "trait")],
            members: [(#"^\#(mods)function\s+&?(\w+)"#, "method")], containers: ["class", "interface", "trait"])
        var t: [String: Lang] = [:]
        for e in ["rs"] { t[e] = rust }; for e in ["swift"] { t[e] = swift }
        for e in ["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"] { t[e] = ts }
        for e in ["py", "pyi"] { t[e] = py }; t["go"] = go
        for e in ["java", "kt", "kts", "cs", "scala"] { t[e] = java }
        for e in ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm"] { t[e] = c }
        t["rb"] = rb; t["php"] = php
        return t
    }()

    public static func supports(_ path: String) -> Bool { langs[PathRules.fileExtension(path, style: PathRules.native).lowercased()] != nil }
    static func lang(_ path: String) -> Lang? { langs[PathRules.fileExtension(path, style: PathRules.native).lowercased()] }

    /// Blanks comments and string/char literals (keeps line structure and columns).
    static func mask(_ source: String, _ l: Lang) -> [String] {
        var out: [String] = [], inBlock = false
        for raw in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let c = Array(raw); var o = [Character](repeating: " ", count: c.count); var i = 0, q: Character? = nil
            while i < c.count {
                if inBlock { if let b = l.block, c[i...].starts(with: Array(b.1)) { i += b.1.count; inBlock = false } else { i += 1 }; continue }
                if let qq = q { if c[i] == "\\" { i += 2; continue }; if c[i] == qq { q = nil }; i += 1; continue }
                if l.line.contains(where: { c[i...].starts(with: Array($0)) }) { break }
                if let b = l.block, c[i...].starts(with: Array(b.0)) { inBlock = true; i += b.0.count; continue }
                if c[i] == "\"" || c[i] == "`" || (c[i] == "'" && !(i > 0 && (c[i - 1].isLetter || c[i - 1].isNumber))) { q = c[i]; i += 1; continue }
                o[i] = c[i]; i += 1
            }
            out.append(String(o))
        }
        return out
    }

    static func firstMatch(_ patterns: [(String, String)], _ line: String) -> (String, String)? {
        for (p, kind) in patterns {
            guard let re = try? NSRegularExpression(pattern: p), let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  m.numberOfRanges > 1, let r = Range(m.range(at: m.numberOfRanges - 1), in: line) else { continue }
            let name = line[r].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return (kind, name) }
        }
        return nil
    }

    static func signature(_ line: String) -> String {
        var s = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        s = s.replacingOccurrences(of: "( ", with: "(").replacingOccurrences(of: ", )", with: ")").replacingOccurrences(of: " )", with: ")")
        if let b = s.firstIndex(of: "{") { s = String(s[..<b]) }
        while let l = s.last, "= {;:".contains(l) { s.removeLast() }
        return s.count > 160 ? String(s.prefix(160)) + "…" : s
    }

    public static func outline(path: String, source: String) -> [Symbol] {
        guard let l = lang(path) else { return [] }
        let masked = mask(source, l), original = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var out: [Symbol] = []
        var brace = 0, containerDepths: [Int] = [], transparentDepths: [Int] = []
        var indentContainers: [Int] = []                      // indentation columns of open classes (indent languages)
        var pendingContainer: (String, Bool)?                 // container header seen, `{` on a later line
        for (idx, line) in masked.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).count
            var depth: Int?
            if l.style == .indent {
                if !trimmed.isEmpty { while let last = indentContainers.last, indent <= last { indentContainers.removeLast() } }
                depth = indentContainers.isEmpty ? (indent == 0 ? 0 : nil) : (indent > indentContainers.last! ? 1 : nil)
                if indentContainers.count > 1 { depth = nil }
            } else {
                let transp = transparentDepths.count
                let effective = brace - transp
                if let top = containerDepths.last, brace == top + 1 { depth = 1 } else if effective <= 0 || (containerDepths.isEmpty && brace == transp) { depth = containerDepths.isEmpty ? 0 : nil }
                if containerDepths.isEmpty && brace == transparentDepths.count { depth = 0 }
            }
            if let d = depth, !trimmed.isEmpty {
                let table = d == 0 ? l.decls : l.members
                if let (kind, nameRaw) = firstMatch(table, trimmed), !(d == 1 && kind == "method" && jsKeywords.contains(nameRaw)) {
                    var name = nameRaw
                    if kind == "impl" { name = nameRaw.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                    let sig = signature(original[idx].trimmingCharacters(in: .whitespaces))
                    let pub = trimmed.hasPrefix("pub") || trimmed.hasPrefix("export") || (d == 1 && !trimmed.hasPrefix("private") && !trimmed.hasPrefix("fileprivate") && !trimmed.hasPrefix("protected"))
                        || (d == 0 && !trimmed.hasPrefix("private") && !trimmed.hasPrefix("fileprivate") && ["go", "py", "rb", "swift", "java", "kt", "cs", "php", "c", "cpp", "h"].contains(PathRules.fileExtension(path, style: PathRules.native).lowercased()) && l.style == .indent)
                    out.append(Symbol(kind: kind, name: name, signature: sig, line: idx + 1, depth: d, isPublic: pub))
                    if d == 0 && l.containers.contains(kind) {
                        if l.style == .indent { indentContainers.append(indent) }
                        else if line.contains("{") { containerDepths.append(brace) } else { pendingContainer = (kind, false) }
                    }
                    if d == 0 && l.transparent.contains(kind) && l.style == .braces && line.contains("{") { transparentDepths.append(brace) }
                }
            }
            if pendingContainer != nil, line.contains("{"), containerDepths.isEmpty || containerDepths.last! < brace { containerDepths.append(brace); pendingContainer = nil }
            // brace accounting
            for ch in line { if ch == "{" { brace += 1 } else if ch == "}" {
                brace = max(0, brace - 1)
                if let t = containerDepths.last, brace == t { containerDepths.removeLast() }
                if let t = transparentDepths.last, brace == t { transparentDepths.removeLast() }
            } }
        }
        return out
    }

    /// Identifier occurrences (1-based line, column) outside comments and strings.
    public static func occurrences(path: String, source: String, name: String) -> [(Int, Int)] {
        guard let l = lang(path), !name.isEmpty, source.contains(name) else { return [] }
        var out: [(Int, Int)] = []
        let re = try! NSRegularExpression(pattern: #"(?<![\w$])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w$])"#)
        for (i, line) in mask(source, l).enumerated() where line.contains(name) {
            for m in re.matches(in: line, range: NSRange(line.startIndex..., in: line)) { out.append((i + 1, m.range.location + 1)) }
        }
        return out
    }
}

extension BuiltinTools {
    public static func outlineTool(_ ws: Workspace) -> Tool {
        Tool("outline", "List a source file's declarations (functions, types, methods, …) with line numbers and signatures; cheaper than reading the whole file. Works for Rust, Swift, TypeScript/JavaScript, Python, Go, Java/Kotlin/C#/Scala, C/C++/Objective-C, Ruby and PHP.",
             parameters: .object(["path": .string("File path")])) { (a: JSON) in
            let req = a["path"]?.string ?? ""
            let url = try await ws.resolveAccess(req, reason: "The model wants to outline \(req), which is outside the workspace.")
            guard Symbols.supports(url.path) else { return "\(req): no symbols (outline supports Rust, Swift, TypeScript, JavaScript, Python, Go, Java/Kotlin/C#, C/C++, Ruby, PHP); use read_file." }
            let source = FileKit.normalize(try Data(contentsOf: url))
            ToolInstructions.current?.observe([url.deletingLastPathComponent()], in: ws.root)
            let syms = Symbols.outline(path: url.path, source: source)
            if syms.isEmpty { return "\(req): no declarations found." }
            return "\(req) (\(syms.count) declarations; line: signature)\n" + syms.map { String(repeating: " ", count: $0.depth == 0 ? 2 : 6) + "\($0.line): \($0.signature)\n" }.joined()
        }
    }

    public static func findSymbolTool(_ ws: Workspace) -> Tool {
        Tool("find_symbol", "Find where an identifier is defined and referenced across the workspace's source files (any supported language). Returns definition lines with signatures and referencing lines.",
             parameters: .object(["name": .string("A single identifier"), "path": .optional(.string("Directory or file, default workspace root"))])) { (a: JSON) in
            let name = (a["name"]?.string ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }) else { throw FileKit.Err("find_symbol name must be a single identifier") }
            let base = try await ws.resolveAccess(a["path"]?.string ?? ".", reason: "The model wants to search symbols outside the workspace.")
            var files: [URL] = []
            func collect(_ u: URL) {
                if FileKit.isLink(u) { return }
                if FileKit.isDir(u) { if files.count < 10_000 { for c in FileKit.entries(u) where !FileKit.ignoredDirs.contains(c.lastPathComponent) { collect(c) } } }
                else if Symbols.supports(u.path) { files.append(u) }
            }
            collect(base)
            var defs: [String] = [], refs: [String] = [], defCount = 0, refFiles = 0, truncated = false
            for f in files.sorted(by: { $0.path < $1.path }) {
                guard let d = try? Data(contentsOf: f), d.count <= 2_097_152, !d.contains(0) else { continue }
                let src = FileKit.normalize(d)
                guard src.contains(name) else { continue }
                let shown = FileKit.rel(ws, f)
                let fileDefs = Symbols.outline(path: f.path, source: src).filter { $0.name == name }
                for s in fileDefs { defCount += 1; if defs.count < 20 { defs.append("  \(shown):\(s.line)  \(s.signature)") } else { truncated = true } }
                let defLines = Set(fileDefs.map(\.line)), lines = src.components(separatedBy: "\n")
                var seen = Set<Int>(), added = false
                for (ln, _) in Symbols.occurrences(path: f.path, source: src, name: name) where !defLines.contains(ln) && seen.insert(ln).inserted {
                    if refs.count < 40 { refs.append("  \(shown):\(ln)  \(String(lines[ln - 1].trimmingCharacters(in: .whitespaces).prefix(140)))"); added = true } else { truncated = true }
                }
                if added { refFiles += 1 }
            }
            var out = "Definitions of \(name) (\(defCount)):\n" + (defCount == 0 ? "  none found in supported sources\n" : defs.joined(separator: "\n") + "\n")
            out += "References (\(refs.count) lines in \(refFiles) files):\n" + (refs.isEmpty ? "" : refs.joined(separator: "\n") + "\n")
            if truncated { out += "Results truncated; narrow with path.\n" }
            return out
        }
    }
}
