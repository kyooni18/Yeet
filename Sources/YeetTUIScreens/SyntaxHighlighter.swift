/// Colours one line of a fenced code block by token: a small scanner per language family (C-like, Python and shell-like,
/// JSON and config, diff) rather than a grammar. Lines are read one at a time, so a block comment or a string that spans
/// lines colours only its first line. A language it does not know comes back in the base style.
enum SyntaxHighlighter {
    typealias Style = ScreenLine.Style

    enum Family {
        case cLike(keywords: Set<String>)
        case hashComment(keywords: Set<String>)
        case data
        case diff
    }

    static func family(for language: String) -> Family? {
        switch language.lowercased() {
        case "swift":
            return .cLike(keywords: swift)
        case "rust", "rs":
            return .cLike(keywords: rust)
        case "ts", "tsx", "typescript", "js", "jsx", "javascript", "mjs", "cjs":
            return .cLike(keywords: script)
        case "go", "golang":
            return .cLike(keywords: go)
        case "c", "h", "cpp", "c++", "cc", "hpp", "objc", "objective-c", "java", "kotlin", "kt", "cs", "csharp", "zig", "dart", "scala":
            return .cLike(keywords: cFamily)
        case "python", "py":
            return .hashComment(keywords: python)
        case "sh", "bash", "zsh", "shell", "fish", "console":
            return .hashComment(keywords: shell)
        case "ruby", "rb":
            return .hashComment(keywords: ruby)
        case "json", "jsonc", "yaml", "yml", "toml", "ini":
            return .data
        case "diff", "patch":
            return .diff
        default:
            return nil
        }
    }

    /// The spans of `line` in `language`, each on the base style's background.
    static func spans(_ line: String, language: String, base: Style) -> [ScreenLine] {
        guard !line.isEmpty, let family = family(for: language) else { return [ScreenLine(line, base)] }
        func styled(_ role: Style.Foreground) -> Style {
            var style = base
            style.foreground = role
            return style
        }
        switch family {
        case .diff:
            let role: Style.Foreground? = line.hasPrefix("+") ? .diffAdd : line.hasPrefix("-") ? .diffDel
                : line.hasPrefix("@@") ? .accent : nil
            return [ScreenLine(line, role.map(styled) ?? base)]
        case .cLike(let keywords):
            return tokenize(line, keywords: keywords, lineComment: ["/", "/"], hash: false, styled: styled, base: base)
        case .hashComment(let keywords):
            return tokenize(line, keywords: keywords, lineComment: nil, hash: true, styled: styled, base: base)
        case .data:
            return tokenize(line, keywords: data, lineComment: ["/", "/"], hash: true, styled: styled, base: base)
        }
    }

    private static func tokenize(_ line: String, keywords: Set<String>, lineComment: [Character]?, hash: Bool,
                                 styled: (Style.Foreground) -> Style, base: Style) -> [ScreenLine] {
        let chars = Array(line)
        var spans: [ScreenLine] = []
        func emit(_ range: Range<Int>, _ style: Style) {
            guard !range.isEmpty else { return }
            let text = String(chars[range])
            if let last = spans.last, last.style == style {
                spans[spans.count - 1] = ScreenLine(last.text + text, style)
            } else {
                spans.append(ScreenLine(text, style))
            }
        }
        var index = 0
        while index < chars.count {
            let current = chars[index]
            let rest = chars.count - index
            // Comments run to the end of the line.
            if let marker = lineComment, rest >= 2, chars[index] == marker[0], chars[index + 1] == marker[1] {
                emit(index..<chars.count, styled(.comment))
                break
            }
            if lineComment != nil, rest >= 2, current == "/", chars[index + 1] == "*" {
                var end = index + 2
                while end + 1 < chars.count, !(chars[end] == "*" && chars[end + 1] == "/") { end += 1 }
                end = min(chars.count, end + 2)
                emit(index..<end, styled(.comment))
                index = end
                continue
            }
            if hash, current == "#", index == 0 || chars[index - 1].isWhitespace {
                emit(index..<chars.count, styled(.comment))
                break
            }
            if current == "\"" || current == "'" || current == "`" {
                var end = index + 1
                while end < chars.count, chars[end] != current {
                    end += chars[end] == "\\" ? 2 : 1
                }
                end = min(chars.count, end + 1)
                // A key in JSON or YAML reads as a name, its value as a string.
                let isKey = keywords == data && chars[end...].first(where: { !$0.isWhitespace }) == ":"
                emit(index..<end, styled(isKey ? .function : .string))
                index = end
                continue
            }
            if current.isNumber || (current == "." && rest > 1 && chars[index + 1].isNumber),
               index == 0 || !isIdentifier(chars[index - 1]) {
                var end = index + 1
                while end < chars.count, chars[end].isLetter || chars[end].isNumber || chars[end] == "." || chars[end] == "_" {
                    end += 1
                }
                emit(index..<end, styled(.number))
                index = end
                continue
            }
            if isIdentifierStart(current) {
                var end = index + 1
                while end < chars.count, isIdentifier(chars[end]) { end += 1 }
                let word = String(chars[index..<end])
                let next = chars[end...].first
                let style: Style
                if keywords.contains(word) {
                    style = styled(.keyword)
                } else if next == "(" {
                    style = styled(.function)
                } else if word.first?.isUppercase == true, word.count > 1 {
                    style = styled(.type)
                } else {
                    style = base
                }
                emit(index..<end, style)
                index = end
                continue
            }
            emit(index..<index + 1, current.isPunctuation || current.isSymbol ? styled(.punctuation) : base)
            index += 1
        }
        return spans
    }

    private static func isIdentifierStart(_ character: Character) -> Bool {
        character.isLetter || character == "_" || character == "$" || character == "@"
    }

    private static func isIdentifier(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }

    // MARK: Keywords

    private static let swift: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "default",
        "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final", "for", "func",
        "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "mutating", "nil", "nonisolated", "open",
        "operator", "override", "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self", "some",
        "static", "struct", "subscript", "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "where",
        "while", "@MainActor", "@escaping", "@Sendable", "@discardableResult", "@available", "@objc",
    ]
    private static let rust: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for",
        "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static",
        "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while",
    ]
    private static let script: Set<String> = [
        "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do", "else", "enum",
        "export", "extends", "false", "finally", "for", "from", "function", "if", "implements", "import", "in", "instanceof",
        "interface", "let", "new", "null", "of", "private", "protected", "public", "readonly", "return", "static", "super",
        "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void", "while", "yield",
    ]
    private static let go: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "false", "for", "func", "go",
        "goto", "if", "import", "interface", "map", "nil", "package", "range", "return", "select", "struct", "switch", "true",
        "type", "var",
    ]
    private static let cFamily: Set<String> = [
        "auto", "bool", "break", "case", "catch", "char", "class", "const", "continue", "default", "delete", "do", "double",
        "else", "enum", "extends", "extern", "false", "final", "float", "for", "fun", "if", "import", "include", "int",
        "interface", "long", "namespace", "new", "null", "nullptr", "override", "package", "private", "protected", "public",
        "return", "short", "signed", "sizeof", "static", "struct", "switch", "template", "this", "throw", "true", "try",
        "typedef", "union", "unsigned", "using", "val", "var", "virtual", "void", "volatile", "while",
    ]
    private static let python: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except",
        "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or",
        "pass", "raise", "return", "self", "True", "try", "while", "with", "yield",
    ]
    private static let shell: Set<String> = [
        "case", "do", "done", "elif", "else", "esac", "exit", "export", "fi", "for", "function", "if", "in", "local",
        "return", "set", "then", "until", "while", "echo", "cd", "sudo",
    ]
    private static let ruby: Set<String> = [
        "begin", "class", "def", "do", "else", "elsif", "end", "ensure", "false", "if", "in", "module", "nil", "require",
        "rescue", "return", "self", "then", "true", "unless", "until", "when", "while", "yield",
    ]
    private static let data: Set<String> = ["true", "false", "null", "yes", "no", "on", "off"]
}
