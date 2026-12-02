/// Editable text with a caret: the composer's draft and the dialogs' search fields. It holds any number of lines, moves by
/// character, word and line as readline does, keeps an undo history, and lays itself out soft-wrapped for a given width.
/// The caret counts characters (grapheme clusters), so a wide character or an emoji with modifiers moves it one step.
public struct TextBuffer: Equatable, Sendable {
    private var characters: [Character]
    /// The caret position, in characters from the start of the text.
    public private(set) var cursor: Int

    private struct Snapshot: Equatable, Sendable {
        let characters: [Character]
        let cursor: Int
    }

    /// What the last edit was, so a run of typed characters or deletions undoes as one step.
    private enum EditKind: Equatable, Sendable {
        case typing, deleting, other
    }

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var lastEdit: EditKind?
    private static let undoLimit = 200

    public init(_ text: String = "") {
        characters = Array(text)
        cursor = characters.count
    }

    public var text: String { String(characters) }
    public var isEmpty: Bool { characters.isEmpty }
    public var count: Int { characters.count }

    /// The text before the caret.
    public var textBeforeCursor: String { String(characters[..<cursor]) }

    /// Two buffers are equal when they show the same text and caret, whatever their undo history.
    public static func == (lhs: TextBuffer, rhs: TextBuffer) -> Bool {
        lhs.characters == rhs.characters && lhs.cursor == rhs.cursor
    }

    // MARK: Undo

    private mutating func checkpoint(_ kind: EditKind) {
        if kind != .other, kind == lastEdit { return }
        undoStack.append(Snapshot(characters: characters, cursor: cursor))
        if undoStack.count > Self.undoLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        lastEdit = kind
    }

    /// Ends the current run of typing, so the next edit undoes on its own. Caret moves end a run.
    private mutating func breakRun() {
        lastEdit = nil
    }

    public mutating func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        redoStack.append(Snapshot(characters: characters, cursor: cursor))
        characters = snapshot.characters
        cursor = snapshot.cursor
        lastEdit = nil
    }

    public mutating func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        undoStack.append(Snapshot(characters: characters, cursor: cursor))
        characters = snapshot.characters
        cursor = snapshot.cursor
        lastEdit = nil
    }

    // MARK: Editing

    /// Inserts `character` at the caret and moves the caret past it. Typing undoes word by word.
    public mutating func insert(_ character: Character) {
        // A space or a line break closes the word typed before it, so undo takes back one word at a time.
        if character.isWhitespace { breakRun() }
        checkpoint(.typing)
        characters.insert(character, at: cursor)
        cursor += 1
    }

    /// Inserts `text` at the caret as one undo step.
    public mutating func insert(_ text: String) {
        guard !text.isEmpty else { return }
        checkpoint(.other)
        let inserted = Array(text)
        characters.insert(contentsOf: inserted, at: cursor)
        cursor += inserted.count
    }

    /// Replaces the whole text, with the caret at its end, as one undo step.
    public mutating func replace(with text: String) {
        checkpoint(.other)
        characters = Array(text)
        cursor = characters.count
    }

    /// Removes the `count` characters before the caret.
    public mutating func deleteBackward(_ count: Int = 1) {
        guard cursor > 0 else { return }
        checkpoint(count == 1 ? .deleting : .other)
        let start = max(0, cursor - count)
        characters.removeSubrange(start..<cursor)
        cursor = start
    }

    /// Removes the character after the caret.
    public mutating func deleteForward() {
        guard cursor < characters.count else { return }
        checkpoint(.deleting)
        characters.remove(at: cursor)
    }

    /// Removes the word before the caret, and the spaces between it and the caret.
    public mutating func deleteWordBackward() {
        let start = wordStart(before: cursor)
        guard start < cursor else { return }
        checkpoint(.other)
        characters.removeSubrange(start..<cursor)
        cursor = start
    }

    /// Removes the word after the caret.
    public mutating func deleteWordForward() {
        let end = wordEnd(after: cursor)
        guard end > cursor else { return }
        checkpoint(.other)
        characters.removeSubrange(cursor..<end)
    }

    /// Removes the text from the caret to the end of its line, or the line break when the caret is already at the end.
    public mutating func killToLineEnd() {
        var end = lineEnd(of: cursor)
        if end == cursor, end < characters.count { end += 1 }
        guard end > cursor else { return }
        checkpoint(.other)
        characters.removeSubrange(cursor..<end)
    }

    /// Removes the text from the start of the caret's line to the caret, or the line break before it when the caret is
    /// already at the start.
    public mutating func killToLineStart() {
        var start = lineStart(of: cursor)
        if start == cursor, start > 0 { start -= 1 }
        guard start < cursor else { return }
        checkpoint(.other)
        characters.removeSubrange(start..<cursor)
        cursor = start
    }

    // MARK: Motion

    public mutating func moveLeft() {
        breakRun()
        cursor = max(0, cursor - 1)
    }

    public mutating func moveRight() {
        breakRun()
        cursor = min(characters.count, cursor + 1)
    }

    public mutating func moveToStart() {
        breakRun()
        cursor = 0
    }

    public mutating func moveToEnd() {
        breakRun()
        cursor = characters.count
    }

    public mutating func moveToLineStart() {
        breakRun()
        cursor = lineStart(of: cursor)
    }

    public mutating func moveToLineEnd() {
        breakRun()
        cursor = lineEnd(of: cursor)
    }

    public mutating func moveWordLeft() {
        breakRun()
        cursor = wordStart(before: cursor)
    }

    public mutating func moveWordRight() {
        breakRun()
        cursor = wordEnd(after: cursor)
    }

    /// Moves the caret `delta` visual rows up or down in a layout `width` columns wide, keeping its column where the row is
    /// long enough. Returns false, and leaves the caret, when there is no row there.
    @discardableResult
    public mutating func moveVertically(by delta: Int, width: Int) -> Bool {
        let lines = visualLines(width: width)
        let position = caretPosition(in: lines)
        let target = position.line + delta
        guard lines.indices.contains(target) else { return false }
        breakRun()
        let line = lines[target]
        var offset = line.start
        var used = 0
        while offset < line.end {
            let size = ScreenText.columns(of: characters[offset])
            if used + size > position.column { break }
            used += size
            offset += 1
        }
        // The end of a soft-wrapped row is the start of the next one, so the caret stops a character short of it.
        if offset == line.end, line.isSoftWrapped, offset > line.start { offset -= 1 }
        cursor = offset
        return true
    }

    private func lineStart(of index: Int) -> Int {
        var start = index
        while start > 0, characters[start - 1] != "\n" { start -= 1 }
        return start
    }

    private func lineEnd(of index: Int) -> Int {
        var end = index
        while end < characters.count, characters[end] != "\n" { end += 1 }
        return end
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// The start of the word before `index`: any separators first, then the word's characters.
    private func wordStart(before index: Int) -> Int {
        var start = index
        while start > 0, !Self.isWord(characters[start - 1]) { start -= 1 }
        while start > 0, Self.isWord(characters[start - 1]) { start -= 1 }
        return start
    }

    /// The end of the word after `index`: any separators first, then the word's characters.
    private func wordEnd(after index: Int) -> Int {
        var end = index
        while end < characters.count, !Self.isWord(characters[end]) { end += 1 }
        while end < characters.count, Self.isWord(characters[end]) { end += 1 }
        return end
    }

    // MARK: Layout

    /// One row of the soft-wrapped text: the characters `start..<end`, without the line break that ends a line.
    public struct VisualLine: Equatable, Sendable {
        public let start: Int
        public let end: Int
        /// Whether the row ends because the text wrapped, rather than at a line break or the end of the text.
        public let isSoftWrapped: Bool
    }

    /// The text's rows at `width` columns. Lines wrap after the last space that fits, or mid-word when a word is wider than
    /// the row. An empty text has one empty row.
    public func visualLines(width: Int) -> [VisualLine] {
        let width = max(1, width)
        var lines: [VisualLine] = []
        var lineStart = 0
        while true {
            let lineEnd = self.lineEnd(of: lineStart)
            var start = lineStart
            repeat {
                var used = 0
                var index = start
                var lastBreak: Int?
                while index < lineEnd {
                    let size = ScreenText.columns(of: characters[index])
                    if used + size > width, index > start { break }
                    used += size
                    if characters[index] == " " { lastBreak = index + 1 }
                    index += 1
                }
                if index >= lineEnd {
                    lines.append(VisualLine(start: start, end: lineEnd, isSoftWrapped: false))
                    start = lineEnd
                } else {
                    let end = lastBreak.map { $0 > start ? $0 : index } ?? index
                    lines.append(VisualLine(start: start, end: end, isSoftWrapped: true))
                    start = end
                }
            } while start < lineEnd
            guard lineEnd < characters.count else { break }
            lineStart = lineEnd + 1
        }
        return lines
    }

    /// The caret's visual row and its column on that row, in `lines` from `visualLines(width:)`.
    public func caretPosition(in lines: [VisualLine]) -> (line: Int, column: Int) {
        for (index, line) in lines.enumerated() where cursor >= line.start && cursor <= line.end {
            // At the end of a soft-wrapped row the caret belongs to the start of the next one.
            if cursor == line.end, line.isSoftWrapped { continue }
            return (index, ScreenText.columns(of: characters[line.start..<cursor]))
        }
        let last = lines.count - 1
        return (max(0, last), lines.last.map { ScreenText.columns(of: characters[$0.start..<$0.end]) } ?? 0)
    }

    /// The characters of a visual row.
    public func text(of line: VisualLine) -> String {
        String(characters[line.start..<line.end])
    }

    // MARK: Keys

    /// Applies an editing key. `wrapWidth` is the width the text is laid out at, which Up and Down move through; nil leaves
    /// them to the caller. With `multiline` off, keys that would add a line break do nothing. Returns whether the key edited
    /// or moved anything.
    public mutating func apply(_ key: ScreenKey, multiline: Bool = true, wrapWidth: Int? = nil) -> Bool {
        switch key {
        case .character(let character):
            if character == "\n" && !multiline { return false }
            insert(character)
        case .newline:
            guard multiline else { return false }
            insert("\n" as Character)
        case .paste(let pasted):
            let text = multiline ? pasted : pasted.replacingOccurrences(of: "\n", with: " ")
            insert(text)
        case .backspace: deleteBackward()
        case .deleteForward: deleteForward()
        case .deleteWordBackward: deleteWordBackward()
        case .deleteWordForward: deleteWordForward()
        case .killToEnd: killToLineEnd()
        case .clearLine: killToLineStart()
        case .left: moveLeft()
        case .right: moveRight()
        case .wordLeft: moveWordLeft()
        case .wordRight: moveWordRight()
        case .home, .lineStart: moveToLineStart()
        case .end, .lineEnd: moveToLineEnd()
        case .undo: undo()
        case .redo: redo()
        case .up, .down:
            guard let wrapWidth else { return false }
            return moveVertically(by: key == .up ? -1 : 1, width: wrapWidth)
        default:
            return false
        }
        return true
    }
}

extension ScreenText {
    static func columns(of characters: ArraySlice<Character>) -> Int {
        characters.reduce(0) { $0 + columns(of: $1) }
    }
}
