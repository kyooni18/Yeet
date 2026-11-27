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

    /// The highlight stops at both ends of the activity list, and an empty list has no highlight to move.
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
        let canvas = empty.canvas(width: 40, height: 10)
        #expect((0..<10).contains { canvas.text(row: $0).contains("No saved sessions") })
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

    /// The activity list scrolls to keep the highlight in view, and the highlighted row is drawn in reverse video.
    @Test func activityScrollsToTheHighlight() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: (1...5).map { Self.session("s\($0)", "Session \($0)") })
        // At height 9 the body has room for one session row above the overflow hint.
        let top = screen.canvas(width: 40, height: 9, now: now)
        #expect(top.text(row: 4).contains("Session 1"))
        #expect(top.spans(row: 4).contains { $0.style == .selected })

        screen.move(by: 3)
        let scrolled = screen.canvas(width: 40, height: 9, now: now)
        #expect(scrolled.text(row: 4).contains("Session 4"))
        #expect(scrolled.spans(row: 4).contains { $0.style == .selected })
        #expect(!(0..<9).contains { scrolled.text(row: $0).contains("Session 1") })
    }

    /// Typing reaches the draft only while the composer has focus. `q` quits only from the rail.
    @Test func typingGoesToTheDraftOnlyWhileTheComposerHasFocus() {
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: [Self.session("a", "First"), Self.session("b", "Second")])
        screen.handle(.escape)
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
        // Width 20 leaves eight columns for the draft after the marker, as the Rust composer does: seven characters and the caret.
        let canvas = screen.canvas(width: 20, height: 8)
        #expect(canvas.text(row: 6).hasPrefix("  +  defghij"))
        #expect(screen.caret(width: 20, height: 8) == Caret(row: 6, column: 12))

        screen.handle(.escape)
        #expect(screen.caret(width: 20, height: 8) == nil)
    }

    /// Enter and Right request the highlighted session once. The caller takes the request, and taking it clears it.
    @Test func enterAndRightRequestTheHighlightedSession() {
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: [Self.session("a", "First"), Self.session("b", "Second")])
        screen.handle(.escape)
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

    /// The composer starts focused, so typing fills the draft. Enter requests the trimmed draft as a new session, and the
    /// draft stays until the caller clears it.
    @Test func enterRequestsTheTrimmedDraftUntilTheCallerClearsIt() {
        var screen = HomeScreen(workspace: Self.workspace, sessions: [])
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

    /// At 100 by 29 the Home matches the Rust Home capture: the overview, the sessions beside the highlighted session's inspector,
    /// the empty panes, the composer and the status row.
    @Test func compactLayoutMatchesTheRustHome() {
        let updated: Int64 = 1_795_799_030 // 2026-11-27T17:03:50Z
        let now = Date(timeIntervalSince1970: TimeInterval(updated + 3600))
        let sessions = [
            SessionSummary(
                id: "seed-long", title: "Fix the parser", model: "claude-opus-5-5",
                updatedAt: SessionTimestamp(unixSeconds: updated, nanoseconds: 0), messageCount: 18),
            SessionSummary(
                id: "b", title: "Refresh the index", model: "m",
                updatedAt: SessionTimestamp(unixSeconds: updated - 3600, nanoseconds: 0), messageCount: 0),
            SessionSummary(
                id: "c", title: "Empty session", model: "m",
                updatedAt: SessionTimestamp(unixSeconds: updated - 169_200, nanoseconds: 0), messageCount: 0),
        ]
        let git = GitSnapshot(
            workspace: "/work/workspace", root: "/work/workspace", branch: "",
            changes: [], message: "fatal: not a git repository (or any of the parent directories): .git")
        let screen = HomeScreen(workspace: URL(fileURLWithPath: "/work/workspace"), sessions: sessions, git: git)
        let canvas = screen.canvas(width: 100, height: 29, now: now)
        func text(_ row: Int) -> String { canvas.text(row: row) }
        // The activity pane is the first 55 columns and the inspector starts at column 57.
        func trimmed(_ row: Int) -> String { String(text(row).prefix(55)).trimmingCharacters(in: .whitespaces) }
        func inspector(_ row: Int) -> String { String(text(row).dropFirst(57)).trimmingCharacters(in: .whitespaces) }

        // The home icon sits at column 1 and the label at column 3, as the Rust tab draws them. The session tab that starts
        // the conversation shows "New conversation" with its close control, and the launcher follows it.
        #expect(String(text(0).dropFirst(3).prefix(4)) == "Home")
        #expect(text(0).hasPrefix(" \u{f015} Home     \u{f27a} New conversation ×  +"))
        #expect(trimmed(1) == "Overview")
        #expect(trimmed(2) == "workspace · local · Git status unavailable")
        #expect(trimmed(8) == "Recent views")
        #expect(trimmed(14) == "Changed files")
        #expect(trimmed(15) == "fatal: not a git repository (or any of the parent …")
        #expect(trimmed(23) == "Provider usage not reported")
        #expect(trimmed(25) == "Usage details →")
        #expect(inspector(3) == "Fix the parser")
        #expect(inspector(4) == "1h ago")
        #expect(inspector(7) == "18 messages")
        #expect(inspector(9) == "Updated: 2026-11-27T17:03:50+00:00")
        #expect(inspector(10) == "Session: seed-long")
        #expect(inspector(13) == "Open session →")
        #expect(inspector(24) == "Esc  Browse   j/k  Select   Enter  Open")
        #expect(trimmed(26) == "model: auto  ·  reasoning: auto")
        #expect(trimmed(27) == "+  Ask Yeet...")
        #expect(String(text(27).dropFirst(95).prefix(1)) == "→")
        #expect(text(28).hasPrefix(" /work/workspace"))
    }

    /// A changed file shows the diff icon and its path, with the added and removed lines at the right edge. A file without
    /// line counts shows its status there, and the overview counts the changes.
    @Test func changedFilesShowTheirLineCounts() {
        let git = GitSnapshot(
            workspace: "/work/demo", root: "/work/demo", branch: "main",
            changes: [
                .init(path: "Sources/App.swift", previousPath: nil, status: " M", stats: .init(added: 27, removed: 8)),
                .init(path: "logo.png", previousPath: nil, status: "??", stats: nil),
            ],
            message: nil)
        let screen = HomeScreen(workspace: Self.workspace, sessions: [], git: git)
        let canvas = screen.canvas(width: 100, height: 29)
        func left(_ row: Int) -> String { String(canvas.text(row: row).prefix(55)).trimmingCharacters(in: .whitespaces) }

        #expect(left(2) == "demo · main · 2 changed")
        #expect(canvas.text(row: 13).hasPrefix("  \u{f407}  Sources/App.swift"))
        #expect(left(13).hasSuffix("+27 \u{2212}8"))
        #expect(left(14).hasPrefix("\u{f407}  logo.png"))
        #expect(left(14).hasSuffix("??"))
    }

    /// With no sessions the highlight starts on the first changed file, and its inspector shows the file's diff detail. Enter
    /// on a changed file requests no session.
    @Test func highlightedChangedFileShowsItsDiffInspector() {
        let git = GitSnapshot(
            workspace: "/work/demo", root: "/work/demo", branch: "main",
            changes: [.init(path: "Sources/App.swift", previousPath: nil, status: " M", stats: .init(added: 27, removed: 8))],
            message: nil)
        var screen = HomeScreen(workspace: Self.workspace, sessions: [], git: git)
        let canvas = screen.canvas(width: 100, height: 29)
        func inspector(_ row: Int) -> String { String(canvas.text(row: row).dropFirst(57)).trimmingCharacters(in: .whitespaces) }

        #expect(inspector(3) == "Sources/App.swift")
        #expect(inspector(4) == "M")
        #expect(inspector(7) == "/work/demo/Sources/App.swift")
        #expect(inspector(9).hasPrefix("Index / working tree:"))
        #expect(inspector(10) == "27 added · 8 removed")
        #expect(inspector(13) == "Review diff →")
        screen.handle(.escape)
        screen.handle(.enter)
        #expect(screen.takeOpenRequest() == nil)
        #expect(screen.takeDiffRequest() == "Sources/App.swift")
    }

    /// A revisited diff moves to the front of Recent views, one entry per file, and each entry shows the time since its visit.
    /// A session with a live run is marked `●` in the wide rail, and an idle one keeps the `·`.
    @Test func runningSessionIsMarkedInTheRail() {
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: [Self.session("a", "Fix the parser"), Self.session("b", "Refresh")])
        screen.runningSessionIDs = ["a"]
        let canvas = screen.canvas(width: 120, height: 36, now: Date(timeIntervalSince1970: 0))
        #expect(canvas.text(row: 4).hasPrefix(" ● Fix the parser"))
        #expect(canvas.text(row: 5).hasPrefix(" · Refresh"))
    }

    @Test func visitedDiffsAreListedMostRecentFirst() {
        let git = GitSnapshot(
            workspace: "/work/demo", root: "/work/demo", branch: "main",
            changes: [
                .init(path: "Sources/App.swift", previousPath: nil, status: " M", stats: .init(added: 3, removed: 1)),
                .init(path: "notes.txt", previousPath: nil, status: " M", stats: .init(added: 3, removed: 1)),
            ],
            message: nil)
        var screen = HomeScreen(workspace: Self.workspace, sessions: [], git: git)
        let start = Date(timeIntervalSince1970: 1_000_000)
        screen.visit(.diff("Sources/App.swift"), at: start)
        screen.visit(.diff("notes.txt"), at: start)
        screen.visit(.diff("Sources/App.swift"), at: start.addingTimeInterval(5))
        #expect(screen.recentViews.map(\.target) == [.diff("Sources/App.swift"), .diff("notes.txt")])

        let canvas = screen.canvas(width: 100, height: 29, now: start.addingTimeInterval(7))
        // The activity pane is the first 55 columns. The first row naming each file is its recent entry, ahead of the changes.
        func activity(_ path: String) -> String? {
            (0..<29).map { String(canvas.text(row: $0).prefix(55)) }.first { $0.contains(path) }?
                .trimmingCharacters(in: .whitespaces)
        }
        #expect(activity("Sources/App.swift")?.hasSuffix("2s") == true)
        #expect(activity("notes.txt")?.hasSuffix("7s") == true)
    }
}
