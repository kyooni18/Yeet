import Foundation
import YeetCore

/// A read-only modal that shows a titled list of lines, scrolled with the arrows. The `/help`, `/workspace` and `/provider`
/// commands open it. It changes nothing: Esc, Enter or `q` closes it.
public struct InfoDialog: Equatable, Sendable {
    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
    }

    public let title: String
    public let lines: [String]
    /// The index of the first line shown.
    public private(set) var offset = 0

    public init(title: String, lines: [String]) {
        self.title = title
        self.lines = lines
    }

    /// Reads one key. The arrows and Page keys scroll, and the close keys return `.close`.
    public mutating func handle(_ key: ScreenKey, pageSize: Int = 8) -> Outcome {
        let last = max(lines.count - 1, 0)
        switch key {
        case .escape, .enter, .character("q"):
            return .close
        case .up, .character("k"):
            offset = max(offset - 1, 0)
        case .down, .character("j"):
            offset = min(offset + 1, last)
        case .pageUp:
            offset = max(offset - pageSize, 0)
        case .pageDown:
            offset = min(offset + pageSize, last)
        case .home:
            offset = 0
        case .end:
            offset = last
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
            into: &canvas, box: box, heading: " \(title) ",
            hint: " ↑/↓ scroll · Esc close ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        var row = top + 2
        for line in lines[min(offset, lines.count)...] where row < bottom {
            canvas.write(
                ScreenText.fit(line, contentWidth), row: row, column: contentX, style: .plain, maxWidth: contentWidth)
            row += 1
        }
    }
}
