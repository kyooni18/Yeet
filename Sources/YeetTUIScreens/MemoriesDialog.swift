import Foundation
import YeetCore

/// The Memories dialog that `/memories` and the Settings "Manage memories" row open. It lists the saved memories of this
/// workspace as the store returns them. `d` asks for a confirmation, Enter deletes the highlighted memory, and Esc closes.
public struct MemoriesDialog: Equatable, Sendable {
    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        /// The memory to delete, with the revision the store checks before it deletes.
        case delete(id: String, revision: UInt64)
    }

    /// One saved memory: its id and revision, its kind and privacy, and its text.
    public struct Item: Equatable, Sendable {
        public let id: String
        public let revision: UInt64
        public let kind: String
        public let privacy: String
        public let text: String

        public init(id: String, revision: UInt64, kind: String, privacy: String, text: String) {
            self.id = id
            self.revision = revision
            self.kind = kind
            self.privacy = privacy
            self.text = text
        }
    }

    public private(set) var items: [Item]
    /// The highlighted item, an index into `items`.
    public private(set) var selected = 0
    /// The status line: the result of the last change or an error, or nil to show the count.
    public private(set) var notice: String?
    /// True after `d`, until Enter confirms the delete or Esc cancels it.
    public private(set) var confirmingDelete = false

    public init(items: [Item]) {
        self.items = items
    }

    /// Replaces the list after a change, keeping the highlight on a row that still exists.
    public mutating func reload(_ items: [Item], notice: String? = nil) {
        self.items = items
        selected = min(selected, max(items.count - 1, 0))
        confirmingDelete = false
        self.notice = notice
    }

    /// Shows an error for the last change.
    public mutating func fail(_ message: String) {
        notice = message
        confirmingDelete = false
    }

    /// Reads one key. The arrows move, `d` asks to delete the highlighted memory, and Esc or `q` closes.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        if confirmingDelete {
            switch key {
            case .enter:
                confirmingDelete = false
                guard items.indices.contains(selected) else { return .keep }
                let item = items[selected]
                return .delete(id: item.id, revision: item.revision)
            case .escape:
                confirmingDelete = false
                notice = nil
            default:
                break
            }
            return .keep
        }
        switch KeyboardLayout.command(key) {
        case .escape, .character("q"):
            return .close
        case .up, .character("k"), .wheelUp:
            selected = max(selected - 1, 0)
        case .down, .character("j"), .wheelDown:
            selected = min(selected + 1, max(items.count - 1, 0))
        case .home:
            selected = 0
        case .end:
            selected = max(items.count - 1, 0)
        case .character("d"):
            guard items.indices.contains(selected) else { return .keep }
            confirmingDelete = true
            notice = "Press Enter to delete this memory, or Esc to keep it."
        default:
            break
        }
        return .keep
    }

    /// The screen cells of the memory row under the pointer.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 84, percentY: 70, rows: max(items.count, 1) + 4)
        guard box.width >= 6, box.height >= 6, !items.isEmpty else { return nil }
        let contentX = box.x + 2
        let contentWidth = box.width - 4
        guard column >= contentX, column < contentX + contentWidth else { return nil }
        let listTop = box.y + 2
        let capacity = max(0, box.y + box.height - 2 - listTop)
        let start = max(0, min(selected, items.count - 1) - capacity + 1)
        let offset = row - listTop
        guard capacity > 0, offset >= 0, offset < capacity else { return nil }
        let index = start + offset
        guard index >= start, index < min(items.count, start + capacity) else { return nil }
        return (index, contentX..<(contentX + contentWidth))
    }

    /// A click on a listed memory selects it.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.index
        return true
    }

    /// The cells of the memory row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        // Sized to all the memories (a frame, a blank row, one row each and the status row), within the 70 percent cap.
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 84, percentY: 70, rows: max(items.count, 1) + 4)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Memories ",
            hint: " ↑/↓ navigate · d delete · Esc close ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        var row = top + 2
        if items.isEmpty {
            canvas.write(
                ScreenText.fit("No memories are saved for this workspace.", contentWidth), row: row, column: contentX,
                style: .muted, maxWidth: contentWidth)
        }
        // The list scrolls to keep the highlighted memory on screen, as the model picker does.
        let capacity = max(0, bottom - 1 - row)
        let start = max(0, min(selected, items.count - 1) - capacity + 1)
        for index in start..<max(start, min(items.count, start + capacity)) {
            let item = items[index]
            let isSelected = index == selected
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let text = item.text.replacingOccurrences(of: "\n", with: " ")
            let line = (isSelected ? "▸ " : "  ") + "[\(item.kind), \(item.privacy)] " + text
            canvas.write(
                ScreenText.fit(line, contentWidth), row: row, column: contentX,
                style: isSelected ? .selected : .plain, maxWidth: contentWidth)
            row += 1
        }

        let status = notice ?? "\(items.count) saved \(items.count == 1 ? "memory" : "memories")."
        canvas.write(
            ScreenText.fit(status, contentWidth), row: bottom - 1, column: contentX,
            style: notice == nil ? .muted : .bold, maxWidth: contentWidth)
    }
}
