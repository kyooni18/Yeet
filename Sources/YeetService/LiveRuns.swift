import Foundation
import YeetCore

/// The runs this process is streaming, each under a serial the caller makes before the run starts. Every update carries the
/// serial of its run, so an update from a run that has settled is never applied to a run that came after it. For each run the
/// state is the session it writes, the reply streamed since its last transcript snapshot, and that snapshot. A view reads a
/// session's live state from here, so the state is kept whichever session is on screen.
public struct LiveRuns: Sendable {
    /// What is known of one run. `sessionID` is nil until the run has started, and updates can arrive before that.
    public struct Run: Equatable, Sendable {
        public fileprivate(set) var sessionID: String?
        /// The reply streamed since the last transcript snapshot.
        public fileprivate(set) var text = ""
        /// The transcript the run reported last, or nil before its first snapshot.
        public fileprivate(set) var conversation: [JSONValue]?
        /// The latest progress of each tool call, by call id.
        public fileprivate(set) var progress: [String: ToolProgress] = [:]

        fileprivate init(sessionID: String?) {
            self.sessionID = sessionID
        }
    }

    private var runs: [Int: Run] = [:]
    private var lastSerial = 0

    public init() {}

    /// True when no run is tracked.
    public var isEmpty: Bool { runs.isEmpty }

    /// A serial for a run that is about to start.
    public mutating func makeSerial() -> Int {
        lastSerial += 1
        return lastSerial
    }

    /// Records the session that the run with `serial` writes.
    public mutating func track(_ serial: Int, sessionID: String) {
        if runs[serial] == nil {
            runs[serial] = Run(sessionID: sessionID)
        } else {
            runs[serial]?.sessionID = sessionID
        }
    }

    /// Applies one update of the run with `serial`. A settled run is no longer tracked, and the outcome it settled with is
    /// returned for the caller to show, whether or not the run was tracked.
    @discardableResult
    public mutating func apply(_ update: RunUpdate, serial: Int) -> RunOutcome? {
        switch update {
        case .assistantStarted:
            break
        case .toolProgress(let progress):
            runs[serial, default: Run(sessionID: nil)].progress[progress.callID] = progress
        case .text(let chunk):
            runs[serial, default: Run(sessionID: nil)].text += chunk
        case .discardText:
            runs[serial, default: Run(sessionID: nil)].text = ""
        case .transcript(let conversation):
            // The snapshot holds everything the reply streamed before its tool calls, so the streamed text starts over.
            runs[serial, default: Run(sessionID: nil)].conversation = conversation
            runs[serial]?.text = ""
        case .settled(let outcome):
            runs[serial] = nil
            return outcome
        }
        return nil
    }

    /// The session the run with `serial` writes, or nil when it is not tracked or has not started.
    public func sessionID(of serial: Int) -> String? {
        runs[serial]?.sessionID
    }

    /// Whether a tracked run writes session `sessionID`.
    public func isLive(_ sessionID: String) -> Bool {
        latest(for: sessionID) != nil
    }

    /// The reply the live run for `sessionID` has streamed so far, or nil when no run is live for it.
    public func streamingText(for sessionID: String) -> String? {
        latest(for: sessionID)?.text
    }

    /// The progress of the tool calls of the live run for `sessionID`, by call id.
    public func progress(for sessionID: String) -> [String: ToolProgress] {
        latest(for: sessionID)?.progress ?? [:]
    }

    /// The transcript the live run for `sessionID` reported last, or nil when none is live or it has reported none.
    public func conversation(for sessionID: String) -> [JSONValue]? {
        latest(for: sessionID)?.conversation
    }

    /// The newest tracked run for a session. A session can have an older run that has settled and a newer one, so the newer
    /// one is the one shown.
    private func latest(for sessionID: String) -> Run? {
        runs.filter { $0.value.sessionID == sessionID }.max { $0.key < $1.key }?.value
    }
}
