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

    /// A question longer than the window is cut with an ellipsis, and its answers and the skip key stay on screen.
    @Test func aQuestionTooLongForTheWindowKeepsItsAnswers() {
        let long = Array(repeating: "데이터베이스 마이그레이션 순서를 정해야 합니다.", count: 12).joined(separator: " ")
        var canvas = ScreenCanvas(width: 60, height: 20)
        QuestionDialog(question: question(long)).draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        #expect(rows.contains { $0.contains("…") })
        #expect(rows.contains { $0.contains("1  SQLite") })
        #expect(rows.contains { $0.contains("Esc skip") })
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
}
