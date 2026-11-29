import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct RunningIndicatorTests {
    private func text(_ canvas: ScreenCanvas, row: Int) -> String {
        canvas.spans(row: row).map(\.text).joined()
    }

    @Test func stopConfirmationAnswersYesAndNo() {
        let dialog = StopConfirmDialog()
        #expect(dialog.handle(.character("y")) == .stop)
        #expect(dialog.handle(.enter) == .stop)
        #expect(dialog.handle(.character("n")) == .keep)
        #expect(dialog.handle(.escape) == .keep)
        // Other keys are not answers, so the dialog keeps waiting.
        #expect(dialog.handle(.up) == nil)
    }

    @Test func stopConfirmationNamesTheDetachKey() {
        var canvas = ScreenCanvas(width: 100, height: 24)
        StopConfirmDialog().draw(into: &canvas)
        let rows = (0..<24).map { text(canvas, row: $0) }.joined(separator: "\n")
        #expect(rows.contains("Stop the running reply?"))
        #expect(rows.contains("Ctrl+D detaches instead"))
    }

    /// A session with a run in flight is marked on its tab, and its status row says the run is going and which keys end it.
    @Test func aRunningSessionIsMarkedOnItsTabAndInTheStatusRow() {
        var screen = SessionScreen(sessionID: "a", title: "Refactor", model: "m", entries: [])
        let idle = screen.canvas(width: 120, height: 30, location: "~/code")
        #expect(!text(idle, row: 0).contains(WorkbenchChrome.runningMark))
        #expect(!text(idle, row: 29).contains("Running"))

        screen.setRunning(true)
        let running = screen.canvas(width: 120, height: 30, location: "~/code")
        #expect(text(running, row: 0).contains("\(WorkbenchChrome.runningMark) Refactor"))
        #expect(text(running, row: 29).contains("Running"))
        #expect(text(running, row: 29).contains("Ctrl+C stop"))

        screen.setRunning(false)
        #expect(!screen.canvas(width: 120, height: 30, location: "~/code").spans(row: 0).map(\.text).joined().contains(WorkbenchChrome.runningMark))
    }

    /// The picker marks the sessions a run is writing, so a session running in the background is visible before it is opened.
    @Test func pickerMarksRunningSessions() {
        let when = SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!
        let items = [
            SessionsDialog.Item(id: "a", title: "Idle one", model: "m", updatedAt: when, messageCount: 1,
                                workspaceName: "ws", workspaceCurrent: true),
            SessionsDialog.Item(id: "b", title: "Busy one", model: "m", updatedAt: when, messageCount: 1,
                                workspaceName: "ws", workspaceCurrent: true, running: true),
        ]
        let dialog = SessionsDialog(items: items, currentSessionID: nil)
        var canvas = ScreenCanvas(width: 100, height: 30)
        dialog.draw(into: &canvas, now: Date())
        let rows = (0..<30).map { text(canvas, row: $0) }
        #expect(rows.contains { $0.contains("Busy one") && $0.contains("running") })
        #expect(rows.contains { $0.contains("Idle one") && !$0.contains("running") })
    }
}
