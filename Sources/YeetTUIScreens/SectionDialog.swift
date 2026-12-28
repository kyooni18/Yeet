import Foundation
import YeetCore

/// A read-only window of titled sections with aligned label and value rows. `/status`, `/workspace`, `/provider`, `/help`
/// and F1 open it. It reads nothing itself: the caller builds the sections and may replace them while it is open, so a live
/// window follows a run. It changes nothing: Esc, Enter or `q` closes it, `r` asks for a refresh.
public struct SectionDialog: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case refresh
    }

    /// How a value reads: plain, or a state coloured as good, waiting or failed.
    public enum Tone: Equatable, Sendable {
        case plain, muted, good, warning, bad
    }

    /// A label and its value. A row with an empty label is a line of text across the whole width.
    public struct Row: Equatable, Sendable {
        public enum Wrapping: Sendable {
            case column
            case words
            case path
        }

        public let label: String
        public let value: String
        public let tone: Tone
        let wrapping: Wrapping

        public init(_ label: String, _ value: String, tone: Tone = .plain, wrapping: Wrapping = .column) {
            self.label = label
            self.value = value
            self.tone = tone
            self.wrapping = wrapping
        }

        public static func path(_ label: String, _ value: String, tone: Tone = .plain) -> Self {
            Self(label, WorkbenchChrome.displayPath(value), tone: tone, wrapping: .path)
        }
    }

    public struct Section: Equatable, Sendable {
        public let title: String
        public let rows: [Row]

        public init(_ title: String, _ rows: [Row]) {
            self.title = title
            self.rows = rows
        }
    }

    public let title: String
    /// Whether `r` refreshes; a fixed window such as the key reference leaves it out of the hint.
    public let refreshable: Bool
    public private(set) var sections: [Section]
    /// The index of the first body line shown.
    public private(set) var offset = 0
    /// When the sections were last built, shown in the hint.
    public private(set) var updatedAt: Date

    public init(
        title: String, sections: [Section], refreshable: Bool = true, updatedAt: Date = Date()
    ) {
        self.title = title
        self.refreshable = refreshable
        self.sections = sections
        self.updatedAt = updatedAt
    }

    /// Replaces the sections with fresh values, keeping the scroll position inside the new body.
    public mutating func update(_ sections: [Section], at date: Date = Date()) {
        self.sections = sections
        updatedAt = date
        offset = min(offset, max(Self.lineCount(sections) - 1, 0))
    }

    public mutating func handle(_ key: ScreenKey, pageSize: Int = 8) -> Outcome {
        let last = max(Self.lineCount(sections) - 1, 0)
        switch KeyboardLayout.command(key) {
        case .escape, .enter, .character("q"): return .close
        case .character("r") where refreshable: return .refresh
        case .up, .character("k"), .wheelUp: offset = max(offset - 1, 0)
        case .down, .character("j"), .wheelDown: offset = min(offset + 1, last)
        case .pageUp: offset = max(offset - pageSize, 0)
        case .pageDown: offset = min(offset + pageSize, last)
        case .home, .character("g"): offset = 0
        case .end, .character("G"): offset = last
        default: break
        }
        return .keep
    }

    /// A section is its heading, its rows and a blank line after all but the last.
    static func lineCount(_ sections: [Section]) -> Int {
        sections.reduce(0) { $0 + 1 + $1.rows.count } + max(sections.count - 1, 0)
    }

    private enum Line {
        case heading(String)
        case row(Row)
        case blank
    }

    private var bodyLines: [Line] {
        var lines: [Line] = []
        for (index, section) in sections.enumerated() {
            if index > 0 { lines.append(.blank) }
            lines.append(.heading(section.title))
            lines += section.rows.map(Line.row)
        }
        return lines
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let lines = bodyLines
        // The width depends only on the canvas, so the wrapped height can be measured before the box is sized. The box
        // is as tall as its physical (wrapped) rows need within the 80 percent cap, as the pickers are; counting only
        // logical lines left a wrapped value outside a fitted box at 60 columns. Its top stays where the capped box's
        // top is (as in the command palette), so a Status or Workspace rebuild while open, which can add or drop a
        // wrapped row, never moves the heading or the line being read.
        let capped = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 86, percentY: 80)
        guard capped.width >= 12, capped.height >= 6 else { return }
        let contentX = capped.x + 2
        let contentWidth = capped.width - 4
        // The label column takes what its longest label needs, up to 34 columns, so a few long command usages do not push
        // every description to the right half of the window. Labels and values wrap inside their columns.
        let labelWidth = min(
            sections.flatMap(\.rows).map { ScreenText.columns(of: $0.label) }.max() ?? 0,
            34, max(contentWidth / 2, 8))
        let valueX = contentX + 1 + labelWidth + 2
        let valueWidth = max(contentX + contentWidth - valueX, 1)
        let physicalTotal = lines.reduce(0) {
            $0 + Self.physicalRows(
                $1, contentX: contentX, contentWidth: contentWidth, labelWidth: labelWidth,
                valueX: valueX, valueWidth: valueWidth).count
        }
        let fitted = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 86, percentY: 80, rows: physicalTotal + 2)
        let box = SessionsDialog.Box(x: fitted.x, y: capped.y, width: fitted.width, height: fitted.height)
        guard box.width >= 12, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }

        let first = min(offset, lines.count)
        var row = top + 1
        var index = first
        while index < lines.count, row < bottom {
            let physical = Self.physicalRows(
                lines[index], contentX: contentX, contentWidth: contentWidth, labelWidth: labelWidth,
                valueX: valueX, valueWidth: valueWidth)
            // A line that does not fit below the rows above waits for the next scroll, unless it is the first line shown.
            if row + physical.count > bottom, index > first { break }
            for (position, cells) in physical.enumerated() where row + position < bottom {
                for cell in cells {
                    canvas.write(cell.text, row: row + position, column: cell.column, style: cell.style, maxWidth: cell.width)
                }
            }
            row += physical.count
            index += 1
        }

        // The heading says where the window is when the body is longer than the box.
        let heading = index < lines.count || first > 0
            ? " \(title) · \(first + 1)–\(index) of \(lines.count) "
            : " \(title) "
        let hint = SessionsDialog.hint(
            refreshable ? ["↑/↓ scroll", "r refresh", "updated \(Self.clock(updatedAt))"] : ["↑/↓ scroll"],
            close: "Esc close", width: box.width - 3)
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: heading, hint: hint)
    }

    /// One piece of text in a physical row, placed in its column.
    private struct Cell {
        let text: String
        let column: Int
        let width: Int
        let style: ScreenLine.Style
    }

    /// The physical rows of one line, each as the cells drawn on it. A line with no label is one full-width text line, and a
    /// label or value wider than its column wraps onto the rows below.
    private static func physicalRows(
        _ line: Line, contentX: Int, contentWidth: Int, labelWidth: Int, valueX: Int, valueWidth: Int
    ) -> [[Cell]] {
        switch line {
        case .blank:
            return [[]]
        case .heading(let title):
            return [[Cell(text: ScreenText.fit(title.uppercased(), contentWidth), column: contentX, width: contentWidth,
                          style: .init(.accent, bold: true))]]
        case .row(let item) where item.label.isEmpty:
            let rows = item.wrapping == .path
                ? pathRows(item.value, width: contentWidth - 1)
                : rowsOf(item.value, width: contentWidth - 1)
            return rows.map {
                [Cell(text: $0, column: contentX + 1, width: contentWidth - 1, style: style(item.tone))]
            }
        case .row(let item):
            let labels = rowsOf(item.label, width: labelWidth)
            // Give long identifiers, title words, and paths the full body width when the value column is too narrow.
            let needsFullWidth = switch item.wrapping {
            case .column: false
            case .words: item.value.split(whereSeparator: \.isWhitespace).contains { ScreenText.columns(of: $0) > valueWidth }
            case .path: ScreenText.columns(of: item.value) > valueWidth
            }
            if needsFullWidth {
                let width = contentWidth - 1
                let values = item.wrapping == .path ? pathRows(item.value, width: width) : rowsOf(item.value, width: width)
                return labels.map { [Cell(text: $0, column: contentX + 1, width: labelWidth, style: .muted)] }
                    + values.map { [Cell(text: $0, column: contentX + 1, width: width, style: style(item.tone))] }
            }
            let values = rowsOf(item.value, width: valueWidth)
            return (0..<max(labels.count, values.count)).map { position in
                var cells: [Cell] = []
                if position < labels.count {
                    cells.append(Cell(text: labels[position], column: contentX + 1, width: labelWidth, style: .muted))
                }
                if position < values.count {
                    cells.append(Cell(text: values[position], column: valueX, width: valueWidth, style: style(item.tone)))
                }
                return cells
            }
        }
    }

    /// `text` as one row when it fits, so its spacing stays as written (`Alt+B  Alt+F` keeps both gaps); otherwise wrapped.
    private static func rowsOf(_ text: String, width: Int) -> [String] {
        ScreenText.columns(of: text) <= width ? [text] : ScreenText.wrap(text, width: width)
    }

    /// Wrap before a slash so folder names (including spaces) stay together. A component wider than the
    /// full body has to continue onto another row. ScreenText.head cuts only between whole characters.
    private static func pathRows(_ path: String, width: Int) -> [String] {
        guard ScreenText.columns(of: path) > width else { return [path] }
        var rows: [String] = []
        var row = ""
        for (index, name) in path.split(separator: "/", omittingEmptySubsequences: false).enumerated() {
            var component = index == 0 ? name : path[path.index(before: name.startIndex)..<name.endIndex]
            if index > 0, ScreenText.columns(of: name) >= width {
                // A slash can stay on the preceding row when the name needs an entire row of its own.
                if ScreenText.columns(of: row) < width {
                    row.append("/")
                } else {
                    rows.append(row)
                    row = "/"
                }
                component = name
            }
            if !row.isEmpty, ScreenText.columns(of: row) + ScreenText.columns(of: component) > width {
                rows.append(row)
                row = ""
            }
            while ScreenText.columns(of: component) > width {
                let piece = ScreenText.head(component, columns: width)
                rows.append(String(piece))
                component = component[piece.endIndex...]
            }
            row += component
        }
        rows.append(row)
        return rows
    }

    static func style(_ tone: Tone) -> ScreenLine.Style {
        switch tone {
        case .plain: return .plain
        case .muted: return .muted
        case .good: return .init(.success)
        case .warning: return .init(.warning)
        case .bad: return .init(.error)
        }
    }

    private static func clock(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
