import Foundation

/// One rendered Markdown line: its styled spans in order, and whether its first span sits on a code panel. The span
/// boundaries matter to the wrap, which breaks a line at each run of text in a span.
struct MarkdownLine: Equatable {
    var spans: [ScreenLine]
    var panel = false

    init(spans: [ScreenLine], panel: Bool = false) {
        self.spans = spans
        self.panel = panel
    }

    var text: String { spans.map(\.text).joined() }
}

/// An assistant's Markdown, laid out the way the Rust `markdown_lines_fit` draws it: headings with a marker, bullets,
/// quotes, rules, tables, fenced code panels with their language label, and inline emphasis, code and links, each in its
/// own style.
enum Markdown {
    typealias Style = ScreenLine.Style

    static let markerStyle = Style(.accent)
    static let codeStyle = Style(.text, on: .code)
    static let inlineCodeStyle = Style(.accentHot, on: .code)
    static let labelStyle = Style(.muted, on: .code, italic: true)
    static let ruleStyle = Style(.border)
    static let quoteStyle = Style(.dim, italic: true)

    /// The rows a session's assistant text takes at `width`, as the Rust session view wraps it, each a run of styled spans.
    /// Code panels keep their background but wrap as prose.
    static func sessionRows(_ content: String, width: Int) -> [[ScreenLine]] {
        lines(content, width: width).flatMap { line -> [[ScreenLine]] in
            var plain = line
            plain.panel = false
            return wrap(plain, width: width)
        }
    }

    /// The parsed lines of one text at one width. A transcript redraws on every key, so a reply is parsed once and reused.
    private final class LinesBox {
        let lines: [MarkdownLine]
        init(_ lines: [MarkdownLine]) { self.lines = lines }
    }
    // NSCache is thread-safe; the annotation tells strict concurrency so.
    nonisolated(unsafe) private static let memo = NSCache<NSString, LinesBox>()

    static func lines(_ content: String, width: Int) -> [MarkdownLine] {
        let key = "\(width)\u{1}\(content)" as NSString
        if let hit = memo.object(forKey: key) { return hit.lines }
        let parsed = parse(content, width: width)
        memo.setObject(LinesBox(parsed), forKey: key)
        return parsed
    }

    private static func parse(_ content: String, width: Int) -> [MarkdownLine] {
        // Models write HTML line breaks into their replies. A `<br>` reads as the line break it is, not as the raw tag.
        let broken = content.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        let source = broken.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var lines: [MarkdownLine] = []
        var index = 0
        while index < source.count {
            let line = source[index]

            if let fence = openingFence(line) {
                let indent = leadingWhitespace(line)
                index += 1
                let bodyStart = index
                while index < source.count && !isClosingFence(source[index], marker: fence.marker, minimum: fence.length) {
                    index += 1
                }
                let body = Array(source[bodyStart..<index])
                // Skip the closing fence; an unfinished (streaming) block simply ends.
                index += 1
                lines += codeBlock(fenceIndent: indent, label: fenceLabel(fence.info), body: body, width: width)
                continue
            }

            if index + 1 < source.count {
                if let level = setextHeadingLevel(source[index + 1]) {
                    lines.append(heading(level, trim(line)))
                    index += 2
                    continue
                }
                if isTableSeparator(source[index + 1]) && looksLikeTableRow(line) {
                    lines.append(tableLine(line, header: true))
                    index += 2
                    while index < source.count && looksLikeTableRow(source[index]) {
                        lines.append(tableLine(source[index], header: false))
                        index += 1
                    }
                    continue
                }
            }

            if let (level, text) = atxHeading(line) {
                lines.append(heading(level, text))
                index += 1
                continue
            }

            if isHorizontalRule(line) {
                lines.append(MarkdownLine(spans: [ScreenLine("◇ ", markerStyle), ScreenLine("──────────────────────", ruleStyle)]))
                index += 1
                continue
            }

            if let (depth, quote) = blockQuote(line) {
                lines.append(MarkdownLine(spans: [ScreenLine(String(repeating: "▎ ", count: depth), ruleStyle)]
                    + inline(quote, base: quoteStyle)))
                index += 1
                continue
            }

            if let (indent, marker, body) = listItem(line) {
                let checked = marker == "☑"
                lines.append(MarkdownLine(spans: [ScreenLine(String(repeating: " ", count: indent)),
                                                  ScreenLine("\(marker) ", checked ? Style(.success) : markerStyle)]
                    + inline(body, base: checked ? Style(.muted, strike: true) : .plain)))
                index += 1
                continue
            }

            lines.append(MarkdownLine(spans: inline(line, base: .plain)))
            index += 1
        }
        return lines
    }

    // MARK: Blocks

    private static let codePadding = 2
    /// A no-break space: a wrapped full-width row that ends in plain spaces splits its panel, so the panel is padded with these.
    private static let panelSpace = "\u{a0}"

    private static func codeBlock(fenceIndent: Int, label: String, body rawBody: [String], width: Int) -> [MarkdownLine] {
        let body = rawBody.map { stripIndent($0, fenceIndent).replacingOccurrences(of: "\t", with: "    ") }
        // Keep the panel nested under its list item while leaving room for code.
        let indent = min(fenceIndent, max(0, width - 12) / 2)
        let available = max(width - indent, 1)
        let padding = available >= 16 ? codePadding : 0
        let natural = (body.map { ScreenText.columns(of: $0) } + [ScreenText.columns(of: label)]).max() ?? 0
        let panel = min(natural + padding * 2, available)
        let inner = max(panel - padding * 2, 1)

        func row(_ content: [ScreenLine], used: Int) -> MarkdownLine {
            var spans: [ScreenLine] = []
            if indent > 0 { spans.append(ScreenLine(String(repeating: " ", count: indent))) }
            spans.append(ScreenLine(String(repeating: panelSpace, count: padding), codeStyle))
            spans += content
            spans.append(ScreenLine(String(repeating: panelSpace, count: max(0, panel - (padding + used))), codeStyle))
            return MarkdownLine(spans: spans.filter { !$0.text.isEmpty }, panel: indent == 0)
        }

        var lines = [row([ScreenLine(label, labelStyle)], used: min(ScreenText.columns(of: label), inner))]
        for line in body {
            for chunk in hardWrap(SyntaxHighlighter.spans(line, language: label, base: codeStyle), width: inner) {
                lines.append(row(chunk.spans, used: chunk.used))
            }
        }
        lines.append(row([], used: 0))
        return lines
    }

    private static func heading(_ level: Int, _ text: String) -> MarkdownLine {
        let marker = switch level {
        case 1: "◆ "
        case 2: "◇ "
        case 3: "› "
        default: "· "
        }
        let style = level <= 2 ? Style(.heading, bold: true) : Style(.text, bold: true)
        return MarkdownLine(spans: [ScreenLine(marker, markerStyle)] + inline(text, base: style))
    }

    private static func tableLine(_ line: String, header: Bool) -> MarkdownLine {
        var spans: [ScreenLine] = []
        for (index, cell) in tableCells(line).enumerated() {
            if index > 0 { spans.append(ScreenLine(" │ ", ruleStyle)) }
            spans += inline(trim(cell), base: header ? .bold : .plain)
        }
        return MarkdownLine(spans: spans)
    }

    // MARK: Block recognition

    private static func openingFence(_ line: String) -> (marker: Character, length: Int, info: String)? {
        let trimmed = trimStart(line)
        guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
        let length = trimmed.prefix(while: { $0 == marker }).count
        guard length >= 3 else { return nil }
        return (marker, length, trim(String(trimmed.dropFirst(length))))
    }

    private static func fenceLabel(_ info: String) -> String {
        let first = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? "code"
        let label = first.trimmingCharacters(in: CharacterSet(charactersIn: "{}."))
        return label.isEmpty ? "code" : label
    }

    private static func isClosingFence(_ line: String, marker: Character, minimum: Int) -> Bool {
        let trimmed = trim(line)
        let length = trimmed.prefix(while: { $0 == marker }).count
        return length >= minimum && trimmed.dropFirst(length).allSatisfy { $0.isWhitespace }
    }

    private static func atxHeading(_ line: String) -> (Int, String)? {
        let trimmed = trimStart(line)
        let level = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level), trimmed.dropFirst(level).first == " " else { return nil }
        var text = trim(String(trimmed.dropFirst(level)))
        while text.last == "#" { text.removeLast() }
        return (level, trimEnd(text))
    }

    private static func setextHeadingLevel(_ line: String) -> Int? {
        let trimmed = trim(line)
        if trimmed.isEmpty { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.allSatisfy({ $0 == "-" }) && trimmed.count >= 3 { return 2 }
        return nil
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let marker = compact.first, "-*_".contains(marker) else { return false }
        return compact.allSatisfy { $0 == marker }
    }

    private static func blockQuote(_ line: String) -> (Int, String)? {
        var rest = Substring(trimStart(line))
        var depth = 0
        while rest.first == ">" {
            depth += 1
            rest = rest.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return depth > 0 ? (depth, String(rest)) : nil
    }

    private static func listItem(_ line: String) -> (Int, String, String)? {
        let indent = leadingWhitespace(line)
        let trimmed = trimStart(line)
        for prefix in ["- ", "* ", "+ "] where trimmed.hasPrefix(prefix) {
            let body = String(trimmed.dropFirst(prefix.count))
            if body.hasPrefix("[ ] ") { return (indent, "☐", String(body.dropFirst(4))) }
            if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") { return (indent, "☑", String(body.dropFirst(4))) }
            return (indent, "•", body)
        }
        let digits = trimmed.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty else { return nil }
        let rest = trimmed.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (indent, String(digits) + String(rest.first!), String(rest.dropFirst(2)))
    }

    private static func looksLikeTableRow(_ line: String) -> Bool {
        let trimmed = trim(line)
        return trimmed.contains("|") && !trimmed.isEmpty
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = tableCells(line)
        return !cells.isEmpty && cells.allSatisfy { cell in
            var value = Substring(trim(cell))
            while value.first == ":" { value = value.dropFirst() }
            while value.last == ":" { value = value.dropLast() }
            let dashes = trim(String(value))
            return dashes.count >= 3 && dashes.allSatisfy { $0 == "-" }
        }
    }

    private static func tableCells(_ line: String) -> [String] {
        var trimmed = Substring(trim(line))
        while trimmed.first == "|" { trimmed = trimmed.dropFirst() }
        while trimmed.last == "|" { trimmed = trimmed.dropLast() }
        return trimmed.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    }

    // MARK: Inline

    /// The spans of one line of inline Markdown: emphasis and code lose their markers, links keep their address in
    /// parentheses, and a backslash before punctuation shows the punctuation.
    static func inline(_ text: String, base: Style = .plain) -> [ScreenLine] {
        inline(Array(text), base: base)
    }

    private static let asciiPunctuation = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")

    private static func inline(_ content: [Character], base: Style) -> [ScreenLine] {
        var spans: [ScreenLine] = []
        var cursor = 0
        var plainStart = 0
        let count = content.count

        func flush(_ end: Int) {
            if plainStart < end { spans.append(ScreenLine(String(content[plainStart..<end]), base)) }
        }
        func matches(_ marker: [Character], at index: Int) -> Bool {
            index + marker.count <= count && content[index..<index + marker.count].elementsEqual(marker)
        }
        func find(_ marker: [Character], from start: Int) -> Int? {
            var index = start
            while index + marker.count <= count {
                if matches(marker, at: index) { return index }
                index += 1
            }
            return nil
        }
        func inWord(_ offset: Int, _ markerLength: Int) -> Bool {
            let before = offset > 0 ? content[offset - 1] : nil
            let after = offset + markerLength < count ? content[offset + markerLength] : nil
            return (before?.isLetter == true || before?.isNumber == true) && (after?.isLetter == true || after?.isNumber == true)
        }

        while cursor < count {
            let current = content[cursor]
            let next: Character? = cursor + 1 < count ? content[cursor + 1] : nil

            if current == "\\", let escaped = next, asciiPunctuation.contains(escaped) {
                flush(cursor)
                spans.append(ScreenLine(String(escaped), base))
                cursor += 2
                plainStart = cursor
                continue
            }

            if current == "`" {
                let ticks = content[cursor...].prefix(while: { $0 == "`" }).count
                let marker = Array(repeating: Character("`"), count: ticks)
                let bodyStart = cursor + ticks
                if let end = find(marker, from: bodyStart) {
                    flush(cursor)
                    var code = inlineCodeStyle
                    code.isBold = base.isBold
                    spans.append(ScreenLine(String(content[bodyStart..<end]), code))
                    cursor = end + ticks
                    plainStart = cursor
                    continue
                }
            }

            if (current == "*" || current == "_") && next == current, current != "_" || !inWord(cursor, 2) {
                let bodyStart = cursor + 2
                if let end = find([current, current], from: bodyStart) {
                    flush(cursor)
                    var strong = base
                    strong.isBold = true
                    spans += inline(Array(content[bodyStart..<end]), base: strong)
                    cursor = end + 2
                    plainStart = cursor
                    continue
                }
            }

            if current == "~" && next == "~" {
                let bodyStart = cursor + 2
                if let end = find(["~", "~"], from: bodyStart) {
                    flush(cursor)
                    var struck = base
                    struck.isStruck = true
                    spans += inline(Array(content[bodyStart..<end]), base: struck)
                    cursor = end + 2
                    plainStart = cursor
                    continue
                }
            }

            if (current == "*" || current == "_") && next != current, current != "_" || !inWord(cursor, 1) {
                let bodyStart = cursor + 1
                if let end = find([current], from: bodyStart) {
                    flush(cursor)
                    var emphasis = base
                    emphasis.isItalic = true
                    spans += inline(Array(content[bodyStart..<end]), base: emphasis)
                    cursor = end + 1
                    plainStart = cursor
                    continue
                }
            }

            if current == "[", let labelEnd = find(["]", "("], from: cursor + 1) {
                let urlStart = labelEnd + 2
                if let urlEnd = find([")"], from: urlStart) {
                    flush(cursor)
                    let url = String(content[urlStart..<urlEnd])
                    let label = Array(content[(cursor + 1)..<labelEnd])
                    spans += inline(label, base: linkStyle(url, base: base))
                    // The address stays readable in terminals that cannot open a link.
                    if !url.isEmpty && String(label) != url { spans.append(ScreenLine(" (\(url))", Style(.muted))) }
                    cursor = urlEnd + 1
                    plainStart = cursor
                    continue
                }
            }

            if current == "<", let end = find([">"], from: cursor + 1) {
                let target = String(content[(cursor + 1)..<end])
                if target.hasPrefix("https://") || target.hasPrefix("http://") {
                    flush(cursor)
                    spans.append(ScreenLine(target, linkStyle(target, base: base)))
                    cursor = end + 1
                    plainStart = cursor
                    continue
                }
            }

            cursor += 1
        }
        flush(count)
        return spans
    }

    private static func linkStyle(_ url: String, base: Style) -> Style {
        var style = base
        style.foreground = .link
        style.isUnderlined = true
        style.link = url.isEmpty ? nil : url
        return style
    }

    // MARK: Wrapping

    /// The rows of one rendered line at `width` columns, as the Rust `prefixed_wrapped_line` breaks it with an empty prefix.
    /// Runs of spaces are kept, a word moves to the next row when it does not fit, and a list item's rows indent under its text.
    static func wrap(_ line: MarkdownLine, width: Int) -> [[ScreenLine]] {
        guard width > 0 else { return [[]] }
        let indent = continuationIndent(line, width: width)
        var rows: [[ScreenLine]] = [[]]
        var used = 0
        var hasContent = false
        var style = Style.plain

        func newRow() {
            rows.append(indent > 0 ? [ScreenLine(String(repeating: " ", count: indent))] : [])
        }
        func append(_ text: String) {
            if let last = rows[rows.count - 1].last, last.style == style {
                rows[rows.count - 1][rows[rows.count - 1].count - 1] = ScreenLine(last.text + text, style)
            } else {
                rows[rows.count - 1].append(ScreenLine(text, style))
            }
        }

        for span in line.spans {
            style = span.style
            for run in textRuns(span.text) {
                let whitespace = run.allSatisfy { $0.isWhitespace }
                let runWidth = ScreenText.columns(of: run)
                if whitespace {
                    if !hasContent && rows.count > 1 { continue }
                    if used + runWidth <= width {
                        append(run)
                        used += runWidth
                        hasContent = true
                    } else {
                        newRow()
                        used = indent
                        hasContent = false
                    }
                    continue
                }

                if hasContent && used + runWidth > width {
                    newRow()
                    used = indent
                    hasContent = false
                }
                if used + runWidth <= width {
                    append(run)
                    used += runWidth
                    hasContent = true
                    continue
                }

                for character in run {
                    let cells = ScreenText.columns(of: character)
                    if used + cells > width {
                        if hasContent {
                            newRow()
                            used = indent
                            hasContent = false
                        }
                        if used + cells > width {
                            append("…")
                            break
                        }
                    }
                    append(String(character))
                    used += cells
                    hasContent = true
                }
            }
        }
        return rows
    }

    /// How far a wrapped row indents: a code panel by two, a bullet or number by its marker's width, and other lines not at all.
    private static func continuationIndent(_ line: MarkdownLine, width: Int) -> Int {
        guard let first = line.spans.first?.text else { return 0 }
        if line.panel { return min(2, max(0, width - 1)) }
        let marker = trim(first)
        let ordered = (marker.hasSuffix(".") || marker.hasSuffix(")"))
            && marker.dropLast().allSatisfy { $0.isASCII && $0.isNumber } && marker.count > 1
        let structural = marker.hasPrefix("│") || marker.hasPrefix("•") || marker.hasPrefix("☐") || marker.hasPrefix("☑") || ordered
        return structural ? min(ScreenText.columns(of: first), max(0, width - 1)) : 0
    }

    /// The runs of one span: a run of whitespace or a run of other characters.
    private static func textRuns(_ value: String) -> [String] {
        var runs: [String] = []
        var current = ""
        var whitespace: Bool?
        for character in value {
            let isSpace = character.isWhitespace
            if let whitespace, whitespace != isSpace {
                runs.append(current)
                current = ""
            }
            current.append(character)
            whitespace = isSpace
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// The rows of a highlighted code line at `width` columns, each with the columns it uses. An empty line still takes a row.
    private static func hardWrap(_ spans: [ScreenLine], width: Int) -> [(spans: [ScreenLine], used: Int)] {
        var rows: [(spans: [ScreenLine], used: Int)] = [([], 0)]
        for span in spans {
            var text = ""
            for character in span.text {
                let cells = ScreenText.columns(of: character)
                if rows[rows.count - 1].used + cells > width && rows[rows.count - 1].used > 0 {
                    if !text.isEmpty { rows[rows.count - 1].spans.append(ScreenLine(text, span.style)) }
                    text = ""
                    rows.append(([], 0))
                }
                text.append(character)
                rows[rows.count - 1].used += cells
            }
            if !text.isEmpty { rows[rows.count - 1].spans.append(ScreenLine(text, span.style)) }
        }
        return rows
    }

    // MARK: Helpers

    private static func stripIndent(_ line: String, _ indent: Int) -> String {
        let removable = line.prefix(indent).prefix(while: { $0 == " " }).count
        return String(line.dropFirst(removable))
    }

    private static func leadingWhitespace(_ line: String) -> Int {
        line.prefix(while: { $0.isWhitespace }).utf8.count
    }

    private static func trim(_ value: String) -> String {
        trimEnd(trimStart(value))
    }

    private static func trimStart(_ value: String) -> String {
        String(value.drop(while: { $0.isWhitespace }))
    }

    private static func trimEnd(_ value: String) -> String {
        var result = value
        while result.last?.isWhitespace == true { result.removeLast() }
        return result
    }
}
