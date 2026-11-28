import Foundation

/// Shell command classifier ported from Yeet's `shell/policy` (spec Ch06 §3). The tree-sitter-bash parser is
/// replaced by a small hand-written tokenizer: quotes, `$(…)`/backticks/`<(…)` (recursed), `;|&` separators,
/// redirections and heredocs. Anything it cannot parse marks the script `incomplete` (→ treated conservatively).
public enum ShellPolicy {
    struct Word { var text: String; var literal: Bool }
    struct Command { var words: [Word]; var stdin: String? }
    struct Script { var commands: [Command] = []; var incomplete = false; var writesFiles = false }

    // MARK: Tables

    static let writeExecutables: Set<String> = ["rm", "mv", "cp", "mkdir", "rmdir", "touch", "truncate", "tee", "install", "ln", "chmod", "chown", "chgrp", "chflags", "xattr", "patch", "ed", "ex", "vi", "vim", "nvim", "nano", "emacs", "del", "erase", "copy", "move", "md", "rd", "ren", "rename", "remove-item", "move-item", "copy-item", "new-item", "set-content", "add-content", "clear-content", "rename-item", "set-item", "out-file"]
    static let gitMutating: Set<String> = ["add", "am", "apply", "branch", "checkout", "cherry-pick", "clean", "clone", "commit", "config", "fetch", "gc", "init", "merge", "mv", "pull", "push", "rebase", "reset", "restore", "revert", "rm", "stash", "submodule", "switch", "tag", "worktree"]
    static let dependencyTools: Set<String> = ["npm", "pnpm", "yarn", "bun", "cargo", "pip", "pip3", "gem", "brew"]
    static let dependencyMutating: Set<String> = ["add", "install", "uninstall", "remove", "rm", "update", "upgrade", "link", "unlink", "publish", "pack", "prune", "dedupe"]
    static let wrappers: [String: Set<String>] = [
        "command": [], "exec": ["-a"], "nohup": [], "time": [], "builtin": [],
        "env": ["-u", "-C", "--unset", "--chdir"], "nice": ["-n"],
        "sudo": ["-u", "-g", "-C", "-D", "-h", "-p", "-U"], "doas": ["-u", "-g", "-C", "-D", "-h", "-p", "-U"],
        "timeout": ["-s", "-k", "--signal", "--kill-after"], "xargs": ["-I", "-n", "-L", "-P", "-d", "-E", "-s", "-a"],
        "stdbuf": ["-i", "-o", "-e"]]
    static let readers: Set<String> = ["cat", "head", "tail", "grep", "ls", "tree", "pwd", "stat", "wc", "file", "ps", "pgrep", "lsof", "shasum", "sha256sum", "md5", "which", "test", "[", "uname", "sw_vers", "echo", "printf", "true", "type"]
    static let keywords: Set<String> = ["if", "then", "else", "elif", "fi", "do", "done", "while", "until", "for", "case", "esac", "in", "function", "select", "{", "}", "!", "time"]

    // MARK: Public API

    /// Approval rule used by `run_shell`: `.denylist` (Yeet-compatible) flags known-mutating operations;
    /// `.allowlist` additionally requires approval for anything that is not a recognised read-only inspection.
    public enum Mode: Sendable { case denylist, allowlist }

    /// First operation needing approval (e.g. `rm`, `git push`, `npm install`, `sed -i`), or nil.
    public static func restrictedOperation(_ command: String) -> String? { restricted(command, 0) }

    /// True iff the command only inspects (no writes, every command is a known reader).
    public static func isReadOnlyInspection(_ command: String) -> Bool {
        let s = parse(command)
        return !s.incomplete && !s.writesFiles && !s.commands.isEmpty && s.commands.allSatisfy { isReader($0.words) }
    }

    /// True when the command is only allowed prefixes of the saved rules, with no file writes and no leading assignments
    /// (Yeet `allowed_by_command_rules`). A rule must match the words of one command exactly, literally.
    public static func allowedByRule(_ command: String, _ rules: Set<[String]>) -> Bool {
        guard !rules.isEmpty else { return false }
        let s = parse(command)
        guard !s.incomplete, !s.writesFiles, !s.commands.isEmpty else { return false }
        return s.commands.allSatisfy { c in
            if let first = c.words.first, isAssignment(first.text) { return false }
            return rules.contains { rule in
                rule.count <= c.words.count && zip(rule, c.words).allSatisfy { $0 == $1.text && $1.literal }
            }
        }
    }

    // MARK: Classification

    static func restricted(_ command: String, _ depth: Int) -> String? {
        if depth >= 32 { return "nested shell command" }
        let s = parse(command)
        for c in s.commands { if let r = classify(c.words, c.stdin, depth) { return r } }
        if s.incomplete {
            for seg in splitSegments(command) {
                let words = commandWords(seg).map { Word(text: $0, literal: true) }
                if let r = classify(words, nil, depth) { return r }
            }
        }
        return nil
    }

    static func isSearchCommand(_ c: String) -> Bool {
        let w = commandWords(c)
        guard let f = w.first else { return false }
        return ["grep", "egrep", "fgrep", "rg"].contains(f) || (f == "git" && w.dropFirst().first == "grep")
    }

    static func isAssignment(_ w: String) -> Bool {
        guard let eq = w.firstIndex(of: "="), eq != w.startIndex else { return false }
        let name = w[..<eq]
        return name.first.map { $0.isLetter || $0 == "_" } == true && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// Command name for policy lookup: the last path component, lowercased. Windows also drops a `.exe` suffix.
    static func base(_ s: String, style: PathRules.Style = PathRules.native) -> String {
        var name = PathRules.leaf(s, style: style).lowercased()
        if style == .windows, name.hasSuffix(".exe") { name.removeLast(4) }
        return name
    }

    static func executableIndex(_ words: [Word]) -> Int? {
        var i = 0
        while i < words.count, isAssignment(words[i].text) { i += 1 }
        while i < words.count {
            let name = base(words[i].text)
            guard let valued = wrappers[name] else { return i }
            if name == "command", i + 1 < words.count, ["-v", "-V"].contains(words[i + 1].text) { return nil }
            i += 1
            var skippedDuration = false
            while i < words.count {
                let w = words[i].text
                if valued.contains(w) { i += 2; continue }
                if w.hasPrefix("-"), w.count > 1 { i += 1; continue }
                if name == "env", isAssignment(w) { i += 1; continue }
                if name == "timeout", !skippedDuration { skippedDuration = true; i += 1; continue }
                break
            }
        }
        return nil
    }

    static func classify(_ words: [Word], _ stdin: String?, _ depth: Int) -> String? {
        // `env -S` / `--split-string` re-parses a string as a command line: not analysable here.
        if let e = words.firstIndex(where: { base($0.text) == "env" }),
           words[(e + 1)...].contains(where: { $0.text == "-S" || $0.text.hasPrefix("--split-string") || ($0.text.hasPrefix("-") && !$0.text.hasPrefix("--") && $0.text.contains("S")) }) { return "env -S" }
        // Environment overrides that make git/pagers/linkers run programs (also via `env VAR=…`).
        if words.contains(where: { isAssignment($0.text) && dangerousEnv($0.text) }) { return "environment override" }
        guard let idx = executableIndex(words) else { return nil }
        // Fail closed on executables decided at run time (`$cmd`, `$'…'`, `` `x` ``, `{rm,x}`, globs).
        if !words[idx].literal || words[idx].text.contains(where: { "{*?[".contains($0) }) { return "dynamic command" }
        let exe = base(words[idx].text)
        let args = Array(words[(idx + 1)...]).map(\.text)
        if writeExecutables.contains(exe) { return exe }
        switch exe {
        case "sed":
            if args.contains(where: { $0 == "--in-place" || $0.hasPrefix("--in-place=") || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("i")) }) { return "sed -i" }
            if sedUnsafe(args) { return "sed with file-writing or command script" }
        case "git":
            if args == ["branch", "--show-current"] { return nil }
            // `-c`/`--config-env` can define aliases or core.pager/core.sshCommand that run arbitrary programs.
            if args.contains(where: { $0 == "-c" || $0.hasPrefix("--config-env") || ($0.hasPrefix("-c") && $0.count > 2 && !$0.hasPrefix("--")) }) { return "git -c" }
            var i = 0
            while i < args.count {
                let a = args[i]
                if a.hasPrefix("-") { i += ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path"].contains(a) ? 2 : 1; continue }
                if gitMutating.contains(a.lowercased()) { return "git \(a.lowercased())" }
                break
            }
        case "find":
            if args.contains("-delete") { return "find -delete" }
            var i = 0
            while i < args.count {
                if ["-exec", "-execdir", "-ok", "-okdir"].contains(args[i]) {
                    var j = i + 1, sub: [Word] = []
                    while j < args.count, args[j] != ";", args[j] != "+" { sub.append(Word(text: args[j], literal: true)); j += 1 }
                    if let r = classify(sub, nil, depth + 1) { return r }
                    i = j
                }
                i += 1
            }
        case "eval":
            return restricted(args.joined(separator: " "), depth + 1)
        case "sh", "bash", "zsh", "dash", "ksh":
            for i in 0..<args.count where args[i].hasPrefix("-") && !args[i].hasPrefix("--") && args[i].contains("c") && i + 1 < args.count {
                return restricted(args[i + 1], depth + 1)
            }
            if args.allSatisfy({ $0.hasPrefix("-") }) {
                if let stdin { return restricted(stdin, depth + 1) }
                return "\(exe) reading commands from stdin"      // e.g. `curl … | sh`
            }
            return "\(exe) running a script file"
        case "python", "python3", "node", "ruby", "perl", "php", "lua", "deno", "bun", "osascript":
            // Interpreters run arbitrary code however they are invoked (-c/-e clusters, `--eval=`, script files, stdin).
            if !args.allSatisfy({ ["--version", "-v", "-V", "--help", "-h"].contains($0) }) || args.isEmpty { return "\(exe) interpreter" }
        case "awk", "gawk", "mawk":
            if awkUnsafe(args) { return "awk running commands" }
        default: break
        }
        if dependencyTools.contains(exe), let sub = args.first(where: { !$0.hasPrefix("-") }), dependencyMutating.contains(sub) { return "\(exe) \(sub)" }
        return nil
    }

    static func dangerousEnv(_ assignment: String) -> Bool {
        let name = assignment.prefix(while: { $0 != "=" }).uppercased()
        return name.hasPrefix("GIT_") || name.hasPrefix("LD_") || name.hasPrefix("DYLD_") || ["PAGER", "MANPAGER", "EDITOR", "VISUAL", "PATH", "BASH_ENV", "ENV", "PROMPT_COMMAND", "IFS", "SHELLOPTS", "BASHOPTS", "RIPGREP_CONFIG_PATH", "LESSOPEN", "NODE_OPTIONS", "PYTHONSTARTUP", "PYTHONPATH"].contains(name)
    }

    static func awkUnsafe(_ args: [String]) -> Bool {
        args.contains { $0 == "-f" || $0.hasPrefix("--file") || $0.hasPrefix("-f") && $0.count > 2 && !$0.hasPrefix("--")
            || $0.contains(">") || $0.contains("|") || $0.contains("getline")
            || $0.range(of: #"system\s*\("#, options: .regularExpression) != nil }
    }

    static func sedUnsafe(_ args: [String]) -> Bool {
        args.contains { $0.hasPrefix("--in-place") || $0.hasPrefix("--file") || ($0.hasPrefix("-") && !$0.hasPrefix("--") && ($0.contains("i") || $0.contains("f")))
            || (!$0.hasPrefix("-") && $0.range(of: #"(^|[;{}\n\s0-9$,/!])[weWrR]\b|/[a-zA-Z]*[we][a-zA-Z]*($|[;}\s])"#, options: .regularExpression) != nil) }
    }

    static func isReader(_ words: [Word]) -> Bool {
        if words.contains(where: { isAssignment($0.text) }) { return false }       // env overrides are never "read-only"
        let w = words.map(\.text)
        guard let first = w.first else { return true }
        let exe = base(first), args = Array(w.dropFirst())
        if readers.contains(exe) { return true }
        switch exe {
        case "sed": return !sedUnsafe(args)
        case "awk", "gawk", "mawk": return !awkUnsafe(args)
        case "rg": return !args.contains { $0.hasPrefix("--pre") || $0 == "-z" || $0.hasPrefix("--search-zip") || $0.hasPrefix("--hostname-bin") }
        case "find": return !args.contains { ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"].contains($0) }
        case "git":
            guard let sub = args.first, ["status", "diff", "log", "show", "rev-parse", "ls-files", "ls-tree", "grep"].contains(sub) else { return false }
            // git accepts abbreviated long options and clustered short ones: match by prefix / cluster, not equality.
            let badLong = ["--output", "--ext-diff", "--textconv", "--open-files-in-pager", "--exec-path", "--upload-pack", "--config-env", "--paginate", "--no-index"]
            for a in args.dropFirst() {
                if a == "--" { break }
                if a.hasPrefix("--") { let n = String(a.dropFirst(2).prefix { $0 != "=" }); if !n.isEmpty, badLong.contains(where: { $0.dropFirst(2).hasPrefix(n) }) { return false } }
                else if a.hasPrefix("-"), a.dropFirst().contains(where: { $0 == "O" || $0 == "c" }) { return false }
            }
            return true
        case "command": return args.first == "-v"
        default: return false
        }
    }

    // MARK: Segment / word splitting (used when parsing is incomplete)

    static func splitSegments(_ s: String) -> [String] {
        var out: [String] = [], cur = "", q: Character? = nil, esc = false
        for c in s {
            if esc { cur.append(c); esc = false; continue }
            if c == "\\" && q != "'" { cur.append(c); esc = true; continue }
            if let qq = q { cur.append(c); if c == qq { q = nil }; continue }
            if c == "'" || c == "\"" { q = c; cur.append(c); continue }
            if ";|&\n\r".contains(c) { out.append(cur); cur = ""; continue }
            cur.append(c)
        }
        out.append(cur)
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func commandWords(_ s: String) -> [String] {
        var out: [String] = [], cur = "", q: Character? = nil, esc = false, has = false
        for c in s {
            if esc { cur.append(c); esc = false; continue }
            if c == "\\" && q != "'" { esc = true; has = true; continue }
            if let qq = q { if c == qq { q = nil } else { cur.append(c) }; continue }
            if c == "'" || c == "\"" { q = c; has = true; continue }
            if c.isWhitespace { if has { out.append(cur); cur = ""; has = false }; continue }
            cur.append(c); has = true
        }
        if has { out.append(cur) }
        return out
    }

    // MARK: Tokenizer / parser

    static func parse(_ src: String) -> Script {
        var script = Script()
        parseInto(&script, Array(src))
        return script
    }

    /// Index of the `)` matching an already-consumed `(` at `from`, honoring quotes; nil if unbalanced.
    static func matchParen(_ c: [Character], _ from: Int) -> Int? {
        var depth = 1, i = from, q: Character? = nil
        while i < c.count {
            let ch = c[i]
            if ch == "\\" , q != "'" { i += 2; continue }
            if let qq = q { if ch == qq { q = nil } }
            else if ch == "'" || ch == "\"" { q = ch }
            else if ch == "(" { depth += 1 }
            else if ch == ")" { depth -= 1; if depth == 0 { return i } }
            i += 1
        }
        return nil
    }

    static func parseInto(_ script: inout Script, _ c: [Character]) {
        var words: [Word] = [], assignments = 0
        var cur = "", has = false, literal = true
        var stdin: String?
        var pendingHeredocs: [String] = []
        var heredocBodies: [String] = []
        var i = 0

        func endWord() { if has { words.append(Word(text: cur, literal: literal)) }; cur = ""; has = false; literal = true }
        func endCommand() {
            endWord()
            var w = words
            while let f = w.first, keywords.contains(f.text) { w.removeFirst() }
            if !w.isEmpty { script.commands.append(Command(words: w, stdin: stdin)) }
            words = []; assignments = 0; stdin = nil
        }
        func sub(_ inner: [Character]) { parseInto(&script, inner) }

        func readRedirectTarget(from j: Int) -> (String, Bool, Int) {      // word after a redirection operator
            var k = j; while k < c.count, c[k] == " " || c[k] == "\t" { k += 1 }
            var t = "", lit = true, q: Character? = nil
            while k < c.count {
                let ch = c[k]
                if let qq = q { if ch == qq { q = nil } else { t.append(ch) }; k += 1; continue }
                if ch == "'" || ch == "\"" { q = ch; k += 1; continue }
                if ch == "$" || ch == "`" { lit = false }
                if ch.isWhitespace || ";|&<>()".contains(ch) { break }
                t.append(ch); k += 1
            }
            return (t, lit, k)
        }

        while i < c.count {
            let ch = c[i]
            switch ch {
            case "\\":
                if i + 1 < c.count { if c[i + 1] != "\n" { cur.append(c[i + 1]); has = true }; i += 2 } else { script.incomplete = true; i += 1 }
            case "'":
                guard let end = c[(i + 1)...].firstIndex(of: "'") else { script.incomplete = true; i = c.count; break }
                cur += String(c[(i + 1)..<end]); has = true; i = end + 1
            case "\"":
                var j = i + 1; has = true; var closed = false
                while j < c.count {
                    let d = c[j]
                    if d == "\\", j + 1 < c.count { if "\"\\$`".contains(c[j + 1]) { cur.append(c[j + 1]) } else if c[j + 1] != "\n" { cur.append(d); cur.append(c[j + 1]) }; j += 2; continue }
                    if d == "\"" { closed = true; break }
                    if d == "$", j + 1 < c.count, c[j + 1] == "(", let e = matchParen(c, j + 2) { sub(Array(c[(j + 2)..<e])); cur += String(c[j...e]); literal = false; j = e + 1; continue }
                    if d == "$" || d == "`" { literal = false }
                    cur.append(d); j += 1
                }
                if !closed { script.incomplete = true }
                i = closed ? j + 1 : c.count
            case "$":
                literal = false; has = true
                if i + 1 < c.count, c[i + 1] == "(" {
                    if let e = matchParen(c, i + 2) { sub(Array(c[(i + 2)..<e])); cur += String(c[i...e]); i = e + 1 }
                    else { script.incomplete = true; i = c.count }
                } else { cur.append(ch); i += 1 }
            case "`":
                literal = false; has = true
                if let e = c[(i + 1)...].firstIndex(of: "`") { sub(Array(c[(i + 1)..<e])); cur += String(c[i...e]); i = e + 1 }
                else { script.incomplete = true; i = c.count }
            case "<", ">":
                if i + 1 < c.count, c[i + 1] == "(" {           // process substitution
                    if let e = matchParen(c, i + 2) { sub(Array(c[(i + 2)..<e])); cur += String(c[i...e]); literal = false; has = true; i = e + 1 }
                    else { script.incomplete = true; i = c.count }
                    break
                }
                if has, cur.allSatisfy(\.isNumber) { cur = ""; has = false }   // fd prefix such as 2>
                else { endWord() }
                var op = String(ch); var j = i + 1
                while j < c.count, "<>&|".contains(c[j]), op.count < 3 { op.append(c[j]); j += 1 }
                if op == "<<" || op == "<<-" {
                    let (delim, _, k) = readRedirectTarget(from: j)
                    pendingHeredocs.append(delim); i = k; if delim.isEmpty { script.incomplete = true }
                    break
                }
                let (target, lit, k) = readRedirectTarget(from: j)
                if op == "<<<" { stdin = target }
                else if op.contains(">") {
                    let fdDup = (op == ">&" || op == "<&") && (target == "-" || target.allSatisfy(\.isNumber))
                    if !(lit && target == "/dev/null") && !fdDup { script.writesFiles = true }
                }
                i = k
            case "\n":
                endCommand(); i += 1
                if !pendingHeredocs.isEmpty {
                    for d in pendingHeredocs {
                        var body: [String] = [], found = false
                        while i < c.count {
                            var j = i; while j < c.count, c[j] != "\n" { j += 1 }
                            let line = String(c[i..<j]); i = min(j + 1, c.count)
                            if line.trimmingCharacters(in: .whitespaces) == d { found = true; break }
                            body.append(line)
                        }
                        if !found { script.incomplete = true }
                        heredocBodies.append(body.joined(separator: "\n"))
                    }
                    if let first = heredocBodies.first, let last = script.commands.indices.last { script.commands[last].stdin = first }
                    pendingHeredocs = []; heredocBodies = []
                }
            case ";", "&", "|", "(", ")":
                endCommand(); i += 1
                if (ch == "&" || ch == "|") , i < c.count, c[i] == ch { i += 1 }
            case " ", "\t", "\r":
                endWord(); i += 1
            case "#" where !has:
                while i < c.count, c[i] != "\n" { i += 1 }
            default:
                cur.append(ch); has = true; i += 1
            }
        }
        if !pendingHeredocs.isEmpty { script.incomplete = true }
        endCommand()
    }
}
