import Foundation
import YeetCore

/// One row of a screen body, before a terminal draws it.
public struct ScreenLine: Equatable, Sendable {
    /// How a run of text is drawn: its colours from the Rust palette, and whether it is bold or a highlighted row. A terminal
    /// without colour draws every style plain, except bold text and highlighted rows, which keep bold and reverse video.
    public struct Style: Equatable, Sendable {
        /// The text colour.
        public enum Foreground: CaseIterable, Sendable {
            case text, muted, dim, accent, accentHot, border, borderDim, warning, success, error, user
        }

        /// The background colour. A region of the screen has one, such as the tab bar or the body.
        public enum Background: CaseIterable, Sendable {
            case background, surface, raised, code, selected, added, removed, user
        }

        public var foreground: Foreground
        /// `nil` keeps the background the cell already has, so text written over a region stays on it.
        public var background: Background?
        public var isBold: Bool
        public var isHighlighted: Bool

        public init(_ foreground: Foreground = .text, on background: Background? = nil, bold: Bool = false, highlighted: Bool = false) {
            self.foreground = foreground
            self.background = background
            self.isBold = bold
            self.isHighlighted = highlighted
        }

        public static let plain = Style()
        public static let bold = Style(bold: true)
        /// Secondary text.
        public static let muted = Style(.muted)
        /// The highlighted row of a list.
        public static let selected = Style(on: .selected, highlighted: true)
        /// The highlighted row of the Home rail, on the surface colour as Rust draws it.
        public static let railSelected = Style(on: .surface, highlighted: true)
    }

    public let text: String
    public let style: Style

    public init(_ text: String, _ style: Style = .plain) {
        self.text = text
        self.style = style
    }
}

/// A key the screens read. Printable keys arrive as characters.
public enum HomeKey: Equatable, Sendable {
    case character(Character)
    case up, down, left, right
    case pageUp, pageDown, home, end
    case enter, tab, escape, backspace
    /// Ctrl-u: a modal clears its form text or its search.
    case clearLine
    /// Ctrl-n: a new conversation.
    case newConversation
}

/// Where the keys go. The rail moves the highlight, and the composer takes the text.
public enum HomeFocus: Equatable, Sendable {
    case rail
    case composer
}

/// Where the terminal caret goes, as a row and a column on the screen.
public struct Caret: Equatable, Sendable {
    public let row: Int
    public let column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}

/// The Home screen: the workspace overview beside the inspector of the highlighted session, with the composer and a status
/// row under them, laid out as the Rust Home view lays them out below 110 columns. The screen holds no terminal state. A key
/// changes it, and the caller redraws the canvas it returns.
public struct HomeScreen: Equatable, Sendable {
    public let workspaceName: String
    /// The workspace path with the home folder written as `~`, as the status row shows it.
    public let location: String
    /// The sessions of this workspace, newest first, as `SessionStore.list` returns them.
    public private(set) var sessions: [SessionSummary]
    /// Why the sessions could not be listed. The activity list shows this message in place of the sessions.
    public private(set) var loadError: String?
    /// The resources the user visited, most recent first. The caller records a visit with `visit`.
    public private(set) var recentViews: [RecentView] = []
    /// The highlighted target. Rust keys the highlight by target, so a recent view and its changed file share one.
    private var selected: RecentView.Target?
    /// The composer has focus at start, as the Rust app starts with its input focused. Esc moves to the rail.
    public private(set) var focus = HomeFocus.composer
    public private(set) var draft = ComposerDraft()
    /// The session the user asked to open. The caller takes it with `takeOpenRequest`, which clears it.
    public private(set) var openRequest: SessionSummary?
    /// The changed file the user asked to open as a diff. The caller takes it with `takeDiffRequest`, which clears it.
    public private(set) var diffRequest: String?
    /// The prompt the user asked to send as a new session. The caller takes it with `takeSubmitRequest`, which clears it.
    public private(set) var submitRequest: String?
    /// A one-line message the caller shows on the status row, such as why a send did not start. Nil shows the status.
    public var notice: String?
    /// The sessions with a live run. The rail marks each one with `●`, as the Rust recent list marks a running session.
    public var runningSessionIDs: Set<String> = []
    /// The session the session tab shows. The tab shows its saved title, or "New conversation" when it has none.
    public var sessionTabID: String? {
        didSet { sessionTabClosed = false }
    }
    /// Whether Ctrl+W has closed the session tab. Rust removes the tab but keeps the session current, so the rail and the
    /// picker still mark it.
    public var sessionTabClosed = false
    /// The model the composer's footer names: the configured model or the last session's, or empty for auto, as Rust's active model reads.
    public var activeModel = ""
    /// The reasoning level the composer's footer names, or empty for auto.
    public var activeReasoning = ""
    /// The git state of the workspace, or nil before it has been read. A read that failed carries git's own message.
    public private(set) var git: GitSnapshot?
    /// Whether `r` asked for a fresh git read. The caller takes it with `takeRefreshRequest`, which clears it.
    public private(set) var refreshRequested = false
    /// Whether `n` or `+` on the rail asked for a new conversation. The caller takes it with `takeNewSessionRequest`.
    public private(set) var newSessionRequested = false

    public init(workspace: URL, sessions: [SessionSummary], loadError: String? = nil, git: GitSnapshot? = nil) {
        let name = workspace.lastPathComponent
        self.workspaceName = name.isEmpty ? workspace.path : name
        self.location = Self.displayPath(workspace.path)
        self.sessions = sessions
        self.loadError = loadError
        self.git = git
        self.selected = targets.first
    }

    public var selectedSession: SessionSummary? {
        switch selectedItem {
        case .session(let id)?, .recent(.session(let id))?:
            return sessions.first { $0.id == id }
        default:
            return nil
        }
    }

    /// The highlighted changed file, or nil when the highlight is on something else.
    private var selectedChange: GitSnapshot.Change? {
        guard case .change(let path)? = selectedItem else { return nil }
        return changes.first { $0.path == path }
    }

    /// The path of the diff the highlight is on: a changed file, or a recent view of one. Relative to the git root.
    private var selectedDiffPath: String? {
        switch selectedItem {
        case .change(let path)?, .recent(.diff(let path))?:
            return path
        default:
            return nil
        }
    }

    /// One selectable item, by identity, so the highlight can follow it across a refresh.
    private enum Item: Equatable {
        case session(String)
        case recent(RecentView.Target)
        case change(String)
    }

    /// The selectable items in Rust's order: the sessions, the recent views, then the changed files. Agent tasks are not
    /// modeled yet, so they add none.
    private var items: [Item] {
        sessions.map { Item.session($0.id) }
            + visibleRecentViews.map { Item.recent($0.target) }
            + changes.map { Item.change($0.path) }
    }

    /// The recent views Rust lists. A session view is listed only while the session is still listed.
    private var visibleRecentViews: [RecentView] {
        recentViews.filter { view in
            guard case .session(let id) = view.target else { return true }
            return sessions.contains { $0.id == id }
        }
    }

    /// The item the inspector shows: the first item with the highlighted target, as Rust's content lookup does.
    private var selectedItem: Item? {
        items.first { target(of: $0) == selected }
    }

    /// The highlight's position in the activity list, at the first item that carries it. Nil when nothing is highlighted.
    public var selection: Int? {
        items.firstIndex { target(of: $0) == selected }
    }

    private func target(of item: Item) -> RecentView.Target {
        switch item {
        case .session(let id): .session(id)
        case .recent(let resource): resource
        case .change(let path): .diff(path)
        }
    }

    /// The selectable targets in order, each once. A recent view and its changed file are one stop, as they are in Rust.
    private var targets: [RecentView.Target] {
        items.reduce(into: []) { targets, item in
            let key = target(of: item)
            if !targets.contains(key) { targets.append(key) }
        }
    }

    /// The request to open the highlighted session, once. Nil when no request is pending.
    public mutating func takeOpenRequest() -> SessionSummary? {
        defer { openRequest = nil }
        return openRequest
    }

    /// The request to open the highlighted changed file as a diff, once. The path is relative to the git root.
    public mutating func takeDiffRequest() -> String? {
        defer { diffRequest = nil }
        return diffRequest
    }

    /// The prompt to send as a new session, once. Nil when no send is pending.
    public mutating func takeSubmitRequest() -> String? {
        defer { submitRequest = nil }
        return submitRequest
    }

    /// Whether a fresh git read was asked for, once. The caller reads git again when it is true.
    public mutating func takeRefreshRequest() -> Bool {
        defer { refreshRequested = false }
        return refreshRequested
    }

    /// Whether a new conversation was asked for, once. The caller shows the welcome in a new session tab when it is true.
    public mutating func takeNewSessionRequest() -> Bool {
        defer { newSessionRequested = false }
        return newSessionRequested
    }

    /// Swaps in a fresh git read. The highlight stays on the same file when it is still listed. The draft and focus stay.
    public mutating func replaceGit(_ git: GitSnapshot) {
        let previous = highlight
        self.git = git
        restoreSelection(previous)
    }

    /// Empties the composer. The caller clears it once a send has started, so a refused send keeps its text.
    public mutating func clearDraft() {
        draft = ComposerDraft()
    }

    /// Swaps in a fresh listing. The highlight stays on the same session when it is still listed. The draft and focus stay.
    public mutating func replaceSessions(_ sessions: [SessionSummary]) {
        let previous = highlight
        self.sessions = sessions
        loadError = nil
        restoreSelection(previous)
    }

    /// Records a visit to `target` at `now`. The target moves to the front of the recent views, and the list keeps the 20 most
    /// recent. The highlight stays on the same item.
    public mutating func visit(_ target: RecentView.Target, at now: Date) {
        let previous = highlight
        recentViews.removeAll { $0.target == target }
        recentViews.insert(RecentView(target: target, visitedAt: now), at: 0)
        recentViews = Array(recentViews.prefix(20))
        restoreSelection(previous)
    }

    /// Keeps the highlight on `previous` when it is still listed. Otherwise the old position is clamped to the list.
    private mutating func restoreSelection(_ previous: (target: RecentView.Target?, index: Int?)) {
        if let kept = previous.target, items.contains(where: { self.target(of: $0) == kept }) {
            selected = kept
        } else {
            let list = targets
            selected = list.first
        }
    }

    /// The highlight as a target and its position in the target list, to restore once the list has changed.
    private var highlight: (target: RecentView.Target?, index: Int?) {
        (selected, selected.flatMap { targets.firstIndex(of: $0) })
    }

    /// Reads one key. Returns `true` when the app should quit, which the rail does on `q` or `Q`. In the composer, `q` is text.
    @discardableResult
    public mutating func handle(_ key: HomeKey) -> Bool {
        // Ctrl-N starts a new conversation from either focus, as the Rust composer's new-session action does.
        if key == .newConversation {
            newSessionRequested = true
            focus = .composer
            return false
        }
        switch focus {
        case .rail: return handleRailKey(key)
        case .composer:
            handleComposerKey(key)
            return false
        }
    }

    /// Moves the highlight by `delta` rows and stops at the first and the last session.
    public mutating func move(by delta: Int) {
        let list = targets
        guard !list.isEmpty else { return }
        let current = selected.flatMap { list.firstIndex(of: $0) } ?? 0
        select(current + delta)
    }

    /// The Home view on a `width` by `height` canvas: the tab row, the activity list and the inspector, the composer on the
    /// two rows above the status row, and the status row. `now` dates the relative ages.
    public func canvas(
        width: Int, height: Int, now: Date = Date(), diffTitles: [String] = [], hasFiles: Bool = false
    ) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        drawTabs(into: &canvas, width: width, diffTitles: diffTitles, hasFiles: hasFiles)
        if width >= Self.wideWidth {
            drawWide(into: &canvas, width: width, height: height, now: now)
            return canvas
        }
        let bodyHeight = max(0, height - 4)
        // The activity list takes 55 percent of the width, rounded to the nearest column as the Rust layout rounds it. Narrow
        // screens give the whole width to it.
        let split = width >= 75 ? (width * 55 + 50) / 100 : width
        drawActivity(into: &canvas, top: 1, height: bodyHeight, width: split, now: now)
        if width >= 75 {
            drawInspector(into: &canvas, top: 1, height: bodyHeight, column: split + 2, width: width - split - 4, now: now)
        }
        drawComposer(into: &canvas, row: height - 3, width: width)
        drawStatus(into: &canvas, row: height - 1, width: width, now: now)
        return canvas
    }

    /// The width from which Home lays the rail, the activity list, the inspector and the composer out side by side, as the Rust
    /// Home does at 110 columns.
    static let wideWidth = 110

    /// A size on the Rust Home's 1440 by 864 design, scaled to `width` columns.
    private static func scaleX(_ px: Int, _ width: Int) -> Int { width * px / 1440 }

    /// A size on the Rust Home's 1440 by 864 design, scaled to `height` rows.
    private static func scaleY(_ px: Int, _ height: Int) -> Int { (height * px + 432) / 864 }

    /// The rows of the wide layout: the body between the tab row and the composer, then the composer's and the status row's.
    private static func wideRows(height: Int) -> (body: Int, composer: Int, status: Int) {
        let composer = max(2, scaleY(48, height))
        let status = max(1, scaleY(24, height))
        return (max(0, height - 1 - composer - status), composer, status)
    }

    /// The Home at `wideWidth` columns and more: the rail beside the composer, the activity list, the inspector at the right, and
    /// the status row, placed as the Rust Home's `draw` places them.
    private func drawWide(into canvas: inout ScreenCanvas, width: Int, height: Int, now: Date) {
        let rows = Self.wideRows(height: height)
        let railWidth = Self.scaleX(232, width)
        drawRail(into: &canvas, top: 1, height: rows.body + rows.composer, width: railWidth, now: now)

        // The activity list is drawn on a canvas of its own and then copied to its column, so its rows keep their insets.
        let activityWidth = min(Self.scaleX(540, width), width - railWidth)
        let activityColumn = railWidth + Self.scaleX(30, width)
        var activity = ScreenCanvas(width: activityWidth, height: height)
        drawActivity(into: &activity, top: 1, height: rows.body, width: activityWidth, now: now, sessionsInRail: true)
        canvas.place(activity, column: activityColumn, lines: 1..<(1 + rows.body), columns: activityWidth)

        let inspectorColumn = Self.scaleX(832, width)
        let inspectorInset = Self.scaleX(24, width)
        drawInspector(
            into: &canvas, top: 1, height: rows.body, column: inspectorColumn + inspectorInset,
            width: max(0, width - inspectorColumn - inspectorInset * 2), now: now)

        drawComposer(into: &canvas, row: 1 + rows.body, origin: railWidth, width: width - railWidth, height: rows.composer)
        // The Rust status row fills its whole area and draws its line on the top row of that area.
        drawStatus(into: &canvas, row: height - rows.status, width: width, now: now)
    }

    /// The rail beside the composer: the new-session button, then the recent items, each with its marker, title and age.
    private func drawRail(into canvas: inout ScreenCanvas, top: Int, height: Int, width: Int, now: Date) {
        guard width > 0, height >= 3 else { return }
        let buttonWidth = max(0, width - 2)
        let label = ScreenText.fit("+  New session", buttonWidth)
        canvas.write(label, row: top + 1, column: 1 + (buttonWidth - ScreenText.columns(of: label)) / 2, maxWidth: buttonWidth)

        let entries = railEntries(now: now)
        guard !entries.isEmpty else {
            for (offset, line) in Self.wrapped("No recent objects", width: buttonWidth).prefix(2).enumerated() {
                canvas.write(line, row: top + 3 + offset, column: 1, style: .muted, maxWidth: buttonWidth)
            }
            return
        }
        let count = max(0, height - 4)
        let selectedIndex = entries.firstIndex { $0.target == selected } ?? 0
        let offset = max(0, selectedIndex - max(0, count - 1))
        for (index, entry) in entries.dropFirst(offset).prefix(count).enumerated() {
            let row = top + 3 + index
            let style: ScreenLine.Style = entry.target == selected ? .selected : .plain
            canvas.fill(row: row, column: 0, width: width, style: style)
            let age = width >= 23 ? entry.age.replacingOccurrences(of: " ago", with: "") : ""
            let ageWidth = ScreenText.columns(of: age)
            let titleWidth = max(0, width - 5 - ageWidth)
            let marker = entry.running ? "●" : "·"
            canvas.write(" \(marker) " + ScreenText.fit(entry.title, titleWidth), row: row, column: 0, style: style, maxWidth: width - ageWidth)
            if ageWidth > 0 {
                canvas.write(age, row: row, column: width - ageWidth - 1, style: .muted)
            }
        }
    }

    /// One entry of the rail: the target it selects, its title, and its age.
    private struct RailEntry {
        let target: RecentView.Target
        let title: String
        let age: String
        /// A session with a live run, which the rail marks with `●`.
        let running: Bool
    }

    /// The rail's entries in the order the Rust recent list keeps them: the recent views, then the changed files, then the
    /// sessions, each target once.
    private func railEntries(now: Date) -> [RailEntry] {
        var entries: [RailEntry] = []
        func append(_ target: RecentView.Target, title: String, age: String, running: Bool = false) {
            guard !entries.contains(where: { $0.target == target }) else { return }
            entries.append(RailEntry(target: target, title: title, age: age, running: running))
        }
        for view in visibleRecentViews {
            switch view.target {
            case .session(let id):
                append(view.target, title: sessions.first { $0.id == id }?.title ?? "", age: view.elapsed(now: now),
                       running: runningSessionIDs.contains(id))
            case .currentSession:
                append(view.target, title: Self.currentSessionTitle, age: view.elapsed(now: now))
            case .diff(let path):
                append(view.target, title: path, age: view.elapsed(now: now))
            }
        }
        for change in changes {
            append(.diff(change.path), title: change.path, age: "")
        }
        for session in sessions {
            append(.session(session.id), title: session.title, age: RelativeAge.label(for: session.updatedAt, now: now),
                   running: runningSessionIDs.contains(session.id))
        }
        return entries
    }

    /// The session tab with no conversation yet, as the Rust session view shows it: the wordmark and its prompt in the body,
    /// the composer under them and the status row. The keys and the caret are the Home's.
    public func welcomeCanvas(
        width: Int, height: Int, now: Date = Date(), diffTitles: [String] = [], hasFiles: Bool = false
    ) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        let tabs = WorkbenchChrome.tabs(
            sessionTitle: sessionTabTitle, diffTitles: diffTitles, active: .session, hasFiles: hasFiles)
        WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)
        // The welcome screen draws no sidebar, so its content column spans the width less the margins. The guides frame that
        // column, and the wordmark, the prompt and the composer sit in it.
        let column = SessionScreen.contentColumn(width: width, height: height, side: 0)
        SessionScreen.drawContentGuides(
            into: &canvas, width: width, height: height, top: 2, capacity: max(0, height - 8), side: 0)
        // The body ends one row above the composer's input row, which has one blank row under it, as the Rust session view lays out.
        drawWelcome(into: &canvas, top: 1, height: max(0, height - 5), width: width, column: column)
        ComposerRow.drawInput(into: &canvas, row: height - 3, width: width, anchor: column.x + 1, draft: draft, placeholder: nil)
        drawStatus(into: &canvas, row: height - 1, width: width, now: now)
        return canvas
    }

    /// Where the terminal caret goes on the welcome canvas: on its input row, when the composer has focus.
    public func welcomeCaret(width: Int, height: Int) -> Caret? {
        guard focus == .composer, height >= 3 else { return nil }
        let anchor = SessionScreen.contentColumn(width: width, height: height, side: 0).x + 1
        let layout = ComposerRow.layout(width: width, anchor: anchor)
        let field = ComposerRow.field(draft: draft, columns: layout.room + ComposerRow.marker.count)
        return Caret(row: height - 3, column: min(layout.textColumn + field.caret, max(0, width - 1)))
    }

    /// The wordmark and its prompt, centred in the body when it is tall and wide enough, else the short brand line.
    private func drawWelcome(into canvas: inout ScreenCanvas, top: Int, height: Int, width: Int, column: (x: Int, width: Int)) {
        let wordmark = [
            "█   █  █▀▀▀  █▀▀▀  ▀▀█▀▀",
            "▀█ █▀  █▄▄   █▄▄     █  ",
            "  █    █     █       █  ",
            "  ▀    ▀▀▀▀  ▀▀▀▀    ▀  ",
        ]
        let showsWordmark = width >= 30 && height >= 9
        let lines = showsWordmark ? wordmark + ["", "What are we building?"] : ["YEET /", "", "What are we building?"]
        let block = showsWordmark ? 8 : 3
        let first = top + max(0, height - block) / 2
        for (index, line) in lines.enumerated() where index < block {
            let columns = ScreenText.columns(of: line)
            // Rust's centring rounds the spare columns up on the left, so a line one column short sits a column right.
            let start = column.x + max(0, (column.width - columns + 1) / 2)
            canvas.write(line, row: first + index, column: start, style: .bold, maxWidth: max(0, width - start))
        }
    }

    /// Where the terminal caret goes: on the composer's input row, at the draft's caret. Nil unless the composer has focus.
    public func caret(width: Int, height: Int) -> Caret? {
        guard focus == .composer, height >= 2 else { return nil }
        let wide = width >= Self.wideWidth
        let origin = wide ? Self.scaleX(232, width) : 0
        let composerWidth = width - origin
        let anchor = origin + ComposerRow.homeAnchor(width: composerWidth)
        let layout = ComposerRow.layout(origin: origin, width: composerWidth, anchor: anchor)
        let field = ComposerRow.field(draft: draft, columns: layout.room + ComposerRow.marker.count)
        // The input row sits under the model line: the second row of the composer in both layouts.
        let row = wide ? Self.wideRows(height: height).body + 2 : height - 2
        return Caret(row: row, column: min(layout.textColumn + field.caret, max(0, width - 1)))
    }

    private mutating func handleRailKey(_ key: HomeKey) -> Bool {
        switch key {
        case .character("i"), .escape, .tab:
            focus = .composer
        case .character("n"), .character("+"):
            // As Rust does, `n` starts a new conversation with the composer focused; the rail keeps its focus otherwise.
            newSessionRequested = true
            focus = .composer
        case .character("j"), .down:
            move(by: 1)
        case .character("k"), .up:
            move(by: -1)
        case .pageDown:
            move(by: 8)
        case .pageUp:
            move(by: -8)
        case .home:
            select(0)
        case .end:
            select(targets.count - 1)
        case .enter, .right:
            if let session = selectedSession {
                openRequest = session
            } else if let path = selectedDiffPath {
                diffRequest = path
            }
        case .character("q"), .character("Q"):
            return true
        case .character("r"):
            refreshRequested = true
        // The tab bar is not wired yet.
        default:
            break
        }
        return false
    }

    private mutating func handleComposerKey(_ key: HomeKey) {
        if key == .escape {
            focus = .rail
        } else if let prompt = ComposerRow.edit(key, draft: &draft) {
            submitRequest = prompt
        }
    }

    private mutating func select(_ index: Int) {
        let list = targets
        guard !list.isEmpty else { return }
        selected = list[min(max(index, 0), list.count - 1)]
    }

    // MARK: - Layout

    /// One row of the activity list. Headings and messages are plain text, and a session is a row of the list.
    private enum ActivityRow: Equatable {
        case heading(String)
        case message(String)
        /// The item at this index of `items`: a session, a recent view or a changed file.
        case item(Int)
        case gap
    }

    private var activityRows: [ActivityRow] {
        var rows: [ActivityRow] = [.heading("Sessions")]
        if let loadError {
            rows.append(.message("Failed: \(loadError)"))
        } else if sessions.isEmpty {
            rows.append(.message("No saved sessions"))
        } else {
            rows += sessions.indices.map { ActivityRow.item($0) }
        }
        let recentStart = sessions.count
        let recent = visibleRecentViews
        rows += [.gap, .heading("Recent views")]
        if recent.isEmpty {
            rows.append(.message("No views opened yet"))
        } else {
            rows += recent.indices.map { ActivityRow.item(recentStart + $0) }
        }
        rows += [.gap, .heading("Agent tasks"), .message("No agent tasks"), .gap, .heading("Changed files")]
        // The changed files come last. Git's own message replaces them when the read failed, and an empty tree says so.
        let changeStart = recentStart + recent.count
        switch git {
        case nil:
            rows.append(.message("Git status unavailable"))
        case let git? where git.message != nil:
            rows.append(.message(git.message ?? ""))
        case let git? where git.changes.isEmpty:
            rows.append(.message("Working tree clean"))
        case let git?:
            rows += git.changes.indices.map { ActivityRow.item(changeStart + $0) }
        }
        return rows
    }

    /// The changed files, or none before the workspace has been read.
    private var changes: [GitSnapshot.Change] {
        git?.changes ?? []
    }

    /// The repository part of the overview: the branch, or "local" when there is none, then the working tree's state. A read
    /// that failed, or no read at all, reports the status as unavailable.
    private var repositoryLine: String {
        let branch = git.flatMap { $0.branch.isEmpty ? nil : $0.branch } ?? "local"
        guard let git, git.message == nil else { return "\(branch) · Git status unavailable" }
        let status = git.changes.isEmpty ? "working tree clean" : "\(git.changes.count) changed"
        return "\(branch) · \(status)"
    }

    /// The session tab's title in the tab row, or nil once Ctrl+W has closed it.
    public var sessionTabStrip: String? {
        sessionTabClosed ? nil : sessionTabTitle
    }

    /// The title on the session tab: the saved title of the session it shows, or "New conversation" when there is none.
    public var sessionTabTitle: String {
        if let id = sessionTabID, let title = sessions.first(where: { $0.id == id })?.title, !title.isEmpty {
            return title
        }
        if let unlistedSessionTitle, !unlistedSessionTitle.isEmpty {
            return unlistedSessionTitle
        }
        return "New conversation"
    }

    /// The name of the open session when it is outside this workspace's list: its first prompt, as Rust's conversation
    /// title names it. The session's open sets it, and nil when the session is listed.
    public var unlistedSessionTitle: String?

    /// The tab row: the Home tab, the session tab, the Files tab when it is open, then one tab per open diff. Home is the active tab.
    private func drawTabs(into canvas: inout ScreenCanvas, width: Int, diffTitles: [String], hasFiles: Bool) {
        let tabs = WorkbenchChrome.tabs(
            sessionTitle: sessionTabStrip, diffTitles: diffTitles, active: .home, hasFiles: hasFiles)
        WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)
    }

    /// The overview, then the activity list from the third row, with the provider usage at the foot when the body is tall enough.
    private func drawActivity(
        into canvas: inout ScreenCanvas, top: Int, height: Int, width: Int, now: Date, sessionsInRail: Bool = false
    ) {
        guard height >= 3, width >= 8 else { return }
        let inner = width - 4
        put("Overview", row: top, column: 2, width: inner, into: &canvas, style: .bold)
        put("\(workspaceName) · \(repositoryLine)", row: top + 1, column: 2, width: inner, into: &canvas, style: .muted)

        let usage = height >= 16 ? 4 : 0
        let capacity = max(0, height - usage - 3)
        // The wide Home lists the sessions in its rail, so the activity list starts after the sessions' gap, as Rust does.
        let rows = sessionsInRail ? Array(activityRows.drop { $0 != .gap }.dropFirst()) : activityRows
        let items = self.items
        let selectedRow = selection.flatMap { rows.firstIndex(of: .item($0)) }
        let offset = selectedRow.map { $0 >= capacity ? $0 - capacity + 1 : 0 } ?? 0
        for (index, row) in rows.dropFirst(offset).prefix(capacity).enumerated() {
            let line = top + 2 + index
            switch row {
            case .heading(let title):
                put(title, row: line, column: 2, width: inner, into: &canvas, style: .muted)
            case .message(let message):
                put(message, row: line, column: 2, width: inner, into: &canvas, style: .muted)
            case .item(let item):
                drawItem(
                    items[item], selected: target(of: items[item]) == selected, row: line, width: inner, into: &canvas,
                    now: now)
            case .gap:
                break
            }
        }
        if offset + capacity < rows.count {
            put("↓ more  ·  Esc then j/k", row: top + height - usage - 1, column: 2, width: inner, into: &canvas, style: .muted)
        }
        if usage > 0 {
            put("Provider usage not reported", row: top + height - usage + 1, column: 2, width: inner, into: &canvas, style: .muted)
            put("Usage details →", row: top + height - 1, column: 2, width: inner, into: &canvas, style: .muted)
        }
    }

    /// One selectable row of the activity list, by its item.
    private func drawItem(_ item: Item, selected: Bool, row: Int, width: Int, into canvas: inout ScreenCanvas, now: Date) {
        switch item {
        case .session(let id):
            guard let session = sessions.first(where: { $0.id == id }) else { return }
            drawSessionRow(session, selected: selected, row: row, width: width, into: &canvas, now: now)
        case .recent(let target):
            guard let view = visibleRecentViews.first(where: { $0.target == target }) else { return }
            drawRecentRow(view, selected: selected, row: row, width: width, into: &canvas, now: now)
        case .change(let path):
            guard let change = changes.first(where: { $0.path == path }) else { return }
            drawChangeRow(change, selected: selected, row: row, width: width, into: &canvas)
        }
    }

    /// The title of the recent view for a session that has no id yet, as Rust names it.
    static let currentSessionTitle = "Current session"

    /// One recent view: the icon of its kind at column 2, its title at column 5, and the elapsed time of its visit at the right
    /// edge. The highlight covers the row.
    private func drawRecentRow(
        _ view: RecentView, selected: Bool, row: Int, width: Int, into canvas: inout ScreenCanvas, now: Date
    ) {
        let style = selected ? ScreenLine.Style.selected : .plain
        let icon: String
        let title: String
        switch view.target {
        case .session(let id):
            icon = WorkbenchChrome.sessionIcon
            title = sessions.first { $0.id == id }?.title ?? ""
        case .currentSession:
            icon = WorkbenchChrome.sessionIcon
            title = Self.currentSessionTitle
        case .diff(let path):
            icon = WorkbenchChrome.diffIcon
            title = path
        }
        canvas.fill(row: row, column: 2, width: width, style: style)
        canvas.write(icon, row: row, column: 2, style: style)
        let age = view.elapsed(now: now)
        let ageWidth = min(ScreenText.columns(of: age), width / 2)
        canvas.write(ScreenText.fit(title, max(0, width - ageWidth - 5)), row: row, column: 5, style: style)
        canvas.write(ScreenText.fit(age, ageWidth), row: row, column: 2 + width - ageWidth, style: selected ? style : .muted)
    }

    /// One session in the activity list: the title, and the age at the right edge without its " ago". The highlight covers the row.
    private func drawSessionRow(
        _ session: SessionSummary, selected: Bool, row: Int, width: Int, into canvas: inout ScreenCanvas, now: Date
    ) {
        let style = selected ? ScreenLine.Style.selected : .plain
        canvas.fill(row: row, column: 2, width: width, style: style)
        let age = RelativeAge.label(for: session.updatedAt, now: now).replacingOccurrences(of: " ago", with: "")
        let ageWidth = min(ScreenText.columns(of: age), width / 2)
        // The Rust Home draws the session's chat icon at column 2 and the title at column 5, two columns clear of the age.
        canvas.write(WorkbenchChrome.sessionIcon, row: row, column: 2, style: style)
        let titleWidth = max(0, width - ageWidth - 5)
        canvas.write(ScreenText.fit(session.title, titleWidth), row: row, column: 5, style: style)
        canvas.write(ScreenText.fit(age, ageWidth), row: row, column: 2 + width - ageWidth, style: selected ? style : .muted)
    }

    /// One changed file: the diff icon at column 2 and the path at column 5. The right edge shows the added and removed lines,
    /// or the porcelain status when the counts are unavailable, and the path is clipped before it. The Rust Home colors the
    /// counts green and red, which a terminal without color draws plain.
    private func drawChangeRow(
        _ change: GitSnapshot.Change, selected: Bool, row: Int, width: Int, into canvas: inout ScreenCanvas
    ) {
        let style = selected ? ScreenLine.Style.selected : .plain
        canvas.fill(row: row, column: 2, width: width, style: style)
        canvas.write(WorkbenchChrome.diffIcon, row: row, column: 2, style: style)
        let right = change.stats.map { "+\($0.added) \u{2212}\($0.removed)" } ?? change.status
        let rightWidth = min(ScreenText.columns(of: right), width / 2)
        let titleWidth = max(0, width - rightWidth - 5)
        canvas.write(ScreenText.fit(change.path, titleWidth), row: row, column: 5, style: style)
        canvas.write(
            String(ScreenText.head(Substring(right), columns: rightWidth)), row: row, column: 2 + width - rightWidth,
            style: selected ? style : .muted)
    }

    /// The inspector of the highlighted session: its title, its age, its details, and the button that opens it. With no
    /// highlight, it shows the workspace and the keys that move between the panes.
    private func drawInspector(into canvas: inout ScreenCanvas, top: Int, height: Int, column: Int, width: Int, now: Date) {
        guard width > 0, height >= 5 else { return }
        let bottom = top + height
        if let change = selectedChange {
            drawDiffInspector(change, into: &canvas, top: top, bottom: bottom, column: column, width: width)
            return
        }
        if case .recent(let target)? = selectedItem, case .diff(let path) = target,
           let visit = recentViews.first(where: { $0.target == target }) {
            drawRecentDiffInspector(
                path, visit: visit, now: now, into: &canvas, top: top, bottom: bottom, column: column, width: width)
            return
        }
        guard let session = selectedSession else {
            let text = [
                workspaceName, "", "Select a session, recent view, task or changed file.", "", "Esc  Browse Home",
                "i    Write a prompt",
            ].joined(separator: "\n")
            for (offset, line) in Self.wrapped(text, width: width).enumerated() {
                canvas.write(line, row: top + 2 + offset, column: column, maxWidth: width)
            }
            return
        }
        let titleLines = Array(Self.wrapped(session.title, width: width).prefix(3))
        for (offset, line) in titleLines.enumerated() {
            canvas.write(line, row: top + 2 + offset, column: column, style: .bold, maxWidth: width)
        }
        let contextRow = top + 2 + titleLines.count
        var context = RelativeAge.label(for: session.updatedAt, now: now)
        if case .recent(let target)? = selectedItem, let visit = recentViews.first(where: { $0.target == target }) {
            context = "visited · \(visit.elapsed(now: now))"
        }
        canvas.write(context, row: contextRow, column: column, style: .muted, maxWidth: width)

        let detail = [
            "\(session.messageCount) messages",
            "Model: \(session.model)",
            "Updated: \(Self.timestamp(session.updatedAt))",
            "Session: \(session.id)",
        ].joined(separator: "\n")
        let detailLines = Self.wrapped(detail, width: width)
        let detailRow = contextRow + 3
        for (offset, line) in detailLines.enumerated() {
            canvas.write(line, row: detailRow + offset, column: column, maxWidth: width)
        }
        let buttonRow = min(detailRow + detailLines.count + 2, bottom - 3)
        canvas.write("Open session →", row: buttonRow, column: column, maxWidth: width)
        Self.drawHint(into: &canvas, bottom: bottom, column: column, width: width)
    }

    /// The inspector of a recent diff: its path, the visit's elapsed time, the absolute path, and the button that opens the diff.
    private func drawRecentDiffInspector(
        _ path: String, visit: RecentView, now: Date, into canvas: inout ScreenCanvas, top: Int, bottom: Int, column: Int,
        width: Int
    ) {
        let titleLines = Array(Self.wrapped(path, width: width).prefix(3))
        for (offset, line) in titleLines.enumerated() {
            canvas.write(line, row: top + 2 + offset, column: column, style: .bold, maxWidth: width)
        }
        let contextRow = top + 2 + titleLines.count
        canvas.write("visited · \(visit.elapsed(now: now))", row: contextRow, column: column, style: .muted, maxWidth: width)

        let detailLines = Self.wrapped("\(git?.root ?? "")/\(path)", width: width)
        let detailRow = contextRow + 3
        for (offset, line) in detailLines.enumerated() {
            canvas.write(line, row: detailRow + offset, column: column, maxWidth: width)
        }
        let buttonRow = min(detailRow + detailLines.count + 2, bottom - 3)
        canvas.write("Review diff →", row: buttonRow, column: column, maxWidth: width)
        Self.drawHint(into: &canvas, bottom: bottom, column: column, width: width)
    }

    /// The inspector of a changed file, as the Rust Home draws it: the path, the porcelain status, the absolute path with the
    /// index and working-tree state and the line counts, and the button that opens its diff. The diff view is not ported yet.
    private func drawDiffInspector(
        _ change: GitSnapshot.Change, into canvas: inout ScreenCanvas, top: Int, bottom: Int, column: Int, width: Int
    ) {
        let titleLines = Array(Self.wrapped(change.path, width: width).prefix(3))
        for (offset, line) in titleLines.enumerated() {
            canvas.write(line, row: top + 2 + offset, column: column, style: .bold, maxWidth: width)
        }
        let contextRow = top + 2 + titleLines.count
        canvas.write(change.status, row: contextRow, column: column, style: .muted, maxWidth: width)

        let counts = change.stats.map { "\($0.added) added · \($0.removed) removed" } ?? "Binary file or line counts unavailable"
        var detail = "\(git?.root ?? "")/\(change.path)\n\nIndex / working tree: \(change.status)\n\(counts)"
        if let previousPath = change.previousPath {
            detail += "\nRenamed from: \(previousPath)"
        }
        let detailLines = Self.wrapped(detail, width: width)
        let detailRow = contextRow + 3
        for (offset, line) in detailLines.enumerated() {
            canvas.write(line, row: detailRow + offset, column: column, maxWidth: width)
        }
        let buttonRow = min(detailRow + detailLines.count + 2, bottom - 3)
        canvas.write("Review diff →", row: buttonRow, column: column, maxWidth: width)
        Self.drawHint(into: &canvas, bottom: bottom, column: column, width: width)
    }

    /// The composer on `row`, with the model line above the input row: the marker, the draft or the placeholder, and the arrow.
    /// The composer on `row` and the input row under it. The session composer has no model line and shows no placeholder.
    private func drawComposer(into canvas: inout ScreenCanvas, row: Int, origin: Int = 0, width: Int, height: Int = 2) {
        let anchor = origin + ComposerRow.homeAnchor(width: width)
        let layout = ComposerRow.layout(origin: origin, width: width, anchor: anchor)
        canvas.write("\(activeModel.isEmpty ? "model: auto" : activeModel)  ·  reasoning: \(activeReasoning.isEmpty ? "auto" : activeReasoning)", row: row, column: layout.textColumn, style: .muted, maxWidth: max(0, origin + width - layout.textColumn))
        // The Rust composer draws its prompt one row under the model line, and a third row beneath it once it is three rows tall.
        let promptRow = row + (height >= 3 ? 2 : 1)
        ComposerRow.drawInput(
            into: &canvas, row: promptRow, origin: origin, width: width, anchor: anchor, draft: draft,
            placeholder: ComposerRow.placeholder)
    }

    /// The last row: the notice when there is one, and otherwise the workspace on the left and the clock on the right.
    private func drawStatus(into canvas: inout ScreenCanvas, row: Int, width: Int, now: Date) {
        WorkbenchChrome.drawStatus(into: &canvas, row: row, width: width, location: location, now: now, notice: notice)
    }

    private func put(
        _ text: String, row: Int, column: Int, width: Int, into canvas: inout ScreenCanvas, style: ScreenLine.Style = .plain
    ) {
        canvas.write(ScreenText.fit(text, width), row: row, column: column, style: style, maxWidth: width)
    }

    private static let hint = "Esc  Browse   j/k  Select   Enter  Open"

    /// The hint cut at words, each line keeping the spaces inside it, and a space run at a break dropped, as the Rust paragraph
    /// wraps it.
    private static func hintLines(_ text: String, width: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        var gap = ""
        var word = ""
        func flushWord() {
            guard !word.isEmpty else { return }
            if line.isEmpty {
                line = word
            } else if ScreenText.columns(of: line + gap + word) <= width {
                line += gap + word
            } else {
                lines.append(line)
                line = word
            }
            word = ""
            gap = ""
        }
        for character in text {
            if character == " " {
                flushWord()
                gap += " "
            } else {
                word.append(character)
            }
        }
        flushWord()
        if !line.isEmpty { lines.append(line) }
        return lines
    }

    /// The key hint under an inspector: two rows from the bottom, word-wrapped as the Rust paragraph wraps it.
    private static func drawHint(into canvas: inout ScreenCanvas, bottom: Int, column: Int, width: Int) {
        for (offset, line) in hintLines(hint, width: width).prefix(2).enumerated() {
            canvas.write(line, row: bottom - 2 + offset, column: column, style: .muted, maxWidth: width)
        }
    }

    private static func wrapped(_ text: String, width: Int) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).flatMap { line -> [String] in
            let parts = ScreenText.wrap(String(line), width: width)
            return parts.isEmpty ? [""] : parts
        }
    }

    /// The session's last update as the stored RFC 3339 text in UTC, such as `2026-11-27T17:03:50+00:00`.
    private static func timestamp(_ value: SessionTimestamp) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(value.unixSeconds))
        return ISO8601DateFormatter().string(from: date).replacingOccurrences(of: "Z", with: "+00:00")
    }

    private static func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
