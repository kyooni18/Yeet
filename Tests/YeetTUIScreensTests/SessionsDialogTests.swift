import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct SessionsDialogTests {
    private func item(
        _ id: String, _ title: String, workspace: String = "workspace", current: Bool = false, running: Bool = false
    ) -> SessionsDialog.Item {
        SessionsDialog.Item(
            id: id, title: title, model: "claude-sonnet-5-5", updatedAt: SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!,
            messageCount: 2, workspaceName: workspace, workspaceCurrent: current, running: running)
    }

    @Test func enterOpensTheHighlightedSessionAndTheLastRowStartsANewOne() {
        var dialog = SessionsDialog(items: [item("a", "First"), item("b", "Second")], currentSessionID: "b")
        // The highlight starts on the open session, so Enter opens it.
        #expect(dialog.handle(.enter) == .open("b"))
        // Moving past the last session lands on "+ New session".
        _ = dialog.handle(.down)
        #expect(dialog.handle(.enter) == .newSession)
    }

    @Test func slashSearchNarrowsTheRowsUntilEscLeavesTheSearch() {
        var dialog = SessionsDialog(items: [item("a", "Refresh the index"), item("b", "Empty session")], currentSessionID: nil)
        _ = dialog.handle(.character("/"))
        for character in "empty" { _ = dialog.handle(.character(character)) }
        #expect(dialog.filtered.map(\.id) == ["b"])
        // Esc leaves the search and keeps the filter; `q` then closes the picker.
        _ = dialog.handle(.escape)
        #expect(dialog.searching == false)
        #expect(dialog.filter == "empty")
        #expect(dialog.handle(.character("q")) == .close)
    }

    @Test func narrowTitlesKeepTheirSuffixAndTheFocusedTitleWrapsWithItsBadges() throws {
        let prefix = "월말 할인 정산 내역 검토를 위한 공통 설명과 청구 계산 확인: "
        var dialog = SessionsDialog(
            items: [item("a", prefix + "A-이월분", running: true), item("b", prefix + "B-반품분")], currentSessionID: "a")
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas, now: Date())
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let first = try #require(rows.firstIndex { $0.contains("▸") })
        let last = try #require(rows.firstIndex { $0.contains("A-이월분") })
        #expect(first < last)
        #expect(rows[first].contains("· running · current"))
        let title = rows[first...last].map { row in
            let text = row.split(separator: "│").dropFirst().first ?? ""
            return text.split(separator: "·").first ?? ""
        }.joined(separator: " ").split(whereSeparator: \.isWhitespace).dropFirst(2).joined(separator: " ")
        #expect(title == prefix + "A-이월분")
        #expect(rows.contains { $0.contains("월말 할인") && $0.contains("…") && $0.contains("B-반품분") })
        #expect(canvas.spans(row: last).contains { $0.style == .selected && $0.text.contains("A-이월분") })
        _ = dialog.handle(.down)
        #expect(dialog.handle(.enter) == .open("b"))
    }

    @Test func decomposedWorkspaceRendersAsSyllablesAndStillMatchesSearch() throws {
        let workspace = "60x20-dark-가격-정산-작업공간".decomposedStringWithCanonicalMapping
        var dialog = SessionsDialog(
            items: [item("korean", "Saved session", workspace: workspace), item("other", "Other session")],
            currentSessionID: nil)
        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.paste("작업공간"))
        _ = dialog.handle(.enter)

        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas, now: Date())
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let detail = try #require(rows.first { $0.contains("2 messages") })
        // Compare scalars because Swift string equality treats decomposed and composed Hangul as equal.
        #expect(!detail.unicodeScalars.contains { (0x1100...0x11FF).contains($0.value) })
        #expect(detail.contains("…업공간"))
        #expect(rows.contains { $0.contains("▸") && $0.contains("Saved session") })
        #expect(dialog.handle(.enter) == .open("korean"))
    }

    @Test func oversizedFocusedTitlePagesWithoutMovingSelection() {
        let title = "첫부분 " + String(repeating: "정산 내역 ", count: 65) + "마지막"
        var dialog = SessionsDialog(items: [item("a", title), item("b", "Short title")], currentSessionID: nil)
        func render() -> String {
            var canvas = ScreenCanvas(width: 60, height: 20)
            dialog.draw(into: &canvas, now: Date())
            return (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        }
        let firstPage = render()
        #expect(firstPage.contains("Title 1/2 ←/→"))
        #expect(firstPage.contains("첫부분"))
        #expect(firstPage.contains("1 of 2 ↓"))
        _ = dialog.handle(.right, width: 60, height: 20)
        #expect(render().contains("Title 2/2 ←/→"))
        #expect(render().contains("마지막"))
        #expect(dialog.handle(.enter) == .open("a"))
        _ = dialog.handle(.down)
        _ = dialog.handle(.up)
        #expect(render().contains("Title 1/2 ←/→"))
    }

    @Test func pastedSearchKeepsTheEndAndCountVisibleAndCanBeCleared() {
        var dialog = SessionsDialog(items: [item("a", "First")], currentSessionID: nil)
        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.paste(String(repeating: "검색", count: 20) + "end\n"))
        var canvas = ScreenCanvas(width: 48, height: 16)
        dialog.draw(into: &canvas, now: Date())
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("end▏"))
        #expect(text.contains("0/1"))
        #expect(text.contains("Ctrl+U"))
        #expect(!text.contains("Enter open"))
        _ = dialog.handle(.clearLine)
        #expect(dialog.filtered.map(\.id) == ["a"])
    }

    @Test func longSearchEditsAtItsGraphemeCaretAndKeepsTheCountVisible() throws {
        let prefix = String(repeating: "한국어", count: 24)
        let suffix = "작업공간"
        var dialog = SessionsDialog(items: [item("match", prefix + "가" + suffix)], currentSessionID: nil)
        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.paste(prefix + "👩🏽‍💻" + suffix))
        #expect(dialog.filtered.isEmpty)
        for _ in suffix { _ = dialog.handle(.left) }

        var canvas = ScreenCanvas(width: 60, height: 20)
        let caret = try #require(dialog.draw(into: &canvas, now: Date()))
        let search = canvas.text(row: caret.row)
        #expect(search.contains("▏작업"))
        #expect(search.contains("0/1"))
        let beforeCaret = try #require(search.split(separator: "▏").first)
        #expect(ScreenText.columns(of: beforeCaret) == caret.column)

        _ = dialog.handle(.backspace)
        #expect(dialog.filter == prefix + suffix)
        _ = dialog.handle(.character("가"))
        #expect(dialog.filtered.map(\.id) == ["match"])
        _ = dialog.handle(.right)
        _ = dialog.handle(.paste("붙"))
        #expect(dialog.filter == prefix + "가작붙업공간")
        _ = dialog.handle(.home)
        _ = dialog.handle(.clearLine)
        #expect(dialog.filter.isEmpty)
        _ = dialog.handle(.enter)
        #expect(dialog.searching == false)
    }

    @Test func resultPositionTracksVisibleSavedSessions() {
        let items = (1...9).map { item("\($0)", "정산 \($0)") }
        var dialog = SessionsDialog(items: items, currentSessionID: nil)
        func render(width: Int = 60, height: Int = 20) -> String {
            var canvas = ScreenCanvas(width: width, height: height)
            dialog.draw(into: &canvas, now: Date())
            return (0..<height).map { canvas.text(row: $0) }.joined(separator: "\n")
        }
        let top = render()
        #expect(top.contains("9/9"))
        #expect(top.contains("1–5 of 9 ↓"))
        for _ in 0..<5 { _ = dialog.handle(.down) }
        #expect(render().contains("↑ 2–6 of 9 ↓"))
        _ = dialog.handle(.end)
        let bottom = render()
        #expect(bottom.contains("↑ 5–9 of 9"))
        #expect(!bottom.contains("of 9 ↓"))
        #expect(bottom.contains("▸   + New session"))
        let wide = render(width: 100, height: 40)
        #expect(!wide.contains("of 9"))
        #expect(wide.contains("정산 1"))
        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.paste("정산 9"))
        let filtered = render()
        #expect(filtered.contains("1/9"))
        #expect(!filtered.contains(" of "))
    }

    @Test func searchArrowsRevealMatchesAndKeepTheSelectionOnFinish() {
        let items = (1...9).map { item("\($0)", "정산 \($0)") }
        var dialog = SessionsDialog(items: items, currentSessionID: nil)
        _ = dialog.handle(.end)
        _ = dialog.handle(.character("/"))
        #expect(dialog.index == 8)
        _ = dialog.handle(.paste("정산"))
        _ = dialog.handle(.left)
        for _ in 0..<10 { _ = dialog.handle(.down) }

        var canvas = ScreenCanvas(width: 60, height: 20)
        #expect(dialog.draw(into: &canvas, now: Date()) != nil)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        #expect(rows.contains { $0.contains("▸") && $0.contains("정산 9") })
        #expect(rows.contains { $0.contains("정▏산") && $0.contains("9/9") })
        #expect(!rows.contains { $0.contains("+ New session") })

        _ = dialog.handle(.up)
        #expect(dialog.handle(.escape) == .keep)
        #expect(dialog.handle(.enter) == .open("8"))
        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.up)
        #expect(dialog.handle(.enter) == .keep)
        #expect(dialog.handle(.enter) == .open("7"))

        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.character("j"))
        _ = dialog.handle(.character("k"))
        #expect(dialog.filter == "정산jk")
        #expect(dialog.filtered.isEmpty)
        _ = dialog.handle(.down)
        _ = dialog.handle(.up)
        #expect(dialog.index == 0)
        #expect(dialog.searching)
    }

    @Test func footerShowsTheActionsForEachModeAtSixtyColumns() {
        var dialog = SessionsDialog(items: [item("a", "First"), item("b", "Second")], currentSessionID: nil)
        func footer() -> String {
            var canvas = ScreenCanvas(width: 60, height: 20)
            dialog.draw(into: &canvas, now: Date())
            return (0..<canvas.height).map { canvas.text(row: $0) }.first { $0.contains("╰") } ?? ""
        }

        #expect(footer().contains("Enter open · / search · e manage · q close"))
        _ = dialog.handle(.character("/"))
        #expect(footer().contains("↑↓ move · Ctrl+U clear · ←→ edit · Enter/Esc done"))
        #expect(!footer().contains("e manage"))
        _ = dialog.handle(.escape)
        _ = dialog.handle(.end)
        #expect(footer().contains("Enter new · / search · q close"))
        #expect(!footer().contains("e manage"))
    }

    /// The box is only as tall as its sessions need, and keeps that height while a search narrows the rows.
    @Test func boxHoldsItsFittedHeightWhileSearching() {
        var dialog = SessionsDialog(items: [item("a", "First"), item("b", "Second")], currentSessionID: nil)
        // A frame, search and result position, two rows per session and one for "+ New session".
        let fitted = 4 + 2 * 2 + 1
        #expect(Self.frameHeight(dialog) == fitted)
        _ = dialog.handle(.character("/"))
        for character in "zzz" { _ = dialog.handle(.character(character)) }
        #expect(dialog.filtered.isEmpty)
        #expect(Self.frameHeight(dialog) == fitted)
    }

    /// Rows from the frame's top edge to its bottom edge, as drawn on a 100 by 40 screen.
    private static func frameHeight(_ dialog: SessionsDialog) -> Int {
        var canvas = ScreenCanvas(width: 100, height: 40)
        dialog.draw(into: &canvas, now: Date())
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        guard let top = rows.firstIndex(where: { $0.contains("╭ Sessions") }),
              let bottom = rows.firstIndex(where: { $0.contains("╰") }) else { return -1 }
        return bottom - top + 1
    }
}
