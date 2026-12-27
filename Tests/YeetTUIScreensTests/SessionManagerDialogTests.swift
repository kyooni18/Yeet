import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct SessionManagerDialogTests {
    @Test func theOpenSessionCanBeRenamedButNotMovedOrDeleted() {
        var manager = SessionManagerDialog(id: "a", title: "Rich", workspaces: ["/work"])
        _ = manager.handle(.character("m"), currentSessionID: "a")
        #expect(manager.stage == .actions)
        #expect(manager.error != nil)
        #expect(manager.handle(.character("r"), currentSessionID: "a") == .keep)
        #expect(manager.stage == .rename)
    }

    private func drawnRows(_ manager: SessionManagerDialog, width: Int, height: Int) -> [String] {
        var canvas = ScreenCanvas(width: width, height: height)
        manager.draw(into: &canvas)
        return (0..<height).map { canvas.text(row: $0) }
    }

    private func frame(_ rows: [String]) -> (top: Int, bottom: Int) {
        (
            rows.firstIndex { $0.contains("╭") } ?? -1,
            rows.firstIndex { $0.contains("╰") } ?? -1
        )
    }

    /// The box is only as tall as the stage it shows: the three choices, each form, and a form's error line each fit
    /// their own rows at wide sizes instead of opening the 72 percent box, with the hint directly above the bottom
    /// border. A long Korean title still wraps whole and grows the box by its wrapped rows at 60 columns.
    @Test func eachStageFitsItsRows() {
        var manager = SessionManagerDialog(id: "b", title: "Old", workspaces: ["/work"])
        func boxHeight(_ manager: SessionManagerDialog, width: Int, height: Int) -> (rows: [String], height: Int) {
            let rows = drawnRows(manager, width: width, height: height)
            let frame = frame(rows)
            return (rows, frame.bottom - frame.top + 1)
        }

        var result = boxHeight(manager, width: 160, height: 45)
        #expect(result.height == 9) // title, blank, three choices, blank, hint, two borders
        #expect(result.rows[frame(result.rows).bottom - 1].contains("j/k select · Enter continue · q/Esc back"))

        _ = manager.handle(.character("r"), currentSessionID: nil)
        result = boxHeight(manager, width: 100, height: 40)
        #expect(result.height == 8) // title, blank, prompt, text, blank, hint, two borders
        #expect(result.rows[frame(result.rows).bottom - 1].contains("Enter submit · Esc cancel"))
        _ = manager.handle(.escape, currentSessionID: nil)

        _ = manager.handle(.character("m"), currentSessionID: nil)
        result = boxHeight(manager, width: 100, height: 40)
        #expect(result.height == 9) // the move form adds its history note
        _ = manager.handle(.escape, currentSessionID: nil)

        _ = manager.handle(.character("d"), currentSessionID: nil)
        result = boxHeight(manager, width: 100, height: 40)
        #expect(result.height == 9) // the delete form adds its archive note
        _ = manager.handle(.enter, currentSessionID: nil) // empty confirmation: the error line appears
        result = boxHeight(manager, width: 100, height: 40)
        #expect(result.height == 10)
        #expect(result.rows[frame(result.rows).bottom - 1].contains("Type delete to confirm"))

        // A Korean title wider than the 60-column content wraps whole onto a second row and grows the box by one.
        let korean = SessionManagerDialog(
            id: "c", title: "할인 계산 설명과 환불 정책 정리 및 이월분 확인 안내 문서입니다", workspaces: [])
        let rows = drawnRows(korean, width: 60, height: 20)
        let koreanFrame = frame(rows)
        #expect(koreanFrame.bottom - koreanFrame.top + 1 == 10)
        #expect(rows.joined(separator: "\n").contains("문서입니다"))
        #expect(rows[koreanFrame.bottom - 1].contains("j/k select"))
    }

    @Test func deleteNeedsTheWordDeleteAndEnterSubmitsIt() {
        var manager = SessionManagerDialog(id: "b", title: "Old", workspaces: [])
        _ = manager.handle(.character("d"), currentSessionID: nil)
        #expect(manager.handle(.enter, currentSessionID: nil) == .keep)
        for character in "delete" { _ = manager.handle(.character(character), currentSessionID: nil) }
        #expect(manager.handle(.enter, currentSessionID: nil) == .delete(id: "b"))
    }
}
