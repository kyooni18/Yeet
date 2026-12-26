import Foundation

/// Searchable model catalog shared by /model and Settings.
public struct ModelPickerDialog: Equatable, Sendable {
    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        /// The `provider/model` id to save.
        case choose(String)
    }

    /// One cached model: its `provider/model` id and its context window when the cache knows it.
    public struct Item: Equatable, Sendable {
        public let id: String
        public let contextLength: UInt64?

        public init(id: String, contextLength: UInt64?) {
            self.id = id
            self.contextLength = contextLength
        }
    }

    public private(set) var items: [Item]
    public let current: String?
    public private(set) var query = TextBuffer()
    /// The highlighted item, an index into the filtered list.
    public private(set) var selected = 0
    public private(set) var notice: String?
    public var isLoading = false

    public init(items: [Item], current: String?) {
        self.items = items
        self.current = current
        selected = items.firstIndex { $0.id == current } ?? 0
    }

    public var matches: [Item] {
        let terms = query.text.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return items }
        return items.filter { item in terms.allSatisfy { item.id.localizedCaseInsensitiveContains($0) } }
    }

    public mutating func reload(_ items: [Item]) {
        let previous = matches
        let highlighted = previous.indices.contains(selected) ? previous[selected].id : current
        self.items = items
        selected = matches.firstIndex { $0.id == highlighted } ?? 0
        isLoading = false
    }

    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Printable characters edit the search. Only navigation keys move the selection.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch key {
        case .escape:
            return .close
        case .up, .wheelUp, .pageUp:
            selected = max(0, selected - (key == .pageUp ? 8 : 1))
        case .down, .wheelDown, .pageDown:
            selected = min(selected + (key == .pageDown ? 8 : 1), max(0, matches.count - 1))
        case .enter:
            let visible = matches
            guard visible.indices.contains(selected) else { return .keep }
            notice = nil
            return .choose(visible[selected].id)
        case .character, .backspace, .clearLine, .paste, .deleteWordBackward, .killToEnd, .deleteForward:
            if key == .clearLine { query = TextBuffer() }
            else { _ = ComposerRow.edit(key, draft: &query) }
            selected = 0
            notice = nil
        default:
            _ = ComposerRow.edit(key, draft: &query)
        }
        return .keep
    }

    private static let searchLabel = "Search: "

    /// The box is as tall as all the models need (counted before the search, so it does not move while typing), within the
    /// 70 percent cap; a long list scrolls inside it.
    private func box(width: Int, height: Int) -> SessionsDialog.Box {
        SessionsDialog.Box.modal(width: width, height: height, percentX: 84, percentY: 70, rows: max(items.count, 1) + 4)
    }

    private func searchField(width: Int) -> (text: String, caret: Int) {
        ComposerRow.field(draft: query, columns: width - Self.searchLabel.count + ComposerRow.marker.count)
    }

    public func caret(width: Int, height: Int) -> Caret? {
        let box = box(width: width, height: height)
        guard box.width > Self.searchLabel.count + 4, box.height >= 6 else { return nil }
        return Caret(row: box.y + 1, column: box.x + 2 + Self.searchLabel.count + searchField(width: box.width - 4).caret)
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let box = box(width: canvas.width, height: canvas.height)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Model ",
            hint: SessionsDialog.hint(["↑/↓ navigate", "Enter choose"], close: "Esc close", width: box.width - 3))

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let field = searchField(width: contentWidth)
        canvas.write(Self.searchLabel + field.text, row: top + 1, column: contentX, style: .bold, maxWidth: contentWidth)
        let visible = matches
        var row = top + 2
        if visible.isEmpty {
            let message = isLoading ? "Loading models…" : (items.isEmpty ? "No models available." : "No matching models.")
            canvas.write(message, row: row, column: contentX, style: .muted, maxWidth: contentWidth)
        }
        let capacity = max(0, bottom - 1 - row)
        let start = max(0, selected - capacity + 1)
        for index in start..<max(start, min(visible.count, start + capacity)) {
            let item = visible[index]
            let isSelected = index == selected
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let context = item.contextLength.map { "\($0) tokens" } ?? "unknown context"
            let marker = item.id == current ? "current  " : ""
            let line = (isSelected ? "▸ " : "  ") + item.id + "  " + marker + context
            canvas.write(
                ScreenText.fit(line, contentWidth), row: row, column: contentX,
                style: isSelected ? .selected : .plain, maxWidth: contentWidth)
            row += 1
        }

        let count = "\(visible.count)/\(items.count) models"
        let status = notice ?? (isLoading
            ? "Refreshing available models…"
            : SessionsDialog.joined(
                ["/model provider/model sets an ID directly"], essential: count, essentialFirst: true, width: contentWidth))
        canvas.write(
            ScreenText.fit(status, contentWidth), row: bottom - 1,
            column: contentX, style: notice == nil ? .muted : .bold, maxWidth: contentWidth)
    }
}
