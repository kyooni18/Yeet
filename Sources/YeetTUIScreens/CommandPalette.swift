/// The Ctrl+P palette: one search over the slash commands, the saved sessions, the models and, once something is typed, the
/// workspace files. Typing filters by fuzzy match (a prefix
/// first, then the starts of words, then letters in order); Enter runs a command, puts a command that takes arguments in the
/// composer, or opens a session.
public struct CommandPalette: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        /// A command with nothing to fill in, run as typed.
        case run(String)
        /// A command that takes arguments: its name goes in the composer to finish.
        case compose(String)
        case session(id: String)
        case model(String)
        /// A workspace file: `@path` goes in the composer.
        case file(String)
    }

    public struct Entry: Equatable, Sendable {
        public let title: String
        public let detail: String
        public let target: Target

        public init(title: String, detail: String, target: Target) {
            self.title = title
            self.detail = detail
            self.target = target
        }
    }

    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case pick(Target)
    }

    public let entries: [Entry]
    private let searchesFiles: Bool
    public private(set) var query = ""
    public private(set) var selected = 0

    /// The commands, then the sessions given as (id, title), newest first, then the models. Files are searched, not listed.
    public init(sessions: [(id: String, title: String)], models: [String] = [], searchesFiles: Bool = false) {
        self.searchesFiles = searchesFiles
        var entries = CommandSuggestions.all.map { command in
            let takesArguments = command.usage.contains(" ")
            return Entry(title: command.usage, detail: command.description,
                         target: takesArguments ? .compose(command.name + " ") : .run(command.name))
        }
        entries += sessions.map { Entry(title: SessionsDialog.displayTitle($0.title), detail: "session", target: .session(id: $0.id)) }
        entries += models.map { Entry(title: $0, detail: "model", target: .model($0)) }
        self.entries = entries
    }

    /// The entries that match the query, best first.
    public var matches: [Entry] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return entries }
        // Four ranks, each in input order. Avoid sorting the entire session list on each key.
        var ranks = Array(repeating: [Entry](), count: 4)
        for entry in entries {
            if let rank = Self.score(needle, entry.title.lowercased()) { ranks[rank].append(entry) }
        }
        let ranked = ranks.flatMap { $0 }
        // Files come after the rest: a workspace has many, and a command or session named the same is the likelier pick.
        let found = searchesFiles ? WorkspaceFiles.shared.matches(needle, limit: 20) : []
        let fileEntries = found.map { Entry(title: $0, detail: "file", target: .file($0)) }
        return ranked + fileEntries
    }

    /// Lower is better: 0 for a prefix (ignoring a leading slash), 1 for a word start, 2 for a substring, 3 for letters in
    /// order; nil for no match.
    static func score(_ needle: String, _ haystack: String) -> Int? {
        let bare = haystack.hasPrefix("/") && !needle.hasPrefix("/") ? String(haystack.dropFirst()) : haystack
        if bare.hasPrefix(needle) { return 0 }
        if bare.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(needle) }) { return 1 }
        if bare.contains(needle) { return 2 }
        var remaining = needle[...]
        for character in bare where remaining.first == character { remaining = remaining.dropFirst() }
        return remaining.isEmpty ? 3 : nil
    }

    private static func firstShown(current: Int, count: Int, listRows: Int, visible: Int) -> Int {
        min(max(0, current - listRows + 1), max(0, count - visible))
    }

    /// A click on a listed entry selects it, for the caller to run as Enter does. Returns whether the click was on one.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let index = Self.entry(atRow: row, column: column, width: width, height: height,
                                     layout: layout(width: width, height: height), selected: selected) else { return false }
        selected = index
        return true
    }

    /// The cells of the listed entry under the pointer, so the row lights up before a click.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        guard let layout = layout(width: width, height: height),
              Self.entry(atRow: row, column: column, width: width, height: height, layout: layout, selected: selected) != nil
        else { return nil }
        return (layout.box.x + 2)..<(layout.box.x + layout.box.width - 2)
    }

    /// The listed entry at a screen cell, as an index into `layout.found`. Shared by hover and click so they agree.
    private static func entry(
        atRow row: Int, column: Int, width: Int, height: Int, layout: Layout?, selected: Int
    ) -> Int? {
        guard let layout, !layout.found.isEmpty,
              column >= layout.box.x + 2, column < layout.box.x + layout.box.width - 2 else { return nil }
        let current = min(selected, layout.found.count - 1)
        let spelled = Self.detail(of: layout.found[current], width: layout.box.width - 4,
                                  column: layout.titleColumn).prefix(layout.detailRows).count
        let visible = layout.listRows + layout.detailRows - spelled
        let offset = row - layout.box.y - 3
        let index = Self.firstShown(current: current, count: layout.found.count, listRows: layout.listRows, visible: visible) + offset
        guard offset >= 0, offset < visible, layout.found.indices.contains(index) else { return nil }
        return index
    }

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch key {
        case .escape:
            return .close
        case .up, .wheelUp:
            let count = matches.count
            selected = count == 0 ? 0 : (selected - 1 + count) % count
        case .down, .tab, .wheelDown:
            let count = matches.count
            selected = count == 0 ? 0 : (selected + 1) % count
        case .home: selected = 0
        case .end: selected = max(0, matches.count - 1)
        case .enter:
            let found = matches
            return found.indices.contains(selected) ? .pick(found[selected].target) : .keep
        case .backspace:
            if !query.isEmpty { query.removeLast(); selected = 0 }
        case .clearLine:
            query = ""
            selected = 0
        case .character(let character):
            query.append(character)
            selected = 0
        case .paste(let text):
            query += text.filter { !$0.isNewline }
            selected = 0
        default:
            break
        }
        return .keep
    }

    private struct Layout {
        let box: SessionsDialog.Box
        let found: [Entry]
        /// List rows, and the rows below them that spell out a selected entry the row had to cut.
        let listRows: Int
        let detailRows: Int
        /// The one column every entry's detail starts at, so descriptions line up down the list.
        let titleColumn: Int
    }

    /// The box is as tall as what matches, so typing does not leave it mostly empty. Its top stays where the unfiltered
    /// palette's is, so the line being typed on does not move.
    private func layout(width: Int, height: Int) -> Layout? {
        func box(rows: Int) -> SessionsDialog.Box {
            SessionsDialog.Box.modal(width: width, height: height, percentX: 84, percentY: 80, rows: rows)
        }
        let full = box(rows: entries.count + 5 + Self.maxDetailRows)
        guard full.width >= 12, full.height >= 6 else { return nil }
        let found = matches
        let inner = full.width - 4
        let column = Self.titleColumn(of: found, width: inner)
        // Reserved for the neediest match, not the selected one, so moving the selection does not resize the box.
        let limit = min(Self.maxDetailRows, max(0, full.height - 10))
        var detailRows = 0
        for entry in found {
            if detailRows == limit { break }
            detailRows = max(detailRows, min(limit, Self.detail(of: entry, width: inner, column: column).count))
        }
        let fitted = box(rows: max(found.count, 1) + detailRows + 5)
        let y = min(full.y, height - fitted.height)
        return Layout(box: SessionsDialog.Box(x: fitted.x, y: y, width: fitted.width, height: fitted.height), found: found,
                      listRows: max(1, fitted.height - 5 - detailRows), detailRows: detailRows, titleColumn: column)
    }

    private static let maxDetailRows = 3

    /// The shared title column: the longest title in the list, capped so the detail keeps most of the row. A single
    /// column for every entry keeps details aligned while the selection moves (DATA-01).
    private static func titleColumn(of found: [Entry], width: Int) -> Int {
        let longest = found.map { ScreenText.columns(of: $0.title) }.max() ?? 0
        let cap = max(10, width * 3 / 5)
        return min(width, max(10, min(longest, cap)))
    }

    /// The full text of an entry whose row cuts its title or detail; nothing for one that fits.
    private static func detail(of entry: Entry, width: Int, column: Int) -> [String] {
        let title = min(width, column)
        let cutTitle = ScreenText.columns(of: entry.title) > title
        let cutDetail = title + 2 + ScreenText.columns(of: entry.detail) > width
        guard cutTitle || cutDetail else { return [] }
        // Only what the row could not show: a session's "session" beside its cut title is not said twice.
        let text = cutTitle ? (cutDetail ? "\(entry.title) · \(entry.detail)" : entry.title) : entry.detail
        var lines = SessionManagerDialog.wrap(text, width: width)
        if lines.count > maxDetailRows {
            lines = Array(lines.prefix(maxDetailRows))
            lines[maxDetailRows - 1] = ScreenText.fit(lines[maxDetailRows - 1] + "…", width)
        }
        return lines
    }

    /// The end of a query wider than its field, so what is being typed stays in sight.
    private func queryTail(width: Int) -> String {
        var start = query.endIndex
        var remaining = width
        while start > query.startIndex {
            let previous = query.index(before: start)
            remaining -= ScreenText.columns(of: query[previous])
            if remaining < 0 { break }
            start = previous
        }
        return String(query[start...])
    }

    private func queryWidth(box: SessionsDialog.Box, position: String) -> Int {
        box.width - 4 - 2 - (position.isEmpty ? 0 : ScreenText.columns(of: position) + 2)
    }

    private func position(of found: [Entry], box: SessionsDialog.Box) -> String {
        guard !found.isEmpty else { return "" }
        let label = "\(min(selected, found.count - 1) + 1)/\(found.count)"
        return queryWidth(box: box, position: label) >= 6 ? label : ""
    }

    /// Where the terminal cursor goes, so an input method composes Korean in the query line.
    public func caret(width: Int, height: Int) -> Caret? {
        guard let layout = layout(width: width, height: height) else { return nil }
        return caret(in: layout)
    }

    private func caret(in layout: Layout) -> Caret {
        let box = layout.box
        let typed = queryTail(width: queryWidth(box: box, position: position(of: layout.found, box: box)) - 1)
        return Caret(row: box.y + 1, column: box.x + 4 + ScreenText.columns(of: typed))
    }

    /// Return the cursor from the same search and layout used to paint the results.
    @discardableResult
    public func draw(into canvas: inout ScreenCanvas) -> Caret? {
        guard let layout = layout(width: canvas.width, height: canvas.height) else { return nil }
        let box = layout.box, found = layout.found
        let top = box.y, bottom = box.y + box.height - 1
        for row in top...bottom { canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface) }
        let action: String
        switch found.isEmpty ? nil : found[min(selected, found.count - 1)].target {
        case .run: action = "Enter run"
        case .session: action = "Enter open"
        case .model: action = "Enter select"
        case .file, .compose: action = "Enter insert"
        case nil: action = "Ctrl+U clear"
        }
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: " Commands ",
                                 hint: SessionsDialog.hint(found.isEmpty ? [action] : ["↑/↓ choose", action], close: "Esc close", width: box.width - 3))
        let x = box.x + 2, width = box.width - 4
        let position = position(of: found, box: box)
        let field = queryWidth(box: box, position: position)
        canvas.write("› ", row: top + 1, column: x, style: ScreenLine.Style(.accent, bold: true))
        if query.isEmpty {
            let prompt = searchesFiles ? "Search commands, sessions, models, files" : "Search commands, sessions, models"
            canvas.write(field >= prompt.count ? prompt : "Search", row: top + 1, column: x + 2,
                         style: .muted, maxWidth: field)
        } else {
            canvas.write(queryTail(width: field - 1), row: top + 1, column: x + 2, style: .plain, maxWidth: field)
        }
        if found.isEmpty {
            canvas.write("No matches", row: top + 3, column: x, style: .muted, maxWidth: width)
            return caret(in: layout)
        }
        canvas.write(position, row: top + 1, column: x + width - ScreenText.columns(of: position), style: .muted,
                     maxWidth: ScreenText.columns(of: position))
        let current = min(selected, found.count - 1)
        // The spelled-out entry takes rows only while it has something to say; the list has them otherwise. Scrolling is
        // worked out from the shortest list, so the highlight does not jump as those rows come and go.
        let spelled = Array(Self.detail(of: found[current], width: width, column: layout.titleColumn).prefix(layout.detailRows))
        let visible = layout.listRows + layout.detailRows - spelled.count
        let first = Self.firstShown(current: current, count: found.count, listRows: layout.listRows, visible: visible)
        if first > 0 { canvas.write("↑ \(first) more", row: top + 2, column: x, style: .muted, maxWidth: width) }
        let below = found.count - first - visible
        // A rule sets the spelled-out entry apart from the list.
        var edge = below > 0 ? "↓ \(below) more" : ""
        if !spelled.isEmpty {
            if !edge.isEmpty { edge += " " }
            edge += String(repeating: "─", count: max(0, width - ScreenText.columns(of: edge)))
        }
        let edgeRow = top + 3 + min(visible, found.count)
        if !edge.isEmpty { canvas.write(edge, row: edgeRow, column: x, style: .muted, maxWidth: width) }
        for (offset, entry) in found.dropFirst(first).prefix(visible).enumerated() {
            let row = top + 3 + offset
            let isSelected = first + offset == current
            let style: ScreenLine.Style = isSelected ? .selected : .plain
            if isSelected {
                canvas.fill(row: row, column: x, width: width, style: .selected)
                canvas.write("›", row: row, column: x - 1, style: ScreenLine.Style(.accentHot, bold: true))
            }
            let titleWidth = layout.titleColumn
            canvas.write(ScreenText.fit(entry.title, titleWidth), row: row, column: x, style: style, maxWidth: titleWidth)
            let detailX = x + titleWidth + 2
            if detailX < x + width {
                let detail: ScreenLine.Style = isSelected ? .selected : .muted
                canvas.write(ScreenText.fit(entry.detail, x + width - detailX), row: row, column: detailX, style: detail,
                             maxWidth: x + width - detailX)
            }
        }
        for (offset, line) in spelled.enumerated() {
            canvas.write(line, row: edgeRow + 1 + offset, column: x, style: .plain, maxWidth: width)
        }
        return caret(in: layout)
    }
}
