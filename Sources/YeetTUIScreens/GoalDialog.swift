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
        switch key {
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
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 64, percentY: 42)
        guard box.width >= 6, box.height >= 8 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: " Goal ", hint: " ↑/↓ select · Enter apply · Esc close ")
        let x = box.x + 2
        let width = box.width - 4
        func write(_ text: String, _ row: Int, _ style: ScreenLine.Style) {
            canvas.write(ScreenText.fit(text, width), row: row, column: x, style: style, maxWidth: width)
        }
        write("Goal  " + current.label, top + 1, ScreenLine.Style(.accent, bold: true))
        write("Runs until a strict judge accepts concrete evidence from tool results.", top + 2, .muted)
        var row = top + 4
        for (index, mode) in Mode.allCases.enumerated() where row < bottom - 1 {
            let isSelected = index == selected
            if isSelected { canvas.fill(row: row, column: x, width: width, style: .selected) }
            let line = (isSelected ? "▸ " : "  ") + (mode == current ? "● " : "  ")
                + mode.label.padding(toLength: 10, withPad: " ", startingAt: 0) + mode.detail
            write(line, row, isSelected ? .selected : .plain)
            row += 1
        }
        if let notice { write(notice, bottom - 1, .bold) }
    }
}
