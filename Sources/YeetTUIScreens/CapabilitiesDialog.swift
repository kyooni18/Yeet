import Foundation
import YeetCore

/// The Capabilities dialog that `/capabilities` and the Settings row open over the current tab. It lists the built-in
/// capabilities of the Rust catalog. The core ones are always on; the optional ones toggle. It does not write anything:
/// Enter returns `Outcome.toggle` for the caller to save into the project settings, then reloads the dialog.
public struct CapabilitiesDialog: Equatable, Sendable {
    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case toggle(id: String, enabled: Bool)
        /// Reads the saved capabilities again, as the `r` key does.
        case refresh
    }

    /// One built-in capability row.
    public struct Item: Equatable, Sendable {
        public let id: String
        public let name: String
        public let detail: String
        /// Core capabilities are always on, so they cannot be toggled.
        public let isCore: Bool
        public let enabled: Bool
    }

    /// The built-in capabilities in the Rust catalog order, with a short description for each row.
    public static let catalog: [(id: String, name: String, detail: String)] = [
        ("builtin:file-read", "File Read", "read UTF-8 files"),
        ("builtin:file-write", "File Write", "create, edit, move, or delete files"),
        ("builtin:workspace-search", "Workspace Search", "search workspace source"),
        ("builtin:code-symbols", "Code Symbols", "find declarations and references"),
        ("builtin:shell", "Shell", "run commands in the sandbox"),
        ("builtin:memory", "Memory", "save and recall workspace knowledge"),
        ("builtin:computer-use", "Computer Use", "control native desktop apps"),
        ("builtin:document-read", "Document Read", "extract PDF, DOCX, and sheet text"),
        ("builtin:data-analysis", "Data Analysis", "summaries and aggregates for local data"),
    ]

    public private(set) var items: [Item]
    /// The highlighted row, kept across a reload.
    public private(set) var selected = 0
    /// The status line: the result of the last change, or nil to show the default line.
    public private(set) var notice: String?

    public init(disabled: [String]) {
        items = Self.items(disabled: disabled)
    }

    static func items(disabled: [String]) -> [Item] {
        catalog.map { entry in
            let isCore = ProjectCapabilities.isPermanentCore(entry.id)
            return Item(
                id: entry.id, name: entry.name, detail: entry.detail, isCore: isCore,
                enabled: isCore || !disabled.contains(entry.id))
        }
    }

    /// Replaces the rows after a change, and shows `notice` on the status line.
    public mutating func reload(disabled: [String], notice: String? = nil) {
        items = Self.items(disabled: disabled)
        self.notice = notice
    }

    /// Shows an error for the last change.
    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Reads one key. The arrows move, Enter or Space toggles the highlighted optional row, and `r` asks for a fresh list.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch key {
        case .escape:
            return .close
        case .up, .character("k"):
            selected = max(selected - 1, 0)
        case .down, .character("j"):
            selected = min(selected + 1, items.count - 1)
        case .enter, .character(" "):
            let item = items[selected]
            if item.isCore {
                notice = "\(item.name) is always on."
                return .keep
            }
            notice = nil
            return .toggle(id: item.id, enabled: !item.enabled)
        case .character("r"):
            return .refresh
        default:
            break
        }
        return .keep
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 84, percentY: 60)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: .plain)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Capabilities · built-in ",
            hint: " ↑/↓ navigate · Enter toggle · r refresh · Esc close ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        var row = top + 2
        Self.write(
            "Built-in capabilities for this project", row: top + 1, column: contentX, width: contentWidth,
            style: ScreenLine.Style(.accent, bold: true), into: &canvas)
        for (index, item) in items.enumerated() where row < bottom - 1 {
            let isSelected = index == selected
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let marker = isSelected ? "▸ " : "  "
            let name = item.name.padding(toLength: 20, withPad: " ", startingAt: 0)
            let state = item.isCore ? "always on" : (item.enabled ? "on" : "off")
            let line = marker + name + state.padding(toLength: 10, withPad: " ", startingAt: 0) + " · " + item.detail
            let style = isSelected ? ScreenLine.Style.selected : ScreenLine.Style.plain
            Self.write(line, row: row, column: contentX, width: contentWidth, style: style, into: &canvas)
            row += 1
        }

        let status = notice ?? "Toggles save to project settings. Swift tools do not enforce them yet."
        Self.write(
            status, row: bottom - 1, column: contentX, width: contentWidth,
            style: notice == nil ? .muted : .bold, into: &canvas)
    }

    /// Writes `text` clipped to `width`, starting at `column`.
    private static func write(
        _ text: String, row: Int, column: Int, width: Int, style: ScreenLine.Style, into canvas: inout ScreenCanvas
    ) {
        canvas.write(ScreenText.fit(text, width), row: row, column: column, style: style, maxWidth: width)
    }
}
