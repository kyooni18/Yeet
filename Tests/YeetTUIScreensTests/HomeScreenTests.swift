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
        #expect(empty.lines(width: 40, height: 10).last?.text == "No recent objects")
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

    /// The rail fits the sessions under the header and scrolls to keep the highlight in view. The age sits at the right edge.
    @Test func railScrollsToTheHighlight() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var screen = HomeScreen(
            workspace: Self.workspace, sessions: (1...5).map { Self.session("s\($0)", "Session \($0)") })
        let top = screen.lines(width: 40, height: 7, now: now)
        #expect(top.count == 7)
        #expect(top[5].style == .selected)
        #expect(top[5].text.hasPrefix(" · Session 1") && top[5].text.hasSuffix("1970-01-01"))
        #expect(top[6].style == .plain && top[6].text.hasPrefix(" · Session 2"))

        screen.move(by: 3)
        let scrolled = screen.lines(width: 40, height: 7, now: now)
        #expect(scrolled[5].style == .plain && scrolled[5].text.hasPrefix(" · Session 3"))
        #expect(scrolled[6].style == .selected && scrolled[6].text.hasPrefix(" · Session 4"))
    }
}
