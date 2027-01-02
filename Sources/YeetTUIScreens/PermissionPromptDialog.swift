import Foundation
import YeetCore

/// The prompt a tool opens when it needs the user's leave to act outside the project or to run a restricted command. It answers
/// the request the broker holds: `y` allows it once, `a` allows that kind of request for the session, and `n` or Esc refuses it.
/// The prompt is shown while the request waits; the caller passes the answer to the broker.
///
/// The user answers for the whole command or path, so none of it is ever cut off: it wraps, and what does not fit in the
/// window scrolls, with the prompt saying how many rows are out of sight.
public struct PermissionPromptDialog: Equatable, Sendable {
    public let request: PermissionRequest
    /// The first body row shown when the body is taller than its room.
    public private(set) var offset = 0

    public init(request: PermissionRequest) {
        self.request = request
    }

    /// The answer for a key, or nil when the key does not answer the prompt.
    public func handle(_ key: ScreenKey) -> PermissionDecision? {
        switch KeyboardLayout.command(key) {
        case .character("y"), .character("Y"): return .once
        case .character("a"), .character("A"): return .session
        case .character("n"), .character("N"), .escape: return .deny
        default: return nil
        }
    }

    /// Scrolls the command or path for a key, on a screen `width` by `height` cells.
    public mutating func scroll(_ key: ScreenKey, width: Int, height: Int) {
        guard let layout = layout(width: width, height: height) else { return }
        let page = max(1, layout.room - 1)
        let target: Int
        switch KeyboardLayout.command(key) {
        case .up, .character("k"): target = layout.offset - 1
        case .down, .character("j"): target = layout.offset + 1
        case .wheelUp: target = layout.offset - 3
        case .wheelDown: target = layout.offset + 3
        case .pageUp: target = layout.offset - page
        case .pageDown, .character(" "): target = layout.offset + page
        case .home: target = 0
        case .end: target = layout.body.count
        default: return
        }
        offset = min(max(target, 0), layout.body.count - layout.room)
    }

    /// The answer hint on the frame's bottom edge, split into its clickable actions. `width` and `height` are the screen's.
    private func answerHints(width: Int, height: Int) -> [(decision: PermissionDecision, columns: Range<Int>)]? {
        guard let layout = layout(width: width, height: height) else { return nil }
        let box = layout.box
        let hints = [" y allow once · a allow for this session · n deny ", " y once · a session · n deny ", " y/a/n "]
        guard let raw = hints.first(where: { ScreenText.columns(of: $0) <= box.width - 2 }) else { return nil }
        let hint = ScreenText.fit(raw, max(box.width - 3, 0))
        let trimmed = hint.trimmingCharacters(in: .whitespaces)
        let pieces = trimmed.contains("·")
            ? trimmed.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) }
            : trimmed.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        var result: [(decision: PermissionDecision, columns: Range<Int>)] = []
        var search = hint.startIndex
        for piece in pieces {
            guard let first = piece.first, let decision = Self.decision(first),
                  let range = hint.range(of: piece, range: search..<hint.endIndex) else { continue }
            let lower = box.x + 1 + ScreenText.columns(of: String(hint[..<range.lowerBound]))
            let upper = box.x + 1 + ScreenText.columns(of: String(hint[..<range.upperBound]))
            result.append((decision, lower..<upper))
            search = range.upperBound
        }
        return result
    }

    private static func decision(_ first: Character) -> PermissionDecision? {
        switch first {
        case "y", "Y": return .once
        case "a", "A": return .session
        case "n", "N": return .deny
        default: return nil
        }
    }

    /// A click on the frame's answer hint returns that answer, as its key does; nil elsewhere.
    public func click(row: Int, column: Int, width: Int, height: Int) -> PermissionDecision? {
        guard let layout = layout(width: width, height: height), row == layout.box.y + layout.box.height - 1,
              let hints = answerHints(width: width, height: height) else { return nil }
        return hints.first { $0.columns.contains(column) }?.decision
    }

    /// The cells of the answer hint under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        guard let layout = layout(width: width, height: height), row == layout.box.y + layout.box.height - 1,
              let hints = answerHints(width: width, height: height) else { return nil }
        return hints.first { $0.columns.contains(column) }?.columns
    }

    /// Paints the prompt over `canvas`, clearing its cells first so the screen behind shows only outside the frame.
    public func draw(into canvas: inout ScreenCanvas) {
        guard let layout = layout(width: canvas.width, height: canvas.height) else { return }
        let box = layout.box
        for row in box.y..<(box.y + box.height) {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        let hints = [" y allow once · a allow for this session · n deny ", " y once · a session · n deny ", " y/a/n "]
        SessionsDialog.drawFrame(
            into: &canvas, box: box, heading: " Permission needed ",
            hint: hints.first { ScreenText.columns(of: $0) <= box.width - 2 } ?? "")

        let contentX = box.x + 2
        let contentWidth = box.width - 4
        var row = box.y + layout.topPadding + 1
        func put(_ line: Line) {
            if let gutter = line.gutter {
                canvas.write(gutter, row: row, column: contentX, style: ScreenLine.Style(.accent))
                canvas.write(line.text, row: row, column: contentX + 2, style: line.style, maxWidth: contentWidth - 2)
            } else {
                canvas.write(line.text, row: row, column: contentX, style: line.style, maxWidth: contentWidth)
            }
            row += 1
        }
        layout.header.forEach(put)
        layout.body.dropFirst(layout.offset).prefix(layout.room).forEach(put)

        let below = layout.body.count - layout.offset - layout.room
        guard layout.body.count > layout.room else { return }
        var parts: [String] = []
        if layout.offset > 0 { parts.append("▲ \(layout.offset) above") }
        if below > 0 { parts.append("▼ \(below) more below") }
        parts.append("↑↓ scroll")
        canvas.write(
            ScreenText.fit(parts.joined(separator: " · "), contentWidth), row: row, column: contentX,
            style: ScreenLine.Style(.warning, bold: true), maxWidth: contentWidth)
    }

    private struct Line {
        var text: String
        var style: ScreenLine.Style = .plain
        /// Marks a row of the command or path: a solid bar starts a line of it, a dotted one continues a wrapped line.
        var gutter: String?
    }

    private struct Layout {
        var box: SessionsDialog.Box
        var topPadding: Int
        /// Rows that stay put above the scrolling ones.
        var header: [Line]
        var body: [Line]
        /// Body rows that fit at once.
        var room: Int
        var offset: Int
    }

    private func layout(width: Int, height: Int) -> Layout? {
        let modal = SessionsDialog.Box.modal(width: width, height: height, percentX: 80)
        guard modal.width >= 8, height >= 4 else { return nil }
        let contentWidth = modal.width - 4

        var header = Self.wrap(request.reason, width: contentWidth).map { Line(text: $0.text) }
        header += Self.wrap("Allowing for the session covers: \(request.operation)", width: contentWidth)
            .map { Line(text: $0.text, style: .muted) }
        header.append(Line(text: ""))
        var body = Self.wrap(request.target, width: contentWidth - 2).map {
            Line(text: $0.text, style: .bold, gutter: $0.continues ? "┊" : "▍")
        }

        // As tall as the content needs: two edges, a blank row under the title, and a blank or scroll row at the bottom.
        let boxHeight = min(header.count + body.count + 4, max(height - 2, min(height, 8)))
        let box = SessionsDialog.Box(x: modal.x, y: (height - boxHeight) / 2, width: modal.width, height: boxHeight)
        let overflows = header.count + body.count + 4 > boxHeight
        let topPadding = boxHeight >= 8 ? 1 : 0
        let inside = boxHeight - 2 - topPadding - (overflows || topPadding == 1 ? 1 : 0)
        // A window too short to keep the reason in place scrolls it along with the rest.
        if inside - header.count < min(3, body.count) {
            body = header + body
            header = []
        }
        let room = max(1, inside - header.count)
        return Layout(
            box: box, topPadding: topPadding, header: header, body: body, room: room,
            offset: min(offset, max(0, body.count - room)))
    }

    /// `text` in rows of at most `width` columns, breaking at a space when one is in reach. Unlike prose wrapping it keeps
    /// the indentation and runs of spaces, which are part of a command.
    private static func wrap(_ text: String, width: Int) -> [(text: String, continues: Bool)] {
        var rows: [(text: String, continues: Bool)] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var row: [Character] = []
            var used = 0
            var space: Int?
            var continues = false
            for character in line {
                let cells = ScreenText.columns(of: character)
                if used + cells > width, !row.isEmpty {
                    // Break after the last space, unless that would leave only indentation on the row.
                    let cut = space.flatMap { row[..<$0].contains { $0 != " " } ? $0 : nil }
                    let rest = cut.map { Array(row[($0 + 1)...]) } ?? []
                    rows.append((String(row[..<(cut ?? row.count)]), continues))
                    continues = true
                    row = rest
                    used = ScreenText.columns(of: rest)
                    space = nil
                    if used + cells > width, !row.isEmpty {
                        rows.append((String(row), true))
                        row = []
                        used = 0
                    }
                }
                if character == " " { space = row.count }
                row.append(character)
                used += cells
            }
            rows.append((String(row), continues))
        }
        return rows
    }
}
