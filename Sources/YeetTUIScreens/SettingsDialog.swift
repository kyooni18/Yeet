import Foundation
import YeetCore

/// The Settings dialog that `/settings` opens over the current tab. It draws the Rust `draw_settings` view: sections of controls,
/// each with its value and a detail line, and a status line at the foot. The runtime controls it changes are the appearance, the
/// dark and light themes, the reasoning level, OpenAI Flex and the current model's context window. It does not write anything:
/// each change comes back as an `Outcome.apply` for the caller to persist, and the caller then reloads the snapshot or reports
/// the failure.
public struct SettingsDialog: Equatable, Sendable {
    /// The values the dialog shows, read from the config and the project settings by the caller.
    public struct Snapshot: Equatable, Sendable {
        /// `auto`, `light` or `dark`.
        public var appearance: String
        public var themeDark: String
        public var themeLight: String
        /// Nil when no reasoning level is saved.
        public var reasoning: String?
        public var openAIFlex: Bool
        /// Whether an OpenAI key is saved or in the environment. OpenAI Flex needs it, as Rust needs an authenticated OpenAI provider.
        public var openAIKeyAvailable: Bool
        /// Nil when no model is selected. The Model and Reasoning rows still show, and the context window row is hidden.
        public var model: String?
        public var contextLengthOverride: UInt64?

        public init(
            appearance: String, themeDark: String, themeLight: String, reasoning: String?, openAIFlex: Bool,
            openAIKeyAvailable: Bool, model: String?, contextLengthOverride: UInt64?
        ) {
            self.appearance = appearance
            self.themeDark = themeDark
            self.themeLight = themeLight
            self.reasoning = reasoning
            self.openAIFlex = openAIFlex
            self.openAIKeyAvailable = openAIKeyAvailable
            self.model = model
            self.contextLengthOverride = contextLengthOverride
        }
    }

    /// One change the caller persists. `contextLength(nil)` returns the window to automatic.
    public enum Change: Equatable, Sendable {
        case appearance(String)
        case theme(mode: String, value: String)
        case openAIFlex(Bool)
        case contextLength(UInt64?)
    }

    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case apply(Change)
        /// Reads the snapshot again, as the `r` key does.
        case refresh
        case openPermissions
        case openCapabilities
        case openReasoning
        case openModels
        case openAuthentication
        case openCustomProviders
        case openMemories
    }

    /// One control row: its id, its label and value, the detail after the value, and how it reacts to Enter.
    struct Control: Equatable {
        enum Kind: Equatable {
            case choice, toggle, editor, navigation
        }

        let id: String
        let icon: String
        let label: String
        let value: String
        let detail: String
        let kind: Kind
        let enabled: Bool
    }

    /// A labelled group of controls, drawn with its label as a muted heading row.
    struct Section: Equatable {
        let label: String
        let controls: [Control]
    }

    /// A text edit in progress on a theme or the context window.
    struct Editor: Equatable {
        let id: String
        var text: String
    }

    public private(set) var snapshot: Snapshot
    /// The control the highlight is on. It is kept by id across a reload, as Rust keeps the selection.
    public private(set) var selectedID: String = "appearance"
    /// The status line: an error from the last change, or nil to show the subtitle.
    public private(set) var notice: String?
    private(set) var editor: Editor?

    public init(snapshot: Snapshot) {
        self.snapshot = snapshot
    }

    /// Every section the snapshot shows, in the Rust order: appearance, runtime, model and advanced.
    var sections: [Section] {
        var sections: [Section] = [
            Section(label: "Appearance", controls: [
                Control(id: "appearance", icon: "◐", label: "Appearance", value: Self.appearanceLabel(snapshot.appearance),
                        detail: "Choose application appearance", kind: .choice, enabled: true),
                Control(id: "theme_dark", icon: "◐", label: "Dark theme", value: snapshot.themeDark,
                        detail: "Built-in name or JSON/Lua theme path", kind: .editor, enabled: true),
                Control(id: "theme_light", icon: "◐", label: "Light theme", value: snapshot.themeLight,
                        detail: "Built-in name or JSON/Lua theme path", kind: .editor, enabled: true),
            ]),
            Section(label: "Runtime", controls: [
                Control(id: "openai_flex", icon: "⚙", label: "OpenAI Flex",
                        value: snapshot.openAIFlex ? "on" : "off",
                        detail: flexAvailable ? "Use flex processing when available"
                            : "Requires OpenAI API billing authentication",
                        kind: .toggle, enabled: flexAvailable),
            ]),
        ]
        var model: [Control] = [
            Control(id: "model", icon: "◇", label: "Model", value: snapshot.model ?? "not selected",
                    detail: "Persistent default", kind: .navigation, enabled: true),
            Control(id: "reasoning", icon: "∴", label: "Reasoning", value: snapshot.reasoning ?? "auto",
                    detail: "Persistent default", kind: .navigation, enabled: true),
        ]
        if snapshot.model != nil {
            model.append(Control(id: "context_length", icon: "▤", label: "Context window",
                                 value: snapshot.contextLengthOverride.map(String.init) ?? "auto",
                                 detail: "Current-model override; auto uses the model default", kind: .editor, enabled: true))
        }
        sections.append(Section(label: "Model", controls: model))
        sections.append(Section(label: "Advanced", controls: [
            Control(id: "permissions", icon: "⚙", label: "Sandbox & permissions", value: "open",
                    detail: "Open detailed controls", kind: .navigation, enabled: true),
            Control(id: "memories", icon: "◈", label: "Manage memories", value: "open",
                    detail: "Open detailed controls", kind: .navigation, enabled: true),
            Control(id: "auth", icon: "●", label: "Authentication", value: "open",
                    detail: "Open detailed controls", kind: .navigation, enabled: true),
            Control(id: "providers", icon: "≡", label: "Custom providers", value: "open",
                    detail: "Open detailed controls", kind: .navigation, enabled: true),
            Control(id: "capabilities", icon: "±", label: "Manage capabilities", value: "open",
                    detail: "Open detailed controls", kind: .navigation, enabled: true),
        ]))
        return sections
    }

    /// The controls the highlight moves over, in the order they are drawn.
    var controls: [Control] { sections.flatMap(\.controls) }

    /// OpenAI Flex is offered only for an OpenAI model with an OpenAI key, as the Rust view requires an authenticated OpenAI provider.
    private var flexAvailable: Bool {
        (snapshot.model?.hasPrefix("openai/") ?? false) && snapshot.openAIKeyAvailable
    }

    /// Replaces the snapshot after a change, closes any edit, and shows `notice` on the status line.
    public mutating func reload(_ snapshot: Snapshot, notice: String? = nil) {
        self.snapshot = snapshot
        editor = nil
        self.notice = notice
        if !controls.contains(where: { $0.id == selectedID }) {
            selectedID = controls.first?.id ?? ""
        }
    }

    /// Shows an error for the last change. An edit stays open, so the value can be corrected.
    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Reads one key. While an edit is open, typing changes its text and Enter submits it. Otherwise the arrows move, Enter or
    /// Space changes or opens the highlighted control, and `r` asks for a fresh snapshot.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        if editor != nil {
            return handleEdit(key)
        }
        let list = controls
        let index = list.firstIndex { $0.id == selectedID } ?? 0
        // No edit is open: a jamo reads as the letter on its key. While editing (above) it is typed instead.
        switch KeyboardLayout.command(key) {
        case .escape:
            return .close
        case .up, .character("k"), .wheelUp:
            moveSelection(to: max(index - 1, 0))
        case .down, .character("j"), .wheelDown:
            moveSelection(to: min(index + 1, list.count - 1))
        case .enter, .character(" "):
            guard index < list.count else { return .keep }
            return activate(list[index])
        case .character("r"):
            return .refresh
        default:
            break
        }
        return .keep
    }

    private mutating func moveSelection(to index: Int) {
        let list = controls
        guard list.indices.contains(index) else { return }
        selectedID = list[index].id
    }

    /// The effect of Enter or Space on one control: a choice steps to its next value, a toggle flips, an editor opens with its
    /// current value, and a navigation row opens its dialog.
    private mutating func activate(_ control: Control) -> Outcome {
        guard control.enabled else { return .keep }
        notice = nil
        switch control.id {
        case "appearance":
            return .apply(.appearance(Self.next(snapshot.appearance, in: ["auto", "light", "dark"])))
        case "reasoning":
            return .openReasoning
        case "model":
            return .openModels
        case "auth":
            return .openAuthentication
        case "providers":
            return .openCustomProviders
        case "memories":
            return .openMemories
        case "openai_flex":
            return .apply(.openAIFlex(!snapshot.openAIFlex))
        case "theme_dark":
            editor = Editor(id: control.id, text: snapshot.themeDark)
        case "theme_light":
            editor = Editor(id: control.id, text: snapshot.themeLight)
        case "context_length":
            editor = Editor(id: control.id, text: snapshot.contextLengthOverride.map(String.init) ?? "auto")
        case "permissions":
            return .openPermissions
        case "capabilities":
            return .openCapabilities
        default:
            break
        }
        return .keep
    }

    /// Keys while an edit is open. Enter submits, Esc cancels, and the rest edit the text.
    private mutating func handleEdit(_ key: ScreenKey) -> Outcome {
        switch key {
        case .escape:
            editor = nil
            notice = nil
        case .enter:
            return submit()
        case .backspace:
            if editor?.text.isEmpty == false { editor?.text.removeLast() }
        case .clearLine:
            editor?.text = ""
        case .character(let character):
            editor?.text.append(character)
        default:
            break
        }
        return .keep
    }

    /// Checks the edited value and returns the change, or shows why it cannot be saved and keeps the edit open.
    private mutating func submit() -> Outcome {
        guard let edit = editor else { return .keep }
        let text = edit.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch edit.id {
        case "theme_dark", "theme_light":
            guard !text.isEmpty else {
                notice = "Theme name or path cannot be empty"
                return .keep
            }
            return .apply(.theme(mode: edit.id == "theme_dark" ? "dark" : "light", value: text))
        case "context_length":
            guard snapshot.model != nil else {
                notice = "Select a model before setting its context window"
                return .keep
            }
            if text.isEmpty || text.lowercased() == "auto" || text.lowercased() == "reset" {
                return .apply(.contextLength(nil))
            }
            do {
                return .apply(.contextLength(try ConfigStore.parseContextLength(text)))
            } catch let error as ConfigError {
                notice = error.message
            } catch {
                notice = String(describing: error)
            }
            return .keep
        default:
            return .keep
        }
    }

    /// The value after `current` in `values`, wrapping to the first. A value not in the list starts at the first.
    static func next(_ current: String, in values: [String]) -> String {
        guard let index = values.firstIndex(of: current) else { return values[0] }
        return values[(index + 1) % values.count]
    }

    static func appearanceLabel(_ value: String) -> String {
        switch value {
        case "light": "Light"
        case "dark": "Dark"
        default: "Auto"
        }
    }

    /// Paints the dialog over `canvas`. The modal's cells are cleared first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        // The box is as tall as every row needs (the frame, the list rows and the status rows), within the same cap as before,
        // so a short list does not open a box of empty rows. The status rows come from the width, which the height does not change.
        let all = controls
        let capped = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 84, percentY: 72)
        let contentWidth = capped.width - 4
        // Two status rows are kept whenever some control's detail is wider than the content, so the list does not change
        // height as the highlight moves; a longer detail wraps onto the second row.
        let longestDetail = all.map { ScreenText.columns(of: $0.detail) }.max() ?? 0
        let statusRows = longestDetail > contentWidth ? 2 : 1
        let rows = rowsForDrawing()
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 84, percentY: 72, rows: rows.count + statusRows + 2)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        // The content sits inside the border and one column of padding on each side. The status line is the row above the
        // bottom border, and the list fills the rows above it.
        let contentX = box.x + 2
        let contentRight = contentX + contentWidth
        let listTop = top + 1
        let listBottom = bottom - 1 - statusRows
        let listHeight = listBottom - listTop + 1

        // The highlighted control's place among all controls, in the heading, so a scrolled list still says where it is.
        let focused = all.first { $0.id == selectedID }
        let place = "\((all.firstIndex { $0.id == selectedID } ?? 0) + 1)/\(all.count)"
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Settings · Runtime controls · \(place) ",
            hint: SessionsDialog.hint(
                ["↑/↓ navigate", "Enter change/open", "r refresh"], close: "Esc close", width: box.width - 3))

        let selectedRow = rows.firstIndex { $0.selected } ?? 0
        // The list scrolls the least it can to keep the highlighted row on screen.
        var offset = 0
        while offset < selectedRow, selectedRow - offset + 1 > listHeight {
            offset += 1
        }
        var row = listTop
        for entry in rows[offset...] {
            guard row <= listBottom else { break }
            if entry.selected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            // The detail follows the value only when the whole sentence fits; the highlighted one is on the status line.
            var pieces = entry.pieces
            if let detail = entry.detail {
                let used = pieces.reduce(0) { $0 + ScreenText.columns(of: $1.text) }
                if used + ScreenText.columns(of: detail.text) <= contentWidth {
                    pieces.append(detail)
                }
            }
            var column = contentX
            for piece in pieces {
                column = Self.put(
                    piece.text, row: row, column: column, style: entry.selected ? .selected : piece.style,
                    limit: contentRight, into: &canvas)
            }
            row += 1
        }
        // A scrolled list says so in the padding column beside its edge: ▲ when rows are hidden above, ▼ when below.
        let cueColumn = box.x + box.width - 2
        if offset > 0 { canvas.write("▲", row: listTop, column: cueColumn, style: .muted) }
        if offset + (row - listTop) < rows.count {
            canvas.write("▼", row: listBottom, column: cueColumn, style: .muted)
        }

        // The status line is the notice, or the highlighted control's full detail.
        let status = ScreenText.wrap(notice ?? focused?.detail ?? "", width: contentWidth)
        for position in 0..<statusRows where position < status.count {
            canvas.write(
                status[position], row: bottom - statusRows + position, column: contentX,
                style: notice == nil ? .muted : .bold, maxWidth: contentWidth)
        }
    }

    /// One drawn row: its pieces, its detail (drawn only when it fits), the control it selects (nil for a section heading),
    /// and whether the highlight is on it.
    private struct Row {
        let pieces: [Piece]
        let detail: Piece?
        let selected: Bool
        let control: String?
    }

    /// A styled run of text in a row.
    private struct Piece {
        let text: String
        let style: ScreenLine.Style
    }

    /// The rows the list draws: each section's heading, then its controls, with the highlight on the selected control.
    private func rowsForDrawing() -> [Row] {
        var rows: [Row] = []
        for section in sections {
            // Section labels are quiet uppercase rules, as the read-only section windows and the Files inspector draw them.
            rows.append(Row(pieces: [Piece(text: section.label.uppercased(), style: Style.muted)], detail: nil,
                            selected: false, control: nil))
            for control in section.controls {
                let selected = control.id == selectedID
                let shownValue = editor?.id == control.id ? (editor?.text ?? "") + "▏" : control.value
                let labelStyle = control.enabled ? ScreenLine.Style.bold : ScreenLine.Style(.muted, bold: true)
                let valueStyle = control.enabled ? ScreenLine.Style(.accent) : ScreenLine.Style(.muted)
                // The Rust row is `{icon} {label:<22}`, so the label column is 24 wide with the icon.
                let label = (control.icon + " " + control.label).padding(toLength: 24, withPad: " ", startingAt: 0)
                rows.append(Row(
                    pieces: [
                        Piece(text: selected ? "▸ " : "  ", style: .plain),
                        Piece(text: label, style: labelStyle),
                        Piece(text: shownValue, style: valueStyle),
                    ],
                    detail: Piece(text: " · " + control.detail, style: Style.muted),
                    selected: selected, control: control.id))
            }
        }
        return rows
    }

    /// The screen cells of the control row under the pointer: its control index and the cells it fills. Nil while an edit
    /// is open, over a section heading, or outside the list.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        guard editor == nil else { return nil }
        let all = controls
        let capped = SessionsDialog.Box.modal(width: width, height: height, percentX: 84, percentY: 72)
        let contentWidth = capped.width - 4
        let longestDetail = all.map { ScreenText.columns(of: $0.detail) }.max() ?? 0
        let statusRows = longestDetail > contentWidth ? 2 : 1
        let rows = rowsForDrawing()
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 84, percentY: 72, rows: rows.count + statusRows + 2)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let contentX = box.x + 2
        let contentRight = contentX + contentWidth
        guard column >= contentX, column < contentRight else { return nil }
        let listTop = box.y + 1
        let listBottom = box.y + box.height - 2 - statusRows
        let listHeight = listBottom - listTop + 1
        let selectedRow = rows.firstIndex { $0.selected } ?? 0
        var offset = 0
        while offset < selectedRow, selectedRow - offset + 1 > listHeight { offset += 1 }
        let drawn = row - listTop + offset
        guard row >= listTop, row <= listBottom, rows.indices.contains(drawn),
              let id = rows[drawn].control, let index = all.firstIndex(where: { $0.id == id }) else { return nil }
        return (index, contentX..<contentRight)
    }

    /// A click on a control row selects it, for the caller to activate as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        moveSelection(to: hit.index)
        return true
    }

    /// The cells of the control row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    private typealias Style = ScreenLine.Style

    /// Writes `text` at `column` clipped to `limit`, and returns the column after it.
    @discardableResult
    private static func put(
        _ text: String, row: Int, column: Int, style: ScreenLine.Style, limit: Int, into canvas: inout ScreenCanvas
    ) -> Int {
        canvas.write(text, row: row, column: column, style: style, maxWidth: max(0, limit - column))
        return column + ScreenText.columns(of: text)
    }
}
