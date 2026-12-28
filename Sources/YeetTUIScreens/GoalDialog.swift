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
        case .up, .character("k"):
            selected = max(selected - 1, 0)
        case .down, .character("j"):
            selected = min(selected + 1, Mode.allCases.count - 1)
        case .enter, .character(" "):
            return .apply(Mode.allCases[selected])
        default:
            break
        }
        return .keep
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let widthBox = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 64, percentY: 80)
        let contentWidth = max(widthBox.width - 4, 1)
        let intro = ScreenText.wrap(
            "Runs until a strict judge accepts concrete evidence from tool results.", width: contentWidth)
        var lines: [(text: String, style: ScreenLine.Style, selected: Bool)] = [
            ("Goal  " + current.label, ScreenLine.Style(.accent, bold: true), false)
        ]
        lines += intro.map { ($0, ScreenLine.Style.muted, false) }
        lines.append(("", .plain, false))
        for (index, mode) in Mode.allCases.enumerated() {
            let isSelected = index == selected
            let marker = isSelected ? "▸ " : "  "
            let state = mode == current ? "● " : "  "
            let style: ScreenLine.Style = isSelected ? .selected : .plain
            lines.append((marker + state + mode.label, style, isSelected))
            for part in ScreenText.wrap(mode.detail, width: max(contentWidth - 4, 1)) {
                lines.append(("    " + part, style, isSelected))
            }
        }
        if let notice {
            lines += ScreenText.wrap(notice, width: contentWidth).map { ($0, ScreenLine.Style.bold, false) }
        }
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
