import Foundation
import YeetCore

/// One row of a screen body, before a terminal draws it.
public struct ScreenLine: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case plain
        case bold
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

/// Where the terminal caret goes, counted from the top-left of the body.
public struct Caret: Equatable, Sendable {
    public let row: Int
    public let column: Int
}

/// The Home screen: the workspace overview over the rail of recent sessions, with the composer under it, as the Rust Home
/// view shows them. The screen holds no terminal state. A key changes it, and the caller redraws the lines it returns.
public struct HomeScreen: Equatable, Sendable {
    /// The marker in front of the composer text. Its width is the column the draft starts at.
    private static let composerMarker = "+  "
    private static let composerPlaceholder = "Ask Yeet..."
    /// The rows at the bottom of the body: a blank row, then the composer.
    private static let composerRows = 2

    public let workspaceName: String
    /// The sessions of this workspace, newest first, as `SessionStore.list` returns them.
    public private(set) var sessions: [SessionSummary]
    /// Why the sessions could not be listed. The rail is replaced by this message.
    public private(set) var loadError: String?
    /// The index of the highlighted session, or `nil` when there is none.
    public private(set) var selection: Int?
    public private(set) var focus = HomeFocus.rail
    public private(set) var draft = ComposerDraft()
    /// The session the user asked to open. The caller takes it with `takeOpenRequest`, which clears it.
    public private(set) var openRequest: SessionSummary?
    /// The prompt the user asked to send as a new session. The caller takes it with `takeSubmitRequest`, which clears it.
    public private(set) var submitRequest: String?
    /// A one-line message the caller shows above the composer, such as why a send did not start. Nil shows nothing.
    public var notice: String?

    public init(workspace: URL, sessions: [SessionSummary], loadError: String? = nil) {
        let name = workspace.lastPathComponent
        self.workspaceName = name.isEmpty ? workspace.path : name
        self.sessions = sessions
        self.loadError = loadError
        self.selection = sessions.isEmpty ? nil : 0
    }

    public var selectedSession: SessionSummary? {
        selection.map { sessions[$0] }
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

    /// Empties the composer. The caller clears it once a send has started, so a refused send keeps its text.
    public mutating func clearDraft() {
        draft = ComposerDraft()
    }

    /// Swaps in a fresh listing. The highlight stays on the same session when it is still listed. The draft and focus stay.
    public mutating func replaceSessions(_ sessions: [SessionSummary]) {
        let previous = selectedSession?.id
        self.sessions = sessions
        loadError = nil
        if let previous, let index = sessions.firstIndex(where: { $0.id == previous }) {
            selection = index
        } else {
            selection = sessions.isEmpty ? nil : min(selection ?? 0, sessions.count - 1)
        }
    }

    /// The hint line under the body, for the current focus.
    public var footer: String {
        switch focus {
        case .rail: "↑↓/jk select  Enter open  i write  q quit"
        case .composer: "Enter send  Esc browse"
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

    /// The body lines for a body `width` columns wide and `height` rows tall. The rail scrolls to keep the highlight in
    /// view, and the composer is always the last row. `now` dates the relative ages.
    public func lines(width: Int, height: Int, now: Date = Date()) -> [ScreenLine] {
        let rows = max(0, height)
        var lines = [
            ScreenLine("Overview  \(workspaceName)", .bold),
            ScreenLine(countLabel),
            ScreenLine(""),
            ScreenLine("+  New session"),
            ScreenLine(""),
        ]
        if let loadError {
            lines.append(ScreenLine(ScreenText.fit("Failed: \(loadError)", width)))
        } else if sessions.isEmpty {
            lines.append(ScreenLine("No recent objects"))
        } else {
            let capacity = max(0, rows - lines.count - Self.composerRows)
            let start = visibleStart(capacity: capacity)
            let end = min(sessions.count, start + capacity)
            for index in start..<end {
                lines.append(sessionLine(index, width: width, now: now))
            }
        }
        // The composer takes the last rows, with the notice on the row above it. Blank rows fill the gap, and the top gives
        // way when the body is short.
        let above = max(0, rows - Self.composerRows)
        lines = Array(lines.prefix(above))
        lines += Array(repeating: ScreenLine(""), count: above - lines.count)
        lines.append(ScreenLine(notice.map { ScreenText.fit($0, width) } ?? ""))
        lines.append(composerLine(width: width))
        return Array(lines.prefix(rows))
    }

    /// Where the terminal caret goes: on the composer row, at the draft's caret. Nil unless the composer has focus and the
    /// body is tall enough to show it.
    public func caret(width: Int, height: Int) -> Caret? {
        let rows = max(0, height)
        guard focus == .composer, rows >= Self.composerRows else { return nil }
        let view = composerView(width: width)
        let column = Self.composerMarker.count + draft.cursor - view.start
        return Caret(row: rows - 1, column: min(column, max(0, width - 1)))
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
            select(sessions.count - 1)
        case .enter, .right:
            if let selection {
                openRequest = sessions[selection]
            }
        case .character("q"), .character("Q"):
            return true
        // Refresh (r) and the tab bar are not wired yet.
        default:
            break
        }
        return false
    }

    private mutating func handleComposerKey(_ key: HomeKey) {
        switch key {
        case .escape:
            focus = .rail
        case .character(let character):
            draft.insert(character)
        case .backspace:
            draft.deleteBackward()
        case .left:
            draft.moveLeft()
        case .right:
            draft.moveRight()
        case .home:
            draft.moveToStart()
        case .end:
            draft.moveToEnd()
        case .enter:
            let prompt = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty {
                submitRequest = prompt
            }
        // The arrows up and down and the tab keep the draft as it is.
        default:
            break
        }
    }

    private mutating func select(_ index: Int) {
        guard !sessions.isEmpty else { return }
        selection = min(max(index, 0), sessions.count - 1)
    }

    private var countLabel: String {
        switch sessions.count {
        case 0: "No saved sessions"
        case 1: "1 saved session"
        default: "\(sessions.count) saved sessions"
        }
    }

    private func visibleStart(capacity: Int) -> Int {
        guard let selection, capacity > 0, selection >= capacity else { return 0 }
        return selection - capacity + 1
    }

    /// One rail row: a marker, the title, and the age at the right edge. The row is exactly `width` wide when it fits, so
    /// the highlight covers the whole row.
    private func sessionLine(_ index: Int, width: Int, now: Date) -> ScreenLine {
        let session = sessions[index]
        let marker = " · "
        let age = RelativeAge.label(for: session.updatedAt, now: now)
        let title = ScreenText.fit(session.title, max(0, width - marker.count - age.count - 1))
        let gap = max(1, width - marker.count - title.count - age.count)
        let text = ScreenText.fit(marker + title + String(repeating: " ", count: gap) + age, width)
        return ScreenLine(text, index == selection ? .selected : .plain)
    }

    /// The composer row: the marker, then the draft scrolled so the caret stays in view. An empty draft shows the placeholder.
    private func composerLine(width: Int) -> ScreenLine {
        guard !draft.isEmpty else {
            return ScreenLine(Self.composerMarker + Self.composerPlaceholder)
        }
        let view = composerView(width: width)
        return ScreenLine(Self.composerMarker + String(draft.text.dropFirst(view.start).prefix(view.room)))
    }

    /// The draft's visible window: `room` characters from `start`. The window slides right only when the caret would
    /// otherwise fall off its last column.
    private func composerView(width: Int) -> (start: Int, room: Int) {
        let room = max(1, width - Self.composerMarker.count)
        let start = draft.cursor >= room ? draft.cursor - room + 1 : 0
        return (start, room)
    }
}
