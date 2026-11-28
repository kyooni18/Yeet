import Foundation
import YeetCore

/// The Model dialog that the Settings Model row opens. It lists the models in the saved catalog cache, which Rust writes to
/// `model-catalog.json`, with the current one marked. It does not fetch the catalog. Enter returns `Outcome.choose(id)` for the
/// caller to save as the default model.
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

    public let items: [Item]
    /// The saved default model, marked in the list.
    public let current: String?
    /// The highlighted item, an index into `items`.
    public private(set) var selected = 0
    /// The status line: the result of the last change or an error, or nil to show the hint.
    public private(set) var notice: String?

    public init(items: [Item], current: String?) {
        self.items = items
        self.current = current
        if let current, let index = items.firstIndex(where: { $0.id == current }) {
            selected = index
        }
    }

    /// Shows an error for the last change.
    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Reads one key. The arrows move, Enter or Space chooses the highlighted model, and Esc closes.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch key {
        case .escape:
            return .close
        case .up, .character("k"):
            selected = max(selected - 1, 0)
        case .down, .character("j"):
            selected = min(selected + 1, max(items.count - 1, 0))
        case .enter, .character(" "):
            guard items.indices.contains(selected) else { return .keep }
            notice = nil
            return .choose(items[selected].id)
        default:
            break
        }
        return .keep
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 84, percentY: 70)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: .plain)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Model ",
            hint: " ↑/↓ navigate · Enter choose · Esc close ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        var row = top + 2
        if items.isEmpty {
            canvas.write(
                ScreenText.fit("No models are cached yet.", contentWidth), row: row, column: contentX,
                style: .muted, maxWidth: contentWidth)
        }
        for (index, item) in items.enumerated() where row < bottom - 1 {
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

        canvas.write(
            ScreenText.fit(notice ?? "Choosing a model saves it as the default.", contentWidth), row: bottom - 1,
            column: contentX, style: notice == nil ? .muted : .bold, maxWidth: contentWidth)
    }
}
