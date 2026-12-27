/// The right-click menu: a small framed list at the pointer. Copying the exact message comes first, then the clipboard
/// actions, each enabled only when it can act. The pointer or Up and Down highlight an item; a click or Enter picks it.
public struct ContextMenu: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case copyMessage(String)
        case copySelection
        case paste
        case clearSelection
    }

    public struct Item: Equatable, Sendable {
        public let title: String
        public let action: Action?
        public var isEnabled: Bool { action != nil }
    }

    public let items: [Item]
    /// The screen cell the menu was opened at.
    public let row: Int
    public let column: Int
    public private(set) var highlighted: Int?

    public init(row: Int, column: Int, message: String?, hasSelection: Bool, canPaste: Bool) {
        self.row = row
        self.column = column
        items = [
            Item(title: "Copy message", action: message.map(Action.copyMessage)),
            Item(title: "Copy selection", action: hasSelection ? .copySelection : nil),
            Item(title: "Paste", action: canPaste ? .paste : nil),
            Item(title: "Clear selection", action: hasSelection ? .clearSelection : nil),
        ]
        highlighted = items.firstIndex(where: \.isEnabled)
    }

    /// Where the menu box sits on a screen this size: at the pointer, moved in so it fits.
    public func box(width: Int, height: Int) -> (row: Int, column: Int, width: Int, height: Int) {
        let boxWidth = min(width, (items.map { ScreenText.columns(of: $0.title) }.max() ?? 0) + 4)
        let boxHeight = min(height, items.count + 2)
        let top = max(0, min(row + 1, height - boxHeight))
        let left = max(0, min(column, width - boxWidth))
        return (top, left, boxWidth, boxHeight)
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let box = box(width: canvas.width, height: canvas.height)
        guard box.width >= 4, box.height >= 3 else { return }
        let frame = ScreenLine.Style(.borderDim, on: .raised)
        let inner = box.width - 2
        canvas.write("╭" + String(repeating: "─", count: inner) + "╮", row: box.row, column: box.column, style: frame)
        for (offset, item) in items.enumerated() where offset < box.height - 2 {
            let row = box.row + 1 + offset
            let style: ScreenLine.Style
            if offset == highlighted && item.isEnabled {
                style = .selected
            } else {
                style = ScreenLine.Style(item.isEnabled ? .text : .muted, on: .raised, dim: !item.isEnabled)
            }
            canvas.write("│", row: row, column: box.column, style: frame)
            canvas.fill(row: row, column: box.column + 1, width: inner, style: style)
            canvas.write(" " + item.title, row: row, column: box.column + 1, style: style, maxWidth: inner)
            canvas.write("│", row: row, column: box.column + box.width - 1, style: frame)
        }
        canvas.write("╰" + String(repeating: "─", count: inner) + "╯", row: box.row + box.height - 1, column: box.column,
                     style: frame)
    }

    /// The item at a screen cell, if the cell is on one.
    private func item(atRow row: Int, column: Int, width: Int, height: Int) -> Int? {
        let box = box(width: width, height: height)
        let index = row - box.row - 1
        guard column > box.column, column < box.column + box.width - 1, items.indices.contains(index) else { return nil }
        return index
    }

    /// The enabled action under a click, carrying any data needed after the menu closes.
    public func action(atRow row: Int, column: Int, width: Int, height: Int) -> Action? {
        guard let index = item(atRow: row, column: column, width: width, height: height) else { return nil }
        return items[index].action
    }

    /// Highlights the item under the pointer; off the items it keeps the last one. Returns whether the highlight moved.
    public mutating func hover(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let index = item(atRow: row, column: column, width: width, height: height), items[index].isEnabled,
              index != highlighted else { return false }
        highlighted = index
        return true
    }

    /// What a key does: Up and Down move through the enabled items, Enter picks one.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case pick(Action)
    }

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch key {
        case .up, .down:
            let enabled = items.indices.filter { items[$0].isEnabled }
            guard !enabled.isEmpty else { return .keep }
            let current = highlighted.flatMap { enabled.firstIndex(of: $0) } ?? (key == .up ? enabled.count : -1)
            let next = (current + (key == .up ? -1 : 1) + enabled.count) % enabled.count
            highlighted = enabled[next]
            return .keep
        case .enter:
            guard let highlighted, let action = items[highlighted].action else { return .close }
            return .pick(action)
        case .escape:
            return .close
        default:
            return .keep
        }
    }
}
