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
    /// The rows the composer takes at the foot of the body.
    private static let composerRows = ComposerRow.rows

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
    /// A one-line message above the composer, such as why a send did not start. Nil shows nothing.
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

    /// The hint line under the body, for the current focus. While a run is live, it names the key that stops it.
    public var footer: String {
        let hint: String
        switch focus {
        case .transcript: hint = "↑↓/jk scroll  PgUp/PgDn page  i write  Esc back"
        case .composer: hint = "Enter send  Esc browse"
        }
        return streamingText == nil ? hint : hint + "  Ctrl-C stop"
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

    /// The body rows for a body `width` columns wide and `height` rows tall: the transcript above the composer, padded to
    /// `height` rows, with the notice and the composer on the last rows.
    public func body(width: Int, height: Int) -> [ScreenLine] {
        let rows = max(0, height)
        let transcriptRows = max(0, rows - Self.composerRows)
        var above = lines(width: width, height: transcriptRows)
        above += Array(repeating: ScreenLine(""), count: transcriptRows - above.count)
        return Array((above + composerLines(width: width)).prefix(rows))
    }

    /// Where the terminal caret goes for a body `height` rows tall: on the composer row, at the draft's caret. Nil unless the
    /// composer has focus.
    public func caret(width: Int, height: Int) -> Caret? {
        let rows = max(0, height)
        guard focus == .composer, rows >= Self.composerRows else { return nil }
        return Caret(row: rows - 1, column: ComposerRow.caretColumn(draft: draft, width: width))
    }

    /// The rows for a body `width` columns wide and `height` rows tall: a header, then the transcript. The rows fill the
    /// view from the top, so a short transcript leaves blank rows at the bottom.
    public func lines(width: Int, height: Int) -> [ScreenLine] {
        let rows = max(0, height)
        var header = [ScreenLine(ScreenText.fit("Session  \(title)", width), .bold)]
        if !model.isEmpty {
            header.append(ScreenLine(ScreenText.fit(model, width)))
        }
        header.append(ScreenLine(""))
        if let loadError {
            let failure = ScreenLine(ScreenText.fit("Failed: \(loadError)", width))
            return Array((header + [failure]).prefix(rows))
        }
        let transcript = transcriptLines(width: width)
        let capacity = max(0, rows - header.count)
        // The window ends `scrollBack` lines above the newest line, and never above the first line.
        let end = transcript.count - min(scrollBack, max(0, transcript.count - capacity))
        let start = max(0, end - capacity)
        var lines = header + transcript[start..<end]
        lines += Array(repeating: ScreenLine(""), count: max(0, rows - lines.count))
        return Array(lines.prefix(rows))
    }

    /// The composer rows: the notice, then the draft.
    private func composerLines(width: Int) -> [ScreenLine] {
        ComposerRow.lines(draft: draft, notice: notice, width: width)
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

    /// Every stored entry, then the live reply, wrapped to `width`, with a blank row between entries.
    private func transcriptLines(width: Int) -> [ScreenLine] {
        var lines: [ScreenLine] = []
        for entry in entries {
            if !lines.isEmpty {
                lines.append(ScreenLine(""))
            }
            lines += Self.entryLines(kind: entry.kind, text: entry.text, width: width)
        }
        if let streamingText, !streamingText.isEmpty {
            if !lines.isEmpty {
                lines.append(ScreenLine(""))
            }
            lines += Self.entryLines(kind: .assistant, text: streamingText, width: width)
        }
        return lines.isEmpty ? [ScreenLine("No messages")] : lines
    }

    /// One entry wrapped to `width`. The first row carries the marker, and the rows after it indent under the text.
    private static func entryLines(kind: TranscriptEntry.Kind, text: String, width: Int) -> [ScreenLine] {
        let lead = marker(for: kind)
        let indent = String(repeating: " ", count: lead.count)
        let rows = ScreenText.wrap(text, width: max(1, width - lead.count))
        return rows.enumerated().map { index, row in
            ScreenLine((index == 0 ? lead : indent) + row, kind == .user && index == 0 ? .bold : .plain)
        }
    }

    private static func marker(for kind: TranscriptEntry.Kind) -> String {
        switch kind {
        case .user: "> "
        case .assistant: ""
        case .system, .tool: "· "
        }
    }
}
