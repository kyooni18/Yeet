/// A mouse selection over the drawn screen, as a terminal selects: from the cell a drag starts at to the cell it is over,
/// running across whole rows in between. It reads the text the canvas shows, so it works on every tab and dialog alike.
public struct ScreenSelection: Equatable, Sendable {
    public struct Point: Equatable, Comparable, Sendable {
        public var row: Int
        public var column: Int

        public init(row: Int, column: Int) {
            self.row = row
            self.column = column
        }

        public static func < (lhs: Point, rhs: Point) -> Bool {
            (lhs.row, lhs.column) < (rhs.row, rhs.column)
        }
    }

    public var anchor: Point
    public var head: Point

    public init(anchor: Point, head: Point) {
        self.anchor = anchor
        self.head = head
    }

    /// A selection of one point, which a plain click leaves: it selects nothing.
    public var isEmpty: Bool { anchor == head }

    private var ordered: (start: Point, end: Point) { anchor < head ? (anchor, head) : (head, anchor) }

    /// The columns selected on `row` of a canvas `width` wide; the end column is included.
    public func columns(row: Int, width: Int) -> Range<Int>? {
        let (start, end) = ordered
        guard !isEmpty, row >= start.row, row <= end.row, width > 0 else { return nil }
        let first = row == start.row ? start.column : 0
        let last = row == end.row ? end.column : width - 1
        let lower = max(0, min(first, width))
        let upper = max(lower, min(last + 1, width))
        return lower < upper ? lower..<upper : nil
    }

    /// The selected text of `canvas`: each row's cells, without the spaces that end it, joined by line breaks.
    public func text(in canvas: ScreenCanvas) -> String {
        let (start, end) = ordered
        guard !isEmpty else { return "" }
        var lines: [String] = []
        for row in max(0, start.row)...min(end.row, canvas.height - 1) {
            guard let range = columns(row: row, width: canvas.width) else { lines.append(""); continue }
            var line = ""
            for column in range { line += canvas[row, column].text }
            lines.append(String(line.reversed().drop(while: { $0 == " " || $0 == "\u{00A0}" }).reversed()))
        }
        return lines.joined(separator: "\n")
    }

    /// Marks the selected cells on `canvas` in the selection colours.
    public func highlight(_ canvas: inout ScreenCanvas) {
        let (start, end) = ordered
        guard !isEmpty else { return }
        for row in max(0, start.row)...min(end.row, canvas.height - 1) {
            guard let range = columns(row: row, width: canvas.width) else { continue }
            canvas.restyle(row: row, columns: range) { style in
                style.background = .selected
                style.isHighlighted = true
            }
        }
    }

    /// The word around `point` on `canvas`: the run of cells that are neither blank nor punctuation that breaks words.
    public static func word(at point: Point, in canvas: ScreenCanvas) -> ScreenSelection {
        func isWord(_ column: Int) -> Bool {
            guard column >= 0, column < canvas.width else { return false }
            let text = canvas[point.row, column].text
            if text.isEmpty { return true }  // The right half of a wide character.
            return !text.allSatisfy { $0.isWhitespace || "│┃()[]{}<>\"'`,;".contains($0) }
        }
        guard point.row >= 0, point.row < canvas.height, isWord(point.column) else {
            return ScreenSelection(anchor: point, head: point)
        }
        var first = point.column
        while isWord(first - 1) { first -= 1 }
        var last = point.column
        while isWord(last + 1) { last += 1 }
        return ScreenSelection(anchor: Point(row: point.row, column: first), head: Point(row: point.row, column: last))
    }

    /// The whole of `row`, without the blank cells that end it.
    public static func line(_ row: Int, in canvas: ScreenCanvas) -> ScreenSelection {
        guard row >= 0, row < canvas.height else {
            return ScreenSelection(anchor: Point(row: row, column: 0), head: Point(row: row, column: 0))
        }
        var last = canvas.width - 1
        while last > 0, canvas[row, last].text.allSatisfy({ $0 == " " || $0 == "\u{00A0}" }) { last -= 1 }
        var first = 0
        while first < last, canvas[row, first].text.allSatisfy({ $0 == " " || $0 == "\u{00A0}" }) { first += 1 }
        return ScreenSelection(anchor: Point(row: row, column: first), head: Point(row: row, column: last))
    }
}
