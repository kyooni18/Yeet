import Foundation
import YeetCore

/// One row of a screen body, before a terminal draws it.
public struct ScreenLine: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case plain
        case bold
        /// Secondary text. A terminal without color draws it plain.
        case muted
        /// The highlighted row. It is drawn in reverse video across the whole width.
        case selected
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
    /// The Nerd Font glyphs the Rust Home draws: the home tab's icon, the chat icon that marks each session, and the diff icon
    /// that marks each changed file.
    static let homeIcon = "\u{f015}"
    static let sessionIcon = "\u{f27a}"
    static let diffIcon = "\u{f407}"
    /// Below this width the tab bar leaves out the session tab, as the Rust tab bar does.
    private static let narrowWidth = 70

    public let workspaceName: String
    /// The workspace path with the home folder written as `~`, as the status row shows it.
    private let location: String
    /// The sessions of this workspace, newest first, as `SessionStore.list` returns them.
    public private(set) var sessions: [SessionSummary]
    /// Why the sessions could not be listed. The activity list shows this message in place of the sessions.
    public private(set) var loadError: String?
    /// The index of the highlighted item: a session, then a changed file. Nil when the list is empty.
    public private(set) var selection: Int?
    public private(set) var focus = HomeFocus.rail
    public private(set) var draft = ComposerDraft()
    /// The session the user asked to open. The caller takes it with `takeOpenRequest`, which clears it.
    public private(set) var openRequest: SessionSummary?
    /// The prompt the user asked to send as a new session. The caller takes it with `takeSubmitRequest`, which clears it.
    public private(set) var submitRequest: String?
    /// A one-line message the caller shows on the status row, such as why a send did not start. Nil shows the status.
    public var notice: String?
    /// The session the session tab shows. The tab shows its saved title, or "New conversation" when it has none.
    public var sessionTabID: String?
    /// The git state of the workspace, or nil before it has been read. A read that failed carries git's own message.
    public private(set) var git: GitSnapshot?
    /// Whether `r` asked for a fresh git read. The caller takes it with `takeRefreshRequest`, which clears it.
    public private(set) var refreshRequested = false

    public init(workspace: URL, sessions: [SessionSummary], loadError: String? = nil, git: GitSnapshot? = nil) {
        let name = workspace.lastPathComponent
        self.workspaceName = name.isEmpty ? workspace.path : name
        self.location = Self.displayPath(workspace.path)
        self.sessions = sessions
        self.loadError = loadError
        self.selection = sessions.isEmpty && (git?.changes ?? []).isEmpty ? nil : 0
        self.git = git
    }

    public var selectedSession: SessionSummary? {
        guard let selection, sessions.indices.contains(selection) else { return nil }
        return sessions[selection]
    }

    /// The highlighted changed file, or nil when the highlight is on a session or on nothing.
    private var selectedChange: GitSnapshot.Change? {
        guard let selection, selection >= sessions.count, changes.indices.contains(selection - sessions.count) else {
            return nil
        }
        return changes[selection - sessions.count]
    }

    /// One selectable item, by identity, so the highlight can follow it across a refresh.
    private enum Item: Equatable {
        case session(String)
        case change(String)
    }

    /// The selectable items in Rust's order: the sessions, then the changed files. The recent views and agent tasks are not
    /// modeled yet, so they add none.
    private var items: [Item] {
        sessions.map { Item.session($0.id) } + changes.map { Item.change($0.path) }
    }

    private var selectedItem: Item? {
        guard let selection, items.indices.contains(selection) else { return nil }
        return items[selection]
    }

    /// The request to open the highlighted session, once. Nil when no request is pending.
    public mutating func takeOpenRequest() -> SessionSummary? {
        defer { openRequest = nil }
        return openRequest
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

    /// Swaps in a fresh git read. The highlight stays on the same file when it is still listed. The draft and focus stay.
    public mutating func replaceGit(_ git: GitSnapshot) {
        let previous = selectedItem
        self.git = git
        restoreSelection(previous)
    }

    /// Empties the composer. The caller clears it once a send has started, so a refused send keeps its text.
    public mutating func clearDraft() {
        draft = ComposerDraft()
    }

    /// Swaps in a fresh listing. The highlight stays on the same session when it is still listed. The draft and focus stay.
    public mutating func replaceSessions(_ sessions: [SessionSummary]) {
        let previous = selectedItem
        self.sessions = sessions
        loadError = nil
        restoreSelection(previous)
    }

    /// Keeps the highlight on `previous` when it is still listed. Otherwise the old position is clamped to the list.
    private mutating func restoreSelection(_ previous: Item?) {
        if let previous, let index = items.firstIndex(of: previous) {
            selection = index
        } else {
            selection = items.isEmpty ? nil : min(selection ?? 0, items.count - 1)
        }
    }

    /// Reads one key. Returns `true` when the app should quit, which the rail does on `q` or `Q`. In the composer, `q` is text.
    @discardableResult
    public mutating func handle(_ key: HomeKey) -> Bool {
        switch focus {
        case .rail: return handleRailKey(key)
        case .composer:
            handleComposerKey(key)
            return false
        }
    }

    /// Moves the highlight by `delta` rows and stops at the first and the last session.
    public mutating func move(by delta: Int) {
        guard let selection else { return }
        select(selection + delta)
    }

    /// The Home view on a `width` by `height` canvas: the tab row, the activity list and the inspector, the composer on the
    /// two rows above the status row, and the status row. `now` dates the relative ages.
    public func canvas(width: Int, height: Int, now: Date = Date()) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        drawTabs(into: &canvas, width: width)
        let bodyHeight = max(0, height - 4)
        // The activity list takes 55 percent of the width. Narrow screens give the whole width to it.
        let split = width >= 75 ? width * 55 / 100 : width
        drawActivity(into: &canvas, top: 1, height: bodyHeight, width: split, now: now)
        if width >= 75 {
            drawInspector(into: &canvas, top: 1, height: bodyHeight, column: split + 2, width: width - split - 4, now: now)
        }
        drawComposer(into: &canvas, row: height - 3, width: width)
        drawStatus(into: &canvas, row: height - 1, width: width, now: now)
        return canvas
    }

    /// Where the terminal caret goes: on the composer's input row, at the draft's caret. Nil unless the composer has focus.
    public func caret(width: Int, height: Int) -> Caret? {
        guard focus == .composer, height >= 2 else { return nil }
        let layout = composerLayout(width: width)
        let field = ComposerRow.field(draft: draft, columns: layout.room + ComposerRow.marker.count)
        return Caret(row: height - 2, column: min(layout.textColumn + field.caret, max(0, width - 1)))
    }

    private mutating func handleRailKey(_ key: HomeKey) -> Bool {
        switch key {
        case .character("i"), .character("n"), .character("N"), .character("+"), .escape, .tab:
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
            select(items.count - 1)
        case .enter, .right:
            // A changed file has no diff view yet, so Enter leaves it as it is.
            if let session = selectedSession {
                openRequest = session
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
        guard !items.isEmpty else { return }
        selection = min(max(index, 0), items.count - 1)
    }

    // MARK: - Layout

    /// One row of the activity list. Headings and messages are plain text, and a session is a row of the list.
    private enum ActivityRow: Equatable {
        case heading(String)
        case message(String)
        case session(Int)
        case change(Int)
        case gap
    }

    private var activityRows: [ActivityRow] {
        var rows: [ActivityRow] = [.heading("Sessions")]
        if let loadError {
            rows.append(.message("Failed: \(loadError)"))
        } else if sessions.isEmpty {
            rows.append(.message("No saved sessions"))
        } else {
            rows += sessions.indices.map { ActivityRow.session($0) }
        }
        rows += [
            .gap, .heading("Recent views"), .message("No views opened yet"), .gap,
            .heading("Agent tasks"), .message("No agent tasks"), .gap, .heading("Changed files"),
        ]
        // The changed files come last. Git's own message replaces them when the read failed, and an empty tree says so.
        switch git {
        case nil:
            rows.append(.message("Git status unavailable"))
        case let git? where git.message != nil:
            rows.append(.message(git.message ?? ""))
        case let git? where git.changes.isEmpty:
            rows.append(.message("Working tree clean"))
        case let git?:
            rows += git.changes.indices.map { ActivityRow.change($0) }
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

    /// The title on the session tab: the saved title of the session it shows, or "New conversation" when there is none.
    private var sessionTabTitle: String {
        if let id = sessionTabID, let title = sessions.first(where: { $0.id == id })?.title, !title.isEmpty {
            return title
        }
        return "New conversation"
    }

    /// The tab row, as the Rust tab bar lays it out: the Home tab, the session tab with its close control, then the launcher
    /// that starts a new conversation. The Home tab is as wide as the Rust tab bar. The session tab is left out below 70
    /// columns and when the row has no room for it.
    private func drawTabs(into canvas: inout ScreenCanvas, width: Int) {
        guard width >= 4 else { return }
        let homeLabel = " \(Self.homeIcon) Home"
        let home = max(ScreenText.columns(of: homeLabel), width * 160 / 1440)
        canvas.fill(row: 0, column: 0, width: home, style: .selected)
        canvas.write(homeLabel, row: 0, column: 0, style: .selected, maxWidth: home)

        let session = " \(Self.sessionIcon) \(ScreenText.fit(sessionTabTitle, 26)) "
        let sessionWidth = ScreenText.columns(of: session) + 2
        let showsSession = width >= Self.narrowWidth && home + sessionWidth <= width - 4
        if showsSession {
            canvas.fill(row: 0, column: home, width: sessionWidth, style: .muted)
            canvas.write(session, row: 0, column: home, style: .muted, maxWidth: sessionWidth - 2)
            canvas.write("×", row: 0, column: home + sessionWidth - 2, style: .muted)
        }
        canvas.write(" + ", row: 0, column: home + (showsSession ? sessionWidth : 0))
    }

    /// The overview, then the activity list from the third row, with the provider usage at the foot when the body is tall enough.
    private func drawActivity(into canvas: inout ScreenCanvas, top: Int, height: Int, width: Int, now: Date) {
        guard height >= 3, width >= 8 else { return }
        let inner = width - 4
        put("Overview", row: top, column: 2, width: inner, into: &canvas, style: .bold)
        put("\(workspaceName) · \(repositoryLine)", row: top + 1, column: 2, width: inner, into: &canvas, style: .muted)

        let usage = height >= 16 ? 4 : 0
        let capacity = max(0, height - usage - 3)
        let rows = activityRows
        let selectedRow = selection.flatMap { index in
            rows.firstIndex(of: index < sessions.count ? .session(index) : .change(index - sessions.count))
        }
        let offset = selectedRow.map { $0 >= capacity ? $0 - capacity + 1 : 0 } ?? 0
        for (index, row) in rows.dropFirst(offset).prefix(capacity).enumerated() {
            let line = top + 2 + index
            switch row {
            case .heading(let title):
                put(title, row: line, column: 2, width: inner, into: &canvas, style: .muted)
            case .message(let message):
                put(message, row: line, column: 2, width: inner, into: &canvas, style: .muted)
            case .session(let session):
                drawSessionRow(session, row: line, width: inner, into: &canvas, now: now)
            case .change(let change):
                drawChangeRow(change, row: line, width: inner, into: &canvas)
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

    /// One session in the activity list: the title, and the age at the right edge without its " ago". The highlight covers the row.
    private func drawSessionRow(_ index: Int, row: Int, width: Int, into canvas: inout ScreenCanvas, now: Date) {
        let session = sessions[index]
        let selected = index == selection
        let style = selected ? ScreenLine.Style.selected : .plain
        canvas.fill(row: row, column: 2, width: width, style: style)
        let age = RelativeAge.label(for: session.updatedAt, now: now).replacingOccurrences(of: " ago", with: "")
        let ageWidth = min(ScreenText.columns(of: age), width / 2)
        // The Rust Home draws the session's chat icon at column 2 and the title at column 5, two columns clear of the age.
        canvas.write(Self.sessionIcon, row: row, column: 2, style: style)
        let titleWidth = max(0, width - ageWidth - 5)
        canvas.write(ScreenText.fit(session.title, titleWidth), row: row, column: 5, style: style)
        canvas.write(ScreenText.fit(age, ageWidth), row: row, column: 2 + width - ageWidth, style: selected ? style : .muted)
    }

    /// One changed file: the diff icon at column 2 and the path at column 5. The right edge shows the added and removed lines,
    /// or the porcelain status when the counts are unavailable, and the path is clipped before it. The Rust Home colors the
    /// counts green and red, which a terminal without color draws plain.
    private func drawChangeRow(_ index: Int, row: Int, width: Int, into canvas: inout ScreenCanvas) {
        let change = changes[index]
        let selected = selection == sessions.count + index
        let style = selected ? ScreenLine.Style.selected : .plain
        canvas.fill(row: row, column: 2, width: width, style: style)
        canvas.write(Self.diffIcon, row: row, column: 2, style: style)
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
        canvas.write(RelativeAge.label(for: session.updatedAt, now: now), row: contextRow, column: column, style: .muted, maxWidth: width)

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
        canvas.write("Esc  Browse   j/k  Select   Enter  Open", row: bottom - 2, column: column, style: .muted, maxWidth: width)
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
        canvas.write("Esc  Browse   j/k  Select   Enter  Open", row: bottom - 2, column: column, style: .muted, maxWidth: width)
    }

    /// The composer on `row`, with the model line above the input row: the marker, the draft or the placeholder, and the arrow.
    private func drawComposer(into canvas: inout ScreenCanvas, row: Int, width: Int) {
        let layout = composerLayout(width: width)
        canvas.write("model: auto  ·  reasoning: auto", row: row, column: layout.textColumn, style: .muted, maxWidth: max(0, width - layout.textColumn))
        let input = row + 1
        let markerColumn = layout.textColumn - ComposerRow.marker.count
        if draft.isEmpty {
            canvas.write(ComposerRow.marker + ComposerRow.placeholder, row: input, column: markerColumn, maxWidth: layout.room + ComposerRow.marker.count)
        } else {
            let field = ComposerRow.field(draft: draft, columns: layout.room + ComposerRow.marker.count)
            canvas.write(ComposerRow.marker + field.text, row: input, column: markerColumn, maxWidth: layout.room + ComposerRow.marker.count)
        }
        canvas.write("→", row: input, column: width - 5)
    }

    /// The last row: the notice when there is one, and otherwise the workspace on the left and the clock on the right.
    private func drawStatus(into canvas: inout ScreenCanvas, row: Int, width: Int, now: Date) {
        canvas.fill(row: row, column: 0, width: width, style: .plain)
        if let notice {
            put(notice, row: row, column: 1, width: max(0, width - 1), into: &canvas)
            return
        }
        let clock = Self.clock(now)
        let clockWidth = ScreenText.columns(of: clock)
        canvas.write(" " + ScreenText.fit(location, max(0, width - clockWidth - 3)), row: row, column: 0)
        canvas.write(clock, row: row, column: max(0, width - clockWidth - 1), style: .muted)
    }

    /// Where the composer's text starts and how many columns it may take: after the marker's inset, and clear of the arrow.
    private func composerLayout(width: Int) -> (textColumn: Int, room: Int) {
        let inset = max(width * 30 / 1208, 2)
        let textColumn = inset + ComposerRow.marker.count
        return (textColumn, max(0, width - textColumn - 6))
    }

    private func put(
        _ text: String, row: Int, column: Int, width: Int, into canvas: inout ScreenCanvas, style: ScreenLine.Style = .plain
    ) {
        canvas.write(ScreenText.fit(text, width), row: row, column: column, style: style, maxWidth: width)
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

    /// The clock on the status row, in the local time zone, as `Sat 28 Nov  03:08`.
    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE dd MMM  HH:mm"
        return formatter.string(from: date)
    }

    private static func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
