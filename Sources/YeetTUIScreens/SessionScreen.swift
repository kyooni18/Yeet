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
    private static let pageLines = 10
    /// Up and Down move this many lines when the transcript has no tool rows to select, as the Rust view does.
    private static let scrollLines = 3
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
    /// The transcript row the view starts at while it is scrolled back, as the Rust view keeps it. Nil follows the newest line.
    private var scrollY: Int?
    /// The tool row that Up and Down selected, as an index into the transcript's tool rows. Nil when none is selected.
    private var selectedWork: Int?
    /// The expansion each tool row was toggled to, by its row key. A row without its own choice follows `expandAll`.
    private var expandedRows: [String: Bool] = [:]
    /// Whether `e` opened every tool row. It is set by `e` when no row is selected.
    private var expandAll = false
    public private(set) var focus = SessionFocus.transcript
    /// The composer's text, which the caller sends as the next turn of this session.
    public private(set) var draft = ComposerDraft()
    /// The prompt the user asked to send. The caller takes it with `takeSubmitRequest`, which clears it.
    public private(set) var submitRequest: String?
    /// A one-line message in the status row, such as why a send did not start. Nil shows the location and the clock.
    public var notice: String?

    /// The message count the session list stores for this session. With entries missing from a session that has messages,
    /// the view says the conversation is unavailable.
    public let storedMessageCount: Int

    public init(sessionID: String, title: String, model: String, entries: [TranscriptEntry], loadError: String? = nil,
                streamingText: String? = nil, storedMessageCount: Int = 0) {
        self.sessionID = sessionID
        self.title = title
        self.model = model
        self.entries = entries
        self.loadError = loadError
        self.streamingText = streamingText
        self.storedMessageCount = storedMessageCount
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
    /// `width` and `height` are the terminal's size, which the transcript's layout depends on for the rows that Up and Down move
    /// through.
    @discardableResult
    public mutating func handle(_ key: HomeKey, width: Int, height: Int) -> SessionAction {
        switch focus {
        case .transcript:
            return handleTranscriptKey(key, width: width, height: height)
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
        let scrolled = scrollY != nil && emptyState == nil
        var view = Window(top: 0, viewport: capacity, maxTop: 0)
        if let empty = emptyState {
            drawEmptyState(empty, into: &canvas, width: width, capacity: capacity)
        } else {
            let rows = transcriptRows(width: transcriptWidth).rows
            view = window(total: rows.count, capacity: capacity)
            for (index, row) in rows[view.top..<min(rows.count, view.top + view.viewport)].enumerated() {
                draw(row, into: &canvas, top: Self.transcriptTop + index, left: 2, width: transcriptWidth)
            }
            drawScrollbar(into: &canvas, column: width - 2, top: Self.transcriptTop, capacity: view.viewport,
                          total: rows.count, position: view.top)
        }
        if scrolled {
            Self.drawHistoryRow(into: &canvas, row: Self.transcriptTop + view.viewport + 1, width: width, maxScroll: view.maxTop)
        }
        if !model.isEmpty, height >= 5 {
            let body = ScreenText.fit("  \(model) (auto)  ", max(0, transcriptWidth - 2))
            canvas.write("│" + body + "│", row: height - 5, column: inset, maxWidth: max(0, transcriptWidth))
        }
        if height >= 3 {
            ComposerRow.drawInput(into: &canvas, row: height - 3, width: width, draft: draft, placeholder: nil)
        }
        if height >= 1 {
            if scrolled, view.maxTop > view.top {
                Self.drawLinesBelow(into: &canvas, row: height - 1, width: width, remaining: view.maxTop - view.top)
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

    /// What an empty transcript says, as the Rust view does: a live run with no text yet waits for its reply, a stored
    /// session that has messages but no transcript is unavailable, and a session with no messages invites the first one.
    /// Nil when there is something to show.
    private var emptyState: (title: String, detail: String)? {
        guard loadError == nil, entries.isEmpty, (streamingText ?? "").isEmpty else { return nil }
        if streamingText != nil {
            return ("Waiting for a response", "The conversation will appear here as it arrives.")
        }
        if storedMessageCount > 0 {
            return ("Conversation unavailable", "Choose the session again with Alt+S to reload it.")
        }
        return ("New session", "Write a message below to begin this conversation.")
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

    private mutating func handleTranscriptKey(_ key: HomeKey, width: Int, height: Int) -> SessionAction {
        switch key {
        case .escape, .left, .backspace: return .back
        case .character("q"), .character("Q"): return .quit
        case .character("i"), .tab: focus = .composer
        case .up, .character("k"): moveWork(-1, width: width, height: height)
        case .down, .character("j"): moveWork(1, width: width, height: height)
        case .enter, .character(" "), .character("e"):
            // With a tool row selected, these keys open or close its details. Without one, `e` opens or closes every row.
            if let selected = selectedWork {
                toggleWork(selected, width: width)
            } else if key == .character("e") {
                expandAll.toggle()
            }
        case .pageUp: scroll(by: -Self.pageLines, width: width, height: height)
        case .pageDown: scroll(by: Self.pageLines, width: width, height: height)
        case .home: scrollY = 0
        case .end:
            scrollY = nil
            selectedWork = nil
        default: break
        }
        return .stay
    }

    /// Up and Down move the selection through the transcript's tool rows, as the Rust view does, and the view moves only when
    /// the selected row is out of view. With no tool rows, they scroll by `scrollLines`.
    private mutating func moveWork(_ direction: Int, width: Int, height: Int) {
        let transcript = transcriptRows(width: max(0, width - 4))
        guard !transcript.work.isEmpty else {
            scroll(by: direction * Self.scrollLines, width: width, height: height)
            return
        }
        let capacity = max(0, height - Self.footRows - Self.transcriptTop)
        let total = transcript.rows.count
        let view = window(total: total, capacity: capacity)
        let index: Int
        if let current = selectedWork {
            index = min(max(current + direction, 0), transcript.work.count - 1)
        } else if direction > 0 {
            index = transcript.work.firstIndex { $0 >= view.top } ?? transcript.work.count - 1
        } else {
            index = transcript.work.lastIndex { $0 < view.top + capacity } ?? 0
        }
        selectedWork = index
        let row = transcript.work[index]
        // The view is scrolled, so its last row is the task row and the viewport is one row shorter.
        let lastTop = max(0, total - (capacity - 1))
        var newTop = view.top
        if row < view.top {
            newTop = row
        } else if row >= view.top + capacity {
            newTop = min(row - (capacity - 1), lastTop)
        }
        scrollY = newTop
    }

    /// Flips the details of the tool row at `index` among the transcript's tool rows, as the Rust view flips a row's disclosure.
    private mutating func toggleWork(_ index: Int, width: Int) {
        let transcript = transcriptRows(width: max(0, width - 4))
        guard transcript.ids.indices.contains(index), let id = transcript.ids[index] else { return }
        expandedRows[id] = !isExpanded(id)
    }

    /// Whether a tool row shows its details: its own choice when it has one, and otherwise the setting of `e`.
    private func isExpanded(_ id: String?) -> Bool {
        expandAll || (id.flatMap { expandedRows[$0] } ?? false)
    }

    /// The view's window over `total` rows in a `capacity`-row area. Scrolled back, the view keeps a row for the task row and
    /// starts at `scrollY`, clamped to the last full window. Otherwise it shows the newest rows.
    private func window(total: Int, capacity: Int) -> Window {
        let scrolled = scrollY != nil && emptyState == nil
        let viewport = scrolled ? max(0, capacity - 1) : capacity
        let maxTop = max(0, total - viewport)
        return Window(top: min(scrollY ?? maxTop, maxTop), viewport: viewport, maxTop: maxTop)
    }

    /// Moves the view `lines` rows: negative up, positive down. Reaching the newest window returns the view to following it.
    private mutating func scroll(by lines: Int, width: Int, height: Int) {
        let capacity = max(0, height - Self.footRows - Self.transcriptTop)
        let view = window(total: transcriptRows(width: max(0, width - 4)).rows.count, capacity: capacity)
        let next = view.top + lines
        if lines < 0 {
            scrollY = max(0, next)
        } else {
            scrollY = next >= view.maxTop ? nil : next
        }
    }

    /// The transcript's scrollbar, in the column past the text: a `│` track with a `┃` thumb, drawn only when the transcript
    /// runs past the view. The thumb is placed as the Rust view's ratatui scrollbar places it.
    private func drawScrollbar(into canvas: inout ScreenCanvas, column: Int, top: Int, capacity: Int, total: Int, position: Int) {
        let maxScroll = max(0, total - capacity)
        guard maxScroll > 0, capacity > 0, column >= 0 else { return }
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

    /// Every stored entry, then the live reply, as rows of `width` columns, with a blank row between entries. Consecutive
    /// tool calls stack without one, as the Rust view groups them into one activity block.
    /// The rows, the row each tool entry starts at, and each tool entry's row key, in order.
    private func transcriptRows(width: Int) -> (rows: [Row], work: [Int], ids: [String?]) {
        if let loadError {
            return ([.text("Failed: \(loadError)")], [], [])
        }
        var rows: [Row] = []
        var work: [Int] = []
        var ids: [String?] = []
        var previous: TranscriptEntry.Kind?
        for entry in entries {
            if !rows.isEmpty && !(entry.kind == .tool && previous == .tool) {
                rows.append(.text(""))
            }
            previous = entry.kind
            if entry.kind == .tool {
                work.append(rows.count)
                ids.append(entry.id)
                rows += Self.entryRows(
                    entry, width: width, selected: selectedWork == work.count - 1, expanded: isExpanded(entry.id))
            } else {
                rows += Self.entryRows(entry, width: width)
            }
        }
        if let streamingText, !streamingText.isEmpty {
            if !rows.isEmpty {
                rows.append(.text(""))
            }
            rows += Self.entryRows(TranscriptEntry(.assistant, streamingText), width: width)
        }
        return (rows, work, ids)
    }

    /// The rows of one entry. A user message is a bubble shrink-wrapped to its longest line, at the right of the transcript.
    /// The assistant's text fills the width. A tool call is a Rust activity row: the tool icon at the transcript's left edge,
    /// its label, and its status after a dot. The other entries keep a leading marker.
    private static func entryRows(_ entry: TranscriptEntry, width: Int, selected: Bool = false, expanded: Bool = false) -> [Row] {
        switch entry.kind {
        case .user:
            return bubbleRows(entry.text, width: width)
        case .assistant:
            return ScreenText.wrap(entry.text, width: max(1, width)).map { Row.text($0) }
        case .tool:
            let icon = entry.icon ?? Self.toolIcon
            let style: ScreenLine.Style = selected ? .selected : .plain
            let open = expanded && entry.expandable
            let line = Self.workRow(
                title: "\(icon) \(entry.text)", status: entry.status, expandable: entry.expandable, expanded: open,
                width: width)
            return open ? [Row.text(line, style)] + detailRows(entry, width: width) : [Row.text(line, style)]
        case .system:
            let lead = "· "
            let indent = String(repeating: " ", count: lead.count)
            return ScreenText.wrap(entry.text, width: max(1, width - lead.count)).enumerated().map { index, row in
                Row.text((index == 0 ? lead : indent) + row)
            }
        }
    }

    /// The Nerd Font gear that Rust draws for a tool call whose kind it does not map to an icon.
    private static let toolIcon = "\u{f013}"

    /// The chevron a row with details shows while it is collapsed, and while it is expanded.
    private static let chevron = "\u{f054}"
    private static let expandedChevron = "\u{f078}"

    /// The rows an expanded tool row adds, as the Rust view draws them: a blank row, the duration, then each section's title
    /// and its body, all behind a two-column rail, and a blank row after. A monospaced body keeps its text literal, and the
    /// other bodies are wrapped as prose.
    private static func detailRows(_ entry: TranscriptEntry, width: Int) -> [Row] {
        let railWidth = min(width, 2)
        let inner = max(0, width - railWidth)
        var lines: [String] = []
        func indented(_ text: String) {
            lines += ScreenText.wrap(text, width: max(1, inner - 1)).map { " " + $0 }
        }
        if let duration = entry.duration {
            indented("Duration: \(duration)")
        }
        for detail in entry.details {
            indented("\(detail.title):")
            if detail.monospaced {
                for line in detail.content.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines += hardWrap(String(line), width: max(1, inner - 1)).map { " " + $0 }
                }
            } else {
                indented(detail.content)
            }
        }
        let rail = ScreenText.fit("│ ", railWidth)
        return [Row.text("")] + lines.map { Row.text(rail + $0) } + [Row.text("")]
    }

    /// A line cut into rows of `width` columns at any character, with no word breaks, so its spaces stay as they are.
    private static func hardWrap(_ line: String, width: Int) -> [String] {
        var rows: [String] = []
        var row = ""
        var used = 0
        for character in line {
            let cells = ScreenText.columns(of: String(character))
            if used + cells > width && !row.isEmpty {
                rows.append(row)
                row = ""
                used = 0
            }
            row.append(character)
            used += cells
        }
        rows.append(row)
        return rows
    }

    /// A tool row on one line, as the Rust work row draws it: the action, then the target after a dot that loses its space,
    /// then the status and the chevron. The action keeps its room first, and the target and suffix cut with an ellipsis.
    static func workRow(title: String, status: String?, expandable: Bool, expanded: Bool = false, width: Int) -> String {
        var suffix = ""
        if let status { suffix += " · \(status)" }
        if expandable { suffix += " \(expanded ? expandedChevron : chevron)" }
        let drawnSuffix = suffix.isEmpty || width <= 0 ? "" : " " + fit(suffix, width: width - 1)
        let budget = max(0, width - ScreenText.columns(of: drawnSuffix))
        let action: String
        let target: String
        if let range = title.range(of: " · ") {
            action = String(title[..<range.lowerBound])
            target = String(title[range.upperBound...])
        } else {
            action = title
            target = ""
        }
        let drawnAction = fit(action, width: budget)
        let remaining = max(0, budget - ScreenText.columns(of: drawnAction))
        let drawnTarget = target.isEmpty ? "" : fit(" · \(target)", width: remaining)
        return drawnAction + drawnTarget + drawnSuffix
    }

    /// A label cut to a width in columns as the Rust view cuts it: runs of whitespace become one space, and a label too
    /// wide ends in an ellipsis.
    static func fit(_ value: String, width: Int) -> String {
        let collapsed = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if ScreenText.columns(of: collapsed) <= width { return collapsed }
        if width <= 0 { return "" }
        var result = ""
        var used = 0
        for character in collapsed {
            let cells = ScreenText.columns(of: String(character))
            if used + cells > width - 1 { break }
            result.append(character)
            used += cells
        }
        return result + "…"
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

    /// The rows the view shows: the first transcript row, how many rows fit, and the last first row. The view is scrolled
    /// when `top` is not the last window's first row.
    private struct Window: Equatable {
        let top: Int
        let viewport: Int
        let maxTop: Int
    }
}
