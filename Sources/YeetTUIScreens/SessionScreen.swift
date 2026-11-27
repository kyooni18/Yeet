import Foundation

/// What a session view asks of the app after a key: keep the view, return to Home, or quit.
public enum SessionAction: Equatable, Sendable {
    case stay
    case back
    case quit
}

/// A stored session as a read-only transcript. The newest lines sit at the bottom, and the view follows them until the
/// reader scrolls. The view takes no text, so a message cannot be sent from here until the run manager is ported.
public struct SessionScreen: Equatable, Sendable {
    /// Scrolling stops this many lines back. Home jumps here, and the view clamps the offset to the transcript.
    private static let topOffset = 1 << 32
    private static let pageLines = 8

    public let title: String
    public let model: String
    public let entries: [TranscriptEntry]
    /// Why the session could not be loaded. The transcript is replaced by this message.
    public let loadError: String?
    /// Lines between the newest line and the bottom of the view. Zero follows the newest line.
    public private(set) var scrollBack = 0

    public init(title: String, model: String, entries: [TranscriptEntry], loadError: String? = nil) {
        self.title = title
        self.model = model
        self.entries = entries
        self.loadError = loadError
    }

    /// The hint line under the body.
    public var footer: String { "↑↓/jk scroll  PgUp/PgDn page  Esc back" }

    /// Reads one key. Esc, Left and Backspace return to Home, and `q` quits. The other keys scroll.
    @discardableResult
    public mutating func handle(_ key: HomeKey) -> SessionAction {
        switch key {
        case .escape, .left, .backspace: return .back
        case .character("q"), .character("Q"): return .quit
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

    /// Every entry wrapped to `width`, with a blank row between entries.
    private func transcriptLines(width: Int) -> [ScreenLine] {
        guard !entries.isEmpty else { return [ScreenLine("No messages")] }
        var lines: [ScreenLine] = []
        for entry in entries {
            if !lines.isEmpty {
                lines.append(ScreenLine(""))
            }
            lines += Self.entryLines(entry, width: width)
        }
        return lines
    }

    /// One entry wrapped to `width`. The first row carries the marker, and the rows after it indent under the text.
    private static func entryLines(_ entry: TranscriptEntry, width: Int) -> [ScreenLine] {
        let lead = marker(for: entry.kind)
        let indent = String(repeating: " ", count: lead.count)
        let rows = ScreenText.wrap(entry.text, width: max(1, width - lead.count))
        return rows.enumerated().map { index, row in
            ScreenLine((index == 0 ? lead : indent) + row, entry.kind == .user && index == 0 ? .bold : .plain)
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
