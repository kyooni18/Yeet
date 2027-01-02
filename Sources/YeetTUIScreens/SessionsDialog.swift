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
    /// The highlight among the filtered rows. In normal mode the row after the last session is "+ New session".
    public private(set) var index: Int
    public var filter: String { query.text }
    public private(set) var searching = false
    private var query = TextBuffer()
    private var titlePage = 0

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

    /// Reads one key. In search, typing edits the filter and Up/Down select matches until Enter or Esc.
    public mutating func handle(_ key: ScreenKey, width: Int = 0, height: Int = 0) -> Outcome {
        let previousIndex = index
        defer { if index != previousIndex { titlePage = 0 } }
        if searching {
            switch key {
            case .escape, .enter:
                searching = false
                return .keep
            case .up, .wheelUp:
                index = max(index - 1, 0)
                return .keep
            case .down, .wheelDown:
                index = min(index + 1, max(filtered.count - 1, 0))
                return .keep
            case .left, .right, .home, .end:
                _ = query.apply(key, multiline: false)
                return .keep
            case .backspace:
                query.deleteBackward()
            case .clearLine:
                query = TextBuffer()
            case .paste(let text):
                query.insert(text.filter { character in
                    !character.isNewline && !character.unicodeScalars.contains { $0.properties.generalCategory == .control }
                })
            case .character(let character):
                query.insert(character)
            default:
                return .keep
            }
            index = 0
            titlePage = 0
            return .keep
        }
        // Not searching: no text field is under the key, so a jamo reads as the letter on its key. While searching
        // (above) the same jamo is typed into the query.
        let key = KeyboardLayout.command(key)
        let shown = filtered
        let count = shown.count
        switch key {
        case .escape, .character("q"): return .close
        case .up, .character("k"), .wheelUp: index = max(index - 1, 0)
        case .down, .character("j"), .wheelDown: index = min(index + 1, count)
        case .home, .character("g"): index = 0
        case .end, .character("G"): index = count
        case .pageUp, .clearLine: index = max(index - 8, 0)
        case .pageDown: index = min(index + 8, count)
        case .left, .right, .character("h"), .character("l"):
            guard index < count else { break }
            let box = fittedBox(width: width, height: height)
            guard box.width >= 6, box.height >= 6 else { break }
            let page = focusedTitle(shown[index], box: box, resultCount: count)
            let delta = key == .left || key == .character("h") ? -1 : 1
            titlePage = min(max(0, page.index + delta), page.count - 1)
        case .character("/"):
            query.moveToLineEnd()
            index = min(index, max(count - 1, 0))
            searching = true
        case .character("e"):
            guard index < shown.count else { return .keep }
            return .manage(shown[index].id)
        case .character("n"): return .newSession
        case .enter:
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
        titlePage = 0
    }

    /// The fill under every modal: opaque, so no background of the screen behind (a code block, a table) shows through the
    /// frame. A `.plain` fill would keep those backgrounds, since a cell without one keeps its own.
    static let modalSurface = ScreenLine.Style(on: .background)

    private func fittedBox(width: Int, height: Int) -> Box {
        // Frame, search and result position, two rows per session, then "+ New session".
        let rows = 4 + (items.isEmpty ? 2 : items.count * 2 + 1)
        let base = Box.modal(width: width, height: height, rows: rows)
        let cap = Box.modal(width: width, height: height)
        guard base.height < cap.height, base.width >= 6 else { return base }
        // A short list reserves enough height for its longest focused title, even while filtering.
        let extra = items.lazy.map { wrappedTitle($0, rowWidth: base.width - 6).count - 1 }.max() ?? 0
        return Box.modal(width: width, height: height, rows: rows + extra)
    }

    private static let searchLabel = "Search  "

    private func searchLayout(box: Box, resultCount: Int) -> (start: Int, limit: Int, count: String) {
        let start = box.x + 2 + Self.searchLabel.count
        let right = box.x + box.width - 2
        let count = "\(resultCount)/\(items.count)"
        let countColumn = right - ScreenText.columns(of: count)
        return countColumn >= start + 4 ? (start, countColumn - 1, count) : (start, right, "")
    }

    /// Keeps an adjacent grapheme on each side of the caret when there is room, then fills the remaining columns.
    private func searchWindow(width: Int) -> (text: String, caret: Int) {
        let before = query.textBeforeCursor.precomposedStringWithCanonicalMapping
        let after = String(filter.dropFirst(query.cursor)).precomposedStringWithCanonicalMapping
        let beforeWidth = ScreenText.columns(of: before)
        let afterWidth = ScreenText.columns(of: after)
        if beforeWidth + 1 + afterWidth <= width {
            return (before + "▏" + after, beforeWidth)
        }
        let next = after.first.map { ScreenText.columns(of: $0) } ?? 0
        // Give the suffix some context without pushing the text before the caret out of view.
        let afterBudget = max(min(afterWidth, (width - 1) / 3), next + (afterWidth > next ? 1 : 0))
        let beforeBudget = max(0, width - 1 - afterBudget)

        var start = before.endIndex
        var used = 0
        while start > before.startIndex {
            let previous = before.index(before: start)
            let size = ScreenText.columns(of: before[previous])
            // Reserve an ellipsis only when earlier text still exists.
            let cue = previous == before.startIndex ? 0 : 1
            guard used + size + cue <= beforeBudget else { break }
            used += size
            start = previous
        }
        let leading = (start > before.startIndex && beforeBudget > 0 ? "…" : "") + before[start...]
        let caret = ScreenText.columns(of: leading)
        return (leading + "▏" + ScreenText.fit(after, width - caret - 1), caret)
    }

    /// Paints the picker and returns its editing caret, which also anchors terminal IME composition.
    @discardableResult
    public func draw(into canvas: inout ScreenCanvas, now: Date) -> Caret? {
        let box = fittedBox(width: canvas.width, height: canvas.height)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        let shown = filtered
        let selected = min(index, shown.count)
        let focused = selected < shown.count ? focusedTitle(shown[selected], box: box, resultCount: shown.count) : nil
        let hint: String
        if searching {
            hint = Self.hint(["↑↓ move", "Ctrl+U clear", "←→ edit"], close: "Enter/Esc done", width: box.width - 3)
        } else if index >= shown.count {
            hint = SessionsDialog.hint(["Enter new", "/ search"], close: "q close", width: box.width - 3)
        } else {
            hint = SessionsDialog.hint(
                ["Enter open", "/ search", "e manage", "j/k move", "n new"], close: "q close", width: box.width - 3)
        }
        let heading = focused.map { page in
            page.count > 1
                ? " Sessions · Title \(page.index + 1)/\(page.count)\(searching ? "" : " ←/→") "
                : " Sessions "
        } ?? " Sessions "
        Self.drawFrame(into: &canvas, box: box, heading: heading, hint: hint)

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let contentRight = contentX + contentWidth
        let search = searchLayout(box: box, resultCount: shown.count)
        if !search.count.isEmpty {
            Self.put(search.count, row: top + 1, column: search.limit + 1, style: .muted, limit: contentRight, into: &canvas)
        }
        Self.put(Self.searchLabel, row: top + 1, column: contentX, style: .bold, limit: search.limit, into: &canvas)
        let room = search.limit - search.start
        var caret: Caret?
        if searching, room > 0 {
            let window = searchWindow(width: room)
            Self.put(window.text, row: top + 1, column: search.start, style: .plain, limit: search.limit, into: &canvas)
            caret = Caret(row: top + 1, column: search.start + window.caret)
        } else if room > 0 {
            let text = Self.truncateMiddle(query.isEmpty ? "/ to search" : filter.precomposedStringWithCanonicalMapping, room)
            Self.put(text, row: top + 1, column: search.start, style: .plain, limit: search.limit, into: &canvas)
        }

        // The list starts below the search and result position rows and ends above the bottom border.
        let listTop = top + 3
        let listHeight = bottom - listTop
        if items.isEmpty {
            Self.put("No saved sessions.", row: listTop, column: contentX, style: .plain, limit: contentRight, into: &canvas)
            guard !searching else { return caret }
            Self.put(
                "Press Enter to start a new session.", row: listTop + 1, column: contentX, style: .muted,
                limit: contentRight, into: &canvas)
            return caret
        }
        if shown.isEmpty {
            Self.put("No matching sessions.", row: listTop, column: contentX, style: .plain, limit: contentRight, into: &canvas)
            Self.put(
                searching ? "Try another search or press Ctrl+U to clear." : "Press / to edit the filter or Enter to start a new session.", row: listTop + 1, column: contentX,
                style: .muted, limit: contentRight, into: &canvas)
            return caret
        }

        let rowWidth = contentWidth - 2
        // Two lines a session when they all fit, or when the list has room to scroll through a few of them.
        let showDetails = Self.showsDetails(listHeight: listHeight, resultCount: shown.count)
        let entryHeight = showDetails ? 2 : 1
        let selectedHeight = focused.map { max(1, $0.lines.count) + entryHeight - 1 } ?? 1
        // All rows above the selection are compact, so only format the entries that fit.
        let offset = Self.firstShown(selected: selected, listHeight: listHeight, selectedHeight: selectedHeight,
                                     entryHeight: entryHeight)
        var visibleEnd = offset
        var row = listTop
        let rowCount = shown.count + (searching ? 0 : 1)
        for position in offset..<rowCount {
            let isSelected = position == selected
            let isNew = position == shown.count
            let height = isSelected ? selectedHeight : (isNew ? 1 : entryHeight)
            guard row + height <= bottom else { break }
            let lines: [[Piece]]
            if isNew {
                lines = [[Piece(text: isSelected ? "▸   + New session" : "    + New session", style: .plain)]]
            } else {
                visibleEnd = position + 1
                let item = shown[position]
                let page = isSelected ? focused?.lines : nil
                let title = page?.first ?? Self.truncateMiddle(Self.displayTitle(item.title), titleBudget(item, rowWidth: rowWidth))
                var itemLines = [titleLine(item, title: title, rowWidth: rowWidth, selected: isSelected)]
                if let page {
                    itemLines += page.dropFirst().map { [Piece(text: "    " + $0, style: .bold)] }
                }
                if showDetails {
                    itemLines.append(detailLine(item, rowWidth: rowWidth, now: now))
                }
                lines = itemLines
            }
            for pieces in lines {
                if isSelected {
                    canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
                }
                var column = contentX
                for piece in pieces {
                    column = Self.put(
                        piece.text, row: row, column: column, style: isSelected ? .selected : piece.style,
                        limit: contentRight, into: &canvas)
                }
                row += 1
            }
        }
        if visibleEnd > offset, offset > 0 || visibleEnd < shown.count {
            let first = offset + 1
            let range = first == visibleEnd ? "\(first)" : "\(first)–\(visibleEnd)"
            let above = offset > 0 ? "↑ " : ""
            let below = visibleEnd < shown.count ? " ↓" : ""
            let position = "\(above)\(range) of \(shown.count)\(below)"
            Self.put(ScreenText.fit(position, contentWidth), row: top + 2, column: contentX, style: .muted,
                     limit: contentRight, into: &canvas)
        }
        return caret
    }

    private static func firstShown(selected: Int, listHeight: Int, selectedHeight: Int, entryHeight: Int) -> Int {
        max(0, selected - (listHeight - selectedHeight) / entryHeight)
    }

    /// A click on a listed session, or on the New session row, selects it for the caller to open as Enter does. Returns
    /// whether the click was on a row. While the search field is being edited it takes no clicks.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = rowHit(row: row, column: column, width: width, height: height) else { return false }
        index = hit.position
        return true
    }

    /// The cells of the listed session or New session row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        rowHit(row: row, column: column, width: width, height: height)?.columns
    }

    /// The drawn row under a screen cell: its position in the list (`shown.count` is the New session row) and the cells it
    /// fills. Shared by hover and click so they always agree.
    private func rowHit(row: Int, column: Int, width: Int, height: Int) -> (position: Int, columns: Range<Int>)? {
        let box = fittedBox(width: width, height: height)
        let shown = filtered
        guard !searching, !items.isEmpty, !shown.isEmpty, box.width >= 6, box.height >= 6,
              column >= box.x + 2, column < box.x + box.width - 2 else { return nil }
        let bottom = box.y + box.height - 1
        let listTop = box.y + 3
        let listHeight = bottom - listTop
        let selected = min(index, shown.count)
        let entryHeight = Self.showsDetails(listHeight: listHeight, resultCount: shown.count) ? 2 : 1
        let selectedHeight = selected < shown.count
            ? max(1, focusedTitle(shown[selected], box: box, resultCount: shown.count).lines.count) + entryHeight - 1 : 1
        let columns = (box.x + 2)..<(box.x + box.width - 2)
        var top = listTop
        for position in Self.firstShown(selected: selected, listHeight: listHeight, selectedHeight: selectedHeight,
                                        entryHeight: entryHeight)...shown.count {
            let rows = position == selected ? selectedHeight : position == shown.count ? 1 : entryHeight
            guard top + rows <= bottom else { break }
            if row >= top, row < top + rows { return (position, columns) }
            top += rows
        }
        return nil
    }

    private static func showsDetails(listHeight: Int, resultCount: Int) -> Bool {
        listHeight >= 4 || listHeight >= resultCount * 2 + 1
    }

    private func titleBadges(_ item: Item, rowWidth: Int) -> String {
        guard rowWidth >= 20 else { return "" }
        return (item.running ? " · running" : "") + (item.id == currentSessionID ? " · current" : "")
    }

    private func titleBudget(_ item: Item, rowWidth: Int) -> Int {
        max(0, rowWidth - 2 - ScreenText.columns(of: titleBadges(item, rowWidth: rowWidth)))
    }

    private func wrappedTitle(_ item: Item, rowWidth: Int) -> [String] {
        let width = titleBudget(item, rowWidth: rowWidth)
        return ScreenText.wrap(Self.displayTitle(item.title), width: width).map { ScreenText.fit($0, width) }
    }

    private func focusedTitle(_ item: Item, box: Box, resultCount: Int) -> (lines: ArraySlice<String>, index: Int, count: Int) {
        let lines = wrappedTitle(item, rowWidth: box.width - 6)
        let listHeight = box.height - 4
        let pageSize = listHeight - (Self.showsDetails(listHeight: listHeight, resultCount: resultCount) ? 1 : 0)
        let count = max(1, (lines.count + pageSize - 1) / pageSize)
        let page = min(titlePage, count - 1)
        let start = page * pageSize
        return (lines[start..<min(start + pageSize, lines.count)], page, count)
    }

    /// The marker, the first row of the title and any running or current badge.
    private func titleLine(_ item: Item, title: String, rowWidth: Int, selected: Bool) -> [Piece] {
        let current = item.id == currentSessionID
        return [
            Piece(text: selected ? "▸ " : "  ", style: .plain),
            Piece(text: (current ? "●" : "○") + " ", style: current ? .bold : .muted),
            Piece(text: title, style: .bold),
            Piece(text: titleBadges(item, rowWidth: rowWidth), style: .bold),
        ]
    }

    /// The second line of a session row: the workspace with its icon, then the age, message count and model. Only the
    /// title line carries the highlight marker, as the Rust picker draws it.
    private func detailLine(_ item: Item, rowWidth: Int, now: Date) -> [Piece] {
        let detailBudget = rowWidth - 2
        // macOS paths can arrive as decomposed Hangul, which terminals may draw as separate jamo.
        let workspaceName = item.workspaceName.precomposedStringWithCanonicalMapping
        let workspace = Self.truncateMiddle(workspaceName, min(detailBudget / 3, 20))
        let messages = item.messageCount == 1 ? "message" : "messages"
        var metadata = " · \(RelativeAge.label(for: item.updatedAt, now: now)) · \(item.messageCount) \(messages)"
        let model = item.model.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if rowWidth >= 60, !model.isEmpty {
            metadata += " · \(model)"
        }
        let style: ScreenLine.Style = item.workspaceCurrent ? .bold : .muted
        return [
            Piece(text: "  ", style: .plain),
            Piece(text: "└ ", style: style),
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

    /// The modal's rectangle on the screen.
    struct Box {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        /// The Rust `modal_rect` at `percentX` by `percentY` (82 by 76 for the picker): the share of the screen, held between
        /// the shape's minimum and cap, centered on the screen. With `rows`, the box is only as tall as its content needs
        /// (at least a few rows), still within the same cap, so a list with four rows does not open 30 rows of nothing.
        static func modal(
            width: Int, height: Int, percentX: Int = 82, percentY: Int = 76,
            rows: Int? = nil, minimumWidth requestedWidth: Int = 0
        ) -> Box {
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
            let boxWidth = min(max(width * percentX / 100, minimumWidth, requestedWidth), widthCap, width)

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
