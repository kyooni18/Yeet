import Foundation
import YeetCore

/// The prompt a tool opens when it needs the user's leave to act outside the project or to run a restricted command. It answers
/// the request the broker holds: `y` allows it once, `a` allows that kind of request for the session, and `n` or Esc refuses it.
/// The prompt is shown while the request waits; the caller passes the answer to the broker.
public struct PermissionPromptDialog: Equatable, Sendable {
    public let request: PermissionRequest

    public init(request: PermissionRequest) {
        self.request = request
    }

    /// The answer for a key, or nil when the key does not answer the prompt.
    public func handle(_ key: ScreenKey) -> PermissionDecision? {
        switch key {
        case .character("y"), .character("Y"): return .once
        case .character("a"), .character("A"): return .session
        case .character("n"), .character("N"), .escape: return .deny
        default: return nil
        }
    }

    /// Paints the prompt over `canvas`, clearing its cells first so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 80, percentY: 40)
        guard box.width >= 6, box.height >= 6 else { return }
        let bottom = box.y + box.height - 1
        for row in box.y...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: .plain)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Permission needed ",
            hint: " y allow once · a allow for this session · n deny ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let lines: [(String, ScreenLine.Style)] = [
            (request.reason, .plain),
            ("Operation: \(request.operation)", ScreenLine.Style(.accent, bold: true)),
            ("Target: \(request.target)", .plain),
        ]
        for (offset, line) in lines.enumerated() where box.y + 2 + offset < bottom - 1 {
            canvas.write(
                ScreenText.fit(line.0, contentWidth), row: box.y + 2 + offset, column: contentX,
                style: line.1, maxWidth: contentWidth)
        }
    }
}
