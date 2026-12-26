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
        let ranked = entries.enumerated()
            .compactMap { index, entry in Self.score(needle, entry.title.lowercased()).map { (entry, $0, index) } }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            .map(\.0)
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

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        let count = matches.count
        switch key {
        case .escape:
            return .close
        case .up:
            selected = count == 0 ? 0 : (selected - 1 + count) % count
        case .down, .tab:
            selected = count == 0 ? 0 : (selected + 1) % count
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

    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 70, percentY: 60)
        guard box.width >= 12, box.height >= 6 else { return }
        let top = box.y, bottom = box.y + box.height - 1
        for row in top...bottom { canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface) }
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: " Commands ",
                                 hint: " Type to search · ↑/↓ choose · Enter run · Esc close ")
        let x = box.x + 2, width = box.width - 4
        canvas.write("› ", row: top + 1, column: x, style: ScreenLine.Style(.accent, bold: true))
        canvas.write(ScreenText.fit(query, width - 2), row: top + 1, column: x + 2, style: .plain, maxWidth: width - 2)
        if query.isEmpty {
            canvas.write("Search commands, sessions, models and files", row: top + 1, column: x + 2, style: .muted, maxWidth: width - 2)
        }
        let found = matches
        let visible = max(0, bottom - top - 3)
        guard visible > 0 else { return }
        if found.isEmpty {
            canvas.write("No matches", row: top + 3, column: x, style: .muted, maxWidth: width)
            return
        }
        let first = min(max(0, selected - visible + 1), max(0, found.count - visible))
        for (offset, entry) in found.dropFirst(first).prefix(visible).enumerated() {
            let row = top + 3 + offset
            let isSelected = first + offset == selected
            let style: ScreenLine.Style = isSelected ? .selected : .plain
            if isSelected { canvas.fill(row: row, column: x, width: width, style: .selected) }
            let titleWidth = min(ScreenText.columns(of: entry.title), max(10, width * 3 / 5))
            canvas.write(ScreenText.fit(entry.title, titleWidth), row: row, column: x, style: style, maxWidth: titleWidth)
            let detailX = x + titleWidth + 2
            if detailX < x + width {
                var detail = isSelected ? ScreenLine.Style.selected : ScreenLine.Style.muted
                detail.foreground = .muted
                canvas.write(ScreenText.fit(entry.detail, x + width - detailX), row: row, column: detailX, style: detail,
                             maxWidth: x + width - detailX)
            }
        }
    }
}
