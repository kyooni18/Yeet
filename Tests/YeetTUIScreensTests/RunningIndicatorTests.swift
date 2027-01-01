import Foundation
import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct RunningIndicatorTests {
    private func text(_ canvas: ScreenCanvas, row: Int) -> String {
        canvas.spans(row: row).map(\.text).joined()
    }

    @Test func usageKeepsSessionTotalsSeparateFromContext() {
        var screen = SessionScreen(sessionID: "a", title: "Review", model: "mock/m", entries: [])
        screen.setRunning(true)
        screen.usage = SessionUsage(input: 250_000, output: 8_000, cacheRead: 10_000, cacheWrite: 2_000, context: 32_000)
        screen.contextLimit = 128_000
        func status(_ width: Int) -> String {
            screen.canvas(width: width, height: 16, location: "").text(row: 14)
        }
        let wide = status(110)
        #expect(wide.contains("250k in") && wide.contains("8k out"))
        #expect(wide.contains("↑2k write") && wide.contains("↓10k read"))
        #expect(wide.contains("32k/128k") && wide.contains("25%"))
        #expect(status(32).contains("Running") && status(32).contains("25%"))
        screen.contextLimit = nil
        #expect(!status(110).contains("%") && status(110).contains("~32k"))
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

    @Test func quitConfirmationFitsAndCoversTheTranscript() throws {
        var canvas = ScreenCanvas(width: 60, height: 20, background: .code)
        StopConfirmDialog().draw(into: &canvas)
        let rows = (0..<canvas.height).map { text(canvas, row: $0) }
        let top = try #require(rows.firstIndex { $0.contains("Quit Yeet?") })
        let bottom = try #require(rows.firstIndex { $0.contains("y/Enter quit · n/Esc keep running") })
        #expect(bottom - top + 1 == 6)
        #expect(rows.contains { $0.contains("The active run will stop and Yeet will exit.") })
        #expect(rows.contains { $0.contains("Partial output stays in this session.") })
        #expect(rows.contains { $0.contains("Ctrl+D detaches and keeps the run going.") })
        let body = try #require(canvas.spans(row: top + 1).first { $0.text.contains("The active run") })
        #expect(body.style.background == .background)
    }

    /// A session with a run in flight is marked on its tab, and the line under its composer says the run is going without shortcut hints. No row moves, and the status row keeps the location.
    @Test func aRunningSessionSaysSoUnderItsComposer() {
        var screen = SessionScreen(sessionID: "a", title: "Refactor", model: "fake/m", entries: [])
        func rows(_ width: Int, _ height: Int) -> [String] {
            let canvas = screen.canvas(width: width, height: height, location: "~/code")
            return (0..<height).map { text(canvas, row: $0) }
        }
        let idle = rows(120, 30)
        #expect(!idle[0].contains(WorkbenchChrome.runningMark))
        #expect(!idle.contains { $0.contains("Running") })

        screen.setRunning(true)
        let running = rows(120, 30)
        #expect(running[0].contains("\(WorkbenchChrome.runningMark) Refactor"))
        #expect(running[28].contains("Running"))
        #expect(running[28].trimmingCharacters(in: .whitespaces).hasSuffix("Running"))
        // The empty composer's send arrow turns into a stop control.
        #expect(running[27].contains("■ Stop"))
        for column in 109..<117 {
            #expect(screen.pointerTarget(row: 27, column: column, width: 120, height: 30)?.action == .stop)
        }
        #expect(running[29] == idle[29])
        // A narrow row keeps the state and model.
        #expect(rows(60, 20)[18].contains("Running"))
        #expect(rows(60, 20)[19].contains("fake/m"))

        // This process has no key that ends another process's run.
        screen.setRunning(true, elsewhere: true)
        #expect(rows(120, 30)[28].contains("Running elsewhere"))
        #expect(!rows(120, 30)[28].contains("Ctrl+C"))

        screen.setRunning(false)
        #expect(rows(120, 30) == idle)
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

    /// A question the model asks stops the run until the owner answers. Neither the status row nor the question's row spins
    /// or says running meanwhile; both say the answer is awaited and that Esc skips it. Once answered, the run reads as running.
    @Test func aPendingQuestionSaysItIsWaitingForTheOwner() {
        let question = TranscriptEntry(.tool, "Question · 어떤 데이터베이스를 쓸까요?", status: "running", isQuestion: true)
        var screen = SessionScreen(sessionID: "q", title: "Ask", model: "fake/m", entries: [question])
        func rows(_ width: Int, _ height: Int) -> [String] {
            let canvas = screen.canvas(width: width, height: height, location: "~/code")
            return (0..<height).map { text(canvas, row: $0) }
        }
        screen.setRunning(true)
        #expect(rows(100, 40).contains { $0.contains("Question") && $0.contains("running") })

        screen.setAwaitingAnswer(true)
        let waiting = rows(100, 40)
        #expect(waiting.contains { $0.contains("Question") && $0.contains("waiting for answer · Esc skips") })
        #expect(!waiting.contains { $0.contains("Question") && $0.contains("running") })
        #expect(waiting[38].contains("Waiting for your answer"))
        #expect(!waiting[38].contains("Running"))
        #expect(rows(60, 20)[18].contains("Waiting for your answer"))

        screen.setAwaitingAnswer(false)
        #expect(rows(100, 40)[38].contains("Running"))
    }

    @Test func approvalWaitMarksOnlyTheMatchingLiveCall() {
        let waiting = TranscriptEntry(.tool, "Command · 승인 명령", status: "running", callID: "waiting")
        let other = TranscriptEntry(.tool, "Command · 동시 명령", status: "running", callID: "other")
        let completed = TranscriptEntry(.tool, "Command · 이전 명령", status: "Completed", callID: "waiting")
        var screen = SessionScreen(sessionID: "a", title: "승인", model: "fake/m", entries: [waiting, other, completed])
        func rows() -> [String] {
            let canvas = screen.canvas(width: 60, height: 20, location: "~/code")
            return (0..<canvas.height).map { text(canvas, row: $0) }
        }

        screen.setRunning(true)
        #expect(rows().contains { $0.contains("승인 명령") && $0.contains("running") })

        screen.setPendingPermissions([
            PermissionRequest(id: "request", kind: "shell", target: "승인 명령", operation: "shell", reason: "test",
                              callID: "waiting"),
        ])
        let pending = rows()
        #expect(pending.contains { $0.contains("승인 명령") && $0.contains("Awaiting approval") })
        #expect(pending.contains { $0.contains("동시 명령") && $0.contains("running") })
        #expect(pending.contains { $0.contains("이전 명령") && $0.contains("✓") })
        #expect(pending[18].contains("Awaiting approval"))
        #expect(pending[19].contains("fake/m"))

        screen.setPendingPermissions([])
        let resumed = rows()
        #expect(resumed.contains { $0.contains("승인 명령") && $0.contains("running") })
        #expect(resumed[18].contains("Running"))
        #expect(!resumed.contains { $0.contains("Awaiting approval") })
    }
}
