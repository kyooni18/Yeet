import Testing
@testable import YeetTUIScreens

@Suite struct TabOrderTests {
    @Test func closingADiffFocusesTheTabAtItsPositionOrTheLastOne() {
        // Strip: Home, session, d0, d1, d2. Closing the middle diff focuses the diff that slid into its place.
        #expect(TabOrder.focusAfterClosing(.diff(1), hasSession: true, diffCount: 3) == .diff(1))
        // Closing the last diff focuses the one before it.
        #expect(TabOrder.focusAfterClosing(.diff(2), hasSession: true, diffCount: 3) == .diff(1))
    }
}
