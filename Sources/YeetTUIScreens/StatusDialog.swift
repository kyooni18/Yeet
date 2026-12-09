import Foundation
import YeetCore

/// The Status window that `/status` opens: the session's model, usage, runtime and workspace in titled sections with
/// aligned labels. It reads nothing itself; the caller builds the sections and replaces them while it is open, so the
/// values follow a live run. It changes nothing: Esc, Enter or `q` closes it, `r` asks for a refresh.
public struct StatusDialog: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case refresh
    }

    /// How a value reads: plain, or a state coloured as good, waiting or failed.
    public enum Tone: Equatable, Sendable {
        case plain, muted, good, warning, bad
    }

    public struct Row: Equatable, Sendable {
        public let label: String
        public let value: String
        public let tone: Tone

        public init(_ label: String, _ value: String, tone: Tone = .plain) {
            self.label = label
            self.value = value
            self.tone = tone
        }
    }

    public struct Section: Equatable, Sendable {
        public let title: String
        public let rows: [Row]

        public init(_ title: String, _ rows: [Row]) {
            self.title = title
            self.rows = rows
        }
    }

    public private(set) var sections: [Section]
    /// The index of the first body line shown.
    public private(set) var offset = 0
    /// When the sections were last built, shown in the hint.
    public private(set) var updatedAt: Date

    public init(sections: [Section], updatedAt: Date = Date()) {
        self.sections = sections
        self.updatedAt = updatedAt
    }

    /// Replaces the sections with fresh values, keeping the scroll position inside the new body.
    public mutating func update(_ sections: [Section], at date: Date = Date()) {
        self.sections = sections
        updatedAt = date
        offset = min(offset, max(Self.lineCount(sections) - 1, 0))
    }

    public mutating func handle(_ key: ScreenKey, pageSize: Int = 8) -> Outcome {
        let last = max(Self.lineCount(sections) - 1, 0)
        switch key {
        case .escape, .enter, .character("q"): return .close
        case .character("r"): return .refresh
        case .up, .character("k"), .wheelUp: offset = max(offset - 1, 0)
        case .down, .character("j"), .wheelDown: offset = min(offset + 1, last)
        case .pageUp: offset = max(offset - pageSize, 0)
        case .pageDown: offset = min(offset + pageSize, last)
        case .home, .character("g"): offset = 0
        case .end, .character("G"): offset = last
        default: break
        }
        return .keep
    }

    /// A section is its heading, its rows and a blank line after all but the last.
    static func lineCount(_ sections: [Section]) -> Int {
        sections.reduce(0) { $0 + 1 + $1.rows.count } + max(sections.count - 1, 0)
    }

    private enum Line {
        case heading(String)
        case row(Row)
        case blank
    }

    private var bodyLines: [Line] {
        var lines: [Line] = []
        for (index, section) in sections.enumerated() {
            if index > 0 { lines.append(.blank) }
            lines.append(.heading(section.title))
            lines += section.rows.map(Line.row)
        }
        return lines
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let box = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 70, percentY: 80)
        guard box.width >= 12, box.height >= 6 else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom {
            canvas.fill(row: row, column: box.x, width: box.width, style: .plain)
        }
        let time = Self.clock(updatedAt)
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Status ",
            hint: " ↑/↓ scroll · r refresh · Esc close · updated \(time) ")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let labelWidth = min(
            sections.flatMap(\.rows).map { ScreenText.columns(of: $0.label) }.max() ?? 0,
            max(contentWidth / 3, 8))
        let lines = bodyLines
        var row = top + 2
        for line in lines[min(offset, lines.count)...] where row < bottom {
            switch line {
            case .blank:
                break
            case .heading(let title):
                canvas.write(
                    ScreenText.fit(title.uppercased(), contentWidth), row: row, column: contentX,
                    style: .init(.accent, bold: true), maxWidth: contentWidth)
            case .row(let item):
                let label = ScreenText.fit(item.label, labelWidth)
                canvas.write(label, row: row, column: contentX + 1, style: .muted, maxWidth: labelWidth)
                let valueX = contentX + 1 + labelWidth + 2
                let valueWidth = max(contentX + contentWidth - valueX, 0)
                canvas.write(
                    ScreenText.fit(item.value, valueWidth), row: row, column: valueX,
                    style: Self.style(item.tone), maxWidth: valueWidth)
            }
            row += 1
        }
    }

    static func style(_ tone: Tone) -> ScreenLine.Style {
        switch tone {
        case .plain: return .plain
        case .muted: return .muted
        case .good: return .init(.success)
        case .warning: return .init(.warning)
        case .bad: return .init(.error)
        }
    }

    private static func clock(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
