import Foundation

/// What a session view asks of the app after a key: keep the view, return to Home, or quit.
public enum SessionAction: Equatable, Sendable {
    case stay
    case back
    case quit
}

/// Where the keys go in a session view. The transcript scrolls, and the composer takes the text.
public enum SessionFocus: Equatable, Sendable {
    case transcript
    case composer
}

/// A stored session: the transcript the reader scrolls, and a composer that sends the next prompt into it. The view follows
/// the newest line until the reader scrolls. The view starts no run itself: the caller takes a sent prompt with
/// `takeSubmitRequest` and starts it, streams the reply in through `setStreaming`, and replaces the transcript through
/// `setTranscript` once the run settles.
public struct SessionScreen: Equatable, Sendable {
    /// Scrolling stops this many lines back. Home jumps here, and the view clamps the offset to the transcript.
    private static let topOffset = 1 << 32
    private static let pageLines = 8
    /// The transcript's first row: the body's top margin is the row above it.
    private static let transcriptTop = 2
    /// The rows at the foot that the transcript does not use: a blank row, the model chip, a blank row, the composer's input,
    /// a blank row, and the status row.
    private static let footRows = 6
    private static let nbsp = "\u{a0}"

    public let sessionID: String
    public let title: String
    public let model: String
    /// The transcript as stored. `setTranscript` replaces it when a run settles.
    public private(set) var entries: [TranscriptEntry]
    /// Why the session could not be loaded. The transcript is replaced by this message.
    public let loadError: String?
    /// The reply a live run has streamed so far, drawn after the stored entries. Nil when no run is live for this session.
    public private(set) var streamingText: String?
    /// Lines between the newest line and the bottom of the view. Zero follows the newest line.
    public private(set) var scrollBack = 0
    public private(set) var focus = SessionFocus.transcript
    /// The composer's text, which the caller sends as the next turn of this session.
    public private(set) var draft = ComposerDraft()
    /// The prompt the user asked to send. The caller takes it with `takeSubmitRequest`, which clears it.
    public private(set) var submitRequest: String?
    /// A one-line message in the status row, such as why a send did not start. Nil shows the location and the clock.
    public var notice: String?

    public init(sessionID: String, title: String, model: String, entries: [TranscriptEntry], loadError: String? = nil,
                streamingText: String? = nil) {
        self.sessionID = sessionID
        self.title = title
        self.model = model
        self.entries = entries
        self.loadError = loadError
        self.streamingText = streamingText
    }

    /// Replaces the stored entries after a run settles. The scroll position stays where it is.
    public mutating func setTranscript(_ entries: [TranscriptEntry]) {
        self.entries = entries
    }

    /// Shows the reply a live run has streamed so far, or nil once the run is no longer live. The scroll position stays.
    public mutating func setStreaming(_ text: String?) {
        streamingText = text
    }

    /// The prompt to send, once. Nil when no send is pending.
    public mutating func takeSubmitRequest() -> String? {
        defer { submitRequest = nil }
        return submitRequest
    }

    /// Empties the composer. The caller clears it once a send has started, so a refused send keeps its text.
    public mutating func clearDraft() {
        draft = ComposerDraft()
    }

    /// Reads one key. In the transcript, Esc, Left and Backspace return to Home, `q` quits, `i` and Tab open the composer,
    /// and the other keys scroll. In the composer, Esc returns to the transcript, and the other keys edit the draft, so `q`
    /// is text there.
    @discardableResult
    public mutating func handle(_ key: HomeKey) -> SessionAction {
        switch focus {
        case .transcript:
            return handleTranscriptKey(key)
        case .composer:
            if key == .escape {
                focus = .transcript
            } else if let prompt = ComposerRow.edit(key, draft: &draft) {
                submitRequest = prompt
            }
            return .stay
        }
    }

    /// The session screen for a `width` by `height` terminal, as the Rust session view lays it out: the tab row, the
    /// transcript under it, the model chip and the composer at the foot, and the status row last.
    public func canvas(width: Int, height: Int, now: Date = Date(), location: String, diffTitles: [String] = []) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        let tabs = WorkbenchChrome.tabs(sessionTitle: tabTitle, diffTitles: diffTitles, active: .session)
        WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)

        let transcriptWidth = max(0, width - 4)
        let capacity = max(0, height - Self.footRows - Self.transcriptTop)
        let inset = ComposerRow.layout(width: width).textColumn - ComposerRow.marker.count
        // Scrolled back, the transcript gives up its last row to the task row under it, as the Rust view does.
        let scrolled = scrollBack > 0 && emptyState == nil
        let viewport = scrolled ? max(0, capacity - 1) : capacity
        var maxScroll = 0
        if let empty = emptyState {
            drawEmptyState(empty, into: &canvas, width: width, capacity: capacity)
        } else {
            let rows = transcriptRows(width: transcriptWidth)
            maxScroll = max(0, rows.count - viewport)
            for (index, row) in visibleRows(rows, capacity: viewport).enumerated() {
                draw(row, into: &canvas, top: Self.transcriptTop + index, left: 2, width: transcriptWidth)
            }
            drawScrollbar(into: &canvas, column: width - 2, top: Self.transcriptTop, capacity: viewport, total: rows.count)
        }
        if scrolled {
            Self.drawHistoryRow(into: &canvas, row: Self.transcriptTop + viewport + 1, width: width, maxScroll: maxScroll)
        }
        if !model.isEmpty, height >= 5 {
            let body = ScreenText.fit("  \(model) (auto)  ", max(0, transcriptWidth - 2))
            canvas.write("│" + body + "│", row: height - 5, column: inset, maxWidth: max(0, transcriptWidth))
        }
        if height >= 3 {
            ComposerRow.drawInput(into: &canvas, row: height - 3, width: width, draft: draft, placeholder: nil)
        }
        if height >= 1 {
            if scrolled, maxScroll > 0 {
                Self.drawLinesBelow(into: &canvas, row: height - 1, width: width, remaining: min(scrollBack, maxScroll))
            } else {
                WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now, notice: notice)
            }
        }
        return canvas
    }

    /// The task row under a scrolled transcript: the ready mark, and whether the view is reading history or is at its
    /// oldest line already, as the Rust task row reads it.
    private static func drawHistoryRow(into canvas: inout ScreenCanvas, row: Int, width: Int, maxScroll: Int) {
        let headline = " ○ Ready"
        let detail = maxScroll > 0 ? "Reading history" : "History Ctrl+End latest"
        canvas.write(headline, row: row, column: 2, style: .bold, maxWidth: max(0, width - 2))
        canvas.write("  · " + detail, row: row, column: 2 + ScreenText.columns(of: headline), style: .muted,
                     maxWidth: max(0, width - 2 - ScreenText.columns(of: headline)))
    }

    /// The status row while the view is scrolled back: how many lines lie below, with Ctrl+End, shortened to fit the width.
    /// It replaces the location and the clock, as the Rust status line does.
    private static func drawLinesBelow(into canvas: inout ScreenCanvas, row: Int, width: Int, remaining: Int) {
        let candidates = ["\(remaining) lines below · Ctrl+End latest", "\(remaining) below · Ctrl+End", "Ctrl+End"]
        let text = candidates.first { ScreenText.columns(of: " \($0) ") <= width } ?? candidates[2]
        canvas.write(text, row: row, column: 0, style: .bold, maxWidth: width)
    }

    /// Where the terminal caret goes on the session canvas: on the composer's input row, at the draft's caret. Nil unless the
    /// composer has focus.
    public func caret(width: Int, height: Int) -> Caret? {
        guard focus == .composer, height >= 3 else { return nil }
        let layout = ComposerRow.layout(width: width)
        let field = ComposerRow.field(draft: draft, columns: layout.room + ComposerRow.marker.count)
        return Caret(row: height - 3, column: min(layout.textColumn + field.caret, max(0, width - 1)))
    }

    /// The session's name on its tab, or "New conversation" for a session without one.
    private var tabTitle: String {
        title.isEmpty ? "New conversation" : title
    }

    /// What an empty transcript says, as the Rust view does: a live run with no text yet waits for its reply, and a stored
    /// session with no messages invites the first one. Nil when there is something to show.
    private var emptyState: (title: String, detail: String)? {
        guard loadError == nil, entries.isEmpty, (streamingText ?? "").isEmpty else { return nil }
        return streamingText == nil
            ? ("New session", "Write a message below to begin this conversation.")
            : ("Waiting for a response", "The conversation will appear here as it arrives.")
    }

    /// Draws the empty state's title and detail in the transcript area: the title a third of the way down, the detail two
    /// rows under it, both centred in the width less the margins and at most 72 columns wide, as Rust centres them.
    private func drawEmptyState(_ state: (title: String, detail: String), into canvas: inout ScreenCanvas, width: Int,
                                capacity: Int) {
        let areaWidth = max(0, width - 2)
        let textWidth = min(max(0, areaWidth - 4), 72)
        let column = 1 + (areaWidth - textWidth) / 2
        let row = Self.transcriptTop + capacity / 3
        canvas.write(state.title, row: row, column: column, style: .bold, maxWidth: textWidth)
        canvas.write(state.detail, row: row + 2, column: column, style: .muted, maxWidth: textWidth)
    }

    private mutating func handleTranscriptKey(_ key: HomeKey) -> SessionAction {
        switch key {
        case .escape, .left, .backspace: return .back
        case .character("q"), .character("Q"): return .quit
        case .character("i"), .tab: focus = .composer
        case .up, .character("k"): scrollBack = min(scrollBack + 1, Self.topOffset)
        case .down, .character("j"): scrollBack = max(scrollBack - 1, 0)
        case .pageUp: scrollBack = min(scrollBack + Self.pageLines, Self.topOffset)
        case .pageDown: scrollBack = max(scrollBack - Self.pageLines, 0)
        case .home: scrollBack = Self.topOffset
        case .end: scrollBack = 0
        default: break
        }
        return .stay
    }

    /// The rows the transcript shows: the window of `capacity` rows that ends `scrollBack` rows above the newest, and never
    /// above the first row.
    private func visibleRows(_ rows: [Row], capacity: Int) -> ArraySlice<Row> {
        let end = rows.count - min(scrollBack, max(0, rows.count - capacity))
        let start = max(0, end - capacity)
        return rows[start..<end]
    }

    /// The transcript's scrollbar, in the column past the text: a `│` track with a `┃` thumb, drawn only when the transcript
    /// runs past the view. The thumb is placed as the Rust view's ratatui scrollbar places it.
    private func drawScrollbar(into canvas: inout ScreenCanvas, column: Int, top: Int, capacity: Int, total: Int) {
        let maxScroll = max(0, total - capacity)
        guard maxScroll > 0, capacity > 0, column >= 0 else { return }
        let position = maxScroll - min(scrollBack, maxScroll)
        let thumb = Self.thumb(track: capacity, contentLength: maxScroll + 1, position: position, viewport: capacity)
        for index in 0..<capacity {
            let inThumb = index >= thumb.start && index < thumb.start + thumb.length
            canvas.write(inThumb ? "┃" : "│", row: top + index, column: column, maxWidth: 1)
        }
    }

    /// The thumb of a scrollbar `track` rows long, as ratatui computes it: its size is the viewport's share of the content,
    /// and it spans at least one row, with its start on the track.
    private static func thumb(track: Int, contentLength: Int, position: Int, viewport: Int) -> (start: Int, length: Int) {
        let trackLength = Double(track)
        let maxPosition = Double(max(0, contentLength - 1))
        let start = min(max(Double(position), 0), maxPosition)
        let maxViewportPosition = maxPosition + Double(viewport)
        let thumbStart = (start * trackLength / maxViewportPosition).rounded()
        let thumbEnd = ((start + Double(viewport)) * trackLength / maxViewportPosition).rounded()
        let startRow = Int(min(max(thumbStart, 0), trackLength - 1))
        let endRow = Int(min(max(thumbEnd, 0), trackLength))
        return (startRow, max(endRow - startRow, 1))
    }

    /// Every stored entry, then the live reply, as rows of `width` columns, with a blank row between entries.
    private func transcriptRows(width: Int) -> [Row] {
        if let loadError {
            return [.text("Failed: \(loadError)")]
        }
        var rows: [Row] = []
        for entry in entries {
            if !rows.isEmpty {
                rows.append(.text(""))
            }
            rows += Self.entryRows(kind: entry.kind, text: entry.text, width: width)
        }
        if let streamingText, !streamingText.isEmpty {
            if !rows.isEmpty {
                rows.append(.text(""))
            }
            rows += Self.entryRows(kind: .assistant, text: streamingText, width: width)
        }
        return rows
    }

    /// The rows of one entry. A user message is a bubble shrink-wrapped to its longest line, at the right of the transcript.
    /// The assistant's text fills the width, and the other entries keep a leading marker.
    private static func entryRows(kind: TranscriptEntry.Kind, text: String, width: Int) -> [Row] {
        switch kind {
        case .user:
            return bubbleRows(text, width: width)
        case .assistant:
            return ScreenText.wrap(text, width: max(1, width)).map { Row.text($0) }
        case .system, .tool:
            let lead = "· "
            let indent = String(repeating: " ", count: lead.count)
            return ScreenText.wrap(text, width: max(1, width - lead.count)).enumerated().map { index, row in
                Row.text((index == 0 ? lead : indent) + row)
            }
        }
    }

    /// The rows of a user message bubble. The bubble is as wide as its longest line plus four columns, and no wider than 55
    /// per cent of the width (80 when the transcript is narrow). From 90 columns it has a blank row above and below.
    private static func bubbleRows(_ text: String, width: Int) -> [Row] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let longest = lines.map(ScreenText.columns(of:)).max() ?? 0
        let cap = width >= 90 ? width * 55 / 100 : max(width * 80 / 100, 6)
        let bubble = min(max(longest + 4, 6), max(cap, 6))
        let indent = max(0, width - bubble)
        let padded = width >= 90
        var rows: [Row] = padded ? [.blank(indent: indent, width: bubble)] : []
        for line in lines {
            if line.allSatisfy(\.isWhitespace) {
                rows.append(.blank(indent: indent, width: bubble))
                continue
            }
            for part in ScreenText.wrap(line, width: max(1, bubble - 2)) {
                rows.append(.bubble("  " + part, indent: indent))
            }
        }
        if padded {
            rows.append(.blank(indent: indent, width: bubble))
        }
        return rows
    }

    private func draw(_ row: Row, into canvas: inout ScreenCanvas, top: Int, left: Int, width: Int) {
        switch row {
        case .text(let text, let style):
            canvas.write(text, row: top, column: left, style: style, maxWidth: width)
        case .bubble(let text, let indent):
            canvas.write(text, row: top, column: left + indent, maxWidth: max(0, width - indent))
        case .blank(let indent, let bubble):
            canvas.write(String(repeating: Self.nbsp, count: bubble), row: top, column: left + indent, maxWidth: width)
        }
    }

    /// One row of the transcript: plain text from the left column, a row of a user bubble from its indent, or the shaded
    /// blank row of a bubble, which is drawn as non-breaking spaces so the row keeps its colour.
    private enum Row: Equatable {
        case text(String, ScreenLine.Style = .plain)
        case bubble(String, indent: Int)
        case blank(indent: Int, width: Int)
    }
}
