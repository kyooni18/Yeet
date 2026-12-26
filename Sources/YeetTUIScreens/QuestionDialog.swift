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
    /// The box is as tall as its question and answers need (up to 80% of the window), and a one-column gutter on each side
    /// is cleared too, so the transcript's rail beside the box does not show through as a stray bar.
    public func draw(into canvas: inout ScreenCanvas) {
        // The width does not depend on the height, so measure the wrapped text at that width first.
        let widthBox = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 80, percentY: 80)
        let contentWidth = widthBox.width - 4
        let questionRows = ScreenText.wrap(question.question, width: contentWidth)
        let answerRows = answerLines(width: contentWidth)
        // Two frame rows, a blank row above and below the content, and the content itself.
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 80, percentY: 80,
            rows: 4 + questionRows.count + answerRows.count)
        guard box.width >= 6, box.height >= 6 else { return }
        let bottom = box.y + box.height - 1
        for row in box.y...bottom {
            if box.x > 0 { canvas.fill(row: row, column: box.x - 1, width: 1, style: SessionsDialog.modalSurface) }
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
            let right = box.x + box.width
            if right < canvas.width { canvas.fill(row: row, column: right, width: 1, style: SessionsDialog.modalSurface) }
        }

        var optional: [String] = []
        if question.options.count > 1 {
            optional.append("1-\(question.options.count) choose")
        } else if !question.options.isEmpty {
            optional.append("1 choose")
        }
        optional.append("Enter send")
        if question.allowCustom { optional.append("type an answer") }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Question ",
            hint: SessionsDialog.hint(optional, close: "Esc skip", width: box.width - 3))

        // The question keeps its place when the box is at its cap: its last visible row says so, and the answers stay whole.
        let room = max(1, box.height - 4 - answerRows.count)
        var lines = questionRows.count > room
            ? Array(questionRows.prefix(room)) : questionRows
        if questionRows.count > room {
            lines[room - 1] = ScreenText.fit(lines[room - 1] + "…", contentWidth)
        }
        let questionStyle = ScreenLine.Style(.accent, bold: true)
        var drawn: [(String, ScreenLine.Style)] = lines.map { ($0, questionStyle) }
        drawn += answerRows.map { ($0, ScreenLine.Style.plain) }
        for (offset, line) in drawn.enumerated() where box.y + 2 + offset < bottom - 1 {
            canvas.write(
                line.0, row: box.y + 2 + offset, column: box.x + 2, style: line.1, maxWidth: contentWidth)
        }
    }

    /// The rows under the question: a blank row, the suggested answers, and with `allowCustom` a blank row and the typed answer.
    /// A long suggestion wraps under its number, so the number and the text both stay whole.
    private func answerLines(width: Int) -> [String] {
        var rows = [""]
        for (offset, option) in question.options.enumerated() {
            for (index, part) in ScreenText.wrap(option, width: max(width - 3, 1)).enumerated() {
                rows.append(index == 0 ? "\(offset + 1)  \(part)" : "   \(part)")
            }
        }
        if question.allowCustom {
            rows.append("")
            rows.append(ScreenText.fit("> \(typed)", width))
        }
        return rows
    }
}
