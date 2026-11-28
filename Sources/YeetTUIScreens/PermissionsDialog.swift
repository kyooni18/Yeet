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

    public init(policy: SandboxPolicy) {
        self.policy = policy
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
        switch key {
        case .escape:
            return .close
        case .up, .character("k"):
            selected = Self.rows[max(index - 1, 0)].preset
        case .down, .character("j"):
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
            into: &canvas, box: box, heading: " Sandbox & permissions ",
            hint: " ↑/↓ navigate · Enter apply preset · r refresh · Esc close ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let listTop = top + 2
        var row = listTop
        Self.write(
            "Current: \(currentName)", row: top + 1, column: contentX, width: contentWidth,
            style: ScreenLine.Style(.accent, bold: true), into: &canvas)
        for entry in Self.rows where row < bottom - 1 {
            let isSelected = entry.preset == selected
            let isCurrent = entry.preset == policy.preset
            if isSelected {
                canvas.fill(row: row, column: contentX, width: contentWidth, style: .selected)
            }
            let marker = isSelected ? "▸ " : "  "
            let name = entry.preset.rawValue.capitalized.padding(toLength: 12, withPad: " ", startingAt: 0)
            let state = isCurrent ? "current" : ""
            let style = isSelected ? ScreenLine.Style.selected : ScreenLine.Style.plain
            let line = marker + name + state.padding(toLength: 10, withPad: " ", startingAt: 0) + " · " + entry.detail
            Self.write(line, row: row, column: contentX, width: contentWidth, style: style, into: &canvas)
            row += 1
        }

        let status = notice ?? "Presets replace the whole sandbox policy in .yeet/sandbox.json"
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
