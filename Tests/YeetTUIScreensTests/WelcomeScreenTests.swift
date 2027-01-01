import Foundation
import YeetCore
import Testing
@testable import YeetTUIScreens

@Suite struct WelcomeScreenTests {
    /// Enter queues the trimmed draft as the prompt to send, once, and the draft stays until the caller clears it.
    @Test func enterQueuesTheTrimmedPromptOnce() {
        var welcome = WelcomeScreen(location: "~/Code")
        for character in "  hi there " {
            welcome.handle(.character(character))
        }
        welcome.handle(.enter)
        #expect(welcome.takeSubmitRequest() == "hi there")
        #expect(welcome.takeSubmitRequest() == nil)
        #expect(!welcome.draft.isEmpty)
        welcome.clearDraft()
        #expect(welcome.draft.isEmpty)
    }

    /// The session tab with no conversation shows the wordmark's prompt in the body, and the composer's input row with its arrow.
    @Test func welcomeShowsItsPromptOverTheComposer() {
        var welcome = WelcomeScreen(location: "~/Code")
        let tabs = WorkbenchChrome.tabs(sessionTitle: "New conversation", diffTitles: [], active: .session)
        let canvas = welcome.canvas(width: 100, height: 28, now: Date(timeIntervalSince1970: 0), tabs: tabs)
        #expect((0..<28).contains { canvas.text(row: $0).contains("What are we building?") })
        #expect((0..<28).contains { canvas.text(row: $0).contains("No model set · /login, then /model") })
        #expect(canvas.text(row: 15).trimmingCharacters(in: .whitespaces).isEmpty)
        let row = welcome.caret(width: 100, height: 28)?.row ?? -1
        #expect(canvas.text(row: row).contains("→"))
        #expect(welcome.control(row: row, column: 83, width: 100, height: 28)?.action == .send)

        welcome.model = "fake/한국어"
        let configured = welcome.canvas(width: 60, height: 20, tabs: tabs)
        #expect((0..<20).contains { configured.text(row: $0).contains("fake/한국어") })
        #expect(!(0..<20).contains { configured.text(row: $0).contains("/login") })
    }

    @Test func resumeOnlyOpensAVisibleSessionAndTypingReturnsToTheDraft() {
        var welcome = WelcomeScreen(location: "~/Code")
        let date = SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!
        welcome.recent = [SidebarSession(id: "a", title: "Previous task", updatedAt: date)]
        welcome.handle(.down)
        #expect(welcome.handle(.enter) == "a")
        welcome.handle(.down)
        #expect(welcome.handle(.enter, height: 10) == nil)
        welcome.handle(.down)
        welcome.handle(.character("x"))
        #expect(welcome.handle(.enter) == nil)
        #expect(welcome.takeSubmitRequest() == "x")
    }

    @Test func compactRecentListKeepsKeyboardAndPointerInSync() {
        var welcome = WelcomeScreen(location: "~/Code")
        let date = SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!
        welcome.recent = (1...6).map { SidebarSession(id: String($0), title: "프로젝트 기록 \($0)", updatedAt: date) }
        welcome.handle(.down, width: 32, height: 24)
        welcome.handle(.end, width: 32, height: 24)
        let canvas = welcome.canvas(width: 32, height: 24, tabs: [])
        let row = (0..<24).first { canvas.text(row: $0).contains("›") && canvas.text(row: $0).contains("프로") }
        #expect(welcome.control(row: row ?? -1, column: 5, width: 32, height: 24)?.action == .openSession("6"))
        #expect(welcome.handle(.enter, width: 32, height: 24) == "6")
    }

    @Test func slashSuggestionsCompleteAndSubmitFromTheComposer() {
        var welcome = WelcomeScreen(location: "")
        for character in "/mod" { welcome.handle(.character(character)) }
        let canvas = welcome.canvas(width: 90, height: 24, tabs: [])
        #expect((0..<24).contains { canvas.text(row: $0).contains("/model [provider/model]") })
        welcome.handle(.tab)
        #expect(welcome.draft.text == "/model ")
        welcome.handle(.enter)
        #expect(welcome.takeSubmitRequest() == "/model")
    }

}
