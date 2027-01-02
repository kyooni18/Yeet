import Foundation
import YeetCore

/// The Capabilities dialog that `/capabilities` and the Settings row open over the current tab. It lists the built-in
/// capabilities of the Rust catalog, then the skills. Each one toggles on and off, and a
/// skill toggles between lazy (found on demand) and attached (its instructions sent every turn). It does not write anything:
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
        /// On for a built-in; attached for a skill.
        public let enabled: Bool
        public var isSkill: Bool { id.hasPrefix("skill:") }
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

    /// The skills shown below the built-ins, as name and description.
    public private(set) var skills: [(name: String, description: String)] = []

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items && lhs.selected == rhs.selected && lhs.notice == rhs.notice
    }

    public init(disabled: [String], attached: [String] = [], skills: [(name: String, description: String)] = []) {
        self.skills = skills
        items = Self.items(disabled: disabled, attached: attached, skills: skills)
    }

    static func items(disabled: [String], attached: [String], skills: [(name: String, description: String)]) -> [Item] {
        let builtins = catalog.map { entry in
            Item(id: entry.id, name: entry.name, detail: entry.detail, enabled: !disabled.contains(entry.id))
        }
        return builtins + skills.map { skill in
            Item(id: "skill:\(skill.name)", name: skill.name, detail: skill.description,
                 enabled: attached.contains("skill:\(skill.name)"))
        }
    }

    /// Replaces the rows after a change, and shows `notice` on the status line.
    public mutating func reload(disabled: [String], attached: [String] = [], notice: String? = nil) {
        items = Self.items(disabled: disabled, attached: attached, skills: skills)
        self.notice = notice
    }

    /// Shows an error for the last change.
    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Reads one key. The arrows move, Enter or Space toggles the highlighted row, and `r` asks for a fresh list.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch KeyboardLayout.command(key) {
        case .escape:
            return .close
        case .up, .character("k"), .wheelUp:
            selected = max(selected - 1, 0)
        case .down, .character("j"), .wheelDown:
            selected = min(selected + 1, items.count - 1)
        case .enter, .character(" "):
            let item = items[selected]
            notice = nil
            return .toggle(id: item.id, enabled: !item.enabled)
        case .character("r"):
            return .refresh
        default:
            break
        }
        return .keep
    }

    /// The box and rows the draw and the pointer hit-test share, so both always agree.
    private struct Drawn {
        let box: SessionsDialog.Box
        let lines: [String]
        let contentX: Int
        let contentWidth: Int
        let row: Int
        let listEnd: Int
        let first: Int
        let detailTop: Int
        let shownDetail: Int
        let statusTop: Int
        let status: [String]
        let detailRows: Int
    }

    private func drawnLayout(width: Int, height: Int) -> Drawn? {
        let widthBox = SessionsDialog.Box.modal(width: width, height: height, percentX: 84, percentY: 80)
        let contentWidth = max(widthBox.width - 4, 1)
        let lines = items.enumerated().map { index, item in Self.line(item, selected: index == selected) }
        // A detail that its row cuts is repeated in full under the list for the highlighted row. The room is reserved for
        // the longest one, so the box does not change height as the highlight moves.
        let cut = lines.contains { ScreenText.columns(of: $0) > contentWidth }
        let detailRows = cut ? items.map { Self.detail($0.detail, width: contentWidth).count }.max() ?? 0 : 0
        let footers = [
            "Toggles save to project settings and apply from the next turn.",
            "Attached skills send their instructions every turn; lazy ones are found on demand.",
        ]
        let isSkill = items.indices.contains(selected) && items[selected].isSkill
        let status = ScreenText.wrap(notice ?? footers[isSkill ? 1 : 0], width: contentWidth)
        let statusRows = max(status.count, (skills.isEmpty ? [footers[0]] : footers)
            .map { ScreenText.wrap($0, width: contentWidth).count }.max() ?? 1)
        // A blank row sets the repeated detail apart from the list.
        let gap = detailRows > 0 ? 1 : 0
        // The frame, the heading, one row per item, then the detail and the status.
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 84, percentY: 80,
            rows: items.count + gap + detailRows + statusRows + 3)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let top = box.y
        let bottom = box.y + box.height - 1
        let contentX = box.x + 2
        let row = top + 2
        let statusTop = max(bottom - statusRows, row + 1)
        // When the list does not fit, it takes the rows the highlighted detail leaves unused; on a short window it keeps
        // at least five rows and the repeated detail gives way.
        let room = statusTop - row
        let needed = detailRows > 0 && items.indices.contains(selected)
            ? Self.detail(items[selected].detail, width: contentWidth).count : 0
        let shownDetail = min(detailRows, max(min(needed, room - 5 - gap), room - items.count - gap, 1))
        let detailTop = statusTop - (detailRows > 0 ? shownDetail : 0)
        let listEnd = max(detailTop - (room >= 7 ? gap : 0), row + 1)
        let visible = listEnd - row
        let first = max(0, selected - visible + 1)
        return Drawn(box: box, lines: lines, contentX: contentX, contentWidth: contentWidth, row: row, listEnd: listEnd,
                     first: first, detailTop: detailTop, shownDetail: shownDetail, statusTop: statusTop, status: status,
                     detailRows: detailRows)
    }

    /// The screen cells of the capability row under the pointer.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        guard let layout = drawnLayout(width: width, height: height) else { return nil }
        guard column >= layout.contentX, column < layout.contentX + layout.contentWidth else { return nil }
        let index = layout.first + row - layout.row
        guard row >= layout.row, row < layout.listEnd, items.indices.contains(index) else { return nil }
        return (index, layout.contentX..<(layout.contentX + layout.contentWidth))
    }

    /// A click on a capability row selects it, for the caller to toggle as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.index
        return true
    }

    /// The cells of the capability row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        guard let layout = drawnLayout(width: canvas.width, height: canvas.height) else { return }
        let box = layout.box
        let top = box.y
        let bottom = box.y + box.height - 1
        let contentX = layout.contentX
        let contentWidth = layout.contentWidth
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }

        let visible = layout.listEnd - layout.row
        let position = items.count > visible ? "\(selected + 1) of \(items.count) " : ""
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Capabilities \(position)",
            hint: SessionsDialog.hint(["↑/↓ select", "Enter toggle", "r refresh"], close: "Esc close", width: box.width - 3))
        Self.write(
            "Built-in capabilities and skills for this project", row: top + 1, column: contentX, width: contentWidth,
            style: ScreenLine.Style(.accent, bold: true), into: &canvas)
        // Scrolls so the highlighted row stays visible when the skills overflow the frame.
        var row = layout.row
        for (index, line) in layout.lines.enumerated() where index >= layout.first && row < layout.listEnd {
            let isSelected = index == selected
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let style = isSelected ? ScreenLine.Style.selected : ScreenLine.Style.plain
            Self.write(line, row: row, column: contentX, width: contentWidth, style: style, into: &canvas)
            row += 1
        }

        if layout.detailRows > 0, items.indices.contains(selected) {
            for (offset, text) in Self.detail(items[selected].detail, width: contentWidth, limit: layout.shownDetail).enumerated()
            where layout.detailTop + offset > layout.listEnd - 1 && layout.detailTop + offset < layout.statusTop {
                Self.write(
                    text, row: layout.detailTop + offset, column: contentX, width: contentWidth, style: .plain, into: &canvas)
            }
        }
        for (offset, text) in layout.status.enumerated() where layout.statusTop + offset < bottom {
            Self.write(
                text, row: layout.statusTop + offset, column: contentX, width: contentWidth,
                style: notice == nil ? .muted : .bold, into: &canvas)
        }
    }

    private static func line(_ item: Item, selected: Bool) -> String {
        let name = ScreenText.fit(item.name, 17)
        let state = item.isSkill ? (item.enabled ? "attached" : "lazy") : (item.enabled ? "on" : "off")
        return (selected ? "▸ " : "  ") + name + String(repeating: " ", count: max(18 - ScreenText.columns(of: name), 1))
            + state.padding(toLength: 9, withPad: " ", startingAt: 0) + "· " + item.detail
    }

    /// A detail wrapped for the area under the list. A skill's description can be very long, so it stops at `limit` lines.
    private static func detail(_ text: String, width: Int, limit: Int = 4) -> [String] {
        let lines = ScreenText.wrap(text.split(whereSeparator: \.isNewline).joined(separator: " "), width: width)
        guard lines.count > limit else { return lines }
        return Array(lines.prefix(limit - 1)) + [ScreenText.fit(lines[(limit - 1)...].joined(separator: " "), width)]
    }

    /// Writes `text` clipped to `width`, starting at `column`.
    private static func write(
        _ text: String, row: Int, column: Int, width: Int, style: ScreenLine.Style, into canvas: inout ScreenCanvas
    ) {
        canvas.write(ScreenText.fit(text, width), row: row, column: column, style: style, maxWidth: width)
    }
}
