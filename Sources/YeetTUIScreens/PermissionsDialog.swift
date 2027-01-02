import Foundation
import YeetCore

/// The Permissions dialog that `/permissions` and the Settings row open over the current tab. It draws the three presets the
/// Rust settings offer: safe, balanced and unlimited, each with its description, and marks the one the saved policy equals.
/// It does not write anything: Enter returns `Outcome.apply(preset)` for the caller to save, and the caller then reloads the
/// dialog with the new policy or shows the failure.
public struct PermissionsDialog: Equatable, Sendable {
    /// What the caller does once the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case apply(SandboxPolicy.Preset)
        /// Reads the saved policy again, as the `r` key does.
        case refresh
    }

    /// One preset row: the preset it applies, and its description.
    struct Row: Equatable {
        let preset: SandboxPolicy.Preset
        let detail: String
    }

    public private(set) var policy: SandboxPolicy
    /// The highlighted preset, kept across a reload.
    public private(set) var selected: SandboxPolicy.Preset = .safe
    /// The status line: the result of the last change, or nil to show the current policy.
    public private(set) var notice: String?

    /// Opens on the preset the saved policy equals, so Enter confirms what is already in force.
    public init(policy: SandboxPolicy) {
        self.policy = policy
        selected = policy.preset ?? .safe
    }

    /// The presets in the Rust order, with the descriptions the Rust toolbar shows.
    static let rows: [Row] = [
        Row(preset: .safe, detail: "strict shell isolation · workspace shell access disabled"),
        Row(preset: .balanced, detail: "sandboxed shell · workspace reads · restricted writes ask first"),
        Row(preset: .unlimited, detail: "normal user authority · approvals handled automatically"),
    ]

    /// The preset name the saved policy equals, or `custom`.
    var currentName: String {
        policy.preset?.rawValue ?? "custom"
    }

    /// Replaces the saved policy after a change, and shows `notice` on the status line.
    public mutating func reload(_ policy: SandboxPolicy, notice: String? = nil) {
        self.policy = policy
        self.notice = notice
    }

    /// Shows an error for the last change.
    public mutating func fail(_ message: String) {
        notice = message
    }

    /// Reads one key. The arrows move, Enter or Space applies the highlighted preset, and `r` asks for a fresh policy.
    public mutating func handle(_ key: ScreenKey) -> Outcome {
        let index = Self.rows.firstIndex { $0.preset == selected } ?? 0
        switch KeyboardLayout.command(key) {
        case .escape:
            return .close
        case .up, .character("k"), .wheelUp:
            selected = Self.rows[max(index - 1, 0)].preset
        case .down, .character("j"), .wheelDown:
            selected = Self.rows[min(index + 1, Self.rows.count - 1)].preset
        case .enter, .character(" "):
            notice = nil
            return .apply(selected)
        case .character("r"):
            return .refresh
        default:
            break
        }
        return .keep
    }

    /// The list rows: each preset's name line, then its description wrapped under it, so every word of it reads at any width.
    /// A preset's rows are highlighted together.
    static func listLines(current: SandboxPolicy.Preset?, selected: SandboxPolicy.Preset, width: Int) -> [(text: String, selected: Bool)] {
        var lines: [(text: String, selected: Bool)] = []
        for entry in rows {
            let isSelected = entry.preset == selected
            let marker = isSelected ? "▸ " : "  "
            let name = entry.preset.rawValue.capitalized.padding(toLength: 12, withPad: " ", startingAt: 0)
            let state = entry.preset == current ? "current" : ""
            lines.append((marker + name + state, isSelected))
            for detail in ScreenText.wrap(entry.detail, width: max(width - 4, 1)) {
                lines.append(("    " + detail, isSelected))
            }
        }
        return lines
    }

    /// Paints the dialog over `canvas`, as tall as its content up to the window and centred. The modal's cells are cleared
    /// first, so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        let frame = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 84, percentY: 100)
        let contentX = frame.x + 2
        let contentWidth = frame.width - 4
        let list = Self.listLines(current: policy.preset, selected: selected, width: contentWidth)
        let status = ScreenText.wrap(notice ?? "Presets replace the whole sandbox policy in .yeet/sandbox.json", width: contentWidth)
        // Top border, the current line, the list, a blank row, the status and the bottom border.
        // Every preset must be reachable, so the box grows to its content and only a window shorter than that cuts it.
        let height = min(frame.height, list.count + status.count + 4)
        let box = SessionsDialog.Box(x: frame.x, y: (canvas.height - height) / 2, width: frame.width, height: height)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Sandbox & permissions ",
            hint: " ↑/↓ move · Enter apply · r refresh · Esc close ")

        Self.write(
            "Current: \(currentName)", row: top + 1, column: contentX, width: contentWidth,
            style: ScreenLine.Style(.accent, bold: true), into: &canvas)
        let statusTop = bottom - status.count
        var row = top + 2
        for line in list where row < statusTop - 1 {
            if line.selected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            Self.write(
                line.text, row: row, column: contentX, width: contentWidth,
                style: line.selected ? .selected : .plain, into: &canvas)
            row += 1
        }
        for (offset, text) in status.enumerated() where statusTop + offset < bottom {
            Self.write(
                text, row: statusTop + offset, column: contentX, width: contentWidth,
                style: notice == nil ? .muted : .bold, into: &canvas)
        }
    }

    /// The screen cells of the preset row under the pointer, if the pointer is on a listed preset.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (preset: SandboxPolicy.Preset, columns: Range<Int>)? {
        let frame = SessionsDialog.Box.modal(width: width, height: height, percentX: 84, percentY: 100)
        let contentX = frame.x + 2
        let contentWidth = frame.width - 4
        let list = Self.listLines(current: policy.preset, selected: selected, width: contentWidth)
        let status = ScreenText.wrap(notice ?? "Presets replace the whole sandbox policy in .yeet/sandbox.json", width: contentWidth)
        let boxHeight = min(frame.height, list.count + status.count + 4)
        let box = SessionsDialog.Box(x: frame.x, y: (height - boxHeight) / 2, width: frame.width, height: boxHeight)
        guard box.width >= 6, box.height >= 6, column >= contentX, column < contentX + contentWidth else { return nil }
        let statusTop = box.y + box.height - 1 - status.count
        let firstRow = box.y + 2
        let drawn = min(list.count, max(0, statusTop - 1 - firstRow))
        var presets: [SandboxPolicy.Preset] = []
        for entry in Self.rows {
            presets.append(entry.preset)
            presets += Array(repeating: entry.preset, count: ScreenText.wrap(entry.detail, width: max(contentWidth - 4, 1)).count)
        }
        let index = row - firstRow
        guard index >= 0, index < drawn, presets.indices.contains(index) else { return nil }
        return (presets[index], contentX..<(contentX + contentWidth))
    }

    /// A click on a listed preset selects it, for the caller to apply as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.preset
        return true
    }

    /// The cells of the preset row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    /// Writes `text` clipped to `width`, starting at `column`.
    private static func write(
        _ text: String, row: Int, column: Int, width: Int, style: ScreenLine.Style, into canvas: inout ScreenCanvas
    ) {
        canvas.write(ScreenText.fit(text, width), row: row, column: column, style: style, maxWidth: width)
    }
}
