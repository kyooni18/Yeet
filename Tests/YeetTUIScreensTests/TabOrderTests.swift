import Testing
@testable import YeetTUIScreens

@Suite struct TabOrderTests {
    @Test func closingADiffFocusesTheTabAtItsPositionOrTheLastOne() {
        // Strip: Home, session, d0, d1, d2. Closing the middle diff focuses the diff that slid into its place.
        #expect(TabOrder.focusAfterClosing(.diff(1), hasSession: true, diffCount: 3) == .diff(1))
        // Closing the last diff focuses the one before it.
        #expect(TabOrder.focusAfterClosing(.diff(2), hasSession: true, diffCount: 3) == .diff(1))
    }

    @Test func theFilesTabSitsAfterTheSessionAndBeforeTheDiffs() {
        // The Files tab is in the strip only once `/files` opened it, between the session tab and the diffs.
        #expect(TabOrder.places(hasSession: true, diffCount: 1, hasFiles: true) == [.home, .session, .files, .diff(0)])
        #expect(TabOrder.cycled(from: .session, hasSession: true, diffCount: 1, backwards: false, hasFiles: true) == .files)
    }
}
