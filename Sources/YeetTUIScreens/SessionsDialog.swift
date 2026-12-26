import Foundation
import YeetCore

/// The Sessions picker that `/sessions` opens over the current tab. It draws the Rust `draw_sessions` modal: a centered frame with a
/// search row, one row per session with its workspace line, and a "+ New session" row. It takes the keys the Rust picker
/// takes; `e` hands the highlighted session to the session manager.
public struct SessionsDialog: Equatable, Sendable {
    /// One session the picker lists, with the name of the workspace it belongs to.
    public struct Item: Equatable, Sendable {
        public let id: String
        public let title: String
        public let model: String
        public let updatedAt: SessionTimestamp
        public let messageCount: Int
        public let workspaceName: String
        public let workspaceCurrent: Bool
        /// Whether a run is writing the session now, in this process or another.
        public let running: Bool

        public init(
            id: String, title: String, model: String, updatedAt: SessionTimestamp, messageCount: Int,
            workspaceName: String, workspaceCurrent: Bool, running: Bool = false
        ) {
            self.id = id
            self.title = title
            self.model = model
            self.updatedAt = updatedAt
            self.messageCount = messageCount
            self.workspaceName = workspaceName
            self.workspaceCurrent = workspaceCurrent
            self.running = running
        }
    }

    /// What the caller does once the picker has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case open(String)
        case newSession
        /// Open the session manager on this session.
        case manage(String)
    }

    /// Every session, the current workspace first, as the Rust picker lists them.
    public private(set) var items: [Item]
    /// The session open in the session tab, if any. Its row is marked current, and the highlight starts on it.
    public let currentSessionID: String?
    /// The highlight among the filtered rows. The row after the last session is "+ New session".
    public private(set) var index: Int
    public private(set) var filter = ""
    public private(set) var searching = false

    public init(items: [Item], currentSessionID: String?) {
        self.items = items
        self.currentSessionID = currentSessionID
        index = items.firstIndex { $0.id == currentSessionID } ?? 0
    }

    /// The sessions the filter keeps: those whose workspace, title, model or id contains it, ignoring case.
    public var filtered: [Item] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return items }
        return items.filter { item in
            [item.workspaceName, item.title, item.model, item.id].contains { $0.lowercased().contains(query) }
        }
    }

    /// Reads one key. `/` starts a search, in which typing edits the filter until Enter or Esc.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        if searching {
            switch key {
            case .escape, .enter:
                searching = false
            case .backspace:
                if !filter.isEmpty { filter.removeLast() }
                index = 0
            case .clearLine:
                filter = ""
                index = 0
            case .paste(let text):
                filter += text.filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
                index = 0
            case .character(let character):
                filter.append(character)
                index = 0
            default:
                break
            }
            return .keep
        }
        let count = filtered.count
        switch key {
        case .escape, .character("q"): return .close
        case .up, .character("k"): index = max(index - 1, 0)
        case .down, .character("j"): index = min(index + 1, count)
        case .home, .character("g"): index = 0
        case .end, .character("G"): index = count
        case .pageUp, .clearLine: index = max(index - 8, 0)
        case .pageDown: index = min(index + 8, count)
        case .character("/"): searching = true
        case .character("e"):
            let shown = filtered
            guard index < shown.count else { return .keep }
            return .manage(shown[index].id)
        case .character("n"): return .newSession
        case .enter:
            let shown = filtered
            guard index < shown.count else { return .newSession }
            return .open(shown[index].id)
        default: break
        }
        return .keep
    }

    /// Replaces the rows after a change to the sessions, keeping the filter. The highlight goes back to the top, as Rust does.
    public mutating func reload(_ items: [Item]) {
        self.items = items
        index = 0
    }

    /// The fill under every modal: opaque, so no background of the screen behind (a code block, a table) shows through the
    /// frame. A `.plain` fill would keep those backgrounds, since a cell without one keeps its own.
    static let modalSurface = ScreenLine.Style(on: .background)

    /// Paints the picker over `canvas`. The modal's cells are cleared first, as the Rust backdrop clears its area, so the
    /// screen behind shows only outside the frame. `now` dates the relative ages.
    /// The rows the picker needs for all its sessions, its frame and its message rows: each session takes two, the
    /// "+ New session" row one. It counts every session, not the filtered ones, so the box holds still while searching.
    var boxRows: Int { 4 + (items.isEmpty ? 2 : items.count * 2 + 1) }

    public func draw(into canvas: inout ScreenCanvas, now: Date) {
        let box = Box.modal(width: canvas.width, height: canvas.height, rows: boxRows)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        let shown = filtered
        let hint: String
        if searching {
            hint = " Ctrl+U clear · Enter/Esc finish "
        } else if index >= shown.count {
            hint = SessionsDialog.hint(["Enter new", "/ search"], close: "q close", width: box.width - 3)
        } else {
            hint = SessionsDialog.hint(
                ["Enter open", "/ search", "j/k move", "e manage", "n new"], close: "q close", width: box.width - 3)
        }
        Self.drawFrame(into: &canvas, box: box, heading: " Sessions ", hint: hint)

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let contentRight = contentX + contentWidth
        let count = "\(shown.count)/\(items.count)"
        let countX = contentRight - ScreenText.columns(of: count)
        let limit = countX >= contentX + 12 ? countX - 1 : contentRight
        if limit < contentRight {
            Self.put(count, row: top + 1, column: countX, style: .muted, limit: contentRight, into: &canvas)
        }
        let column = Self.put("Search  ", row: top + 1, column: contentX, style: .bold, limit: limit, into: &canvas)
        let label = searching ? filter + "▏" : (filter.isEmpty ? "/ to search" : filter)
        Self.put(Self.truncateMiddle(label, limit - column), row: top + 1, column: column,
                 style: .plain, limit: limit, into: &canvas)

        // The list starts below the search row and its blank line, and ends above the bottom border.
        let listTop = top + 3
        let listHeight = bottom - listTop
        if items.isEmpty {
            Self.put("No saved sessions.", row: listTop, column: contentX, style: .plain, limit: contentRight, into: &canvas)
            guard !searching else { return }
            Self.put(
                "Press Enter to start a new session.", row: listTop + 1, column: contentX, style: .muted,
                limit: contentRight, into: &canvas)
            return
        }
        if shown.isEmpty {
            Self.put("No matching sessions.", row: listTop, column: contentX, style: .plain, limit: contentRight, into: &canvas)
            Self.put(
                searching ? "Try another search or press Ctrl+U to clear." : "Press / to edit the filter or Enter to start a new session.", row: listTop + 1, column: contentX,
                style: .muted, limit: contentRight, into: &canvas)
            return
        }

        let rowWidth = contentWidth - 2
        // Two lines a session when they all fit, or when the list has room to scroll through a few of them.
        let showDetails = listHeight >= 4 || listHeight >= shown.count * 2 + 1
        let selected = min(index, shown.count)
        let entries = shown.enumerated().map { position, item in
            Entry(
                lines: showDetails
                    ? [
                        titleLine(item, rowWidth: rowWidth, selected: position == selected),
                        detailLine(item, rowWidth: rowWidth, now: now),
                    ]
                    : [titleLine(item, rowWidth: rowWidth, selected: position == selected)],
                selected: position == selected)
        } + [Entry(lines: [[Piece(text: selected == shown.count ? "▸ " : "  ", style: .plain),
                             Piece(text: "  + New session", style: .plain)]],
                   selected: selected == shown.count)]

        // The list scrolls the least it can to keep the highlighted row on screen, as the Rust list does.
        var offset = 0
        while offset < selected, entries[offset...selected].reduce(0, { $0 + $1.lines.count }) > listHeight {
            offset += 1
        }
        var row = listTop
        for entry in entries[offset...] {
            guard row + entry.lines.count <= bottom else { break }
            for pieces in entry.lines {
                if entry.selected {
                    canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
                }
                var column = contentX
                for piece in pieces {
                    column = Self.put(
                        piece.text, row: row, column: column, style: entry.selected ? .selected : piece.style,
                        limit: contentRight, into: &canvas)
                }
                row += 1
            }
        }
    }

    /// The first line of a session row: the marker, the title clipped to fit, and the badge for the current session.
    private func titleLine(_ item: Item, rowWidth: Int, selected: Bool) -> [Piece] {
        let current = item.id == currentSessionID
        let badge = current && rowWidth >= 20 ? " · current" : ""
        let running = item.running && rowWidth >= 20 ? " · running" : ""
        let budget = max(0, rowWidth - (2 + ScreenText.columns(of: badge) + ScreenText.columns(of: running)))
        return [
            Piece(text: selected ? "▸ " : "  ", style: .plain),
            Piece(text: (current ? "\u{f111}" : "\u{f10c}") + " ", style: current ? .bold : .muted),
            Piece(text: ScreenText.fit(Self.displayTitle(item.title), budget), style: .bold),
            Piece(text: running, style: .bold),
            Piece(text: badge, style: .bold),
        ]
    }


    /// The second line of a session row: the workspace with its icon, then the age, message count and model. Only the
    /// title line carries the highlight marker, as the Rust picker draws it.
    private func detailLine(_ item: Item, rowWidth: Int, now: Date) -> [Piece] {
        let detailBudget = rowWidth - 2
        let workspace = Self.truncateMiddle(item.workspaceName, min(detailBudget / 3, 20))
        let messages = item.messageCount == 1 ? "message" : "messages"
        var metadata = " · \(RelativeAge.label(for: item.updatedAt, now: now)) · \(item.messageCount) \(messages)"
        let model = item.model.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if rowWidth >= 60, !model.isEmpty {
            metadata += " · \(model)"
        }
        let style: ScreenLine.Style = item.workspaceCurrent ? .bold : .muted
        return [
            Piece(text: "  ", style: .plain),
            Piece(text: "\u{f07b} ", style: style),
            Piece(text: workspace, style: style),
            Piece(
                text: ScreenText.fit(metadata, max(0, detailBudget - ScreenText.columns(of: workspace))),
                style: .muted),
        ]
    }

    /// The rounded frame: the heading on the top edge and, when given, the key hints on the bottom edge.
    /// The text of a frame hint for a box `width` columns wide: `optional` parts in priority order, joined with " · ", with
    /// as many kept as fit, then `close`, which is always kept and shown last. A hint never cuts the close key short of
    /// its own text, so `q close` or `Esc close` stays on screen at 60 columns.
    static func hint(_ optional: [String], close: String, width: Int) -> String {
        " " + joined(optional, essential: close, width: width - 2) + " "
    }

    /// `optional` parts in order, dropped from the end until the line fits `width`, then `essential` (placed last, or first
    /// when `essentialFirst`). The essential part is never dropped.
    static func joined(_ optional: [String], essential: String, essentialFirst: Bool = false, width: Int) -> String {
        var kept: [String] = []
        var used = ScreenText.columns(of: essential)
        for part in optional {
            let next = used + 3 + ScreenText.columns(of: part)
            guard next <= width else { break }
            kept.append(part)
            used = next
        }
        let parts = essentialFirst ? [essential] + kept : kept + [essential]
        return parts.joined(separator: " · ")
    }

    static func drawFrame(into canvas: inout ScreenCanvas, box: Box, heading headingText: String, hint hintText: String) {
        let top = box.y
        let bottom = box.y + box.height - 1
        let left = box.x
        let right = box.x + box.width - 1
        // A title or hint wider than the frame is cut with an ellipsis; without that it would run over the right edge.
        let heading = ScreenText.fit(headingText, max(box.width - 3, 0))
        let hint = ScreenText.fit(hintText, max(box.width - 3, 0))

        canvas.write("╭", row: top, column: left)
        canvas.write(heading, row: top, column: left + 1, style: .bold)
        let topFill = max(0, box.width - 2 - ScreenText.columns(of: heading))
        canvas.write(String(repeating: "─", count: topFill), row: top, column: left + 1 + ScreenText.columns(of: heading))
        canvas.write("╮", row: top, column: right)

        for row in (top + 1)..<bottom {
            canvas.write("│", row: row, column: left)
            canvas.write("│", row: row, column: right)
        }

        canvas.write("╰", row: bottom, column: left)
        canvas.write(hint, row: bottom, column: left + 1, style: .muted)
        let bottomFill = max(0, box.width - 2 - ScreenText.columns(of: hint))
        canvas.write(String(repeating: "─", count: bottomFill), row: bottom, column: left + 1 + ScreenText.columns(of: hint))
        canvas.write("╯", row: bottom, column: right)
    }

    /// Writes `text` at `column` clipped to `limit`, and returns the column after it.
    @discardableResult
    private static func put(
        _ text: String, row: Int, column: Int, style: ScreenLine.Style, limit: Int, into canvas: inout ScreenCanvas
    ) -> Int {
        canvas.write(text, row: row, column: column, style: style, maxWidth: max(0, limit - column))
        return column + ScreenText.columns(of: text)
    }

    /// The title with its whitespace collapsed, or the placeholder a session without one shows.
    public static func displayTitle(_ title: String) -> String {
        let collapsed = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? "Untitled session" : collapsed
    }

    /// `value` cut to `maxCells` columns with an ellipsis in the middle, keeping both ends (Rust `truncate_middle`).
    static func truncateMiddle(_ value: String, _ maxCells: Int) -> String {
        guard maxCells > 0 else { return "" }
        if ScreenText.columns(of: value) <= maxCells { return value }
        if maxCells <= 2 { return "…" }
        let chars = Array(value)
        let widths = chars.map { ScreenText.columns(of: $0) }
        let payload = maxCells - 1
        let leftTarget = payload / 2
        let rightTarget = payload - leftTarget

        var leftCount = 0
        var leftWidth = 0
        while leftCount < chars.count {
            if leftWidth + widths[leftCount] > leftTarget { break }
            leftWidth += widths[leftCount]
            leftCount += 1
        }
        var rightStart = chars.count
        var rightWidth = 0
        while rightStart > leftCount {
            if rightWidth + widths[rightStart - 1] > rightTarget { break }
            rightWidth += widths[rightStart - 1]
            rightStart -= 1
        }
        var remaining = max(0, payload - (leftWidth + rightWidth))
        while true {
            var progressed = false
            if leftCount < rightStart, widths[leftCount] <= remaining {
                remaining -= widths[leftCount]
                leftCount += 1
                progressed = true
            }
            if leftCount < rightStart, widths[rightStart - 1] <= remaining {
                remaining -= widths[rightStart - 1]
                rightStart -= 1
                progressed = true
            }
            if !progressed { break }
        }
        return String(chars[..<leftCount]) + "…" + String(chars[rightStart...])
    }

    /// A styled run of text in a row.
    private struct Piece {
        let text: String
        let style: ScreenLine.Style
    }

    /// One picker row: its lines, and whether the highlight is on it.
    private struct Entry {
        let lines: [[Piece]]
        let selected: Bool
    }

    /// The modal's rectangle on the screen.
    struct Box {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        /// The Rust `modal_rect` at `percentX` by `percentY` (82 by 76 for the picker): the share of the screen, held between
        /// the shape's minimum and cap, centered on the screen. With `rows`, the box is only as tall as its content needs
        /// (at least a few rows), still within the same cap, so a list with four rows does not open 30 rows of nothing.
        static func modal(width: Int, height: Int, percentX: Int = 82, percentY: Int = 76, rows: Int? = nil) -> Box {
            guard width > 0, height > 0 else { return Box(x: 0, y: 0, width: width, height: height) }
            let shape = Shape(width: width, height: height)
            let widthCap: Int
            let minimumWidth: Int
            switch shape {
            case .ultraWide: widthCap = 148
            case .wide: widthCap = 132
            case .standard: widthCap = 116
            case .portrait: widthCap = max(width - 2, 1)
            case .shortWide: widthCap = 120
            case .compact, .tiny: widthCap = width
            }
            switch shape {
            case .tiny: minimumWidth = width
            case .portrait: minimumWidth = min(width, 44)
            case .compact: minimumWidth = min(width, 54)
            default: minimumWidth = min(width, 64)
            }
            let boxWidth = min(max(width * percentX / 100, minimumWidth), widthCap, width)

            let heightCap: Int
            switch shape {
            case .shortWide: heightCap = max(height - 1, 1)
            case .portrait: heightCap = max(height - 2, 1)
            default: heightCap = height
            }
            let minimumHeight = shape == .tiny || shape == .shortWide ? min(height, 6) : min(height, 12)
            let boxHeight: Int
            if let rows {
                boxHeight = min(max(rows, min(height, 6)), max(height * percentY / 100, minimumHeight), heightCap, height)
            } else {
                boxHeight = min(max(height * percentY / 100, minimumHeight), heightCap, height)
            }
            return Box(x: (width - boxWidth) / 2, y: (height - boxHeight) / 2, width: boxWidth, height: boxHeight)
        }
    }

    /// The responsive shape the Rust layout picks for a terminal, which sets the modal's caps.
    private enum Shape {
        case tiny, shortWide, portrait, compact, standard, wide, ultraWide

        init(width: Int, height: Int) {
            if width < 34 || height < 9 {
                self = .tiny
                return
            }
            // The corrected aspect: columns to twice the rows, in percent.
            let aspect = width * 100 / max(height * 2, 1)
            if height <= 14, width >= 58 {
                self = .shortWide
            } else if aspect <= 95 || (width < 96 && height >= 28 && aspect <= 140) || (width < 72 && height >= 26) {
                self = .portrait
            } else if width < 92 || height < 18 {
                self = .compact
            } else if width >= 176, aspect >= 230 {
                self = .ultraWide
            } else if width >= 132, aspect >= 150 {
                self = .wide
            } else {
                self = .standard
            }
        }
    }
}
