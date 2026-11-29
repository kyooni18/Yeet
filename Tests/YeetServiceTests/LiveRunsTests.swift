import Foundation
import Testing
import YeetCore
@testable import YeetService

@Suite struct LiveRunsTests {
    private func outcome(_ id: String, _ status: RunOutcome.Status = .completed) -> RunOutcome {
        RunOutcome(sessionID: id, status: status)
    }

    /// The reply streamed for a session stays with that session. Another session shows none, and switching the screen away
    /// and back finds the same reply.
    @Test func streamedTextBelongsToItsSession() {
        var live = LiveRuns()
        let serial = live.makeSerial()
        live.track(serial, sessionID: "a")
        live.apply(.text("Hel"), serial: serial)
        live.apply(.text("lo"), serial: serial)
        #expect(live.streamingText(for: "a") == "Hello")
        #expect(live.streamingText(for: "b") == nil)
        #expect(live.isLive("a"))
        #expect(!live.isLive("b"))
    }

    /// Updates can arrive before the run is tracked, since its session is known only once it has started. They are kept.
    @Test func updatesBeforeTheRunIsTrackedAreKept() {
        var live = LiveRuns()
        let serial = live.makeSerial()
        live.apply(.text("early"), serial: serial)
        live.track(serial, sessionID: "a")
        #expect(live.streamingText(for: "a") == "early")
    }

    /// A transcript snapshot holds what the reply streamed before its tool calls, so the streamed text starts over, and the
    /// snapshot is what a session shows while the run is in flight.
    @Test func transcriptSnapshotReplacesTheStreamedText() {
        var live = LiveRuns()
        let serial = live.makeSerial()
        live.track(serial, sessionID: "a")
        live.apply(.text("thinking"), serial: serial)
        let conversation: [JSONValue] = [.string("snapshot")]
        live.apply(.transcript(conversation), serial: serial)
        #expect(live.streamingText(for: "a") == "")
        #expect(live.conversation(for: "a") == conversation)
        #expect(live.conversation(for: "b") == nil)
    }

    /// The settlement of an older run can arrive after a newer run on the same session has started. It ends only its own run,
    /// so the newer run keeps its stream.
    @Test func aSettledRunDoesNotEndANewerRunOnTheSameSession() {
        var live = LiveRuns()
        let first = live.makeSerial()
        live.track(first, sessionID: "a")
        live.apply(.text("old"), serial: first)
        let second = live.makeSerial()
        live.track(second, sessionID: "a")
        live.apply(.text("new"), serial: second)

        #expect(live.apply(.settled(outcome("a")), serial: first) == outcome("a"))
        #expect(live.isLive("a"))
        #expect(live.streamingText(for: "a") == "new")

        live.apply(.settled(outcome("a")), serial: second)
        #expect(!live.isLive("a"))
        #expect(live.streamingText(for: "a") == nil)
        #expect(live.isEmpty)
    }

    /// Settling returns the outcome for the caller to show and stops tracking the run.
    @Test func settlingReturnsTheOutcomeAndEndsTheRun() {
        var live = LiveRuns()
        let serial = live.makeSerial()
        live.track(serial, sessionID: "a")
        #expect(live.apply(.settled(outcome("a", .cancelled)), serial: serial) == outcome("a", .cancelled))
        #expect(live.isEmpty)
        #expect(live.sessionID(of: serial) == nil)
    }
}
