import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct QuestionDialogTests {
    private func question(_ text: String) -> UserQuestion {
        UserQuestion(id: "q", question: text, options: ["SQLite", "PostgreSQL"], allowCustom: true)
    }

    /// The rows from the frame's top border to its bottom border.
    private func frame(_ canvas: ScreenCanvas) -> ClosedRange<Int> {
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let top = rows.firstIndex { $0.contains("╭ Question") } ?? 0
        let bottom = rows.firstIndex { $0.contains("╰") } ?? top
        return top...max(top, bottom)
    }

    /// The box is only as tall as two options need, `Esc skip` stays listed at 60 columns, and no transcript glyph shows
    /// beside the frame when the transcript runs right up to it.
    @Test func fitsItsContentKeepsSkipAndLeavesNoStrayRail() {
        let dialog = QuestionDialog(question: question("어떤 데이터베이스를 쓸까요?"))

        var wide = ScreenCanvas(width: 100, height: 40)
        dialog.draw(into: &wide)
        #expect(frame(wide).count <= 12)

        var narrow = ScreenCanvas(width: 60, height: 20)
        for row in 0..<narrow.height { narrow.write("│", row: row, column: 2) }
        dialog.draw(into: &narrow)
        let rows = (0..<narrow.height).map { narrow.text(row: $0) }
        #expect(rows.contains { $0.contains("Esc skip") })
        #expect(!frame(narrow).contains { rows[$0].hasPrefix("  │") })
    }

    @Test func overflowingQuestionAndChoicesScrollWithoutAnswering() {
        let questionRows = (1...14).map { "질문 \($0)번째 줄" }
        let optionRows = (1...3).map { option in
            (1...5).map { "선택 \(option)번의 \($0)번째 줄" }
        }
        let options = optionRows.map { $0.joined(separator: "\n") }
        var dialog = QuestionDialog(question: UserQuestion(
            id: "long", question: questionRows.joined(separator: "\n"), options: options, allowCustom: true))

        func shown() -> String {
            var canvas = ScreenCanvas(width: 60, height: 20)
            dialog.draw(into: &canvas)
            return frame(canvas).map { canvas.text(row: $0) }.joined(separator: "\n")
        }

        let first = shown()
        #expect(first.contains("↑↓ scroll · 1–"))
        #expect(first.contains(questionRows[0]))
        #expect(!first.contains(options[2].split(separator: "\n")[0]))
        var seen = first
        for _ in 0..<4 {
            #expect(dialog.handle(.pageDown, width: 60, height: 20) == nil)
            let page = shown()
            #expect(page.contains("Esc skip"))
            #expect(page.contains("│ > "))
            seen += page
        }
        for line in questionRows + optionRows.flatMap({ $0 }) {
            #expect(seen.contains(line))
        }
        for (index, lines) in optionRows.enumerated() {
            #expect(seen.contains("\(index + 1)  \(lines[0])"))
        }
        #expect(dialog.handle(.home, width: 60, height: 20) == nil)
        #expect(shown() == first)
        #expect(dialog.handle(.end, width: 60, height: 20) == nil)
        #expect(shown().contains("–30 of 30"))
        #expect(dialog.handle(.character("3"), width: 60, height: 20) == .answer(options[2]))
        #expect(dialog.handle(.enter, width: 60, height: 20) == .answer(options[0]))
        #expect(dialog.handle(.character("답"), width: 60, height: 20) == nil)
        #expect(shown().contains("> 답"))
        #expect(dialog.handle(.enter, width: 60, height: 20) == .answer("답"))
        #expect(dialog.handle(.escape, width: 60, height: 20) == .dismiss)
    }

    /// A long Korean question wraps between words, so every word reads whole at 60 columns.
    @Test func aLongKoreanQuestionWrapsBetweenWords() {
        let text = "프로젝트의 데이터베이스 마이그레이션 순서와 롤백 방법을 어떻게 정할까요?"
        var canvas = ScreenCanvas(width: 60, height: 20)
        QuestionDialog(question: question(text)).draw(into: &canvas)
        let shown = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        for word in text.split(separator: " ") {
            #expect(shown.contains(String(word)))
        }
    }

    @Test func longCustomAnswerKeepsTheEditedTailAndCaretVisible() throws {
        var dialog = QuestionDialog(question: question("어떤 데이터베이스를 쓸까요?"))
        let beginning = "처음 " + String(repeating: "가", count: 40)
        for character in beginning + "끝" {
            _ = dialog.handle(.character(character), width: 60, height: 20)
        }

        var canvas = ScreenCanvas(width: 60, height: 20)
        let caret = try #require(dialog.draw(into: &canvas))
        let tail = "… " + String(repeating: "가", count: 23) + "끝"
        #expect(canvas.text(row: caret.row).contains("│ " + tail + " │"))
        #expect(caret.column == 55)

        _ = dialog.handle(.backspace, width: 60, height: 20)
        #expect(dialog.draw(into: &canvas) == caret)
        #expect(canvas.text(row: caret.row).contains("│ … " + String(repeating: "가", count: 24) + " │"))
        #expect(dialog.handle(.enter, width: 60, height: 20) == .answer(beginning))
    }
}
