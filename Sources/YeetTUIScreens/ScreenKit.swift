import Foundation

/// One row of a screen body, before a terminal draws it.
public struct ScreenLine: Equatable, Sendable {
    /// How a run of text is drawn: its colours from the Rust palette, and whether it is bold or a highlighted row. A terminal
    /// without colour draws every style plain, except bold text and highlighted rows, which keep bold and reverse video.
    public struct Style: Equatable, Sendable {
        /// The text colour.
        public enum Foreground: CaseIterable, Sendable {
            case text, muted, dim, accent, accentHot, border, borderDim, warning, success, error, user
        }

        /// The background colour. A region of the screen has one, such as the tab bar or the body.
        public enum Background: CaseIterable, Sendable {
            case background, surface, raised, code, selected, added, removed, user
        }

        public var foreground: Foreground
        /// `nil` keeps the background the cell already has, so text written over a region stays on it.
        public var background: Background?
        public var isBold: Bool
        public var isHighlighted: Bool

        public init(_ foreground: Foreground = .text, on background: Background? = nil, bold: Bool = false, highlighted: Bool = false) {
            self.foreground = foreground
            self.background = background
            self.isBold = bold
            self.isHighlighted = highlighted
        }

        public static let plain = Style()
        public static let bold = Style(bold: true)
        /// Secondary text.
        public static let muted = Style(.muted)
        /// The highlighted row of a list.
        public static let selected = Style(on: .selected, highlighted: true)
    }

    public let text: String
    public let style: Style

    public init(_ text: String, _ style: Style = .plain) {
        self.text = text
        self.style = style
    }
}

/// A key the screens read. Printable keys arrive as characters.
public enum ScreenKey: Equatable, Sendable {
    case character(Character)
    case up, down, left, right
    case pageUp, pageDown, home, end
    case wheelUp, wheelDown, latest
    case enter, tab, escape, backspace
    /// Ctrl-u: a modal clears its form text or its search.
    case clearLine
    /// Ctrl-s: a modal form saves.
    case save
    /// Ctrl-n: a new conversation.
    case newConversation
}

/// Where the terminal caret goes, as a row and a column on the screen.
public struct Caret: Equatable, Sendable {
    public let row: Int
    public let column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}
