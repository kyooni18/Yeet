/// Turns frames into the bytes that draw them. It keeps the frame it drew last and writes only the cells that changed, with
/// as few cursor moves and style changes as it can. Each frame is one synchronized update (`CSI ? 2026`), so a terminal
/// that supports it never shows half a frame.
public struct TerminalRenderer: Sendable {
    public var colorDepth: ColorDepth
    /// Whether the terminal draws curly underlines (`CSI 4:3 m`); others get a straight one.
    public var supportsCurlyUnderline: Bool
    private var previous: TerminalFrame?

    public init(colorDepth: ColorDepth, supportsCurlyUnderline: Bool = false) {
        self.colorDepth = colorDepth
        self.supportsCurlyUnderline = supportsCurlyUnderline
    }

    /// Forgets the frame on screen, so the next frame is drawn whole: after a resize, a resume, or anything else that may
    /// have changed the screen behind the renderer's back.
    public mutating func invalidate() {
        previous = nil
    }

    public mutating func render(_ frame: TerminalFrame, cursor: TerminalCursor?) -> String {
        var out = "\u{1B}[?2026h\u{1B}[?25l"
        let full = previous.map { $0.columns != frame.columns || $0.rows != frame.rows } ?? true
        if full {
            out += "\u{1B}[0m\u{1B}[H\u{1B}[2J"
        }
        var style: CellStyle?
        var at: (row: Int, column: Int)?
        var dirty = [Bool](repeating: false, count: frame.columns)

        for row in 0..<frame.rows {
            markDirty(&dirty, row: row, frame: frame, full: full)
            for column in 0..<frame.columns where dirty[column] {
                let cell = frame[row, column]
                // The right half of a wide character is drawn with its left half.
                if cell.text.isEmpty { continue }
                if at.map({ $0.row != row || $0.column != column }) ?? true {
                    out += "\u{1B}[\(row + 1);\(column + 1)H"
                }
                if style != cell.style {
                    out += transition(from: style, to: cell.style)
                    style = cell.style
                }
                out += Self.printable(cell.text)
                let wide = column + 1 < frame.columns && frame[row, column + 1].text.isEmpty
                at = (row, column + (wide ? 2 : 1))
            }
        }
        if let style {
            out += "\u{1B}[0m"
            if style.link != nil { out += "\u{1B}]8;;\u{1B}\\" }
        }
        if let cursor, cursor.row < frame.rows, cursor.column < frame.columns, cursor.row >= 0, cursor.column >= 0 {
            out += "\u{1B}[\(cursor.row + 1);\(cursor.column + 1)H\u{1B}[\(cursor.shape.rawValue) q\u{1B}[?25h"
        }
        out += "\u{1B}[?2026l"
        previous = frame
        return out
    }

    /// Which cells of `row` to draw. A changed half of a wide character draws the whole character, and a cell that used to
    /// be the right half of one redraws the character to its left, which the terminal has cut in two.
    private func markDirty(_ dirty: inout [Bool], row: Int, frame: TerminalFrame, full: Bool) {
        guard let previous, !full else {
            for index in dirty.indices { dirty[index] = true }
            return
        }
        for column in 0..<frame.columns {
            dirty[column] = frame[row, column] != previous[row, column]
        }
        for column in 0..<frame.columns where dirty[column] && column > 0 {
            if frame[row, column].text.isEmpty || previous[row, column].text.isEmpty {
                dirty[column - 1] = true
            }
            if column + 1 < frame.columns && frame[row, column + 1].text.isEmpty {
                dirty[column + 1] = true
            }
        }
        if frame.columns > 1, dirty[0], frame[row, 1].text.isEmpty { dirty[1] = true }
    }

    /// The SGR (and OSC 8) bytes that change the pen from one style to the next. The pen is reset and set whole, which is
    /// a few bytes more than a minimal delta and never leaves an attribute behind.
    private func transition(from old: CellStyle?, to new: CellStyle) -> String {
        var out = "\u{1B}[0"
        let attributes = new.attributes
        if attributes.contains(.bold) { out += ";1" }
        if attributes.contains(.dim) { out += ";2" }
        if attributes.contains(.italic) { out += ";3" }
        if attributes.contains(.curlyUnderline) {
            out += supportsCurlyUnderline ? ";4:3" : ";4"
        } else if attributes.contains(.underline) {
            out += ";4"
        }
        if attributes.contains(.reverse) { out += ";7" }
        if attributes.contains(.strikethrough) { out += ";9" }
        out += Self.sgr(new.foreground.downsampled(to: colorDepth), background: false)
        out += Self.sgr(new.background.downsampled(to: colorDepth), background: true)
        out += "m"
        if old?.link != new.link {
            out += "\u{1B}]8;;\(new.link.map(Self.printable) ?? "")\u{1B}\\"
        }
        return out
    }

    private static func sgr(_ color: TerminalColor, background: Bool) -> String {
        switch color {
        case .default:
            return ""
        case .indexed(let index) where index < 8:
            return ";\((background ? 40 : 30) + Int(index))"
        case .indexed(let index) where index < 16:
            return ";\((background ? 100 : 90) + Int(index) - 8)"
        case .indexed(let index):
            return background ? ";48;5;\(index)" : ";38;5;\(index)"
        case .rgb(let rgb):
            return "\(background ? ";48;2;" : ";38;2;")\(rgb.red);\(rgb.green);\(rgb.blue)"
        }
    }

    /// The text with control characters replaced, so text from a model or a file can never drive the terminal.
    static func printable(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isControl) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { isControl($0) ? "\u{FFFD}" : $0 }))
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }
}
