import Foundation

/// The Goal dialog that a bare `/goal` opens (Rust `draw_goal`). It lists Off, On and Infinite, marks the current one, and
/// returns the choice for the caller to save.
public struct GoalDialog: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Equatable, Sendable {
        case off, on, infinite

        var label: String { rawValue.uppercased() }

        var detail: String {
            switch self {
            case .off: "Replies end normally."
            case .on: "Keep working until the strict judge accepts; pause on a real blocker."
            case .infinite: "Like On, but never pause: work around blockers and keep going."
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case apply(Mode)
    }

    public let current: Mode
    public private(set) var selected: Int
    public private(set) var notice: String?

    public init(current: Mode) {
        self.current = current
        selected = Mode.allCases.firstIndex(of: current) ?? 0
    }

    public mutating func fail(_ message: String) {
        notice = message
    }

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch KeyboardLayout.command(key) {
        case .escape:
            return .close
        case .up, .character("k"), .wheelUp:
            selected = max(selected - 1, 0)
        case .down, .character("j"), .wheelDown:
            selected = min(selected + 1, Mode.allCases.count - 1)
        case .enter, .character(" "):
            return .apply(Mode.allCases[selected])
        default:
            break
        }
        return .keep
    }

    /// One drawn line of the Goal dialog: its text and style, whether it belongs to the highlighted mode, and which mode
    /// it names (nil for the intro and notice lines).
    private struct Line {
        let text: String
        let style: ScreenLine.Style
        let selected: Bool
        let mode: Int?
    }

    private func drawnLines(width: Int, height: Int) -> (lines: [Line], contentWidth: Int) {
        let widthBox = SessionsDialog.Box.modal(width: width, height: height, percentX: 64, percentY: 80)
        let contentWidth = max(widthBox.width - 4, 1)
        let intro = ScreenText.wrap(
            "Runs until a strict judge accepts concrete evidence from tool results.", width: contentWidth)
        var lines: [Line] = [
            Line(text: "Goal  " + current.label, style: ScreenLine.Style(.accent, bold: true), selected: false, mode: nil)
        ]
        lines += intro.map { Line(text: $0, style: .muted, selected: false, mode: nil) }
        lines.append(Line(text: "", style: .plain, selected: false, mode: nil))
        for (index, mode) in Mode.allCases.enumerated() {
            let isSelected = index == selected
            let marker = isSelected ? "▸ " : "  "
            let state = mode == current ? "● " : "  "
            let style: ScreenLine.Style = isSelected ? .selected : .plain
            lines.append(Line(text: marker + state + mode.label, style: style, selected: isSelected, mode: index))
            for part in ScreenText.wrap(mode.detail, width: max(contentWidth - 4, 1)) {
                lines.append(Line(text: "    " + part, style: style, selected: isSelected, mode: index))
            }
        }
        if let notice {
            lines += ScreenText.wrap(notice, width: contentWidth)
                .map { Line(text: $0, style: ScreenLine.Style.bold, selected: false, mode: nil) }
        }
        return (lines, contentWidth)
    }

    /// The screen cells of the mode row under the pointer.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        let drawn = drawnLines(width: width, height: height)
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 64, percentY: 80, rows: drawn.lines.count + 2)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let contentX = box.x + 2
        let contentWidth = box.width - 4
        guard column >= contentX, column < contentX + contentWidth else { return nil }
        let offset = row - (box.y + 1)
        guard offset >= 0, offset < drawn.lines.count, row < box.y + box.height - 1,
              let mode = drawn.lines[offset].mode else { return nil }
        return (mode, contentX..<(contentX + contentWidth))
    }

    /// A click on a mode selects it, for the caller to apply as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.index
        return true
    }

    /// The cells of the mode row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let drawn = drawnLines(width: canvas.width, height: canvas.height)
        let lines = drawn.lines
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 64, percentY: 80, rows: lines.count + 2)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Goal ",
            hint: SessionsDialog.hint(["↑/↓ select", "Enter apply"], close: "Esc close", width: box.width - 3))
        let x = box.x + 2
        let width = box.width - 4
        var row = top + 1
        for line in lines where row < bottom {
            if line.selected {
                canvas.fill(row: row, column: x, width: width, style: .selected)
            }
            if !line.text.isEmpty {
                canvas.write(line.text, row: row, column: x, style: line.style, maxWidth: width)
            }
            row += 1
        }
    }
}
