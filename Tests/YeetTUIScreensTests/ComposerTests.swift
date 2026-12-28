import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct ComposerTests {
    /// Word edits, undo by word, and soft-wrap with the caret moving between wrapped rows.
    @Test func textBufferEditsUndoesAndWraps() {
        var buffer = TextBuffer()
        for character in "hello brave world" { buffer.insert(character) }
        buffer.deleteWordBackward()
        #expect(buffer.text == "hello brave ")
        buffer.undo()
        #expect(buffer.text == "hello brave world")
        buffer.undo()
        #expect(buffer.text == "hello brave")

        let lines = buffer.visualLines(width: 6)
        #expect(lines.map { buffer.text(of: $0) } == ["hello ", "brave"])
        let moved = buffer.moveVertically(by: -1, width: 6)
        #expect(moved)
        #expect(buffer.textBeforeCursor == "hello")
    }

    /// History from empty, a long paste folding into a chip that expands on send, and a continued line.
    @Test func composerHistoryPasteAndSubmit() {
        var composer = Composer(history: ["first", "second"])
        let up = composer.handle(.up, wrapWidth: 40)
        #expect(up == .handled)
        #expect(composer.text == "second")
        let down = composer.handle(.down, wrapWidth: 40)
        #expect(down == .handled)
        #expect(composer.text == "")

        _ = composer.handle(.paste("a\nb\nc\nd\ne"), wrapWidth: 40)
        #expect(composer.text == "[Pasted text #1 +5 lines]")
        _ = composer.handle(.character("\\"), wrapWidth: 40)
        _ = composer.handle(.enter, wrapWidth: 40)
        _ = composer.handle(.character("x"), wrapWidth: 40)
        let sent = composer.handle(.enter, wrapWidth: 40)
        #expect(sent == .submit("a\nb\nc\nd\ne\nx"))
    }

    @Test func composerArrowsPreserveLiveDraftsAndRestoreUntouchedStash() {
        var composer = Composer(history: ["예전 요청", "이전 요청"])
        func press(_ key: ScreenKey) {
            _ = composer.handle(key, wrapWidth: 20)
        }

        press(.up)
        press(.paste(" 수정한 초안"))
        press(.down)
        #expect(composer.text == "이전 요청 수정한 초안")

        composer.setText("첫째 줄\n마지막 줄")
        press(.up)
        let draft = composer.buffer
        #expect(draft.textBeforeCursor == "첫째 줄")
        press(.up)
        #expect(composer.buffer == draft)

        press(.historySearch)
        press(.character("요"))
        press(.historySearch)
        press(.enter)
        #expect(composer.text == "예전 요청")
        press(.down)
        #expect(composer.text == "이전 요청")
        press(.down)
        #expect(composer.buffer == draft)
    }

    /// A draft taller than the composer's eight rows cues the hidden rows beside the send arrow, follows the caret,
    /// and disappears when the whole draft fits.
    @Test func composerOverflowCuesTrackTheCaret() {
        var composer = Composer()
        let width = 60
        let bottom = 17
        let room = ComposerRow.layout(width: width, anchor: 8).room
        func drawn() -> [String] {
            var canvas = ScreenCanvas(width: width, height: 20)
            let top = ComposerRow.drawComposer(into: &canvas, bottom: bottom, width: width, anchor: 8, composer: composer, placeholder: nil)
            return (top...bottom).map { canvas.text(row: $0) }
        }
        func press(_ key: ScreenKey) { _ = composer.handle(key, wrapWidth: room) }

        // Caret at the tail of a 13-line Korean draft: lines 01–05 are hidden above, nothing below.
        composer.setText((1...13).map { String(format: "%02d 한국어 초안", $0) }.joined(separator: "\n"))
        var rows = drawn()
        #expect(rows.first?.contains("▲") == true)
        #expect(rows.first?.contains("01") == false)
        #expect(rows.last?.contains("▼") == false)
        #expect(rows.last?.contains("→") == true)
        #expect(rows.last?.contains("13") == true)

        // Caret at the top: nothing above, lines below are hidden.
        for _ in 0..<12 { press(.up) }
        rows = drawn()
        #expect(rows.first?.contains("▲") == false)
        #expect(rows.first?.contains("01") == true)
        #expect(rows.last?.contains("▼") == true)
        #expect(rows.last?.contains("08") == true)

        // Caret in the middle: rows are hidden on both sides.
        for _ in 0..<8 { press(.down) }
        rows = drawn()
        #expect(rows.first?.contains("▲") == true)
        #expect(rows.last?.contains("▼") == true)

        // A short draft that fits shows neither cue, and the whole draft is on screen.
        composer.setText("짧은 초안")
        rows = drawn()
        #expect(rows.joined().contains("▲") == false)
        #expect(rows.joined().contains("▼") == false)
        #expect(rows.joined().contains("짧은 초안"))

        // One long line wraps past eight visual rows: the cue follows the wrap, caret at the end.
        composer.setText(String(repeating: "가", count: 300))
        rows = drawn()
        #expect(rows.count == Composer.maxRows)
        #expect(rows.first?.contains("▲") == true)
        #expect(rows.last?.contains("▼") == false)
        let view = composer.view(room: room, rows: Composer.maxRows)
        #expect(view.hiddenAbove > 0 && view.hiddenBelow == 0)
    }
}

@Suite struct ScreenSelectionTests {
    /// A drag over rows reads the cells as drawn, without the spaces that end each row; a double click takes the word.
    @Test func selectionReadsDrawnTextAndWords() {
        var canvas = ScreenCanvas(width: 12, height: 3)
        canvas.write("hello world", row: 0, column: 0)
        canvas.write("│ next", row: 1, column: 0)
        let drag = ScreenSelection(anchor: .init(row: 1, column: 3), head: .init(row: 0, column: 6))
        #expect(drag.text(in: canvas) == "world\n│ ne")
        let word = ScreenSelection.word(at: .init(row: 1, column: 3), in: canvas)
        #expect(word.text(in: canvas) == "next")
        var highlighted = canvas
        drag.highlight(&highlighted)
        #expect(highlighted[0, 6].style.background == .selected && highlighted[0, 5].style.background != .selected)
    }
}

/// Serialized: the `@` tests all set the one shared workspace listing.
@Suite(.serialized) struct CommandPaletteTests {
    @Test func theBoxFitsTheMatchesAndSpellsOutACutOne() {
        let title = "설정 화면에서 한글 제목이 잘리는 버그를 고치고 팔레트에서도 전체 제목을 보여 주기"
        var palette = CommandPalette(sessions: [(id: "s1", title: title)])
        func rows() -> [String] {
            var canvas = ScreenCanvas(width: 60, height: 20)
            palette.draw(into: &canvas)
            return (0..<canvas.height).map { canvas.text(row: $0) }
        }
        let open = rows()
        let top = open.firstIndex { $0.contains("Commands") }
        #expect(open.contains { $0.contains("1/\(palette.entries.count)") })
        #expect(open.contains { $0.contains("↓") && $0.contains("more") })
        #expect(open.contains { $0.contains("Esc close") })
        for character in "설정" { _ = palette.handle(.character(character)) }
        let typed = rows()
        // The query line stays put, the box ends just under what matched, and the cut title is readable in full.
        #expect(typed.firstIndex { $0.contains("Commands") } == top)
        #expect(typed.filter { $0.contains("│") }.count < 9)
        #expect(typed.joined().contains("보여 주기"))
        #expect(palette.caret(width: 60, height: 20)?.row == (top ?? 0) + 1)
    }

    @Test func searchRanksPrefixFirstAndPicksTargets() {
        var palette = CommandPalette(sessions: [(id: "s1", title: "Fix the settings bug")])
        for character in "set" { _ = palette.handle(.character(character)) }
        #expect(palette.matches.first?.target == .run("/settings"))
        #expect(palette.matches.contains { $0.target == .session(id: "s1") })
        _ = palette.handle(.clearLine)
        for character in "model" { _ = palette.handle(.character(character)) }
        #expect(palette.handle(.enter) == .pick(.compose("/model ")))
    }

    /// `@` after a space opens the file list; Enter puts the best match in place of the word instead of sending, and an `@`
    /// inside a word (an email address) opens nothing.
    @Test func fileMentionInsertsTheBestMatch() {
        WorkspaceFiles.shared.set(["Sources/YeetTUI/main.swift", "Package.swift", "docs/Packaging.md"])
        var composer = Composer(history: [])
        for character in "see @pack" { _ = composer.handle(.character(character), wrapWidth: 40) }
        #expect(composer.mentions.isShowing(composer.buffer))
        #expect(composer.handle(.enter, wrapWidth: 40) == .handled)
        #expect(composer.text == "see @Package.swift ")
        #expect(FileMentions.token(TextBuffer("me@pack")) == nil)

        // The palette lists models and, after the commands and sessions, the matching files.
        var palette = CommandPalette(sessions: [], models: ["openai/gpt-x"], searchesFiles: true)
        for character in "pack" { _ = palette.handle(.character(character)) }
        #expect(palette.matches.first?.target == .file("Package.swift"))
        _ = palette.handle(.clearLine)
        for character in "gpt-x" { _ = palette.handle(.character(character)) }
        #expect(palette.handle(.enter) == .pick(.model("openai/gpt-x")))
    }

    /// Completing with the caret inside an `@` word takes the whole word, leaves the rest of the line and one space, and
    /// Esc keeps the list hidden while the caret moves within that word.
    @Test func fileMentionReplacesTheWholeWord() {
        WorkspaceFiles.shared.set(["src/가격표.txt"])
        func composer(_ text: String, left: Int) -> Composer {
            var composer = Composer(history: [])
            for character in text { _ = composer.handle(.character(character), wrapWidth: 60) }
            for _ in 0..<left { _ = composer.handle(.left, wrapWidth: 60) }
            return composer
        }
        var inside = composer("검토 @가격ZZ 뒤문장", left: 6)
        #expect(inside.handle(.tab, wrapWidth: 60) == .handled)
        #expect(inside.text == "검토 @src/가격표.txt 뒤문장")
        #expect(inside.buffer.textBeforeCursor == "검토 @src/가격표.txt ")

        var atEnd = composer("@가격ZZ", left: 2)
        _ = atEnd.handle(.tab, wrapWidth: 60)
        #expect(atEnd.text == "@src/가격표.txt ")

        var hidden = composer("@가격", left: 0)
        _ = hidden.handle(.escape, wrapWidth: 60)
        _ = hidden.handle(.left, wrapWidth: 60)
        #expect(!hidden.mentions.isShowing(hidden.buffer))
    }

    /// Two long Korean paths with the same prefix stay distinguishable at every width: the kept middle and the file's
    /// name at the end show the difference, the marker and position stay, and decomposed input draws composed.
    @Test func longKoreanFileMentionsKeepDistinctEndings() {
        let folder = "src/" + String(repeating: "공통업무정산보고서", count: 8) + "/"
            + String(repeating: "공통업무정산세부항목", count: 3)
        let paths = [folder + "_매출.txt", folder + "_환불.txt"].map { $0.decomposedStringWithCanonicalMapping }
        WorkspaceFiles.shared.set(paths)

        for width in [60, 100, 160] {
            var composer = Composer(history: [])
            for character in "@정산" { _ = composer.handle(.character(character), wrapWidth: width) }
            var canvas = ScreenCanvas(width: width, height: 20, background: .background)
            composer.drawPopup(into: &canvas, above: 15, column: 0, width: width)
            let rows = (0..<canvas.height).map { canvas.text(row: $0).trimmingCharacters(in: .whitespaces) }
            let first = rows.first { $0.contains("매출.txt") } ?? ""
            let second = rows.first { $0.contains("환불.txt") } ?? ""
            #expect(first.hasPrefix("▸"), "selected row keeps its marker at \(width)")
            #expect(second.hasPrefix("src/") || second.hasPrefix("src"), "second row keeps its start at \(width)")
            #expect(!first.isEmpty && !second.isEmpty && first != second)
            #expect(!first.contains("ᄀ") && !first.contains("ᅩ"), "Korean paths draw composed at \(width)")
            // The hint keeps the position of the selected match.
            #expect(rows.contains { $0.contains("1 of 2") })
            for row in rows where !row.isEmpty {
                #expect(ScreenText.columns(of: row) <= width)
            }
        }
    }
}

@Suite struct SuggestionPopupTests {
    /// The list keeps the composer's rows clear and shows its position, and a narrow hint drops keys but keeps the position.
    @Test func popupSizeAndHintFitTheRow() {
        #expect(SuggestionPopup.rows(above: 36, count: 29) == 8)
        #expect(SuggestionPopup.rows(above: 16, count: 29) == 5)
        #expect(SuggestionPopup.rows(above: 3, count: 29) == 1)
        #expect(SuggestionPopup.rows(above: 36, count: 2) == 2)

        let keys = ["↑/↓ browse", "Tab complete", "Enter run", "Esc hide"]
        #expect(SuggestionPopup.hint(position: "3 of 29", keys: keys, width: 80)
            == "3 of 29 · ↑/↓ browse · Tab complete · Enter run · Esc hide")
        let narrow = SuggestionPopup.hint(position: "3 of 29", keys: keys, width: 30)
        #expect(narrow == "3 of 29 · ↑/↓ browse")
        #expect(ScreenText.columns(of: narrow) <= 30)
        #expect(SuggestionPopup.hint(position: "3 of 29", keys: keys, width: 6) == "3 of …")
    }
}
