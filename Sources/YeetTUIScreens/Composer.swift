import Foundation

/// The prompt editor at the foot of the welcome and of a session: a multiline `TextBuffer` with slash-command completion,
/// the workspace's prompt history (Up from empty, Ctrl+R to search), and pastes that fold
/// into a short chip when they are long. It grows up to `maxRows` rows and then scrolls inside itself.
public struct Composer: Equatable, Sendable {
    public private(set) var buffer = TextBuffer()
    var suggestions = CommandSuggestions()
    var mentions = FileMentions()
    /// Earlier prompts, oldest first.
    public private(set) var history: [String] = []
    /// The history entry Up and Down are showing, and the draft they replaced, which Down past the newest entry brings back.
    private var historyIndex: Int?
    private var stash: TextBuffer?
    /// The Ctrl+R search, while it is open.
    public private(set) var search: Search?
    /// The text behind each paste chip, by its label.
    private var pastes: [String: String] = [:]
    private var pasteCount = 0

    public static let maxRows = 8
    static let historyLimit = 500
    /// A paste with this many lines, or more characters than `pasteChipCharacters`, folds into a chip.
    static let pasteChipLines = 5
    static let pasteChipCharacters = 800

    public struct Search: Equatable, Sendable {
        public var query = ""
        /// The matching history entry, as an index into `history`.
        public var match: Int?
    }

    public enum Outcome: Equatable, Sendable {
        /// The key edited, moved or completed something.
        case handled
        /// Enter sent this prompt, paste chips expanded. The composer keeps its text until the caller clears it.
        case submit(String)
        /// The key means nothing here; the caller may use it (Esc, for instance).
        case ignored
    }

    public init(history: [String] = []) {
        self.history = history
    }

    public var isEmpty: Bool { buffer.isEmpty }
    public var text: String { buffer.text }

    public mutating func setHistory(_ history: [String]) {
        self.history = Array(history.suffix(Self.historyLimit))
        leaveHistory()
        search = nil
    }

    /// Adds a sent prompt to the history, unless it repeats the newest entry.
    public mutating func remember(_ prompt: String) {
        guard !prompt.isEmpty, history.last != prompt else { return }
        history.append(prompt)
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
    }

    /// Empties the editor, once its prompt has started a run. The history stays.
    public mutating func clear() {
        buffer = TextBuffer()
        suggestions = CommandSuggestions()
        mentions = FileMentions()
        leaveHistory()
        search = nil
        pastes = [:]
    }

    /// Draws the popup over the composer: the `@` file list while a mention is being typed, else the slash commands.
    func drawPopup(into canvas: inout ScreenCanvas, above row: Int, column: Int, width: Int) {
        if mentions.isShowing(buffer) {
            mentions.draw(into: &canvas, above: row, column: column, width: width, buffer: buffer)
        } else {
            suggestions.draw(into: &canvas, above: row, column: column, width: width, draft: buffer)
        }
    }

    /// Puts `text` in the editor, as one undoable step, with the caret at its end.
    public mutating func setText(_ text: String) {
        if historyIndex != nil, buffer.text != text { leaveHistory() }
        buffer.replace(with: text)
    }

    /// Reads one key. `wrapWidth` is the width the text wraps at, which Up and Down move through.
    public mutating func handle(_ key: ScreenKey, wrapWidth: Int) -> Outcome {
        if search != nil, let outcome = handleSearch(key) { return outcome }
        let recalledIndex = historyIndex
        let recalledText = recalledIndex.map { _ in buffer.text }
        defer {
            // An edit makes this a live draft, even when a completion or undo did the editing.
            if let recalledText, historyIndex == recalledIndex, buffer.text != recalledText { leaveHistory() }
        }
        if mentions.handle(key, buffer: &buffer) { return .handled }
        if !mentions.isShowing(buffer), !buffer.text.contains("\n"), suggestions.handle(key, draft: &buffer) {
            return .handled
        }
        switch key {
        case .historySearch:
            search = Search()
            return .handled
        case .paste(let text):
            insertPaste(text)
            return .handled
        case .backspace:
            if let label = pastes.keys.first(where: { buffer.textBeforeCursor.hasSuffix($0) }) {
                buffer.deleteBackward(label.count)
                pastes[label] = nil
                return .handled
            }
        case .enter:
            // A line ending in a backslash continues on the next line, as a shell does.
            if buffer.textBeforeCursor.hasSuffix("\\") {
                buffer.deleteBackward()
                buffer.insert("\n" as Character)
                return .handled
            }
            let prompt = expanded(buffer.text).trimmingCharacters(in: .whitespacesAndNewlines)
            return prompt.isEmpty ? .handled : .submit(prompt)
        case .up, .down:
            if buffer.apply(key, wrapWidth: wrapWidth) { return .handled }
            if historyIndex != nil || (key == .up && buffer.isEmpty) {
                browseHistory(key == .up ? -1 : 1)
            }
            return .handled
        default:
            break
        }
        return buffer.apply(key, wrapWidth: wrapWidth) ? .handled : .ignored
    }

    // MARK: History

    private mutating func browseHistory(_ direction: Int) {
        let next = (historyIndex ?? history.endIndex) + direction
        if history.indices.contains(next) {
            recall(next)
        } else if next == history.endIndex, let stash {
            buffer = stash
            leaveHistory()
        }
    }

    private mutating func recall(_ index: Int) {
        if historyIndex == nil { stash = buffer }
        historyIndex = index
        buffer.replace(with: history[index])
    }

    private mutating func leaveHistory() {
        historyIndex = nil
        stash = nil
    }

    /// Keys while Ctrl+R is open: typing narrows the search, Ctrl+R again finds an older match, Enter takes the match into
    /// the editor without sending it, and Esc closes the search. Any other key takes the match and then acts as usual.
    private mutating func handleSearch(_ key: ScreenKey) -> Outcome? {
        guard var current = search else { return nil }
        switch key {
        case .character(let character):
            current.query.append(character)
            current.match = Self.find(current.query, in: history, before: current.match.map { $0 + 1 } ?? history.count)
        case .backspace:
            guard !current.query.isEmpty else { break }
            current.query.removeLast()
            current.match = Self.find(current.query, in: history, before: history.count)
        case .historySearch:
            if let match = current.match {
                current.match = Self.find(current.query, in: history, before: match) ?? match
            }
        case .escape:
            search = nil
            return .handled
        default:
            accept(current)
            return key == .enter ? .handled : nil
        }
        search = current
        return .handled
    }

    private mutating func accept(_ current: Search) {
        search = nil
        if let match = current.match { recall(match) }
    }

    /// The newest entry before `end` that contains `query`, ignoring case.
    private static func find(_ query: String, in history: [String], before end: Int) -> Int? {
        guard !query.isEmpty else { return nil }
        return history[..<min(end, history.count)].lastIndex { $0.localizedCaseInsensitiveContains(query) }
    }

    // MARK: Paste

    /// Inserts pasted text with its line endings made `\n`, tabs made spaces and other control characters dropped. A long
    /// paste goes in as a chip that `expanded(_:)` turns back into the text when the prompt is sent.
    private mutating func insertPaste(_ raw: String) {
        let text = Self.normalizePaste(raw)
        guard !text.isEmpty else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        if lines >= Self.pasteChipLines || text.count > Self.pasteChipCharacters {
            pasteCount += 1
            let label = "[Pasted text #\(pasteCount) +\(lines) lines]"
            pastes[label] = text
            buffer.insert(label)
        } else {
            buffer.insert(text)
        }
    }

    static func normalizePaste(_ raw: String) -> String {
        let unified = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\t", with: "    ")
        return String(String.UnicodeScalarView(unified.unicodeScalars.filter {
            $0 == "\n" || !($0.properties.generalCategory == .control)
        }))
    }

    private func expanded(_ text: String) -> String {
        pastes.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    }

    // MARK: Layout

    /// The buffer the editor shows: the search's match while Ctrl+R is open, else the text being edited.
    private var shown: TextBuffer {
        if let match = search?.match { return TextBuffer(history[match]) }
        return buffer
    }

    /// How many rows the editor takes when its text wraps at `room` columns: 1 to `maxRows`.
    public func rows(room: Int) -> Int {
        min(Self.maxRows, shown.visualLines(width: room).count)
    }

    /// The rows shown in `rows` rows wrapped at `room`, scrolled so the caret's row is in view, the caret's place in them,
    /// and how many visual rows stay hidden above and below the window.
    func view(room: Int, rows: Int) -> (lines: [String], caretRow: Int, caretColumn: Int, hiddenAbove: Int, hiddenBelow: Int) {
        let buffer = shown
        let lines = buffer.visualLines(width: room)
        let caret = buffer.caretPosition(in: lines)
        let first = max(0, min(caret.line - rows + 1, lines.count - rows))
        let last = min(lines.count, first + rows)
        let visible = lines[first..<last].map { buffer.text(of: $0) }
        return (visible, caret.line - first, caret.column, first, lines.count - last)
    }

    /// The line the hint row shows while Ctrl+R is open.
    var searchLabel: String? {
        guard let search else { return nil }
        let state = search.query.isEmpty || search.match != nil ? "" : " (no match)"
        return "history search: \(search.query)\(state) · Ctrl+R older · Enter take · Esc cancel"
    }
}
