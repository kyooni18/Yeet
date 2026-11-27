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

/// The Home screen: the workspace overview over the rail of recent sessions, as the Rust Home view shows them. The screen
/// holds no terminal state. A key changes it, and the caller redraws the lines it returns.
public struct HomeScreen: Equatable, Sendable {
    /// The hint line under the body.
    public static let footer = "↑↓/jk select  q quit"

    public let workspaceName: String
    /// The sessions of this workspace, newest first, as `SessionStore.list` returns them.
    public let sessions: [SessionSummary]
    /// Why the sessions could not be listed. The rail is replaced by this message.
    public let loadError: String?
    /// The index of the highlighted session, or `nil` when there is none.
    public private(set) var selection: Int?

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

    /// Moves the highlight by `delta` rows and stops at the first and the last session.
    public mutating func move(by delta: Int) {
        guard let selection else { return }
        self.selection = min(max(selection + delta, 0), sessions.count - 1)
    }

    /// The body lines for a body `width` columns wide and `height` rows tall. The rail scrolls to keep the highlight in
    /// view. `now` dates the relative ages.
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
            lines.append(ScreenLine(Self.fit("Failed: \(loadError)", width)))
        } else if sessions.isEmpty {
            lines.append(ScreenLine("No recent objects"))
        } else {
            let capacity = max(0, rows - lines.count)
            let start = visibleStart(capacity: capacity)
            let end = min(sessions.count, start + capacity)
            for index in start..<end {
                lines.append(sessionLine(index, width: width, now: now))
            }
        }
        return Array(lines.prefix(rows))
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
        let title = Self.fit(session.title, max(0, width - marker.count - age.count - 1))
        let gap = max(1, width - marker.count - title.count - age.count)
        let text = Self.fit(marker + title + String(repeating: " ", count: gap) + age, width)
        return ScreenLine(text, index == selection ? .selected : .plain)
    }

    /// `text` clipped to `width` characters. A clipped text ends with an ellipsis.
    private static func fit(_ text: String, _ width: Int) -> String {
        guard width > 0 else { return "" }
        guard text.count > width else { return text }
        return String(text.prefix(width - 1)) + "…"
    }
}
