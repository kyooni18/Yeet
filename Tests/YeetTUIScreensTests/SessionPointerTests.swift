import Testing
import Tessera
import YeetCore
@testable import YeetTUIScreens

/// The pointer on a session: what it lands on is what is drawn there.
struct SessionPointerTests {
    private func rows(_ screen: SessionScreen) -> [String] {
        let canvas = screen.canvas(width: 140, height: 30, location: "~/code")
        return (0..<30).map { canvas.text(row: $0) }
    }

    @Test func aMarkOnTheTrailNamesItsPromptAndGoesToIt() throws {
        let entries = (1...12).flatMap { turn in
            [TranscriptEntry(.user, "prompt \(turn)"),
             TranscriptEntry(.assistant, "answer \(turn)\n\nmore\n\nmore still")]
        }
        var screen = SessionScreen(sessionID: "a", title: "Long", model: "fake/m", entries: entries)
        #expect(!rows(screen).contains { $0.contains("prompt 1 ") })

        let marks = (0..<30).flatMap { row in (0..<140).compactMap { column -> (Int, Int, String)? in
            guard case .trail(let prompt?) = screen.pointerTarget(row: row, column: column, width: 140, height: 30)?.action
            else { return nil }
            return (row, column, prompt)
        } }
        let first = try #require(marks.first { $0.2 == "prompt 1" })
        #expect(screen.canvas(width: 140, height: 30, location: "~")[first.0, first.1].text == "●")

        screen.scrub(toRow: first.0, width: 140, height: 30)
        #expect(rows(screen).contains { $0.contains("prompt 1") })
        #expect(screen.pointerTarget(row: 29, column: 5, width: 140, height: 30)?.action == .latest)
    }

    @Test func theSidebarAndSendAreUnderTheirLabels() throws {
        let screen = SessionScreen(
            sessionID: "a", title: "Shown", model: "fake/m", entries: [],
            sidebar: [SidebarSession(id: "b", title: "Other work", updatedAt: SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!)])
        let drawn = rows(screen)
        func action(at label: String) throws -> SessionScreen.PointerTarget.Action? {
            let row = try #require(drawn.firstIndex { $0.contains(label) })
            let column = drawn[row].distance(from: drawn[row].startIndex, to: try #require(drawn[row].range(of: label)).lowerBound)
            return screen.pointerTarget(row: row, column: column, width: 140, height: 30)?.action
        }
        #expect(try action(at: "+ New session") == .newSession)
        #expect(try action(at: "Other work") == .openSession("b"))
        #expect(try action(at: "→") == .send)
        #expect(try action(at: "fake/m") == .model)
    }
}

struct PaletteClickTests {
    @Test func aClickOnAListedEntrySelectsThatEntry() throws {
        var palette = CommandPalette(sessions: [])
        var canvas = ScreenCanvas(width: 120, height: 30)
        palette.draw(into: &canvas)
        let title = palette.matches[2].title
        let row = try #require((0..<30).first { canvas.text(row: $0).contains(" \(title) ") })
        let hit = palette.click(row: row, column: 60, width: 120, height: 30)
        #expect(hit)
        #expect(palette.matches[palette.selected].title == title)
        let missed = !palette.click(row: 0, column: 60, width: 120, height: 30)
        #expect(missed)
    }
}
