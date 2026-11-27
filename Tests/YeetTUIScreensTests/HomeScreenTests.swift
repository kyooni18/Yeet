import Foundation
import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct HomeScreenTests {
    private static let workspace = URL(fileURLWithPath: "/work/demo")

    private static func session(_ id: String, _ title: String) -> SessionSummary {
        SessionSummary(
            id: id, title: title, model: "model",
            updatedAt: SessionTimestamp(unixSeconds: 0, nanoseconds: 0), messageCount: 0)
    }

    /// The highlight stops at both ends of the rail, and an empty rail has no highlight to move.
    @Test func highlightStopsAtTheEndsOfTheRail() {
        var screen = HomeScreen(workspace: Self.workspace, sessions: [Self.session("a", "First"), Self.session("b", "Second")])
        #expect(screen.selectedSession?.id == "a")
        screen.move(by: -1)
        #expect(screen.selection == 0)
        screen.move(by: 5)
        #expect(screen.selectedSession?.id == "b")

        var empty = HomeScreen(workspace: Self.workspace, sessions: [])
        empty.move(by: 1)
        #expect(empty.selection == nil)
        #expect(empty.lines(width: 40, height: 10).contains { $0.text == "No recent objects" })
    }

    /// The ages match the Rust home labels: minutes, hours and days with "ago", then the UTC date.
    @Test func ageLabelsMatchTheRustHome() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func age(_ unix: Int64) -> String {
            RelativeAge.label(for: SessionTimestamp(unixSeconds: unix, nanoseconds: 0), now: now)
        }
        #expect(age(1_000_000 - 300) == "5m ago")
        #expect(age(1_000_000 - 7200) == "2h ago")
        #expect(age(1_000_000 - 3 * 86400) == "3d ago")
        #expect(age(1_000_000 - 8 * 86400) == "1970-01-04")
        #expect(age(1_000_010) == "1970-01-12")
    }

    /// The rail fits the sessions above the composer and scrolls to keep the highlight in view. The age sits at the right edge.
    @Test func railScrollsToTheHighlight() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: (1...5).map { Self.session("s\($0)", "Session \($0)") })
        let top = screen.lines(width: 40, height: 9, now: now)
        #expect(top.count == 9)
        #expect(top[5].style == .selected)
        #expect(top[5].text.hasPrefix(" · Session 1") && top[5].text.hasSuffix("1970-01-01"))
        #expect(top[6].style == .plain && top[6].text.hasPrefix(" · Session 2"))

        screen.move(by: 3)
        let scrolled = screen.lines(width: 40, height: 9, now: now)
        #expect(scrolled[5].style == .plain && scrolled[5].text.hasPrefix(" · Session 3"))
        #expect(scrolled[6].style == .selected && scrolled[6].text.hasPrefix(" · Session 4"))
    }

    /// Typing reaches the draft only while the composer has focus. `q` quits only from the rail.
    @Test func typingGoesToTheDraftOnlyWhileTheComposerHasFocus() {
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: [Self.session("a", "First"), Self.session("b", "Second")])
        let quitFromRail = screen.handle(.character("q"))
        #expect(quitFromRail)
        screen.handle(.character("i"))
        #expect(screen.focus == .composer)

        screen.handle(.character("j"))
        let quitFromComposer = screen.handle(.character("q"))
        #expect(!quitFromComposer)
        #expect(screen.draft.text == "jq")
        #expect(screen.selection == 0)

        screen.handle(.backspace)
        #expect(screen.draft.text == "j")
        screen.handle(.escape)
        #expect(screen.focus == .rail)
        screen.handle(.character("j"))
        #expect(screen.selection == 1)
    }

    /// The caret sits after the last typed character. A draft too long for the row scrolls to keep the caret on screen.
    @Test func draftScrollsToKeepTheCaretInView() {
        var screen = HomeScreen(workspace: Self.workspace, sessions: [])
        screen.handle(.character("i"))
        for character in "abcdefghij" {
            screen.handle(.character(character))
        }
        // Width 9 leaves six columns after the marker: five characters and the caret.
        #expect(screen.lines(width: 9, height: 8).last?.text == "+  fghij")
        #expect(screen.caret(width: 9, height: 8) == Caret(row: 7, column: 8))

        screen.handle(.escape)
        #expect(screen.caret(width: 9, height: 8) == nil)
    }

    /// Enter and Right request the highlighted session once. The caller takes the request, and taking it clears it.
    @Test func enterAndRightRequestTheHighlightedSession() {
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: [Self.session("a", "First"), Self.session("b", "Second")])
        screen.move(by: 1)
        screen.handle(.enter)
        let opened = screen.takeOpenRequest()
        #expect(opened?.id == "b")
        let repeated = screen.takeOpenRequest()
        #expect(repeated == nil)

        screen.handle(.right)
        let viaRight = screen.takeOpenRequest()
        #expect(viaRight?.id == "b")
    }

    /// `n` opens the composer, and Enter requests the trimmed draft as a new session. The draft stays until the caller clears it.
    @Test func enterRequestsTheTrimmedDraftUntilTheCallerClearsIt() {
        var screen = HomeScreen(workspace: Self.workspace, sessions: [])
        screen.handle(.character("n"))
        #expect(screen.focus == .composer)
        for character in "  hi  " {
            screen.handle(.character(character))
        }
        screen.handle(.enter)
        #expect(screen.takeSubmitRequest() == "hi")
        #expect(screen.takeSubmitRequest() == nil)
        #expect(screen.draft.text == "  hi  ")
        screen.clearDraft()
        #expect(screen.draft.isEmpty)
    }

    /// A fresh listing keeps the highlight on the same session when a newer one is listed above it.
    @Test func refreshKeepsTheHighlightOnTheSameSession() {
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: [Self.session("a", "First"), Self.session("b", "Second")])
        screen.move(by: 1)
        screen.replaceSessions([Self.session("c", "New"), Self.session("a", "First"), Self.session("b", "Second")])
        #expect(screen.selectedSession?.id == "b")
    }
}
