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
    private var scrollOffset = 0

    public init(question: UserQuestion) {
        self.question = question
    }

    /// Navigation and text editing keep the question pending.
    public mutating func handle(_ key: ScreenKey, width: Int, height: Int) -> Outcome? {
        switch key {
        case .up, .down, .pageUp, .pageDown, .home, .end, .wheelUp, .wheelDown:
            scroll(key, width: width, height: height)
            return nil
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

    private mutating func scroll(_ key: ScreenKey, width: Int, height: Int) {
        guard let layout = layout(width: width, height: height) else { return }
        let page = max(1, layout.room - 1)
        let next: Int
        switch key {
        case .up: next = layout.offset - 1
        case .down: next = layout.offset + 1
        case .pageUp: next = layout.offset - page
        case .pageDown: next = layout.offset + page
        case .home: next = 0
        case .end: next = layout.lastOffset
        case .wheelUp: next = layout.offset - 3
        case .wheelDown: next = layout.offset + 3
        default: return
        }
        scrollOffset = min(max(next, 0), layout.lastOffset)
    }

    /// Paints the prompt over `canvas`, clearing its cells first so the screen behind shows only outside the frame.
    /// The box is as tall as its question and answers need (up to 80% of the window), and a one-column gutter on each side
    /// is cleared too, so the transcript's rail beside the box does not show through as a stray bar.
    /// Returns the caret position when the question accepts a custom answer.
    @discardableResult
    public func draw(into canvas: inout ScreenCanvas) -> Caret? {
        guard let layout = layout(width: canvas.width, height: canvas.height) else { return nil }
        let box = layout.box
        let contentWidth = box.width - 4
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

        let end = min(layout.lines.count, layout.offset + layout.room)
        let bodyTop = box.y + 1 + layout.padding
        let questionStyle = ScreenLine.Style(.accent, bold: true)
        for index in layout.offset..<end {
            canvas.write(
                layout.lines[index], row: bodyTop + index - layout.offset, column: box.x + 2,
                style: index < layout.questionRows ? questionStyle : .plain, maxWidth: contentWidth)
        }
        if layout.lastOffset > 0 {
            canvas.write(
                "↑↓ scroll · \(layout.offset + 1)–\(end) of \(layout.lines.count)", row: bottom - 1,
                column: box.x + 2, style: .muted, maxWidth: contentWidth)
        }
        guard question.allowCustom else { return nil }
        let input = visibleInput(width: contentWidth)
        let row = bodyTop + end - layout.offset + layout.padding
        let column = box.x + 2
        canvas.write(input.text, row: row, column: column, maxWidth: contentWidth)
        // When the field fills its row, the caret can still use the padding cell inside the right border.
        return Caret(row: row, column: column + input.columns)
    }

    private func visibleInput(width: Int) -> (text: String, columns: Int) {
        // Keep a whole wide character visible even in a box too narrow for the prompt marker.
        let markerWidth = width >= 4 ? 2 : 0
        var start = typed.endIndex
        var columns = markerWidth
        while start > typed.startIndex {
            let previous = typed.index(before: start)
            let cells = ScreenText.columns(of: typed[previous])
            guard columns + cells <= width else { break }
            columns += cells
            start = previous
        }
        let marker = markerWidth == 0 ? "" : (start == typed.startIndex ? "> " : "… ")
        return (marker + typed[start...], columns)
    }

    /// The option row under a screen cell: its option index and the cells the row fills.
    private func option(atRow row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        guard let layout = layout(width: width, height: height), !question.options.isEmpty else { return nil }
        let box = layout.box
        let contentX = box.x + 2
        let contentWidth = box.width - 4
        guard column >= contentX, column < contentX + contentWidth else { return nil }
        let bodyTop = box.y + 1 + layout.padding
        let end = min(layout.lines.count, layout.offset + layout.room)
        let index = layout.offset + row - bodyTop
        guard row >= bodyTop, index < end else { return nil }
        var cursor = layout.questionRows + 1
        for (offset, option) in question.options.enumerated() {
            let count = ScreenText.wrap(option, width: max(contentWidth - 3, 1)).count
            if index >= cursor, index < cursor + count { return (offset, contentX..<(contentX + contentWidth)) }
            cursor += count
        }
        return nil
    }

    /// A click on a listed option answers with it, as its number key does.
    public func click(row: Int, column: Int, width: Int, height: Int) -> Int? {
        option(atRow: row, column: column, width: width, height: height)?.index
    }

    /// The cells of the option row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        option(atRow: row, column: column, width: width, height: height)?.columns
    }

    private struct Layout {
        let box: SessionsDialog.Box
        let lines: [String]
        let questionRows: Int
        let padding: Int
        let room: Int
        let offset: Int

        var lastOffset: Int { max(0, lines.count - room) }
    }

    private func layout(width: Int, height: Int) -> Layout? {
        // The width does not depend on the height, so measure the wrapped text at that width first.
        let widthBox = SessionsDialog.Box.modal(width: width, height: height, percentX: 80, percentY: 80)
        guard widthBox.width >= 6 else { return nil }
        let contentWidth = widthBox.width - 4
        let questionRows = ScreenText.wrap(question.question, width: contentWidth)
        var lines = questionRows
        lines.append("")
        for (offset, option) in question.options.enumerated() {
            // Continuations line up with the first row's text, under its number.
            for (index, part) in ScreenText.wrap(option, width: max(contentWidth - 3, 1)).enumerated() {
                lines.append(index == 0 ? "\(offset + 1)  \(part)" : "   \(part)")
            }
        }
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 80, percentY: 80,
            rows: 4 + lines.count + (question.allowCustom ? 2 : 0))
        guard box.height >= 6 else { return nil }
        let padding = box.height >= 8 ? 1 : 0
        // Keep the custom field and the footer outside the viewport. On overflow, use the bottom blank for the scroll cue.
        let customRows = question.allowCustom ? 1 + padding : 0
        let room = box.height - 3 - padding - customRows
        return Layout(
            box: box, lines: lines, questionRows: questionRows.count, padding: padding, room: room,
            offset: min(scrollOffset, max(0, lines.count - room)))
    }
}
