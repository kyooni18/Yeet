import Foundation
import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct SessionScreenTests {
    /// The transcript keeps messages and tool calls, and drops reasoning and assistant turns with no text.
    @Test func transcriptKeepsMessagesAndToolCallsOnly() throws {
        let json = """
        [
          {"id":"1","kind":{"type":"user","content":"Fix the bug"}},
          {"id":"2","kind":{"type":"reasoning","content":"thinking"}},
          {"id":"3","kind":{"type":"assistant","content":"","toolCalls":[]}},
          {"id":"4","kind":{"type":"toolCall","toolCall":{"id":"t","name":"read","label":"Read Foo.swift"}}},
          {"id":"5","kind":{"type":"assistant","content":"Done."}}
        ]
        """
        guard case .array(let items) = try JSONValue(parsing: Data(json.utf8)) else {
            Issue.record("the conversation is not an array")
            return
        }
        #expect(TranscriptEntry.entries(from: items) == [
            TranscriptEntry(.user, "Fix the bug"),
            TranscriptEntry(.tool, "Read Foo.swift"),
            TranscriptEntry(.assistant, "Done."),
        ])
    }

    /// The view follows the newest line, scrolls back by line, page and top, and returns to the newest line at the end.
    /// Esc returns to Home, and `q` quits. A message wraps under its marker.
    @Test func sessionFollowsTheNewestLineAndReturnsHome() {
        var screen = SessionScreen(
            sessionID: "s", title: "Demo", model: "model",
            entries: (1...6).map { TranscriptEntry(.assistant, "line \($0)") })
        // The header takes three rows, so six rows leave three for the transcript.
        #expect(screen.lines(width: 40, height: 6).map(\.text) == [
            "Session  Demo", "model", "", "line 5", "", "line 6",
        ])

        screen.handle(.up)
        screen.handle(.up)
        #expect(screen.lines(width: 40, height: 6).map(\.text) == [
            "Session  Demo", "model", "", "line 4", "", "line 5",
        ])

        screen.handle(.home)
        #expect(screen.lines(width: 40, height: 6).map(\.text) == [
            "Session  Demo", "model", "", "line 1", "", "line 2",
        ])

        screen.handle(.end)
        #expect(screen.lines(width: 40, height: 6).last?.text == "line 6")

        let back = screen.handle(.escape)
        let quit = screen.handle(.character("q"))
        #expect(back == .back)
        #expect(quit == .quit)

        let wrapped = SessionScreen(
            sessionID: "s", title: "W", model: "", entries: [TranscriptEntry(.user, "one two three four")])
        #expect(wrapped.lines(width: 12, height: 6).map(\.text) == [
            "Session  W", "", "> one two", "  three four", "", "",
        ])
    }

    /// A live reply draws after the stored entries and names the stop key in the footer. Replacing the transcript keeps
    /// the scroll position.
    @Test func liveReplyDrawsAfterTheStoredEntries() {
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: [TranscriptEntry(.user, "hi")])
        screen.setStreaming("partial")
        #expect(screen.lines(width: 40, height: 6).map(\.text) == ["Session  Demo", "", "> hi", "", "partial", ""])
        #expect(screen.footer.contains("Ctrl-C stop"))

        screen.handle(.up)
        screen.setTranscript([TranscriptEntry(.user, "hi"), TranscriptEntry(.assistant, "done")])
        screen.setStreaming(nil)
        #expect(screen.scrollBack == 1)
        #expect(!screen.footer.contains("Ctrl-C stop"))
    }

    /// The composer takes text while it has focus, so `q` is typed rather than quitting. Enter requests the draft, and
    /// Esc returns to the transcript before it returns to Home.
    @Test func composerTakesTextUntilEscReturnsToTheTranscript() {
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: [])
        #expect(screen.handle(.character("q")) == .quit)
        screen.handle(.character("i"))
        for character in "hi" {
            screen.handle(.character(character))
        }
        #expect(screen.handle(.character("q")) == .stay)
        #expect(screen.body(width: 40, height: 4).last?.text == "+  hiq")

        screen.handle(.enter)
        #expect(screen.takeSubmitRequest() == "hiq")
        #expect(screen.takeSubmitRequest() == nil)
        #expect(screen.draft.text == "hiq")
        screen.clearDraft()
        #expect(screen.draft.isEmpty)

        screen.handle(.escape)
        #expect(screen.focus == .transcript)
        #expect(screen.handle(.escape) == .back)
    }
}
