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

    /// A context window as compact text: 200K tokens, not 200000 tokens.
    static func contextLabel(_ length: UInt64?) -> String {
        guard let length else { return "unknown context" }
        let compact: String
        if length >= 1_000_000 {
            let value = (Double(length) / 100_000).rounded() / 10
            compact = (value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)) + "M"
        } else if length >= 1_000 {
            compact = "\(length / 1_000)K"
        } else {
            compact = "\(length)"
        }
        return compact + " tokens"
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

    /// The index of the model under a screen cell, if the pointer is on a listed row.
    private func item(atRow row: Int, column: Int, width: Int, height: Int) -> Int? {
        let box = box(width: width, height: height)
        guard box.width >= 6, box.height >= 6,
              column >= box.x + 2, column < box.x + box.width - 2 else { return nil }
        let visible = matches
        let top = box.y + 2
        let capacity = max(0, box.y + box.height - 2 - top)
        let start = max(0, selected - capacity + 1)
        guard capacity > 0, row >= top, row < top + capacity else { return nil }
        let index = start + row - top
        guard index >= 0, index < min(visible.count, start + capacity) else { return nil }
        return index
    }

    /// A click on a listed model selects it, for the caller to choose as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let index = item(atRow: row, column: column, width: width, height: height) else { return false }
        selected = index
        return true
    }

    /// The cells of the model row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        guard item(atRow: row, column: column, width: width, height: height) != nil else { return nil }
        let box = box(width: width, height: height)
        return (box.x + 2)..<(box.x + box.width - 2)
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
        let shown = Array(visible[start..<max(start, min(visible.count, start + capacity))])
        // One name column and a right-aligned context column keep the list scannable (DATA-01).
        let nameWidth = min(
            shown.map { ScreenText.columns(of: $0.id) }.max() ?? 0, max(8, contentWidth * 2 / 5))
        let hasCurrent = shown.contains { $0.id == current }
        for (offset, item) in shown.enumerated() {
            let isSelected = start + offset == selected
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let style: ScreenLine.Style = isSelected ? .selected : .plain
            let mutedStyle: ScreenLine.Style = isSelected ? .selected : .muted
            let context = Self.contextLabel(item.contextLength)
            let stateX = contentX + 2 + nameWidth + 1
            let contextX = contentX + contentWidth - ScreenText.columns(of: context)
            let fixedEnd = contentX + 2 + nameWidth + (hasCurrent ? 8 : 0)
            canvas.write(isSelected ? "▸ " : "  ", row: row, column: contentX, style: style)
            canvas.write(ScreenText.fit(item.id, nameWidth), row: row, column: contentX + 2, style: style, maxWidth: nameWidth)
            if hasCurrent {
                canvas.write(item.id == current ? "current" : "", row: row, column: stateX, style: mutedStyle, maxWidth: 7)
            }
            if contextX >= fixedEnd + 1 {
                canvas.write(context, row: row, column: contextX, style: mutedStyle,
                             maxWidth: contentX + contentWidth - contextX)
            } else {
                // Too narrow for a right column: the context follows the name with one space, cut to fit.
                canvas.write(context, row: row, column: fixedEnd, style: mutedStyle,
                             maxWidth: max(0, contentX + contentWidth - fixedEnd))
            }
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
