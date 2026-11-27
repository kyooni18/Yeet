import Testing
@testable import YeetCore

struct SessionTimestampTests {
    /// Leap seconds are refused rather than folded into the next minute, so a stored `:60` cannot silently change order.
    @Test func rejectsLeapSecondButAcceptsLastSecondOfMinute() {
        #expect(SessionTimestamp(rfc3339: "2016-12-31T23:59:60Z") == nil)
        #expect(SessionTimestamp(rfc3339: "2016-12-31T23:59:59Z") != nil)
    }
}
