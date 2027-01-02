import Foundation
import YeetCore

/// The Reasoning dialog that `/reasoning` and the Settings row open. It lists the levels the current model supports, with
/// `auto` first, and marks the saved one. It does not write anything: Enter returns `Outcome.apply(level)` for the caller to
/// save, where a nil level means `auto` (clear the saved level).
public struct ReasoningDialog: Equatable, Sendable {
    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        /// A level to save, or nil for `auto`.
        case apply(String?)
    }

    /// The model the choices are for, shown in the title. Nil when no model is set.
    public let model: String?
    /// The saved level, or nil for `auto`.
    public let current: String?
    /// The choices in display order, `auto` first.
    public let choices: [String]
    /// The highlighted choice, an index into `choices`.
    public private(set) var selected: Int
    /// The status line: the result of the last change, or nil to show the hint.
    public private(set) var notice: String?

    public init(model: String?, current: String?) {
        self.model = model
        self.current = current
        choices = ReasoningPolicy.choices(for: model)
        let saved = current ?? "auto"
        selected = choices.firstIndex(of: saved) ?? 0
    }

    /// Shows an error for the last change.
    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Reads one key. The arrows move, Enter or Space applies the highlighted choice, and Esc closes.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch KeyboardLayout.command(key) {
        case .escape:
            return .close
        case .up, .character("k"), .wheelUp:
            selected = max(selected - 1, 0)
        case .down, .character("j"), .wheelDown:
            selected = min(selected + 1, choices.count - 1)
        case .enter, .character(" "):
            notice = nil
            let choice = choices[selected]
            return .apply(choice == "auto" ? nil : choice)
        default:
            break
        }
        return .keep
    }

    /// The screen cells of the reasoning level under the pointer.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        let widthBox = SessionsDialog.Box.modal(width: width, height: height, percentX: 70, percentY: 80)
        let contentWidth = max(widthBox.width - 4, 1)
        let status = ScreenText.wrap(notice ?? "Auto uses the provider default.", width: contentWidth)
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 70, percentY: 80,
            rows: choices.count + status.count + 3)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let contentX = box.x + 2
        guard column >= contentX, column < contentX + contentWidth else { return nil }
        let listTop = box.y + 2
        let statusTop = box.y + box.height - 1 - status.count
        let first = max(0, selected - max(statusTop - listTop, 1) + 1)
        let index = first + row - listTop
        guard row >= listTop, row < statusTop, choices.indices.contains(index) else { return nil }
        return (index, contentX..<(contentX + contentWidth))
    }

    /// A click on a listed level selects it, for the caller to apply as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.index
        return true
    }

    /// The cells of the level row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let widthBox = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 70, percentY: 80)
        let contentWidth = max(widthBox.width - 4, 1)
        let status = ScreenText.wrap(notice ?? "Auto uses the provider default.", width: contentWidth)
        // The frame, the model line, one row per level and the status.
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 70, percentY: 80,
            rows: choices.count + status.count + 3)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Reasoning ",
            hint: SessionsDialog.hint(["↑/↓ navigate", "Enter apply"], close: "Esc close", width: box.width - 3))

        let contentX = box.x + 2
        let saved = current ?? "auto"
        Self.write(
            "Model: \(model ?? "none")", row: top + 1, column: contentX, width: contentWidth,
            style: ScreenLine.Style(.accent, bold: true), into: &canvas)
        var row = top + 2
        let statusTop = bottom - status.count
        // Scrolls so the highlighted level stays visible on a very short window.
        let first = max(0, selected - max(statusTop - row, 1) + 1)
        for (index, choice) in choices.enumerated() where index >= first && row < statusTop {
            let isSelected = index == selected
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let marker = isSelected ? "▸ " : "  "
            let state = choice == saved ? "current" : ""
            let style = isSelected ? ScreenLine.Style.selected : ScreenLine.Style.plain
            let line = marker + choice.padding(toLength: 10, withPad: " ", startingAt: 0) + state
            Self.write(line, row: row, column: contentX, width: contentWidth, style: style, into: &canvas)
            row += 1
        }
        for (offset, line) in status.enumerated() where statusTop + offset > top + 1 {
            Self.write(
                line, row: statusTop + offset, column: contentX, width: contentWidth,
                style: notice == nil ? .muted : .bold, into: &canvas)
        }
    }

    /// Writes `text` clipped to `width`, starting at `column`.
    private static func write(
        _ text: String, row: Int, column: Int, width: Int, style: ScreenLine.Style, into canvas: inout ScreenCanvas
    ) {
        canvas.write(ScreenText.fit(text, width), row: row, column: column, style: style, maxWidth: width)
    }
}
