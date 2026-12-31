import Foundation
import YeetCore

/// What a session view asks of the app after a key.
public enum SessionAction: Equatable, Sendable {
    case stay
    case quit
    case copyMessage(String)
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
/// One session the sidebar lists beside the current one: its title, when it was last updated, and whether a run is writing it.
public struct SidebarSession: Equatable, Sendable {
    public let id: String
    public let title: String
    public let updatedAt: SessionTimestamp
    public let running: Bool

    public init(id: String = "", title: String, updatedAt: SessionTimestamp, running: Bool = false) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.running = running
    }
}


public struct SessionScreen: Equatable, Sendable {
    private static let pageLines = 10
    /// Up and Down move this many lines when the transcript has no tool rows to select, as the Rust view does.
    private static let scrollLines = 3
    /// The transcript's first row: the body's top margin is the row above it.
    private static let transcriptTop = 2
    /// The first row of a portrait-shaped terminal's transcript, which the Rust view starts four rows below the tab row.
    private static let portraitTranscriptTop = 5
    /// The rows at the foot that the transcript does not use: the task row or a blank row, a blank row, the composer's input,
    /// the focus hint (which also carries the model), and the status row.
    private static let footRows = 5
    private static let nbsp = "\u{a0}"

    public let sessionID: String
    public let title: String
    public var model: String
    /// The transcript as stored, in the order the view draws it. `setTranscript` replaces it when a run settles.
    public private(set) var items: [TranscriptItem]
    /// The stored entries in order. A narration counts as its text followed by its tool calls.
    public var entries: [TranscriptEntry] { items.flatMap(\.entries) }
    /// The phase of the latest turn's last activity row, which the task row reads: "done", "failed" or "interrupted". Nil when the
    /// turn has none.
    public private(set) var turnPhase: String?
    /// Why the session could not be loaded. The transcript is replaced by this message.
    public let loadError: String?
    /// The reply a live run has streamed so far, drawn after the stored entries. Nil when no run is live for this session.
    public private(set) var streamingText: String?
    /// What the running tool calls report, by call id.
    private var progress: [String: ToolProgress] = [:]
    /// Whether a run is writing this session now, in this process or another. The tab and the status row mark it while it does.
    public private(set) var isRunning = false
    public private(set) var awaitingAnswer = false
    private var pendingPermissions: [PermissionRequest] = []
    /// The run writing this session belongs to another process, so this one has no key that stops or detaches it.
    public private(set) var runsElsewhere = false
    /// Goal mode is on for this session (or for the next new one), shown on the status row.
    public private(set) var isGoal = false
    /// The transcript row the view starts at while it is scrolled back, as the Rust view keeps it. Nil follows the newest line.
    private var scrollY: Int?
    /// The disclosure selected with j/k or a click, as an index into the transcript's stops. Nil when none is selected.
    private var selectedWork: Int?
    /// The keyboard copy target. Keep the source text so a transcript update cannot silently retarget the copy.
    private var messageCopy: MessageCopy?
    /// The expansion each tool row was toggled to, by its row key. A row without its own choice follows `expandAll`.
    private var expandedRows: [String: Bool] = [:]
    /// The raw-inspection disclosure each rich tool row was toggled to, by its row key.
    private var rawRows: [String: Bool] = [:]
    /// Whether `e` opened every tool row. It is set by `e` when no row is selected.
    private var expandAll = false
    public private(set) var focus = SessionFocus.composer
    /// The prompt editor, whose text the caller sends as the next turn of this session.
    public private(set) var composer = Composer()
    /// The composer's text and caret.
    public var draft: TextBuffer { composer.buffer }
    /// The prompt the user asked to send. The caller takes it with `takeSubmitRequest`, which clears it.
    public private(set) var submitRequest: String?
    /// A one-line message in the status row, such as why a send did not start. Nil shows the location and the clock.
    public var notice: String?

    /// The message count the session list stores for this session. With entries missing from a session that has messages,
    /// the view says the conversation is unavailable.
    public let storedMessageCount: Int
    /// When the session was last updated. The narrow title row shows its age; nil shows the time of day instead.
    public let updatedAt: SessionTimestamp?
    /// The other sessions the sidebar lists under the current one, most recently updated first. The sidebar shows the first four.
    public let sidebar: [SidebarSession]
    /// The last transcript layout, kept so a redraw or a scroll does not lay every row out again.
    private let rowCache = RowCache()

    public init(sessionID: String, title: String, model: String, entries: [TranscriptEntry], loadError: String? = nil,
                streamingText: String? = nil, storedMessageCount: Int = 0, updatedAt: SessionTimestamp? = nil,
                sidebar: [SidebarSession] = []) {
        self.init(
            sessionID: sessionID, title: title, model: model, items: TranscriptItem.grouping(entries), loadError: loadError,
            streamingText: streamingText, storedMessageCount: storedMessageCount, updatedAt: updatedAt, sidebar: sidebar)
    }

    public init(sessionID: String, title: String, model: String, items: [TranscriptItem], turnPhase: String? = nil,
                loadError: String? = nil, streamingText: String? = nil, storedMessageCount: Int = 0,
                updatedAt: SessionTimestamp? = nil, sidebar: [SidebarSession] = []) {
        self.sidebar = sidebar
        self.sessionID = sessionID
        self.title = title
        self.model = model
        self.items = items
        self.turnPhase = turnPhase
        self.loadError = loadError
        self.streamingText = streamingText
        self.storedMessageCount = storedMessageCount
        self.updatedAt = updatedAt
    }

    /// Replaces the stored entries after a run settles. The scroll position stays where it is.
    public mutating func setTranscript(_ entries: [TranscriptEntry]) {
        items = TranscriptItem.grouping(entries)
    }

    /// Replaces the stored items after a run settles. The scroll position stays where it is.
    public mutating func setTranscript(items: [TranscriptItem], turnPhase: String? = nil) {
        self.items = items
        self.turnPhase = turnPhase
    }

    /// Shows the reply a live run has streamed so far, or nil once the run is no longer live. The scroll position stays.
    public mutating func setStreaming(_ text: String?) {
        streamingText = text
    }

    /// Shows what the running tool calls report: how long each has run, and the last lines it printed. By call id.
    public mutating func setProgress(_ progress: [String: ToolProgress]) {
        self.progress = progress
    }

    /// Marks the session as written by a run now, or as idle. The status row and the tab show the mark while it is running.
    public mutating func setGoal(_ goal: Bool) {
        isGoal = goal
    }

    public mutating func setRunning(_ running: Bool, elsewhere: Bool = false) {
        isRunning = running
        runsElsewhere = running && elsewhere
        if !running || elsewhere { pendingPermissions = [] }
    }

    /// Updates the local run's approval state and reports whether the screen needs a redraw.
    @discardableResult
    public mutating func setPendingPermissions(_ requests: [PermissionRequest]) -> Bool {
        guard requests != pendingPermissions else { return false }
        pendingPermissions = requests
        return true
    }

    /// Marks whether a question from `ask_user` waits for the owner's answer. While it does, the run is not spinning: the
    /// status row says so, and the question's row says so with the key that skips it.
    public mutating func setAwaitingAnswer(_ waiting: Bool) {
        awaitingAnswer = waiting
    }


    /// The prompt to send, once. Nil when no send is pending.
    public mutating func takeSubmitRequest() -> String? {
        defer { submitRequest = nil }
        return submitRequest
    }

    /// Empties the composer. The caller clears it once a send has started, so a refused send keeps its text.
    public mutating func clearDraft() {
        composer.clear()
    }

    /// Puts back the composer a conversation was left with: its text, caret, undo steps and paste chips. A screen read
    /// again from the store starts with an empty one.
    public mutating func restoreComposer(_ saved: Composer) {
        composer = saved
    }

    /// Gives the composer the workspace's earlier prompts, which Up and Ctrl+R browse.
    public mutating func setHistory(_ history: [String]) {
        composer.setHistory(history)
    }

    /// Adds a prompt that started a run to the composer's history.
    public mutating func remember(_ prompt: String) {
        composer.remember(prompt)
    }

    /// Reads one key. Sessions open in the composer and keep their focus through submission and reply updates. Esc leaves
    /// the composer after any editor popup closes. In the transcript, `q` quits and `i` or Tab returns to the draft.
    /// `width` and `height` are the terminal's size, which the transcript's layout depends on for the rows that Up and Down move
    /// through.
    @discardableResult
    public mutating func handle(_ key: ScreenKey, width: Int, height: Int) -> SessionAction {
        // In the transcript no text field is under the key, so a jamo reads as the letter on its key (`ㅏ` is `k`).
        // In the composer the key passes through, and typed Hangul stays Hangul.
        let key = focus == .transcript ? KeyboardLayout.command(key) : key
        if focus == .transcript {
            switch key {
            case .character("y"), .up, .down, .character("k"), .character("j"), .enter, .escape:
                if messageCopy != nil || key == .character("y") {
                    return handleMessageCopy(key, width: width, height: height)
                }
            default:
                messageCopy = nil
            }
        }
        // Scrolling the transcript never takes focus away from a draft.
        switch key {
        case .pageUp, .pageDown, .wheelUp, .wheelDown:
            let distance = switch key {
            case .pageUp: -Self.pageLines
            case .pageDown: Self.pageLines
            case .wheelUp: -Self.scrollLines
            default: Self.scrollLines
            }
            selectedWork = nil
            scroll(by: distance, width: width, height: height)
            return .stay
        case .latest:
            scrollY = nil
            selectedWork = nil
            return .stay
        default: break
        }
        switch focus {
        case .transcript:
            return handleTranscriptKey(key, width: width, height: height)
        case .composer:
            switch composer.handle(key, wrapWidth: Self.composerRoom(width: width, height: height)) {
            case .submit(let prompt): submitRequest = prompt
            case .ignored: if key == .escape { focus = .transcript }
            case .handled: break
            }
            return .stay
        }
    }

    /// The session screen for a `width` by `height` terminal, as the Rust session view lays it out: the tab row, the
    /// transcript under it, the composer at the foot with the model on the line under it, and the status row last.
    public func canvas(
        width: Int, height: Int, now: Date = Date(), location: String, diffTitles: [String] = [], hasFiles: Bool = false,
        transcriptSelection: ScreenSelection? = nil
    ) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        if width < WorkbenchChrome.narrowWidth {
            drawTitleRow(into: &canvas, width: width, now: now)
        } else {
            let tabs = WorkbenchChrome.tabs(
                sessionTitle: WorkbenchChrome.sessionTitle(tabTitle, running: isRunning), diffTitles: diffTitles,
                active: .session, hasFiles: hasFiles)
            WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)
        }

        let placement = transcriptLayout(width: width, height: height)
        let portrait = placement.portrait
        let top = placement.top
        let left = placement.left
        let transcriptWidth = placement.textWidth
        let capacity = placement.capacity
        // The main pane starts after the sidebar, if there is one.
        let side = Self.sidebarWidth(width: width, height: height)
        if side > 0 {
            drawSidebar(into: &canvas, side: side, height: height, now: now)
        }
        // The task row takes rows under the transcript: while scrolled back, or for a failed or interrupted turn, as the Rust view does.
        let scrolled = scrollY != nil && emptyState == nil
        let taskCount = taskRowCount(portrait: portrait)
        var view = Window(top: 0, viewport: capacity, maxTop: 0)
        var copyTarget: Range<Int>?
        var hasWork = false
        var selectingWork = false
        if let empty = emptyState {
            drawEmptyState(empty, into: &canvas, width: width, capacity: capacity)
            Self.drawContentGuides(into: &canvas, width: width, height: height, top: top, capacity: capacity, side: side)
        } else {
            let transcript = transcriptRows(width: transcriptWidth, bubbleWidth: placement.bubbleWidth, now: now)
            let rows = transcript.rows
            copyTarget = messageCopy?.rows(in: transcript)
            hasWork = !transcript.stops.isEmpty
            selectingWork = selectedWork.map { transcript.stops.indices.contains($0) } ?? false
            view = window(total: rows.count, capacity: capacity, taskRows: taskCount, revealing: copyTarget)
            for (index, row) in rows[view.top..<min(rows.count, view.top + view.viewport)].enumerated() {
                let screenRow = top + index
                let transcriptRow = view.top + index
                draw(row, into: &canvas, top: screenRow, left: left, width: placement.bubbleWidth, now: now)
                let selected = copyTarget?.contains(transcriptRow) == true ? 0..<placement.bubbleWidth
                    : transcriptSelection?.columns(row: transcriptRow, width: placement.bubbleWidth)
                if let selected {
                    var start = left + selected.lowerBound
                    var end = left + selected.upperBound
                    // Include both cells of a wide glyph, as ScreenSelection does when copying.
                    if start > left, canvas[screenRow, start].text.isEmpty { start -= 1 }
                    if end < left + placement.bubbleWidth, canvas[screenRow, end].text.isEmpty { end += 1 }
                    canvas.restyle(row: screenRow, columns: start..<end) {
                        $0.background = .selected
                        $0.isHighlighted = true
                    }
                }
            }
            drawTrail(into: &canvas, column: left + transcriptWidth, top: top, capacity: view.viewport,
                      total: rows.count, position: view.top, prompts: transcript.prompts)
        }
        // The task row sits one blank row under the transcript.
        if taskCount > 0 {
            Self.drawTask(taskBlock(), into: &canvas, row: top + view.viewport + 1, left: left, width: width)
        }
        if height >= 3 {
            let anchor = Self.composerAnchor(width: width, height: height)
            let composerBottom = height - 3 - (portrait ? 1 : 0)
            let input = ComposerRow.layout(origin: side, width: width - side, anchor: anchor)
            let composerTop = ComposerRow.drawComposer(
                into: &canvas, bottom: composerBottom, origin: side, width: width - side, anchor: anchor,
                composer: composer, placeholder: focus == .composer ? ComposerRow.placeholder : nil, focused: focus == .composer,
                stoppable: isRunning && !runsElsewhere)
            let hintEnd = drawHint(into: &canvas, row: composerBottom + 1, column: input.textColumn, arrow: width - 5,
                                   pickingMessage: copyTarget != nil, hasWork: hasWork, selectingWork: selectingWork, now: now)
            Self.drawModel(model, into: &canvas, row: composerBottom + 1, after: hintEnd, arrow: width - 5)
            if focus == .composer {
                if let label = composer.searchLabel {
                    canvas.fill(row: composerTop - 1, column: input.textColumn, width: input.room, style: .plain)
                    canvas.write(label, row: composerTop - 1, column: input.textColumn, style: .muted, maxWidth: input.room)
                } else {
                    composer.drawPopup(into: &canvas, above: composerTop, column: input.textColumn, width: input.room)
                }
            }
        }
        if height >= 1 {
            // Scrolled back, the status row counts the lines below the view; the location and the clock stay.
            let status = notice ?? (isRunning && copyTarget != nil ? "↑/↓ pick · Enter copy · Esc cancel" : nil)
            let linesBelow = status == nil && scrolled && view.maxTop > view.top ? view.maxTop - view.top : nil
            WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now, notice: status,
                                       goal: isGoal, linesBelow: linesBelow)
        }
        return canvas
    }

    /// Draws the line under the composer and returns the column after its text. While idle it names the area that takes
    /// keys. While a run writes the session it names the run, with the spinner in the column of the composer's `+`.
    /// A narrow row shortens the wording, giving selected tool actions priority over the model label.
    private func drawHint(into canvas: inout ScreenCanvas, row: Int, column: Int, arrow: Int,
                          pickingMessage: Bool, hasWork: Bool, selectingWork: Bool, now: Date) -> Int {
        let typing = focus == .composer
        let available = max(0, arrow + 1 - column)
        let toolKeys = "j/k move · Enter toggle · Esc clear"
        let compactToolKeys = "j/k · Enter · Esc"
        let transcriptWithTools = "Transcript · j/k tools · i/Tab type"
        guard isRunning else {
            let hint = if pickingMessage { "↑/↓ pick · Enter copy · Esc" }
                else if typing { "Composer · Esc transcript" }
                else if selectingWork { available >= ScreenText.columns(of: toolKeys) ? toolKeys : compactToolKeys }
                else if hasWork && available >= ScreenText.columns(of: transcriptWithTools) { transcriptWithTools }
                else { "Transcript · i/Tab to type" }
            canvas.write(hint, row: row, column: column, style: .muted, maxWidth: available)
            return column + ScreenText.columns(of: hint)
        }
        let awaitingApproval = !pendingPermissions.isEmpty
        let waiting = awaitingApproval || awaitingAnswer
        let state = if awaitingApproval { "Awaiting approval" }
            else if awaitingAnswer { "Waiting for your answer" }
            else { runsElsewhere ? "Running elsewhere" : "Running" }
        // Keep the active keys beside the run state. Outside tool selection, the way back to the draft outlasts detaching.
        let tails: [String] = if awaitingApproval {
            [" · Ctrl+C stop · Ctrl+D detach", " · ^C stop · ^D detach", " · ^C stop", ""]
        } else if awaitingAnswer {
            [" · Esc skips", ""]
        } else if !typing && selectingWork {
            runsElsewhere
                ? [" · " + toolKeys, " · " + compactToolKeys, ""]
                : [" · " + toolKeys + " · ^C stop", " · " + toolKeys, " · " + compactToolKeys + " · ^C stop",
                   " · " + compactToolKeys, ""]
        } else if runsElsewhere {
            typing ? [" · Esc transcript", ""] : [" · i/Tab to type", ""]
        } else if typing {
            [" · Ctrl+C stop · Ctrl+D detach · Esc transcript", " · Ctrl+C stop · Ctrl+D detach", " · ^C stop · ^D detach",
             " · ^C stop", ""]
        } else {
            [" · Ctrl+C stop · Ctrl+D detach · i/Tab to type", " · ^C stop · ^D detach · i/Tab to type",
             " · ^C stop · i/Tab to type", " · i/Tab to type", ""]
        }
        let modelRoom = model.isEmpty ? 0 : min(14, ScreenText.columns(of: model + " (auto)")) + 2
        let keepModel = typing || !selectingWork || waiting
        let tail = tails.first { ScreenText.columns(of: state + $0) <= available - (keepModel ? modelRoom : 0) } ?? ""
        // A run in another process is not ticked here, so its mark stands still.
        let mark = waiting ? "?" : runsElsewhere ? WorkbenchChrome.runningMark : String(Self.spinnerFrame(now))
        let style = ScreenLine.Style(awaitingApproval ? .warning : .accent, bold: true)
        canvas.write(mark, row: row, column: max(0, column - 3), style: style)
        canvas.write(state, row: row, column: column, style: style, maxWidth: available)
        let stateEnd = column + ScreenText.columns(of: state)
        canvas.write(tail, row: row, column: stateEnd, style: .muted, maxWidth: max(0, arrow + 1 - stateEnd))
        return stateEnd + ScreenText.columns(of: tail)
    }

    /// Whether the Rust responsive shape calls this terminal portrait: its corrected aspect (columns to twice the rows, times
    /// one hundred) is narrow, or a tall-enough terminal is narrow-ish. A tiny or short-wide terminal is not portrait.
    static func isPortrait(width: Int, height: Int) -> Bool {
        if width < 34 || height < 9 { return false }
        if height <= 14 && width >= 58 { return false }
        let aspect = width * 100 / max(1, height * 2)
        return aspect <= 95 || (width < 96 && height >= 28 && aspect <= 140) || (width < 72 && height >= 26)
    }

    /// Where the transcript sits in a terminal of this size. Text wraps at the same width in both shapes. A portrait user
    /// bubble runs to the right edge two columns further out, and the portrait rail starts one column further left.
    struct TranscriptLayout {
        let portrait: Bool
        let top: Int
        let left: Int
        let textWidth: Int
        let bubbleWidth: Int
        let capacity: Int
        /// The rows the composer takes above its one row, which come out of the transcript.
        var composerExtra = 0
    }

    /// The text room of the composer's rows, which its text wraps at.
    static func composerRoom(width: Int, height: Int) -> Int {
        let side = sidebarWidth(width: width, height: height)
        return max(1, ComposerRow.layout(origin: side, width: width - side,
                                         anchor: composerAnchor(width: width, height: height)).room)
    }

    /// The layout for this terminal with the composer at its current height. The composer may take at most half the
    /// transcript's rows.
    func transcriptLayout(width: Int, height: Int) -> TranscriptLayout {
        var layout = Self.transcriptLayout(width: width, height: height)
        let extra = min(composer.rows(room: Self.composerRoom(width: width, height: height)) - 1, layout.capacity / 2)
        guard extra > 0 else { return layout }
        layout = TranscriptLayout(portrait: layout.portrait, top: layout.top, left: layout.left, textWidth: layout.textWidth,
                                  bubbleWidth: layout.bubbleWidth, capacity: layout.capacity - extra, composerExtra: extra)
        return layout
    }

    static func transcriptLayout(width: Int, height: Int) -> TranscriptLayout {
        let portrait = isPortrait(width: width, height: height)
        let top = portrait ? portraitTranscriptTop : transcriptTop
        // The portrait composer carries one more chrome row above the status row, as the Rust portrait composer does. The model
        let foot = footRows + (portrait ? 1 : 0)
        // The Rust view centers a content column between the shape's margins, and the transcript sits one column in from it.
        let column = contentColumn(width: width, height: height)
        let transcriptWidth = max(0, column.width - 2)
        return TranscriptLayout(
            portrait: portrait,
            top: top,
            left: column.x + 1,
            textWidth: transcriptWidth,
            bubbleWidth: transcriptWidth,
            capacity: max(0, height - foot - top))
    }

    /// The width of the sidebar beside the session, or 0 when the shape has none. The Wide and UltraWide shapes draw one at
    /// 33 columns, narrowed to a quarter of the terminal and at least 24, and only while the main pane keeps 96 columns.
    static func sidebarWidth(width: Int, height: Int) -> Int {
        guard height >= 20, width >= 132, width * 100 / max(1, height * 2) >= 150 else { return 0 }
        guard width - 33 >= 82 else { return 0 }
        let side = min(33, width / 4) > 24 ? min(33, width / 4) : 24
        return width - side >= 96 ? side : 0
    }

    /// The column the session composer's text anchors at: one column in from the content column, as the Rust render passes it.
    static func composerAnchor(width: Int, height: Int) -> Int {
        contentColumn(width: width, height: height).x + 1
    }

    /// The content column of the Rust responsive shape as `(x, width)`: its horizontal margin on each side, centered within
    /// the shape's widest content width.
    static func contentColumn(width: Int, height: Int) -> (x: Int, width: Int) {
        contentColumn(width: width, height: height, side: sidebarWidth(width: width, height: height))
    }

    /// The content column beside a sidebar of `side` columns, which is 0 where no sidebar is drawn.
    static func contentColumn(width: Int, height: Int, side: Int) -> (x: Int, width: Int) {
        let rules = columnRules(width: width, height: height)
        let body = width - side
        let margin = min(rules.margin, body / 2)
        let available = body - 2 * margin
        let contentWidth = min(available, rules.maxWidth)
        return (side + margin + (available - contentWidth) / 2, contentWidth)
    }

    /// The horizontal margin and the widest content column of the Rust shape, as `(margin, maxWidth)`, in the order the Rust
    /// shape is chosen: tiny, short-wide, portrait, compact, ultra-wide, wide, then standard.
    private static func columnRules(width: Int, height: Int) -> (margin: Int, maxWidth: Int) {
        if width < 34 || height < 9 { return (0, width) }
        if height <= 14 && width >= 58 { return (width >= 64 ? 1 : 0, min(width, 132)) }
        if isPortrait(width: width, height: height) { return (0, width) }
        if width < 92 || height < 18 { return (width >= 48 ? 1 : 0, width) }
        let aspect = width * 100 / max(1, height * 2)
        if width >= 176 && aspect >= 230 { return (6, 160) }
        if width >= 132 && aspect >= 150 { return (4, 136) }
        return (1, 106)
    }

    /// The task row the Rust task module draws under the transcript: a marker and headline, then the turn's counts. A failed or
    /// interrupted turn draws its detail on a line beneath. While the view is scrolled back, the detail is the history line.
    private struct TaskBlock {
        let marker: String
        let headline: String
        /// The counts, and any detail drawn inline, after the headline.
        let tail: String
        /// The detail line beneath the headline, which shows when the view follows the newest line.
        let detailLine: String?
    }

    /// The rows the task block takes under the transcript: two for a failed or interrupted turn, none otherwise. It does not
    /// depend on scrolling, so scrolling back never moves a row. The portrait shape draws no task row, and an empty session
    /// draws none either.
    private func taskRowCount(portrait: Bool) -> Int {
        guard !portrait, emptyState == nil else { return 0 }
        return turnPhase == "failed" || turnPhase == "interrupted" ? 2 : 0
    }

    /// The task block for the turn's phase, as the Rust task module words it. The scroll position is not here: the status row
    /// carries it.
    private func taskBlock() -> TaskBlock {
        let counts = turnCounts
        let (marker, headline, detail): (String, String, String) = switch turnPhase ?? "" {
        case "failed":
            (
                "×", "Failed",
                counts.failed > 0
                    ? "\(counts.failed) tool step\(counts.failed == 1 ? "" : "s") failed in the current turn"
                    : "Current turn failed"
            )
        case "interrupted": ("—", "Interrupted", "Current turn interrupted")
        case "done": ("✓", "Complete", "")
        default: ("○", "Ready", "")
        }
        let detailLine = turnPhase == "failed" || turnPhase == "interrupted" ? detail : nil
        return TaskBlock(marker: marker, headline: headline, tail: Self.metricsText(counts), detailLine: detailLine)
    }

    private static func drawTask(_ block: TaskBlock, into canvas: inout ScreenCanvas, row: Int, left: Int, width: Int) {
        let headline = " \(block.marker) \(block.headline)"
        let headlineWidth = ScreenText.columns(of: headline)
        canvas.write(headline, row: row, column: left, style: .bold, maxWidth: max(0, width - left))
        if !block.tail.isEmpty {
            canvas.write("  · " + block.tail, row: row, column: left + headlineWidth, style: .muted,
                         maxWidth: max(0, width - left - headlineWidth))
        }
        if let detail = block.detailLine {
            canvas.write("  ╰ " + detail, row: row + 1, column: left, style: .muted, maxWidth: max(0, width - left))
        }
    }

    /// The latest turn's tool outcomes. The turn starts at the latest user entry, or at the first entry when there is none.
    private var turnCounts: (running: Int, done: Int, failed: Int, cancelled: Int, unapproved: Int) {
        let start = entries.lastIndex { $0.kind == .user } ?? 0
        var counts = (running: 0, done: 0, failed: 0, cancelled: 0, unapproved: 0)
        for entry in entries.dropFirst(start) where entry.kind == .tool {
            switch entry.status {
            case "Completed", "No matches", "Differs", "False": counts.done += 1
            case "Cancelled": counts.cancelled += 1
            case TranscriptEntry.unapprovedCommandStatus: counts.unapproved += 1
            case "Interrupted", "Timed out": counts.failed += 1
            case let status? where status.hasPrefix("Failed"): counts.failed += 1
            case "Preparing", "Awaiting approval", "running": counts.running += 1
            default: break
            }
        }
        return counts
    }

    /// One line of model narration as readable text: block markers are replaced and inline Markdown is stripped, so a
    /// heading or bold phrase does not show its source syntax in a work row.
    static func narrationLineText(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if text.hasPrefix(">") {
            let rest = text.drop(while: { $0 == ">" }).trimmingCharacters(in: .whitespaces)
            text = rest.isEmpty ? "▎" : "▎ " + rest
        } else {
            let hashes = text.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), text.dropFirst(hashes).first == " " {
                text = String(text.dropFirst(hashes)).trimmingCharacters(in: .whitespaces)
            } else if text.hasPrefix("- ") || text.hasPrefix("* ") || text.hasPrefix("+ ") {
                let rest = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
                text = rest.isEmpty ? "•" : "• " + rest
            }
        }
        return Markdown.inline(text).map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The status a narration header shows, as the Rust group labels it: approval first when a call awaits it, then each
    /// attention-worthy status of its calls once, joined with a dot. Nil when no call needs attention.
    static func narrationStatus(_ tools: [TranscriptEntry]) -> String? {
        var labels: [String] = []
        if tools.contains(where: { $0.status == "Awaiting approval" }) { labels.append("Awaiting approval") }
        for tool in tools {
            guard var status = tool.status, isAttention(status) else { continue }
            // The header names the kind of trouble once; each row keeps its own exit code.
            if status.hasPrefix("Failed") { status = "Failed" }
            guard !labels.contains(status) else { continue }
            labels.append(status)
        }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }

    /// The Rust `attention_label` test: a status that names a permission, an approval, a failure, an error, a denial, a timeout,
    /// a cancellation or an interruption.
    private static func isAttention(_ status: String) -> Bool {
        let label = status.lowercased()
        return ["permission", "approv", "fail", "error", "denied", "timed", "cancel", "interrupt"].contains { label.contains($0) }
    }

    /// The counts the task row shows after its headline.
    private static func metricsText(_ counts: (running: Int, done: Int, failed: Int, cancelled: Int, unapproved: Int)) -> String {
        var parts: [String] = []
        if counts.running > 0 { parts.append("\(counts.running) RUN") }
        if counts.done > 0 { parts.append("\(counts.done) OK") }
        if counts.failed > 0 { parts.append("\(counts.failed) ERR") }
        if counts.unapproved > 0 { parts.append("\(counts.unapproved) not approved") }
        if counts.cancelled > 0 { parts.append("\(counts.cancelled) cancelled") }
        return parts.joined(separator: " · ")
    }

    /// Where the terminal caret goes on the session canvas: on the composer's input row, at the draft's caret. Nil unless the
    /// composer has focus.
    public func caret(width: Int, height: Int) -> Caret? {
        guard focus == .composer, height >= 3 else { return nil }
        let side = Self.sidebarWidth(width: width, height: height)
        let row = height - 3 - (Self.isPortrait(width: width, height: height) ? 1 : 0)
        return ComposerRow.composerCaret(bottom: row, origin: side, width: width - side,
                                         anchor: Self.composerAnchor(width: width, height: height), composer: composer)
    }

    /// The session's name on its tab, or "New conversation" for a session without one.
    private var tabTitle: String {
        title.isEmpty ? "New conversation" : title
    }

    /// The row a session shows under 70 columns in place of the tab row, as the Rust title row does: the bold title on the
    /// left, and on the right the age of the session without its " ago", or the time of day when its age is unknown.
    /// The sidebar beside the session, as the Rust shell draws it: a `+` row for a new session, then the current session, which
    /// is selected, and up to four others, each with its age on the right. The list starts under the header's two rows.
    private func drawSidebar(into canvas: inout ScreenCanvas, side: Int, height: Int, now: Date) {
        let innerWidth = side - 2
        canvas.write(" + New session", row: 2, column: 1, style: .bold, maxWidth: innerWidth)

        let currentDetail = updatedAt.map { RelativeAge.label(for: $0, now: now).replacingOccurrences(of: " ago", with: "") } ?? ""
        var rows: [(prefix: String, label: String, detail: String, current: Bool)] = [
            (" ○ ", tabTitle, currentDetail, true),
        ]
        for other in sidebar.prefix(4) {
            let age = RelativeAge.label(for: other.updatedAt, now: now).replacingOccurrences(of: " ago", with: "")
            rows.append((other.running ? " \(WorkbenchChrome.runningMark) " : " · ", other.title.isEmpty ? "New conversation" : other.title, age, false))
        }
        let visible = max(0, height - 6)
        for (index, row) in rows.prefix(visible).enumerated() {
            let line = 4 + index
            if row.current {
                canvas.fill(row: line, column: 1, width: innerWidth, style: .selected)
            }
            let style: ScreenLine.Style = row.current ? .selected : .plain
            let prefix = ScreenText.fit(row.prefix, innerWidth)
            let width = max(0, innerWidth - ScreenText.columns(of: prefix))
            // The label keeps at least half the row, and the detail stays flush right, as the Rust sidebar aligns them.
            let detail = ScreenText.fit(row.detail, max(0, width - 1) / 2)
            let detailWidth = ScreenText.columns(of: detail)
            let label = ScreenText.fit(row.label, max(0, width - detailWidth - (detailWidth > 0 ? 1 : 0)))
            let gap = max(0, width - ScreenText.columns(of: label) - detailWidth)
            canvas.write(prefix, row: line, column: 1, style: row.current ? .selected : .muted, maxWidth: innerWidth)
            let labelColumn = 1 + ScreenText.columns(of: prefix)
            canvas.write(label, row: line, column: labelColumn, style: style, maxWidth: width)
            canvas.write(detail, row: line, column: labelColumn + ScreenText.columns(of: label) + gap,
                         style: row.current ? .selected : .muted, maxWidth: detailWidth)
        }
    }

    private func drawTitleRow(into canvas: inout ScreenCanvas, width: Int, now: Date) {
        let clock: String
        if let updatedAt {
            clock = RelativeAge.label(for: updatedAt, now: now).replacingOccurrences(of: " ago", with: "")
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm"
            clock = formatter.string(from: now)
        }
        let clockWidth = ScreenText.columns(of: clock)
        canvas.fill(row: 0, column: 0, width: width, style: .plain)
        canvas.write(" " + ScreenText.fit(tabTitle, max(0, width - clockWidth - 3)), row: 0, column: 0,
                     style: .bold, maxWidth: width)
        canvas.write(clock, row: 0, column: max(0, width - clockWidth - 1), style: .muted)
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

    /// The Rust content guides of an empty conversation: a frame of marks round the content column, on the Wide and UltraWide
    /// shapes only, and only where the gutters on both sides are at least two columns. The corners are accent, the sides carry
    /// dim rules and accent ticks, and a centre mark sits on the top and bottom edges.
    static func drawContentGuides(into canvas: inout ScreenCanvas, width: Int, height: Int, top: Int, capacity: Int, side: Int) {
        guard height >= 18, width >= 132, width * 100 / max(1, height * 2) >= 150 else { return }
        let column = Self.contentColumn(width: width, height: height, side: side)
        let left = column.x - 2
        let right = column.x + column.width + 1
        guard left > 0, right < width, left - side >= 2, width - right - 1 >= 2 else { return }
        let bottom = top + capacity - 1
        guard capacity > 0, bottom > top else { return }
        let center = column.x + column.width / 2
        let showCenter = center > left + 2 && center < right - 2

        func paint(_ symbol: String, row: Int, column: Int, _ style: ScreenLine.Style) {
            canvas.write(symbol, row: row, column: column, style: style)
        }
        paint("╭", row: top, column: left, ScreenLine.Style(.accent))
        paint("─", row: top, column: left + 1, ScreenLine.Style(.borderDim))
        paint("─", row: top, column: right - 1, ScreenLine.Style(.borderDim))
        paint("╮", row: top, column: right, ScreenLine.Style(.accentHot))
        if showCenter { paint("·", row: top, column: center, ScreenLine.Style(.muted)) }

        let span = bottom - top
        if span >= 10 {
            let middle = top + span / 2
            paint("╴", row: middle, column: left, ScreenLine.Style(.borderDim))
            paint("╶", row: middle, column: right, ScreenLine.Style(.borderDim))
            paint("·", row: top + span / 3, column: left, ScreenLine.Style(.accent))
            paint("·", row: top + span * 2 / 3, column: right, ScreenLine.Style(.accentHot))
        }

        paint("╰", row: bottom, column: left, ScreenLine.Style(.accent))
        paint("─", row: bottom, column: left + 1, ScreenLine.Style(.borderDim))
        paint("─", row: bottom, column: right - 1, ScreenLine.Style(.borderDim))
        paint("╯", row: bottom, column: right, ScreenLine.Style(.accent))
        if showCenter { paint("◇", row: bottom, column: center, ScreenLine.Style(.border)) }
    }

    private mutating func handleTranscriptKey(_ key: ScreenKey, width: Int, height: Int) -> SessionAction {
        switch key {
        case .escape: selectedWork = nil
        case .left, .backspace: return .stay
        case .character("q"), .character("Q"): return .quit
        case .character("i"), .tab: focus = .composer
        case .character("/"):
            focus = .composer
            if composer.isEmpty { composer.setText("/") }
        case .paste, .historySearch:
            focus = .composer
            _ = composer.handle(key, wrapWidth: Self.composerRoom(width: width, height: height))
        case .up, .down:
            selectedWork = nil
            scroll(by: key == .up ? -Self.scrollLines : Self.scrollLines, width: width, height: height)
        case .character("k"): moveWork(-1, width: width, height: height)
        case .character("j"): moveWork(1, width: width, height: height)
        case .enter, .character(" "), .character("e"):
            // With a tool row selected, these keys open or close its details. Without one, `e` opens or closes every row.
            if let selected = selectedWork {
                toggleWork(selected, width: width, height: height)
            } else if key == .character("e") {
                expandAll.toggle()
            }
        case .home: scrollY = 0
        case .end:
            scrollY = nil
            selectedWork = nil
        default: break
        }
        return .stay
    }

    /// Starts with a visible message and walks between whole messages, skipping tool rows and gaps.
    private mutating func handleMessageCopy(_ key: ScreenKey, width: Int, height: Int) -> SessionAction {
        if key == .escape || (key == .character("y") && messageCopy != nil) {
            messageCopy = nil
            return .stay
        }
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        let taskRows = taskRowCount(portrait: placement.portrait)
        let target = messageCopy?.rows(in: transcript)
        let view = window(total: transcript.rows.count, capacity: placement.capacity, taskRows: taskRows, revealing: target)
        guard view.viewport > 0 else {
            messageCopy = nil
            return .stay
        }
        if let current = messageCopy {
            guard target != nil else {
                messageCopy = nil
                return .stay
            }
            if key == .enter {
                messageCopy = nil
                return .copyMessage(current.text)
            }
            let direction = key == .up || key == .character("k") ? -1 : 1
            let index = current.index + direction
            if transcript.messages.indices.contains(index) {
                let next = transcript.messages[index]
                messageCopy = MessageCopy(index: index, text: next.text)
                let revealed = window(total: transcript.rows.count, capacity: placement.capacity, taskRows: taskRows,
                                      revealing: next.rows)
                if revealed.top != view.top { scrollY = revealed.top }
            }
        } else {
            let visible = view.top..<view.top + view.viewport
            let visibleIndex = scrollY == nil
                ? transcript.messages.lastIndex { $0.rows.overlaps(visible) }
                : transcript.messages.firstIndex { $0.rows.overlaps(visible) }
            let index = visibleIndex ?? transcript.messages.lastIndex { $0.rows.lowerBound < view.top }
                ?? transcript.messages.indices.first
            if let index {
                selectedWork = nil
                messageCopy = MessageCopy(index: index, text: transcript.messages[index].text)
            }
        }
        return .stay
    }

    /// j and k move the selection through tool rows, revealing the selected row when needed. With no tool rows, they scroll
    /// by `scrollLines`.
    private mutating func moveWork(_ direction: Int, width: Int, height: Int) {
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        guard !transcript.stops.isEmpty else {
            scroll(by: direction * Self.scrollLines, width: width, height: height)
            return
        }
        let capacity = placement.capacity
        let total = transcript.rows.count
        let view = window(total: total, capacity: capacity, taskRows: taskRowCount(portrait: placement.portrait))
        let index: Int
        if let current = selectedWork {
            index = min(max(current + direction, 0), transcript.stops.count - 1)
        } else if direction > 0 {
            index = transcript.stops.firstIndex { $0.row >= view.top } ?? transcript.stops.count - 1
        } else {
            index = transcript.stops.lastIndex { $0.row < view.top + capacity } ?? 0
        }
        selectedWork = index
        let row = transcript.stops[index].row
        // Scrolled back, the view keeps a row for the task row, so its viewport is one row shorter.
        let reserved = placement.portrait ? 0 : 1
        let lastTop = max(0, total - (capacity - reserved))
        var newTop = view.top
        if row < view.top {
            newTop = row
        } else if row >= view.top + capacity {
            newTop = min(row - (capacity - reserved), lastTop)
        }
        scrollY = newTop
    }

    /// A click at `row`, `column` of the screen: on a tool row, reasoning block or raw disclosure it selects that row and flips
    /// it open or shut. Returns whether the click landed on one.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard emptyState == nil else { return false }
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        let view = window(total: transcript.rows.count, capacity: placement.capacity,
                          taskRows: taskRowCount(portrait: placement.portrait), revealing: messageCopy?.rows(in: transcript))
        guard row >= placement.top, row < placement.top + view.viewport,
              column >= placement.left - 2, column < placement.left + placement.textWidth else { return false }
        let line = view.top + row - placement.top
        guard let index = transcript.stops.firstIndex(where: { $0.row == line }) else { return false }
        if messageCopy != nil { scrollY = view.top }
        messageCopy = nil
        selectedWork = index
        toggleWork(index, width: width, height: height)
        return true
    }

    /// What the pointer is over: something a click does, and the cells that light up to say so.
    public struct PointerTarget: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case newSession
            case openSession(String)
            case send
            case stop
            case model
            case latest
            /// A tool row, reasoning block or raw disclosure. `click(row:column:width:height:)` opens it.
            case disclosure
            /// The trail beside the transcript. `prompt` is the one marked under the pointer.
            case trail(prompt: String?)
        }

        public let action: Action
        public let row: Int
        public let columns: Range<Int>
    }

    public func pointerTarget(row: Int, column: Int, width: Int, height: Int) -> PointerTarget? {
        func target(_ action: PointerTarget.Action, _ columns: Range<Int>) -> PointerTarget? {
            columns.contains(column) ? PointerTarget(action: action, row: row, columns: columns) : nil
        }
        let side = Self.sidebarWidth(width: width, height: height)
        if side > 0, column < side, row < height - 1 {
            if row == 2 { return target(.newSession, 1..<side - 1) }
            // Row 4 is the shown session; the others follow it.
            let index = row - 5
            guard row < height - 2, index >= 0, index < min(4, sidebar.count), !sidebar[index].id.isEmpty else { return nil }
            return target(.openSession(sidebar[index].id), 1..<side - 1)
        }
        let placement = transcriptLayout(width: width, height: height)
        let portrait = placement.portrait
        if height >= 3 {
            let composerBottom = height - 3 - (portrait ? 1 : 0)
            if row == composerBottom, column >= width - 6, column < width - 3 {
                return target(isRunning && !runsElsewhere && composer.isEmpty ? .stop : .send, width - 6..<width - 3)
            }
            if row == composerBottom + 1, !model.isEmpty {
                let columns = max(0, min(ScreenText.columns(of: model) + 7, (width - side) / 2))
                if let hit = target(.model, width - 4 - columns..<width - 4) { return hit }
            }
        }
        guard emptyState == nil else { return nil }
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        let view = window(total: transcript.rows.count, capacity: placement.capacity,
                          taskRows: taskRowCount(portrait: portrait), revealing: messageCopy?.rows(in: transcript))
        if row == height - 1 {
            return scrollY != nil && view.maxTop > view.top ? target(.latest, 0..<width) : nil
        }
        guard row >= placement.top, row < placement.top + view.viewport else { return nil }
        let slot = row - placement.top
        let rail = placement.left + placement.textWidth
        if transcript.rows.count > view.viewport, column >= rail, column <= rail + 1 {
            let prompt = transcript.prompts.last {
                Self.trailSlot($0.row, capacity: view.viewport, total: transcript.rows.count) == slot
            }
            return PointerTarget(action: .trail(prompt: prompt?.text), row: row, columns: rail..<rail + 1)
        }
        guard transcript.stops.contains(where: { $0.row == view.top + slot }) else { return nil }
        return target(.disclosure, max(0, placement.left - 2)..<placement.left + placement.textWidth)
    }

    /// Scrolls to the place `row` of the screen stands for on the trail: a prompt's mark goes to that prompt, the last row
    /// to the newest rows, and anywhere else centres the view there.
    public mutating func scrub(toRow row: Int, width: Int, height: Int) {
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        let total = transcript.rows.count
        let view = window(total: total, capacity: placement.capacity, taskRows: taskRowCount(portrait: placement.portrait))
        guard view.viewport > 0, total > view.viewport else { return }
        let slot = min(max(0, row - placement.top), view.viewport - 1)
        let marked = transcript.prompts.last { Self.trailSlot($0.row, capacity: view.viewport, total: total) == slot }
        let next = marked?.row ?? (slot == view.viewport - 1 ? view.maxTop : slot * total / view.viewport - view.viewport / 2)
        selectedWork = nil
        messageCopy = nil
        scrollY = next >= view.maxTop ? nil : max(0, next)
    }

    /// Returns to the newest rows and follows them.
    public mutating func followLatest() {
        scrollY = nil
        selectedWork = nil
    }

    /// Puts the keys back in the composer, as a click on it does.
    public mutating func focusComposer() {
        focus = .composer
    }

    /// The source text of the message drawn at screen `row`: a user prompt as typed, or a reply's original Markdown.
    public func message(atRow row: Int, width: Int, height: Int) -> String? {
        guard emptyState == nil else { return nil }
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        let view = window(total: transcript.rows.count, capacity: placement.capacity,
                          taskRows: taskRowCount(portrait: placement.portrait), revealing: messageCopy?.rows(in: transcript))
        guard row >= placement.top, row < placement.top + view.viewport else { return nil }
        let line = view.top + row - placement.top
        return transcript.messages.first { $0.rows.contains(line) }?.text
    }

    /// The on-screen transcript area and the offset of its first row in the laid-out conversation.
    public struct TranscriptViewport: Equatable, Sendable {
        public let rows: Range<Int>
        public let columns: Range<Int>
        fileprivate var first: Int
        fileprivate let maxTop: Int
        fileprivate let transcript: [Row]

        /// A run update can reflow rows even before the pointer moves. Keep the starting layout for comparison.
        public func hasSameTranscript(as previous: TranscriptViewport) -> Bool {
            transcript == previous.transcript
        }

        public func contains(_ point: ScreenSelection.Point) -> Bool {
            rows.contains(point.row) && columns.contains(point.column)
        }

        /// Maps to a transcript row and a column relative to the text area, clamping a drag at its edges.
        public func transcriptPoint(at point: ScreenSelection.Point) -> ScreenSelection.Point {
            ScreenSelection.Point(
                row: first + min(max(point.row, rows.lowerBound), rows.upperBound - 1) - rows.lowerBound,
                column: min(max(point.column, columns.lowerBound), columns.upperBound - 1) - columns.lowerBound)
        }
    }

    public func transcriptViewport(width: Int, height: Int, now: Date = Date()) -> TranscriptViewport? {
        guard emptyState == nil else { return nil }
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth, now: now)
        let view = window(total: transcript.rows.count, capacity: placement.capacity,
                          taskRows: taskRowCount(portrait: placement.portrait), revealing: messageCopy?.rows(in: transcript))
        let visible = min(view.viewport, transcript.rows.count - view.top)
        guard visible > 0, placement.textWidth > 0 else { return nil }
        return TranscriptViewport(rows: placement.top..<placement.top + visible,
                                  columns: placement.left..<placement.left + placement.textWidth, first: view.top,
                                  maxTop: view.maxTop,
                                  transcript: transcript.rows)
    }

    /// Reads selected rows using their normal cell rendering, including offscreen rows and soft-wrap joins.
    public func transcriptText(selected: ScreenSelection, viewport: TranscriptViewport, now: Date = Date()) -> String {
        guard !selected.isEmpty else { return "" }
        let first = min(selected.anchor.row, selected.head.row)
        let last = max(selected.anchor.row, selected.head.row)
        guard viewport.transcript.indices.contains(first), viewport.transcript.indices.contains(last) else { return "" }
        let width = viewport.columns.count
        var canvas = ScreenCanvas(width: width, height: last - first + 1)
        for row in first...last {
            draw(viewport.transcript[row], into: &canvas, top: row - first, left: 0, width: width, now: now)
        }
        var local = selected
        local.anchor.row -= first
        local.head.row -= first
        return local.text(in: canvas)
    }

    /// Scrolls under a mouse selection, starting at the visible window even if the keyboard picker had revealed a row.
    public mutating func scrollTranscriptSelection(by lines: Int, from viewport: TranscriptViewport) -> TranscriptViewport {
        var moved = viewport
        moved.first = min(max(viewport.first + lines, 0), viewport.maxTop)
        scrollY = moved.first < viewport.maxTop ? moved.first : nil
        messageCopy = nil
        return moved
    }

    /// Flips the selected stop: a tool row's details, or a rich tool row's raw disclosure, as the Rust view flips them.
    private mutating func toggleWork(_ index: Int, width: Int, height: Int) {
        let placement = transcriptLayout(width: width, height: height)
        let transcript = transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth)
        guard transcript.stops.indices.contains(index), let id = transcript.stops[index].id else { return }
        if transcript.stops[index].raw {
            rawRows[id] = !isRawExpanded(id)
        } else {
            expandedRows[id] = !transcript.stops[index].expanded
        }
    }

    /// Whether a tool row shows its details: its own choice when it has one, and otherwise the setting of `e`.
    /// Narration groups resolve their own default in the transcript layout.
    private func isExpanded(_ id: String?) -> Bool {
        id.flatMap { expandedRows[$0] } ?? expandAll
    }

    /// Whether a rich tool row shows its raw input and output. Only its own choice opens it; `e` does not.
    private func isRawExpanded(_ id: String?) -> Bool {
        id.flatMap { rawRows[$0] } ?? false
    }

    /// The view's window over `total` rows in a `capacity`-row area, less the `taskRows` the task block takes. Scrolled back, the
    /// view starts at `scrollY`, clamped to the last full window. Otherwise it shows the newest rows.
    private func window(total: Int, capacity: Int, taskRows: Int, revealing target: Range<Int>? = nil) -> Window {
        let viewport = max(0, capacity - taskRows)
        let maxTop = max(0, total - viewport)
        var top = min(scrollY ?? maxTop, maxTop)
        if let target, viewport > 0, !target.overlaps(top..<top + viewport) {
            // Reveal the start of a message even if it is taller than the window.
            top = target.lowerBound < top ? target.lowerBound : target.lowerBound - viewport + 1
        }
        return Window(top: min(top, maxTop), viewport: viewport, maxTop: maxTop)
    }

    /// Moves the view `lines` rows: negative up, positive down. Reaching the newest window returns the view to following it.
    private mutating func scroll(by lines: Int, width: Int, height: Int) {
        let placement = transcriptLayout(width: width, height: height)
        let view = window(
            total: transcriptRows(width: placement.textWidth, bubbleWidth: placement.bubbleWidth).rows.count,
            capacity: placement.capacity, taskRows: taskRowCount(portrait: placement.portrait))
        let next = view.top + lines
        if lines < 0 {
            if view.maxTop > 0 { scrollY = max(0, next) }
        } else {
            scrollY = next >= view.maxTop ? nil : next
        }
    }

    /// The trail: the transcript's scrollbar, in the column past the text, as a map of the conversation. A `│` track with a
    /// `┃` thumb for the view, and a `●` where each prompt was thrown. It is drawn only when the transcript runs past the view.
    private func drawTrail(into canvas: inout ScreenCanvas, column: Int, top: Int, capacity: Int, total: Int, position: Int,
                           prompts: [(row: Int, text: String)]) {
        let maxScroll = max(0, total - capacity)
        guard maxScroll > 0, capacity > 0, column >= 0 else { return }
        let thumb = Self.thumb(track: capacity, contentLength: maxScroll + 1, position: position, viewport: capacity)
        let marks = Set(prompts.map { Self.trailSlot($0.row, capacity: capacity, total: total) })
        for index in 0..<capacity {
            let inThumb = index >= thumb.start && index < thumb.start + thumb.length
            let glyph = marks.contains(index) ? "●" : inThumb ? "┃" : "│"
            let role: ScreenLine.Style.Foreground = inThumb ? .accent : marks.contains(index) ? .muted : .borderDim
            canvas.write(glyph, row: top + index, column: column, style: ScreenLine.Style(role), maxWidth: 1)
        }
    }

    private static func trailSlot(_ row: Int, capacity: Int, total: Int) -> Int {
        min(capacity - 1, row * capacity / max(1, total))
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
    private func transcriptRows(width: Int, bubbleWidth: Int? = nil, now: Date = Date()) -> TranscriptLayoutRows {
        let key = RowCache.Key(
            width: width, bubbleWidth: bubbleWidth, items: items, loadError: loadError,
            selectedWork: selectedWork, expandedRows: expandedRows, rawRows: rawRows, expandAll: expandAll,
            awaitingAnswer: awaitingAnswer, pendingPermissions: pendingPermissions)
        var stored: TranscriptLayoutRows
        if key == rowCache.key, let value = rowCache.value {
            stored = value
        } else {
            stored = buildTranscriptRows(width: width, bubbleWidth: bubbleWidth)
            rowCache.key = key
            rowCache.value = stored
        }
        guard loadError == nil else { return stored }
        stored = showingProgress(stored, now: now)
        let gap: [Row] = stored.rows.isEmpty ? [] : [.text("")]
        if let streamingText, !streamingText.isEmpty {
            // Only the last paragraph of the live reply is laid out again as it grows.
            let live = streamingRows(streamingText, width: width)
            if !live.isEmpty {
                let start = stored.rows.count + gap.count
                return TranscriptLayoutRows(rows: stored.rows + gap + live, stops: stored.stops,
                                            messages: stored.messages + [(start..<start + live.count, streamingText)],
                                            promptMessages: stored.promptMessages)
            }
        }
        // Give the first response row to the waiting indicator until text or visible work takes its place.
        if isRunning, case .entry(let last)? = items.last, last.kind == .user {
            let waiting = Row.animated([ScreenLine("\(Self.spinnerFrames[0]) Waiting for a response…", .muted)])
            return TranscriptLayoutRows(rows: stored.rows + gap + [waiting], stops: stored.stops, messages: stored.messages,
                                        promptMessages: stored.promptMessages)
        }
        return stored
    }

    /// The rows of the live reply. The text up to its last paragraph break outside a code fence is laid out once and kept;
    /// the paragraph after it, the one still growing, is laid out on each call.
    private func streamingRows(_ text: String, width: Int) -> [Row] {
        let split = Self.stableSplit(text)
        let prefix = String(text[..<split])
        let tail = String(text[split...])
        let head: [Row]
        if let cached = rowCache.stream, cached.prefix == prefix, cached.width == width {
            head = cached.rows
        } else {
            var rows = prefix.isEmpty ? [] : Self.entryRows(TranscriptEntry(.assistant, prefix), width: width)
            while let last = rows.last, Self.isBlank(last) { rows.removeLast() }
            head = rows
            rowCache.stream = (prefix, width, head)
        }
        let rest = tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? [] : Self.entryRows(TranscriptEntry(.assistant, tail), width: width)
        return head + (head.isEmpty || rest.isEmpty ? [] : [.text("")]) + rest
    }

    /// Whether a row draws nothing but spaces.
    private static func isBlank(_ row: Row) -> Bool {
        switch row {
        case .text(let text, _): return text.allSatisfy(\.isWhitespace)
        case .styled(let spans), .animated(let spans): return spans.allSatisfy { $0.text.allSatisfy(\.isWhitespace) }
        default: return false
        }
    }

    /// Where a streamed reply's settled text ends: just after its last blank line that is outside a code fence. The text
    /// after it may still change shape as more arrives.
    static func stableSplit(_ text: String) -> String.Index {
        var split = text.startIndex
        var inFence = false
        var lineStart = text.startIndex
        var previousBlank = false
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            guard lineEnd < text.endIndex else { break }  // The last line has not ended yet.
            let line = text[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence.toggle() }
            let blank = line.isEmpty
            let next = text.index(after: lineEnd)
            // A break between two paragraphs, not inside a fence, and not before an indented or list continuation.
            if blank && !previousBlank && !inFence && next < text.endIndex {
                let following = text[next...].prefix(while: { $0 != "\n" })
                if !following.isEmpty, !(following.first?.isWhitespace ?? false),
                   !following.hasPrefix("- "), !following.hasPrefix("* "), !(following.first?.isNumber ?? false) {
                    split = next
                }
            }
            previousBlank = blank
            lineStart = next
        }
        return split
    }

    /// The rows of the transcript for one set of inputs. A redraw or a scroll repeats them, so they are kept until an input changes.
    /// A cache is derived from the other fields, so two screens with the same state are equal whatever they cached. The screen
    /// is only drawn on the thread that owns it, which is what lets the reference cross the Sendable check.
    private final class RowCache: Equatable, @unchecked Sendable {
        static func == (lhs: RowCache, rhs: RowCache) -> Bool { true }

        struct Key: Equatable {
            let width: Int
            let bubbleWidth: Int?
            let items: [TranscriptItem]
            let loadError: String?
            let selectedWork: Int?
            let expandedRows: [String: Bool]
            let rawRows: [String: Bool]
            let expandAll: Bool
            let awaitingAnswer: Bool
            let pendingPermissions: [PermissionRequest]
        }
        var key: Key?
        var value: TranscriptLayoutRows?
        /// The laid-out settled part of the live reply, for the width it was laid out at.
        var stream: (prefix: String, width: Int, rows: [Row])?
    }

    private func buildTranscriptRows(width: Int, bubbleWidth: Int? = nil) -> TranscriptLayoutRows {
        if let loadError {
            return TranscriptLayoutRows(rows: [.text("Failed: \(loadError)")], stops: [])
        }
        var rows: [Row] = []
        var stops: [Stop] = []
        var running: [RunningSlot] = []
        var messages: [(rows: Range<Int>, text: String)] = []
        var promptMessages: [Int] = []
        let approvalCalls = Set(pendingPermissions.compactMap(\.callID))

        func liveStatus(_ call: TranscriptEntry) -> TranscriptEntry {
            guard Self.isLive(call.status) else { return call }
            if let id = call.callID, approvalCalls.contains(id) { return call.withStatus("Awaiting approval") }
            if awaitingAnswer, call.isQuestion, call.status == "running" { return call.withStatus(Self.awaitingAnswerStatus) }
            return call
        }

        // The tool row is the stop before its raw disclosure, which j and k can select separately.
        func appendTool(_ entry: TranscriptEntry, width: Int, railed: Bool) {
            let tool = Self.toolRows(
                entry, width: width, selected: selectedWork == stops.count, expanded: isExpanded(entry.id),
                rawSelected: selectedWork == stops.count + 1, rawExpanded: isRawExpanded(entry.id))
            if entry.status == "running" {
                running.append(RunningSlot(row: rows.count, head: tool.head, entry: entry, width: width, railed: railed,
                                           selected: selectedWork == stops.count,
                                           expanded: isExpanded(entry.id) && entry.expandable))
            }
            stops.append(Stop(row: rows.count, id: entry.id, raw: false, expanded: isExpanded(entry.id)))
            if let raw = tool.raw {
                stops.append(Stop(row: rows.count + raw, id: entry.id, raw: true))
            }
            rows += tool.rows.map { railed ? Self.railed($0) : $0 }
            // A failed command's last output lines sit under its collapsed row. Once the row opens, its body shows them.
            if !(isExpanded(entry.id) && entry.expandable) {
                let rail = railed ? "│  " : "  "
                let room = max(1, width - 2)
                rows += entry.outputTail.map { Row.text(rail + ScreenText.fit(Self.sourceText($0), room), .muted) }
            }
        }
        var previousWasEntry = false
        var previousWasReasoning: Bool?
        for item in items {
            let isEntry: Bool
            if case .entry = item { isEntry = true } else { isEntry = false }
            let isReasoning: Bool
            if case .reasoning = item { isReasoning = true } else { isReasoning = false }
            // As the Rust shared transcript: an item gets a blank row before it when it or the item before it is an entry,
            // or when reasoning and work change places.
            if !rows.isEmpty && (isEntry || previousWasEntry || (previousWasReasoning.map { $0 != isReasoning } ?? false)) {
                rows.append(.text(""))
            }
            previousWasEntry = isEntry
            previousWasReasoning = isReasoning
            switch item {
            case .entry(let entry):
                let start = rows.count
                rows += Self.entryRows(entry, width: width, bubbleWidth: bubbleWidth ?? width)
                if entry.kind == .user || entry.kind == .assistant { messages.append((start..<rows.count, entry.text)) }
                if entry.kind == .user { promptMessages.append(messages.count - 1) }
            case .tools(let tools):
                for tool in tools { appendTool(liveStatus(tool), width: width, railed: false) }
            case .reasoning(let id, let summary):
                // The summary's lines follow the Rust reasoning rows: indented two columns, dimmed and in italics. A
                // summary longer than three rows folds behind a disclosure that shows its first row until it is opened.
                let lines = Self.prefixedWrap(summary, width: max(1, width - 2))
                let thought = ScreenLine.Style(.muted, italic: true, dim: true)
                guard lines.count > 3 else {
                    rows += lines.map { Row.text("  " + $0, thought) }
                    break
                }
                let key = "reasoning:" + id
                let open = isExpanded(key)
                stops.append(Stop(row: rows.count, id: key, raw: false, expanded: open))
                let selected = selectedWork == stops.count - 1
                let header = Self.workRow(
                    title: "\u{2234} Thinking · " + (lines.first ?? ""), status: "\(lines.count) lines", expandable: true,
                    expanded: open, width: width)
                rows.append(.text(header, selected ? .selected : ScreenLine.Style(.muted, italic: true)))
                if open {
                    rows += lines.map { Row.text("  " + $0, thought) }
                }
            case .narration(let id, let text, let thinking, let calls):
                let tools = calls.map(liveStatus)
                // The header is the first line of the assistant text as readable inline Markdown, without its source
                // markers. Its other lines follow muted, and the calls sit behind its disclosure, railed. A settled group
                // starts collapsed; it stays open while a call is live or waits for approval or an answer.
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { Self.narrationLineText(String($0)) }
                    .filter { !$0.isEmpty }
                let first = lines.first ?? Self.narrationLineText(text)
                let awaitsDecision = tools.contains {
                    $0.status == "Awaiting approval" || $0.status == Self.awaitingAnswerStatus
                }
                let live = tools.contains { Self.isLive($0.status) }
                let open = expandedRows[id] ?? (expandAll || awaitsDecision || live)
                stops.append(Stop(row: rows.count, id: id, raw: false, expanded: open))
                let count = tools.count
                let countLabel = count == 1 ? "1 call" : "\(count) calls"
                let status = Self.narrationStatus(tools) ?? (live ? "running" : (open || count == 0 ? nil : countLabel))
                rows.append(Self.statusRow(
                    title: first, status: status, expandable: true, expanded: open, width: width,
                    selected: selectedWork == stops.count - 1))
                for extra in lines.dropFirst() {
                    rows += Self.prefixedWrap(extra, width: max(1, width - 2)).map { Row.text("  " + $0, .muted) }
                }
                if open {
                    // The thinking behind the calls reads first, muted, behind the rail.
                    for paragraph in (thinking ?? "").split(separator: "\n")
                        .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                        .filter({ !$0.isEmpty }) {
                        rows += Self.prefixedWrap(paragraph, width: max(1, width - 1)).map { Row.text("│" + $0, .muted) }
                    }
                    for tool in tools { appendTool(tool, width: max(0, width - min(width, 2)), railed: true) }
                }
            }
        }
        return TranscriptLayoutRows(rows: rows, stops: stops, messages: messages, running: running,
                                    promptMessages: promptMessages)
    }

    /// Lays each running call's elapsed time and last output lines over its row. It happens outside the row cache, which
    /// would otherwise be rebuilt for every line printed. A call shows nothing for its first second, so a quick one does
    /// not flash a preview.
    private func showingProgress(_ layout: TranscriptLayoutRows, now: Date) -> TranscriptLayoutRows {
        var result = layout
        // From the last slot up, so the rows inserted do not move the slots still to do.
        for slot in layout.running.reversed() {
            guard let call = slot.entry.callID, let shown = progress[call] else { continue }
            let seconds = Int(now.timeIntervalSince(shown.started))
            guard seconds >= 1 else { continue }
            var head = Self.headRows(
                slot.entry, elapsed: Self.elapsed(seconds), open: slot.expanded, width: slot.width,
                selected: slot.selected)
            if slot.railed { head = head.map(Self.railed) }
            // The output starts under the row's title, past its icon.
            let rail = slot.railed ? "│  " : "  "
            let room = max(1, slot.width - 2)
            let preview = shown.lines.map { Row.text(rail + ScreenText.fit(Self.sourceText($0), room), .muted) }
            result.rows.replaceSubrange(slot.row..<slot.row + slot.head, with: head + preview)
            let added = head.count - slot.head + preview.count
            result.stops = result.stops.map {
                $0.row > slot.row ? Stop(row: $0.row + added, id: $0.id, raw: $0.raw, expanded: $0.expanded) : $0
            }
            result.messages = result.messages.map {
                $0.rows.lowerBound > slot.row
                    ? ($0.rows.lowerBound + added..<$0.rows.upperBound + added, $0.text) : $0
            }
        }
        return result
    }

    /// `42s`, `3m 05s` or `1h 02m`.
    static func elapsed(_ seconds: Int) -> String {
        func two(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(two(seconds % 60))s" }
        return "\(seconds / 3600)h \(two(seconds / 60 % 60))m"
    }

    /// A row with the Rust rail, `│`, in front of its text. The Rust rail is `│` alone: its trailing space is trimmed as the
    /// view fits it, so the row starts on the rail's next column.
    private static func railed(_ row: Row) -> Row {
        switch row {
        case .text(let text, let style): return .text("│" + text, style)
        case .styled(let spans): return .styled([ScreenLine("│")] + spans)
        case .animated(let spans): return .animated([ScreenLine("│")] + spans)
        default: return row
        }
    }

    /// The transcript laid out: its rows, the stops j and k can select, and the rows each message takes with its source text.
    private struct TranscriptLayoutRows {
        var rows: [Row]
        var stops: [Stop]
        var messages: [(rows: Range<Int>, text: String)] = []
        var running: [RunningSlot] = []
        /// The messages that are the user's prompts, as indices into `messages`. Rows move; these stay.
        var promptMessages: [Int] = []

        var prompts: [(row: Int, text: String)] {
            promptMessages.map { (messages[$0].rows.lowerBound, messages[$0].text) }
        }
    }

    private struct MessageCopy: Equatable, Sendable {
        let index: Int
        let text: String

        func rows(in transcript: TranscriptLayoutRows) -> Range<Int>? {
            guard transcript.messages.indices.contains(index), transcript.messages[index].text == text else { return nil }
            return transcript.messages[index].rows
        }
    }

    /// A running tool call's row, and what it was drawn with, so its progress can be laid over it.
    private struct RunningSlot {
        let row: Int
        /// How many rows the call's own row takes, more than one for a long command.
        let head: Int
        let entry: TranscriptEntry
        let width: Int
        let railed: Bool
        let selected: Bool
        let expanded: Bool
    }

    private struct Stop: Equatable {
        let row: Int
        let id: String?
        let raw: Bool
        /// Whether the disclosure at this stop is open now, so toggling flips what the reader sees.
        let expanded: Bool

        init(row: Int, id: String?, raw: Bool, expanded: Bool = false) {
            self.row = row
            self.id = id
            self.raw = raw
            self.expanded = expanded
        }
    }

    /// The rows of one entry. A user message is a bubble shrink-wrapped to its longest line, at the right of the transcript.
    /// The assistant's text fills the width. A tool call is a Rust activity row: the tool icon at the transcript's left edge,
    /// its label, and its status after a dot. The other entries keep a leading marker.
    private static func entryRows(
        _ entry: TranscriptEntry, width: Int, bubbleWidth: Int? = nil, selected: Bool = false, expanded: Bool = false
    ) -> [Row] {
        switch entry.kind {
        case .user:
            return bubbleRows(entry.text, width: bubbleWidth ?? width)
        case .assistant:
            return Markdown.sessionRows(entry.text, width: max(1, width)).map { Row.styled($0) }
        case .tool:
            return toolRows(entry, width: width, selected: selected, expanded: expanded, rawSelected: false, rawExpanded: false).rows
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

    /// The rows an expanded tool row adds, as the Rust view draws them: a blank row, the duration, then the body, all behind a
    /// two-column rail, and a blank row after. A rich body is drawn as its blocks; a read's raw sections sit behind a
    /// disclosure row, and the other tools' sections are drawn directly. A monospaced section keeps its text literal, and the
    /// other sections are wrapped as prose.
    /// The rows of a tool call, and the offset of its raw disclosure row in them when the row is expanded and has one.
    private static func toolRows(
        _ entry: TranscriptEntry, width: Int, selected: Bool, expanded: Bool, rawSelected: Bool, rawExpanded: Bool
    ) -> (rows: [Row], head: Int, raw: Int?) {
        let open = expanded && entry.expandable
        let head = headRows(entry, elapsed: nil, open: open, width: width, selected: selected)
        guard open else { return (head, head.count, nil) }
        let detail = detailRows(entry, width: width, rawExpanded: rawExpanded, rawSelected: rawSelected)
        return (head + detail.rows, head.count, detail.raw.map { $0 + head.count })
    }

    /// The most rows a collapsed command takes under its title.
    static let commandRowLimit = 8

    /// A call's own row. A collapsed command too long for one row is written whole under its title instead of being cut,
    /// since its end may be the part that deletes something. A very long one keeps both ends.
    private static func headRows(
        _ entry: TranscriptEntry, elapsed: String?, open: Bool, width: Int, selected: Bool
    ) -> [Row] {
        let icon = entry.icon ?? toolIcon
        func row(_ title: String) -> Row {
            statusRow(title: title, status: entry.status, elapsed: elapsed, expandable: entry.expandable,
                      expanded: open, width: width, selected: selected)
        }
        let full = row("\(icon) \(entry.text)")
        let prefix = "Command · "
        guard !open, entry.text.hasPrefix(prefix) else { return [full] }
        let command = entry.text.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let drawn: String
        switch full {
        case .text(let text, _): drawn = text
        case .styled(let spans), .animated(let spans): drawn = spans.map(\.text).joined()
        default: drawn = ""
        }
        guard !drawn.contains(command) else { return [full] }
        var lines = ScreenText.wrap(command, width: max(1, width - 2))
        if lines.count > commandRowLimit {
            let cut = lines.count - commandRowLimit + 1
            lines.replaceSubrange(commandRowLimit - 3..<lines.count - 2, with: ["… \(cut) more lines"])
        }
        let style: ScreenLine.Style = selected ? .selected : .plain
        return [row("\(icon) Command")] + lines.map { Row.text("  " + $0, style) }
    }

    /// The detail rows, and the offset of the raw disclosure row among them, when the entry has one.
    private static func detailRows(
        _ entry: TranscriptEntry, width: Int, rawExpanded: Bool, rawSelected: Bool
    ) -> (rows: [Row], raw: Int?) {
        let railWidth = min(width, 2)
        let inner = max(0, width - railWidth)
        var lines: [[ScreenLine]] = []
        func plain(_ text: String) { lines.append([ScreenLine(text)]) }
        func indented(_ text: String) {
            prefixedWrap(text, width: max(1, inner - 1)).forEach { plain(" " + $0) }
        }
        func section(_ detail: ToolDetail) {
            indented("\(detail.title):")
            if detail.monospaced {
                for line in detail.content.split(separator: "\n", omittingEmptySubsequences: false) {
                    for row in Self.hardWrap(Self.sourceText(String(line)), width: max(1, inner - 1)) {
                        let text = " " + row
                        lines.append([ScreenLine(text, diffRole(text).map { .init($0) } ?? .plain)])
                    }
                }
            } else {
                indented(detail.content)
            }
        }
        // A read and a generic tool name the duration first. A command says it after its output, and an edit and a search
        // have no use for it.
        let bodyRow = entry.rich.contains { if case .lines = $0 { true } else if case .command = $0 { true } else { false } }
        if let duration = entry.duration, !bodyRow {
            indented("Duration: \(duration)")
        }
        var rawLine: Int?
        if entry.rich.isEmpty {
            entry.details.forEach(section)
        } else {
            // The title row holds the whole command unless it had to be cut.
            let titleCut = !workRow(title: "\(entry.icon ?? toolIcon) \(entry.text)", status: entry.status,
                                    expandable: true, expanded: true, width: width).contains(entry.text)
            lines += richLines(entry.rich, inner: inner, showCommand: titleCut)
            if !entry.details.isEmpty {
                // The disclosure row keeps its chevron at the column the rail leaves, as the Rust work row does.
                if !lines.isEmpty { plain("") }
                rawLine = lines.count
                plain(" \(rawExpanded ? expandedChevron : chevron) Raw input and output")
                if rawExpanded {
                    entry.details.forEach(section)
                }
            }
        }
        let rail = ScreenText.fit("│ ", railWidth)
        let rows = lines.enumerated().map { index, spans -> Row in
            if rawSelected && index == rawLine { return Row.text(rail + spans.map(\.text).joined(), .selected) }
            return Row.styled([ScreenLine(rail)] + spans.filter { !$0.text.isEmpty })
        }
        return ([Row.text("")] + rows + [Row.text("")], rawLine.map { $0 + 1 })
    }

    /// The diff colour of a detail line, read after its one-column indent: added and removed lines of a unified diff, and
    /// its hunk headers. File headers (`+++`, `---`) keep the plain style.
    static func diffRole(_ line: String) -> ScreenLine.Style.Foreground? {
        let body = line.hasPrefix(" ") ? line.dropFirst() : Substring(line)
        if body.hasPrefix("+++") || body.hasPrefix("---") { return nil }
        if body.hasPrefix("@@") { return .accent }
        if body.hasPrefix("+") { return .diffAdd }
        if body.hasPrefix("-") { return .diffDel }
        return nil
    }

    /// A status that is still moving: the row spins while it reads this way.
    static func isLive(_ status: String?) -> Bool { status == "running" || status == "Preparing" }

    /// The colour a status word is drawn in: live and waiting states in the accent and warning colours, outcomes in
    /// success or error, and the rest muted.
    static func statusRole(_ status: String) -> ScreenLine.Style.Foreground {
        if isLive(status) { return .accent }
        if status.contains("Awaiting") || status == TranscriptEntry.unapprovedCommandStatus { return .warning }
        if status == "Completed" { return .success }
        if isAttention(status) { return status.contains("Cancel") || status.contains("Interrupt") ? .muted : .error }
        return .muted
    }

    /// The status of a question that waits for the owner's answer. It is not live, so no spinner shows.
    static let awaitingAnswerStatus = "waiting for answer · Esc skips"

    /// The braille frames of the running spinner. The first stands in for the live frame in cached rows.
    static let spinnerFrames: [Character] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// The spinner frame for `now`, at about twelve frames a second.
    static func spinnerFrame(_ now: Date) -> Character {
        if reducedMotion { return spinnerFrames[0] }
        return spinnerFrames[Int(now.timeIntervalSinceReferenceDate * 12) % spinnerFrames.count]
    }

    /// Whether motion is turned off: `YEET_REDUCED_MOTION` set to anything but `0` holds the spinner on one frame.
    public static let reducedMotion: Bool = {
        guard let value = ProcessInfo.processInfo.environment["YEET_REDUCED_MOTION"] else { return false }
        return !value.isEmpty && value != "0"
    }()

    /// A work row with its status coloured. A live status reads behind a spinner, drawn as `.animated` so the cached row
    /// takes the frame for the moment it is drawn. A selected row keeps the selection style throughout.
    private static func statusRow(
        title: String, status: String?, elapsed: String? = nil, expandable: Bool, expanded: Bool, width: Int, selected: Bool
    ) -> Row {
        let live = isLive(status)
        let shown = status.map { live ? "\(spinnerFrames[0]) \($0)" + (elapsed.map { " \($0)" } ?? "") : $0 }
        let line = workRow(title: title, status: shown, expandable: expandable, expanded: expanded, width: width)
        guard let status, let shown, let range = line.range(of: " · " + shown, options: .backwards) else {
            return .text(line, selected ? .selected : .plain)
        }
        let base: ScreenLine.Style = selected ? .selected : .plain
        var statusStyle = base
        statusStyle.foreground = statusRole(status)
        let spans = [
            ScreenLine(String(line[..<range.lowerBound]) + " · ", base),
            ScreenLine(shown, statusStyle),
            ScreenLine(String(line[range.upperBound...]), base),
        ].filter { !$0.text.isEmpty }
        return live ? .animated(spans) : .styled(spans)
    }

    /// The rich blocks of a tool row. A block follows the one before it after a blank row, except a notice, which follows
    /// directly.
    private static func richLines(_ blocks: [RichDetail], inner: Int, showCommand: Bool) -> [[ScreenLine]] {
        var lines: [[ScreenLine]] = []
        for block in blocks {
            var isNotice = false
            if case .notice = block { isNotice = true }
            if !lines.isEmpty, !isNotice {
                lines.append([])
            }
            switch block {
            case .source(let files):
                lines += sourceLines(files, inner: inner).map { [ScreenLine($0)] }
            case .notice(let message, let isError):
                let style = isError ? ScreenLine.Style(.error) : .plain
                lines.append([ScreenLine(" " + (isError ? "Error:" : "Note:"), style)])
                for line in message.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines += ScreenText.wrap(sourceText(String(line)), width: max(1, inner - 1))
                        .map { [ScreenLine(" " + $0, style)] }
                }
            case .lines(let body):
                lines += body.flatMap { bodyRows($0, inner: inner) }
            case .command(let command, let body):
                if showCommand, !command.isEmpty {
                    let commands = command.split(separator: "\n", omittingEmptySubsequences: false)
                    for (index, line) in commands.enumerated() {
                        lines += bodyRows(BodyLine(String(line), lead: index == 0 ? "$ " : "  ", leadRole: .muted), inner: inner)
                    }
                }
                // A command that prints a patch, such as `git diff`, reads in its colours.
                let patch = body.contains { $0.text.hasPrefix("diff --git ") || $0.text.hasPrefix("@@ -") }
                lines += body.flatMap { line -> [[ScreenLine]] in
                    guard patch, line.role == .plain, let role = diffRole(" " + line.text) else {
                        return bodyRows(line, inner: inner)
                    }
                    let shown: BodyRole = role == .diffAdd ? .added : role == .diffDel ? .removed : .location
                    return bodyRows(BodyLine(line.text, shown), inner: inner)
                }
            }
        }
        return lines
    }

    private static func bodyStyle(_ role: BodyRole) -> ScreenLine.Style {
        switch role {
        case .plain: return .plain
        case .muted: return .muted
        case .heading: return .bold
        case .location: return .init(.accent)
        case .added: return .init(.diffAdd)
        case .removed: return .init(.diffDel)
        case .error: return .init(.error)
        }
    }

    /// One body line wrapped to the rail's room, behind its one-column indent.
    private static func bodyRows(_ line: BodyLine, inner: Int) -> [[ScreenLine]] {
        let room = max(1, inner - 1)
        let lead = sourceText(line.lead), text = sourceText(line.text)
        let style = bodyStyle(line.role), leadStyle = bodyStyle(line.leadRole)
        let leadWidth = ScreenText.columns(of: lead)
        if leadWidth + ScreenText.columns(of: text) <= room {
            return [[ScreenLine(" " + lead, leadStyle), ScreenLine(text, style)]]
        }
        // Code keeps its spacing when it wraps, so it breaks by cells, and prose without a lead breaks at words.
        func wrapped(_ width: Int) -> [String] {
            lead.isEmpty && line.role != .added && line.role != .removed
                ? wrapLine(text, width: width) : hardWrap(text, width: width)
        }
        if leadWidth <= room / 2 {
            let hang = String(repeating: " ", count: leadWidth)
            return wrapped(max(1, room - leadWidth)).enumerated().map { index, row in
                [ScreenLine(" " + (index == 0 ? lead : hang), leadStyle), ScreenLine(row, style)]
            }
        }
        return hardWrap(lead.trimmingCharacters(in: .whitespaces), width: room).map { [ScreenLine(" " + $0, leadStyle)] }
            + wrapped(max(1, room - 4)).map { [ScreenLine("     " + $0, style)] }
    }

    /// The source of a read, as the Rust `source_lines` draws it: each file's path and range, its error, its numbered lines
    /// up to the row limit, and the notes on what was left out.
    private static func sourceLines(_ files: [SourceFile], inner: Int) -> [String] {
        // The source gutter takes the indent, the line number, and its rule, as the Rust view counts them.
        let maxRows = 400
        var lines: [String] = []
        func indented(_ text: String) {
            lines += ScreenText.wrap(text, width: max(1, inner - 1)).map { " " + $0 }
        }
        for (index, file) in files.enumerated() {
            if index > 0 {
                lines.append("")
            }
            var header = file.path
            if let range = sourceRange(file) {
                header += " · " + range
            }
            indented(header)
            if let error = file.error {
                indented(error)
            }
            let last = file.lines.last?.number ?? 0
            let digitWidth = max(String(max(last, 1)).count, 2)
            let textWidth = max(1, inner - (digitWidth + 5))
            let take = min(file.lines.count, maxRows)
            for line in file.lines.prefix(take) {
                let body = sourceText(line.text)
                for (row, segment) in hardWrap(body, width: textWidth).enumerated() {
                    let number = row == 0 ? String(repeating: " ", count: max(0, digitWidth - String(line.number).count)) + String(line.number)
                        : String(repeating: " ", count: digitWidth)
                    lines.append(" " + number + " │ " + segment)
                }
            }
            if take < file.lines.count {
                indented("⋯ \(file.lines.count - take) more lines; see the raw output")
            }
            switch file.availability {
            case .preview:
                let note = "preview of an externalized read; remaining lines are not included"
                indented(file.artifactId.map { "\(note) · artifact \($0)" } ?? note)
            case .pending:
                indented("no source lines recorded")
            case .lines, .failed:
                break
            }
            if let next = file.nextStartLine {
                indented("more from line \(next)")
            }
        }
        return lines
    }

    /// A line of tool text as the Rust view shows it: tabs run to the next multiple of four columns, and control characters
    /// are dropped, so no text can move the cursor. The text stops at its first newline.
    private static func sourceText(_ text: String) -> String {
        var out = ""
        var column = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                break
            } else if scalar == "\t" {
                let fill = 4 - column % 4
                out += String(repeating: " ", count: fill)
                column += fill
            } else if scalar.value >= 0x20, scalar.value != 0x7f {
                out.unicodeScalars.append(scalar)
                column += ScreenText.columns(of: String(scalar))
            }
        }
        return out
    }

    /// The range a file's source covers, as the Rust view words it: the lines shown, or the recorded range, and the total.
    private static func sourceRange(_ file: SourceFile) -> String? {
        let shown: (Int, Int)? = file.lines.first.flatMap { first in file.lines.last.map { (first.number, $0.number) } }
            ?? file.startLine.flatMap { start in file.endLine.map { (start, $0) } }
        switch (shown, file.totalLines) {
        case let ((start, end)?, total?) where start <= 1 && end >= total:
            return "\(total) lines"
        case let ((start, end)?, total?):
            return "lines \(start)–\(end) of \(total)"
        case let ((start, end)?, nil):
            return "lines \(start)–\(end)"
        case let (nil, total?):
            return "\(total) lines"
        case (nil, nil):
            return nil
        }
    }

    /// Each line of `text` wrapped as the Rust `prefixed_wrapped_line` wraps it: words are kept whole where they fit, a
    /// continuation row drops the spaces it starts with, and a word wider than the row is cut at its characters.
    private static func prefixedWrap(_ text: String, width: Int) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).flatMap { wrapLine(String($0), width: width) }
    }

    private static func wrapLine(_ line: String, width: Int) -> [String] {
        var rows = [""]
        var used = 0
        var hasContent = false
        func newRow() {
            rows.append("")
            used = 0
            hasContent = false
        }
        for run in textRuns(line) {
            let whitespace = run.allSatisfy(\.isWhitespace)
            let runWidth = ScreenText.columns(of: run)
            if whitespace {
                if !hasContent && rows.count > 1 { continue }
                if used + runWidth <= width {
                    rows[rows.count - 1] += run
                    used += runWidth
                    hasContent = true
                } else {
                    newRow()
                }
                continue
            }
            if hasContent && used + runWidth > width {
                newRow()
            }
            if used + runWidth <= width {
                rows[rows.count - 1] += run
                used += runWidth
                hasContent = true
                continue
            }
            for character in run {
                let value = String(character)
                let cells = ScreenText.columns(of: value)
                if used + cells > width {
                    if hasContent {
                        newRow()
                    }
                    if used + cells > width {
                        rows[rows.count - 1] += "…"
                        break
                    }
                }
                rows[rows.count - 1] += value
                used += cells
                hasContent = true
            }
        }
        return rows
    }

    /// The maximal runs of whitespace and of non-whitespace in a line, as the Rust `text_runs` splits them.
    private static func textRuns(_ line: String) -> [String] {
        var runs: [String] = []
        var current = ""
        var currentIsSpace: Bool?
        for character in line {
            let isSpace = character.isWhitespace
            if let previous = currentIsSpace, previous != isSpace {
                runs.append(current)
                current = ""
            }
            current.append(character)
            currentIsSpace = isSpace
        }
        if !current.isEmpty {
            runs.append(current)
        }
        return runs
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
        // `fit` trims, so the separator's leading space is added outside it.
        let drawnTarget = target.isEmpty || remaining < 1 ? "" : " " + fit("· \(target)", width: remaining - 1)
        return drawnAction + drawnTarget + drawnSuffix
    }

    /// Writes the model and its mode on the composer's hint row, ending at the arrow's column, in the room the hint leaves
    /// after `hintEnd`. A name too long for that room is cut before its mode; with too little room the model is left out.
    static func drawModel(_ model: String, into canvas: inout ScreenCanvas, row: Int, after hintEnd: Int, arrow: Int) {
        guard !model.isEmpty else { return }
        let suffix = " (auto)"
        let room = arrow + 1 - hintEnd - 2
        guard room >= suffix.count + 5 else { return }
        let label = fit(model, width: room - suffix.count) + suffix
        canvas.write(label, row: row, column: arrow + 1 - ScreenText.columns(of: label), style: .muted, maxWidth: room)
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
                // The text row is filled to the bubble's width, or the default background shows through after the text.
                let fill = max(0, bubble - 2 - ScreenText.columns(of: part))
                rows.append(.bubble("  " + part + String(repeating: nbsp, count: fill), indent: indent))
            }
        }
        if padded {
            rows.append(.blank(indent: indent, width: bubble))
        }
        return rows
    }

    private func draw(_ row: Row, into canvas: inout ScreenCanvas, top: Int, left: Int, width: Int, now: Date) {
        switch row {
        case .animated(let spans):
            let frame = String(Self.spinnerFrame(now))
            let placeholder = String(Self.spinnerFrames[0])
            let current = spans.map { span in
                span.text.hasPrefix(placeholder)
                    ? ScreenLine(frame + span.text.dropFirst(), span.style) : span
            }
            draw(.styled(current), into: &canvas, top: top, left: left, width: width, now: now)
        case .text(let text, let style):
            canvas.write(text, row: top, column: left, style: style, maxWidth: width)
        case .styled(let spans):
            var column = left
            for span in spans {
                let room = width - (column - left)
                guard room > 0 else { break }
                canvas.write(span.text, row: top, column: column, style: span.style, maxWidth: room)
                column += ScreenText.columns(of: span.text)
            }
        case .bubble(let text, let indent):
            canvas.write(text, row: top, column: left + indent, style: Self.bubbleStyle, maxWidth: max(0, width - indent))
        case .blank(let indent, let bubble):
            canvas.write(
                String(repeating: Self.nbsp, count: bubble), row: top, column: left + indent, style: Self.bubbleStyle,
                maxWidth: width)
        }
    }

    /// The Rust user bubble: the user colour on the user surface.
    private static let bubbleStyle = ScreenLine.Style(.user, on: .user)

    /// One row of the transcript: plain text from the left column, a row of a user bubble from its indent, or the shaded
    /// blank row of a bubble, which is drawn as non-breaking spaces so the row keeps its colour.
    fileprivate enum Row: Equatable, Sendable {
        case text(String, ScreenLine.Style = .plain)
        /// A row of runs in their own styles, such as rendered Markdown.
        case styled([ScreenLine])
        /// Styled runs whose leading spinner placeholder takes the frame for the time the row is drawn.
        case animated([ScreenLine])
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
