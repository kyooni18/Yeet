import Foundation

/// Confirms an explicit quit during an active run. Quitting stops the run and saves its partial output.
public struct StopConfirmDialog: Equatable, Sendable {
    /// What the answer does: stop the run and quit, or keep it running.
    public enum Answer: Equatable, Sendable {
        case stop
        case keep
    }

    public init() {}

    /// The answer for a key, or nil when the key does not answer the dialog. `y` and Enter stop, and `n` and Esc keep.
    public func handle(_ key: ScreenKey) -> Answer? {
        switch KeyboardLayout.command(key) {
        case .character("y"), .character("Y"), .enter: return .stop
        case .character("n"), .character("N"), .escape: return .keep
        default: return nil
        }
    }

    /// Paints the dialog over `canvas`, clearing its cells first so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let width = min(canvas.width, 52)
        guard width >= 6, canvas.height >= 3 else { return }
        let contentWidth = width - 4
        let paragraphs: [(String, ScreenLine.Style)] = [
            ("The active run will stop and Yeet will exit.", .plain),
            ("Partial output stays in this session.", .plain),
            ("Ctrl+D detaches and keeps the run going.", .muted),
        ]
        let lines = paragraphs.flatMap { text, style in
            ScreenText.wrap(text, width: contentWidth).map { ($0, style) }
        }
        let height = min(canvas.height, lines.count + 3)
        let box = SessionsDialog.Box(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2,
                                     width: width, height: height)
        for row in box.y..<(box.y + height) {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        let fullHint = " y/Enter quit · n/Esc keep running "
        let hint = ScreenText.columns(of: fullHint) <= width - 3 ? fullHint : " y quit · n keep "
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Quit Yeet? ", hint: hint)
        for (offset, line) in lines.prefix(height - 2).enumerated() {
            canvas.write(line.0, row: box.y + 1 + offset, column: box.x + 2, style: line.1, maxWidth: contentWidth)
        }
    }
}
