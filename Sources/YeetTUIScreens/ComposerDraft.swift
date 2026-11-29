/// The text of the composer and where its caret sits. The caret counts characters, so a character moves it one step.
public struct ComposerDraft: Equatable, Sendable {
    public private(set) var text = ""
    /// The caret position, in characters from the start of the text.
    public private(set) var cursor = 0

    public init(_ text: String = "") {
        self.text = text
        cursor = text.count
    }

    public var isEmpty: Bool { text.isEmpty }

    /// Inserts `character` at the caret and moves the caret past it.
    public mutating func insert(_ character: Character) {
        text.insert(character, at: text.index(text.startIndex, offsetBy: cursor))
        cursor += 1
    }

    /// Removes the character before the caret.
    public mutating func deleteBackward() {
        guard cursor > 0 else { return }
        text.remove(at: text.index(text.startIndex, offsetBy: cursor - 1))
        cursor -= 1
    }

    public mutating func moveLeft() {
        cursor = max(0, cursor - 1)
    }

    public mutating func moveRight() {
        cursor = min(text.count, cursor + 1)
    }

    public mutating func moveToStart() {
        cursor = 0
    }

    public mutating func moveToEnd() {
        cursor = text.count
    }
}
