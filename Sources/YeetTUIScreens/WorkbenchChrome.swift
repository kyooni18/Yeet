import Foundation

/// One tab of the workbench tab row: Home, the session, the Files browser, or a diff. Every tab but Home closes with `×`.
public struct WorkbenchTab: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case home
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
        case .home: " \(WorkbenchChrome.homeIcon) Home "
        case .session: " \(WorkbenchChrome.sessionIcon) \(ScreenText.fit(title, 26)) "
        case .files: " \(WorkbenchChrome.filesIcon) Files "
        case .diff: " \(WorkbenchChrome.diffIcon) \(ScreenText.fit(title, 26)) "
        }
    }

    var isClosable: Bool { kind != .home }
}

/// The chrome the Home and the diff views share: the tab row above them and the status row below them, laid out as the Rust
/// workbench lays them out.
public enum WorkbenchChrome {
    /// The Nerd Font glyphs of the tabs: Home, a conversation, the Files browser, and a diff.
    public static let homeIcon = "\u{f015}"
    public static let sessionIcon = "\u{f27a}"
    public static let filesIcon = "\u{f07b}"
    public static let diffIcon = "\u{f407}"

    /// Below this width the tab row keeps only the active tab and Home, and a session shows its title row instead.
    static let narrowWidth = 70
    /// The launcher that starts a new conversation, drawn after the last tab.
    private static let launcher = " + "

    /// The tab that shows the body of the screen: Home, or the diff at an index in the list of diff tabs.
    public enum ActiveTab: Equatable, Sendable {
        case home
        case session
        case files
        case diff(Int)
    }

    /// The tabs in the order the row shows them: Home, the session tab, the Files tab when it is open, then one tab per open diff.
    public static func tabs(
        sessionTitle: String?, diffTitles: [String], active: ActiveTab, hasFiles: Bool = false
    ) -> [WorkbenchTab] {
        // A nil session title is a closed session tab, which Rust removes from the row.
        var tabs = [WorkbenchTab(kind: .home, title: "Home", isActive: active == .home)]
        if let sessionTitle {
            tabs.append(WorkbenchTab(kind: .session, title: sessionTitle, isActive: active == .session))
        }
        if hasFiles {
            tabs.append(WorkbenchTab(kind: .files, title: "Files", isActive: active == .files))
        }
        for (index, title) in diffTitles.enumerated() {
            tabs.append(WorkbenchTab(kind: .diff, title: title, isActive: active == .diff(index)))
        }
        return tabs
    }

    /// Draws the tab row. The active tab and Home are bold and muted otherwise. Below 70 columns only those two are kept, and
    /// while the tabs need more than the row less four columns, the rightmost inactive tab other than Home is dropped.
    public static func drawTabs(into canvas: inout ScreenCanvas, width: Int, tabs: [WorkbenchTab]) {
        guard width >= 4 else { return }
        var shown = tabs
        if width < narrowWidth {
            shown = shown.filter { $0.isActive || $0.kind == .home }
        }
        // The Home tab is at least a sixteenth of the row wide, as the Rust tab bar sizes it.
        func columns(_ tab: WorkbenchTab) -> Int {
            let label = ScreenText.columns(of: tab.label)
            if tab.kind == .home { return max(label, width * 160 / 1440) }
            return label + (tab.isClosable ? 2 : 0)
        }
        var total = shown.reduce(0) { $0 + columns($1) }
        while total > width - 4, let index = shown.lastIndex(where: { !$0.isActive && $0.kind != .home }) {
            total -= columns(shown[index])
            shown.remove(at: index)
        }

        // The row sits on the code background, and the active tab on the surface, as the Rust tab bar draws them.
        canvas.fill(row: 0, column: 0, width: width, style: ScreenLine.Style(on: .code))
        var column = 0
        for tab in shown {
            let style = tab.isActive ? ScreenLine.Style.bold : .muted
            let tabWidth = columns(tab)
            if tab.isActive {
                canvas.fill(row: 0, column: column, width: tabWidth, style: ScreenLine.Style(on: .surface))
            }
            canvas.write(tab.label, row: 0, column: column, style: style, maxWidth: tab.isClosable ? tabWidth - 2 : tabWidth)
            if tab.isClosable {
                canvas.write("×", row: 0, column: column + tabWidth - 2, style: style)
            }
            column += tabWidth
        }
        canvas.write(launcher, row: 0, column: column)
    }

    /// Draws the status row: the notice when there is one, and otherwise the location on the left and the clock on the right.
    public static func drawStatus(
        into canvas: inout ScreenCanvas, row: Int, width: Int, location: String, now: Date, notice: String? = nil
    ) {
        canvas.fill(row: row, column: 0, width: width, style: .plain)
        if let notice {
            canvas.write(ScreenText.fit(notice, max(0, width - 1)), row: row, column: 1, maxWidth: max(0, width - 1))
            return
        }
        // Below 100 columns the Rust status row drops the clock and keeps only the location, so the location gets the room.
        guard width >= 100 else {
            canvas.write(" " + ScreenText.fit(location, max(0, width - 3)), row: row, column: 0)
            return
        }
        let clock = clock(now)
        let clockWidth = ScreenText.columns(of: clock)
        canvas.write(" " + ScreenText.fit(location, max(0, width - clockWidth - 3)), row: row, column: 0)
        canvas.write(clock, row: row, column: max(0, width - clockWidth - 1), style: .muted)
    }

    /// The workspace path with the home folder written as `~`, as the status row shows it.
    public static func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// The clock on the status row, in the local time zone, as `Sat 28 Nov  03:08`.
    public static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE dd MMM  HH:mm"
        return formatter.string(from: date)
    }
}
