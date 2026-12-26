import Foundation
import YeetCore

/// The prompt an `ask_user` call opens. Digits 1 to 3 pick a suggested answer while nothing is typed; other characters type a
/// custom answer when the question allows one. Enter sends the typed answer (or the first option when nothing is typed), and
/// Esc dismisses the question, which the model then proceeds without.
public struct QuestionDialog: Equatable, Sendable {
    /// What the user did with the question.
    public enum Outcome: Equatable, Sendable {
        case answer(String)
        case dismiss
    }

    public let question: UserQuestion
    public private(set) var typed = ""

    public init(question: UserQuestion) {
        self.question = question
    }

    /// The outcome for a key, or nil when the key only edits the typed answer or does nothing.
    public mutating func handle(_ key: ScreenKey) -> Outcome? {
        switch key {
        case .escape:
            return .dismiss
        case .enter:
            let answer = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            if !answer.isEmpty, question.allowCustom { return .answer(answer) }
            if answer.isEmpty, let first = question.options.first { return .answer(first) }
            return nil
        case .backspace:
            if !typed.isEmpty { typed.removeLast() }
            return nil
        case .character(let character):
            if typed.isEmpty, let index = Int(String(character)), index >= 1, index <= question.options.count {
                return .answer(question.options[index - 1])
            }
            if question.allowCustom { typed.append(character) }
            return nil
        default:
            return nil
        }
    }

    /// Paints the prompt over `canvas`, clearing its cells first so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 80, percentY: 50)
        guard box.width >= 6, box.height >= 6 else { return }
        let bottom = box.y + box.height - 1
        for row in box.y...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Question ",
            hint: " 1-3 choose · type an answer · Enter send · Esc skip ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        var lines: [(String, ScreenLine.Style)] = [(question.question, ScreenLine.Style(.accent, bold: true))]
        lines.append(("", .plain))
        for (offset, option) in question.options.enumerated() {
            lines.append(("\(offset + 1)  \(option)", .plain))
        }
        if question.allowCustom {
            lines.append(("", .plain))
            lines.append(("> \(typed)", .plain))
        }
        for (offset, line) in lines.enumerated() where box.y + 2 + offset < bottom - 1 {
            canvas.write(
                ScreenText.fit(line.0, contentWidth), row: box.y + 2 + offset, column: contentX,
                style: line.1, maxWidth: contentWidth)
        }
    }
}
