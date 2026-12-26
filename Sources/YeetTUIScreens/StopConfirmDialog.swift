import Foundation

/// The confirmation explicit quit opens while a reply runs. Stopping cancels the reply, which keeps what it has streamed in its session,
/// and then the TUI quits. Keeping closes the dialog, and the reply goes on. Ctrl-D detaches instead, which leaves the reply
/// running in the background.
public struct StopConfirmDialog: Equatable, Sendable {
    /// What the answer does: stop the run and quit, or keep it running.
    public enum Answer: Equatable, Sendable {
        case stop
        case keep
    }

    public init() {}

    /// The answer for a key, or nil when the key does not answer the dialog. `y` and Enter stop, and `n` and Esc keep.
    public func handle(_ key: ScreenKey) -> Answer? {
        switch key {
        case .character("y"), .character("Y"), .enter: return .stop
        case .character("n"), .character("N"), .escape: return .keep
        default: return nil
        }
    }

    /// Paints the dialog over `canvas`, clearing its cells first so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 80, percentY: 40)
        guard box.width >= 6, box.height >= 6 else { return }
        let bottom = box.y + box.height - 1
        for row in box.y...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Stop the running reply? ",
            hint: " y/Enter stop and quit · n/Esc keep running ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let lines: [(String, ScreenLine.Style)] = [
            ("The reply stops. What it has streamed so far stays in this session.", .plain),
            ("Ctrl+D detaches instead: the reply keeps running in the background.", .muted),
        ]
        for (offset, line) in lines.enumerated() where box.y + 2 + offset < bottom - 1 {
            canvas.write(
                ScreenText.fit(line.0, contentWidth), row: box.y + 2 + offset, column: contentX,
                style: line.1, maxWidth: contentWidth)
        }
    }
}
