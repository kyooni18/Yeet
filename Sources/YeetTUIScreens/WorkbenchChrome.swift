import Foundation

/// One tab of the workbench tab row: the session, the Files browser, or a diff. The session tab stays in the row, and the
/// other tabs close with `×`.
public struct WorkbenchTab: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case session
        case files
        case diff
    }

    public let kind: Kind
    public let title: String
    public let isActive: Bool

    public init(kind: Kind, title: String, isActive: Bool) {
        self.kind = kind
        self.title = title
        self.isActive = isActive
    }

    /// The text the tab draws: its icon and its title, with a space either side. The title is fit to 26 columns.
    var label: String {
        switch kind {
        case .session: " \(WorkbenchChrome.sessionIcon) \(ScreenText.fit(title, 26)) "
        case .files: " \(WorkbenchChrome.filesIcon) Files "
        case .diff: " \(WorkbenchChrome.diffIcon) \(ScreenText.fit(title, 26)) "
        }
    }

    var isClosable: Bool { kind != .session }
}

/// The chrome the workbench views share: the tab row above them and the status row below them, laid out as the Rust
/// workbench lays them out.
public enum WorkbenchChrome {
    /// The symbols of the tabs: a conversation, the Files browser, and a diff.
    public static let sessionIcon = "›"
    public static let filesIcon = "≡"
    public static let diffIcon = "±"
    /// The mark a session carries while a run is writing it, on its tab and in the picker and sidebar.
    public static let runningMark = "●"
    /// Leads the status row while Goal mode is on for the shown session.
    public static let goalStatus = "◎ Goal"


    /// Below this width the tab row keeps only the active tab and the session tab.
    static let narrowWidth = 70
    /// The launcher that starts a new conversation, drawn after the last tab.
    private static let launcher = " + "

    /// The tabs in the order the row shows them: the session tab, the Files tab when it is open, then one tab per open diff.
    /// The tab `active` is the one shown.
    public static func tabs(
        sessionTitle: String, diffTitles: [String], active: TabPlace, hasFiles: Bool = false
    ) -> [WorkbenchTab] {
        var tabs = [WorkbenchTab(kind: .session, title: sessionTitle, isActive: active == .session)]
        if hasFiles {
            tabs.append(WorkbenchTab(kind: .files, title: "Files", isActive: active == .files))
        }
        for (index, title) in diffTitles.enumerated() {
            tabs.append(WorkbenchTab(kind: .diff, title: title, isActive: active == .diff(index)))
        }
        return tabs
    }

    /// Draws the tab row. The active tab is bold and the others muted. Below 70 columns only the active tab and the session tab
    /// are kept, and while the tabs need more than the row less four columns, the rightmost inactive tab other than the session
    /// tab is dropped.
    public static func drawTabs(into canvas: inout ScreenCanvas, width: Int, tabs: [WorkbenchTab]) {
        guard width >= 4 else { return }
        // A single session has room for its full title. Only open editors need a tab strip.
        if tabs.count == 1, let session = tabs.first, session.kind == .session {
            canvas.fill(row: 0, column: 0, width: width, style: ScreenLine.Style(on: .surface))
            canvas.write(" YEET", row: 0, column: 0, style: ScreenLine.Style(.accentHot, bold: true))
            let hint = "Ctrl+P  Palette"
            let room = width - (width >= 70 ? hint.count + 4 : 1)
            canvas.write(ScreenText.fit(session.title, max(0, room - 7)), row: 0, column: 7, style: .bold)
            if width >= 70 {
                canvas.write(hint, row: 0, column: width - hint.count - 2, style: .muted)
            }
            return
        }
        canvas.fill(row: 0, column: 0, width: width, style: ScreenLine.Style(on: .code))
        var end = 0
        for slot in tabSlots(width: width, tabs: tabs) {
            let tab = tabs[slot.index]
            let style = tab.isActive ? ScreenLine.Style.bold : .muted
            if tab.isActive {
                canvas.fill(row: 0, column: slot.column, width: slot.width, style: ScreenLine.Style(on: .selected))
            }
            canvas.write(tab.label, row: 0, column: slot.column, style: style,
                         maxWidth: tab.isClosable ? slot.width - 2 : slot.width)
            if tab.isClosable {
                canvas.write("×", row: 0, column: slot.column + slot.width - 2, style: style)
            }
            end = slot.column + slot.width
        }
        canvas.write(launcher, row: 0, column: end)
    }

    /// What a click on the tab row at `column` lands on: the index in `tabs` of the tab under it, and whether it is that tab's ×.
    public static func tabHit(column: Int, width: Int, tabs: [WorkbenchTab]) -> (index: Int, close: Bool)? {
        guard width >= 4, tabs.count > 1 else { return nil }
        for slot in tabSlots(width: width, tabs: tabs) where column >= slot.column && column < slot.column + slot.width {
            let close = tabs[slot.index].isClosable && column >= slot.column + slot.width - 2
            return (slot.index, close)
        }
        return nil
    }

    /// Where each shown tab sits on the row. Below 70 columns only the active tab and the session tab are kept, and while the
    /// tabs need more than the row less four columns, the rightmost inactive tab other than the session tab is dropped.
    private static func tabSlots(width: Int, tabs: [WorkbenchTab]) -> [(index: Int, column: Int, width: Int)] {
        var shown = Array(tabs.indices)
        if width < narrowWidth {
            shown = shown.filter { tabs[$0].isActive || tabs[$0].kind == .session }
        }
        // The session tab is at least a sixteenth of the row wide, as the Rust tab bar sizes its first tab.
        func columns(_ tab: WorkbenchTab) -> Int {
            let label = ScreenText.columns(of: tab.label)
            if tab.kind == .session { return max(label, width * 160 / 1440) }
            return label + (tab.isClosable ? 2 : 0)
        }
        var total = shown.reduce(0) { $0 + columns(tabs[$1]) }
        while total > width - 4, let at = shown.lastIndex(where: { !tabs[$0].isActive && tabs[$0].kind != .session }) {
            total -= columns(tabs[shown[at]])
            shown.remove(at: at)
        }
        var column = 0
        return shown.map { index in
            defer { column += columns(tabs[index]) }
            return (index, column, columns(tabs[index]))
        }
    }

    /// The title a session tab shows: the title, marked while a run writes the session.
    public static func sessionTitle(_ title: String, running: Bool) -> String {
        running ? "\(runningMark) \(title)" : title
    }

    /// Keep the model's visible name and its pointer target identical after resizing.
    static func statusModel(_ model: String?, width: Int) -> (text: String, columns: Range<Int>)? {
        guard let model, !model.isEmpty, width >= 22 else { return nil }
        let room = width / 2
        let short = model.split(separator: "/").last.map(String.init) ?? model
        let text = ScreenText.fit(ScreenText.columns(of: model) <= room ? model : short, room)
        let end = width - 2
        return (text, end - ScreenText.columns(of: text)..<end)
    }

    /// Notices and scroll recovery take priority over the normal workspace and model strip.
    public static func drawStatus(
        into canvas: inout ScreenCanvas, row: Int, width: Int, location: String, now: Date, notice: String? = nil,
        goal: Bool = false, linesBelow: Int? = nil, hint: String? = nil, model: String? = nil
    ) {
        canvas.fill(row: row, column: 0, width: width, style: ScreenLine.Style(on: .code))
        if let notice {
            // A notice is a toast: a dot in the colour of its tone, then the text.
            let lowered = notice.lowercased()
            let failure = ["fail", "error", "could not", "cannot", "denied", "not found"].contains { lowered.contains($0) }
            let tone: ScreenLine.Style.Foreground = failure ? .error : lowered.hasPrefix("usage:") || lowered.hasPrefix("unknown command") ? .warning : .accent
            canvas.write("●", row: row, column: 1, style: ScreenLine.Style(tone, bold: true))
            canvas.write(ScreenText.fit(notice, max(0, width - 4)), row: row, column: 3, maxWidth: max(0, width - 4))
            return
        }
        var end = width - 2
        if let linesBelow {
            let text = linesBelowText(linesBelow, room: width - 4)
            let start = max(0, end - ScreenText.columns(of: text))
            canvas.write(text, row: row, column: start, style: ScreenLine.Style(.accentHot, bold: true))
            end = start - 2
        } else if let label = statusModel(model, width: width) {
            canvas.write("◇", row: row, column: label.columns.lowerBound - 2, style: ScreenLine.Style(.accentHot))
            canvas.write(label.text, row: row, column: label.columns.lowerBound, style: .bold)
            end = label.columns.lowerBound - 4
        }
        if let hint, end - ScreenText.columns(of: hint) >= 18 {
            end -= ScreenText.columns(of: hint)
            canvas.write(hint, row: row, column: end, style: .muted)
            end -= 3
        }
        var x = 1
        if goal {
            canvas.write(goalStatus, row: row, column: x, style: ScreenLine.Style(.accentHot, bold: true), maxWidth: max(0, end - x))
            x += ScreenText.columns(of: goalStatus) + 2
        }
        let room = max(0, end - x)
        let folder = location.split(separator: "/").last.map(String.init) ?? location
        let path = ScreenText.columns(of: location) <= room ? location : ScreenText.fit(folder, room)
        canvas.write(path, row: row, column: x, style: .muted)
        if path.hasSuffix(folder) {
            let start = x + ScreenText.columns(of: path) - ScreenText.columns(of: folder)
            canvas.write(folder, row: row, column: start, style: ScreenLine.Style(.accentHot, bold: true))
        }
    }

    /// The scroll position in the status row. The longest wording that keeps at least 30 columns for the location wins; the key
    /// to the latest stays in every wording, since it is the one thing the owner needs to get back.
    static func linesBelowText(_ count: Int, room: Int) -> String {
        let candidates = [
            "\(count) lines below · Ctrl+End latest", "\(count) below · Ctrl+End latest", "\(count) below · Ctrl+End", "Ctrl+End",
        ]
        return candidates.first { ScreenText.columns(of: $0) <= room - 30 } ?? candidates[candidates.count - 1]
    }


    /// The workspace path with the home folder written as `~`, as the status row shows it.
    /// The path as the screens show it, with `~` for the home folder. The process can report a folder name in decomposed
    /// Hangul (jamo), which the terminal draws as separate letters, so the text is composed first.
    public static func displayPath(_ path: String) -> String {
        let path = path.precomposedStringWithCanonicalMapping
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
