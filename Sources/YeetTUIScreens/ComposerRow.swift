import Foundation
import YeetCore

/// The composer form drawn at the foot of the welcome and of a session: a marker, the draft scrolled so the caret stays in view,
/// and an arrow at the right edge. The keys that edit the draft are the same on both, and each view decides what Esc does.
enum ComposerRow {
    static let marker = "+  "
    static let placeholder = "Ask Yeet..."

    /// The text anchor the welcome passes the composer: the marker's inset from the left edge, plus the marker's width.
    static func composerAnchor(width: Int) -> Int {
        max(width * 30 / 1208, 2) + marker.count
    }

    /// Where the composer's text starts and how many columns it may take, as the Rust composer lays them out. The anchor is
    /// the column the caller would start the text at; the text starts no further right than a third of the row and no
    /// further left than column 5, and the marker sits three columns before it. The text stops two columns before the arrow.
    static func layout(origin: Int = 0, width: Int, anchor: Int) -> (textColumn: Int, room: Int) {
        let textColumn = max(min(anchor, origin + width / 3), origin + 5)
        return (textColumn, max(0, origin + width - textColumn - 7))
    }

    /// Draws the marker and the draft on `row`, and the arrow at the right edge. An empty draft shows `placeholder`. The
    /// `anchor` is the text anchor `layout(width:anchor:)` takes.
    static func drawInput(
        into canvas: inout ScreenCanvas, row: Int, origin: Int = 0, width: Int, anchor: Int, draft: TextBuffer,
        placeholder: String?
    ) {
        let layout = layout(origin: origin, width: width, anchor: anchor)
        let markerColumn = layout.textColumn - marker.count
        let room = layout.room + marker.count
        if draft.isEmpty {
            canvas.write(marker + (placeholder ?? ""), row: row, column: markerColumn, maxWidth: room)
        } else {
            canvas.write(marker + field(draft: draft, columns: room).text, row: row, column: markerColumn, maxWidth: room)
        }
        canvas.write("→", row: row, column: origin + width - 5)
    }

    /// The draft's visible text in a row `columns` wide, marker included, and the caret's column counted from the text's start.
    /// The text starts after the marker, so a caller that draws the marker itself passes the text room plus the marker.
    static func field(draft: TextBuffer, columns: Int) -> (text: String, caret: Int) {
        let view = window(draft: draft, width: columns)
        let before = draft.text.dropFirst(view.start).prefix(draft.cursor - view.start)
        let visible = ScreenText.head(draft.text.dropFirst(view.start), columns: view.room)
        return (String(visible), ScreenText.columns(of: before))
    }

    /// Applies a key that edits a one-line field. Returns the trimmed text when Enter sends a non-empty field, and nil otherwise.
    static func edit(_ key: ScreenKey, draft: inout TextBuffer) -> String? {
        if key == .enter {
            let prompt = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return prompt.isEmpty ? nil : prompt
        }
        _ = draft.apply(key, multiline: false)
        return nil
    }

    static func drawSurface(into canvas: inout ScreenCanvas, row: Int, textColumn: Int, end: Int, focused: Bool) {
        let edge = textColumn - marker.count - 1
        guard end - edge > 2 else { return }
        canvas.fill(row: row, column: edge, width: end - edge - 2, style: ScreenLine.Style(on: focused ? .raised : .surface))
        canvas.write(focused ? "▌" : "│", row: row, column: edge, style: focused ? ScreenLine.Style(.accentHot) : .muted)
    }

    /// The stop label only occupies space while the field is empty. Keep its entire painted area clickable.
    static func stopControl(end: Int, textColumn: Int) -> (label: String, columns: Range<Int>) {
        let label = end - textColumn >= 20 ? " ■ Stop " : " ■ "
        let right = end - 3
        return (label, right - label.count..<right)
    }

    /// Draws `composer` with its last row on `bottom`, growing upward: the marker on its first row, the arrow on its last,
    /// and the text wrapped at the layout's room. Returns the first row it took.
    @discardableResult
    static func drawComposer(
        into canvas: inout ScreenCanvas, bottom: Int, origin: Int = 0, width: Int, anchor: Int, composer: Composer,
        placeholder: String?, focused: Bool = true, stoppable: Bool = false, visibleRows: Int? = nil
    ) -> Int {
        let layout = layout(origin: origin, width: width, anchor: anchor)
        let markerColumn = layout.textColumn - marker.count
        let room = max(1, layout.room)
        let rows = min(max(1, bottom), visibleRows ?? composer.rows(room: room))
        let top = bottom - rows + 1
        for row in top...bottom where layout.room > 0 {
            drawSurface(into: &canvas, row: row, textColumn: layout.textColumn, end: origin + width, focused: focused)
        }
        let markerStyle = focused ? ScreenLine.Style(.accentHot, bold: true) : .muted
        canvas.write(" › ", row: top, column: markerColumn, style: markerStyle, maxWidth: max(0, layout.room + marker.count))
        if composer.isEmpty, composer.search == nil {
            let stop = stopControl(end: origin + width, textColumn: layout.textColumn)
            let room = stoppable ? max(0, stop.columns.lowerBound - layout.textColumn - 1) : layout.room
            let prompt = focused && stoppable && room >= 18 ? "Draft a follow-up…" : placeholder ?? ""
            canvas.write(ScreenText.fit(prompt, room), row: top, column: layout.textColumn, style: .muted, maxWidth: room)
        } else {
            let view = composer.view(room: room, rows: rows)
            for (index, line) in view.lines.enumerated() {
                canvas.write(line, row: top + index, column: layout.textColumn, maxWidth: layout.room)
            }
            // Rows the eight-row window hides say so in the column left of the send arrow: ▲ on the first row when the
            // draft continues above, ▼ on the last when it continues below. The text stops two columns short of the
            // arrow, so the cue takes no text space and no extra row.
            if layout.room > 0 {
                let cueColumn = origin + width - 6
                if view.hiddenAbove > 0 {
                    canvas.write("▲", row: top, column: cueColumn, style: markerStyle)
                }
                if view.hiddenBelow > 0 {
                    canvas.write("▼", row: bottom, column: cueColumn, style: markerStyle)
                }
            }
        }
        if stoppable, composer.isEmpty {
            let stop = stopControl(end: origin + width, textColumn: layout.textColumn)
            canvas.write(stop.label, row: bottom, column: stop.columns.lowerBound,
                         style: ScreenLine.Style(.text, on: .selected, bold: true))
        } else {
            canvas.write("→", row: bottom, column: origin + width - 5,
                         style: composer.isEmpty || !focused ? .muted : ScreenLine.Style(.accentHot, bold: true))
        }
        return top
    }

    /// Where the caret goes in a composer drawn by `drawComposer` with the same arguments.
    static func composerCaret(bottom: Int, origin: Int = 0, width: Int, anchor: Int, composer: Composer, visibleRows: Int? = nil) -> Caret {
        let layout = layout(origin: origin, width: width, anchor: anchor)
        let room = max(1, layout.room)
        let rows = min(max(1, bottom), visibleRows ?? composer.rows(room: room))
        let view = composer.view(room: room, rows: rows)
        return Caret(row: bottom - rows + 1 + view.caretRow,
                     column: min(layout.textColumn + view.caretColumn, max(0, origin + width - 1)))
    }

    /// The rows above one that a composer drawn in this layout adds.
    static func extraRows(width: Int, anchor: Int, origin: Int = 0, composer: Composer) -> Int {
        composer.rows(room: max(1, layout(origin: origin, width: width, anchor: anchor).room)) - 1
    }

    /// The draft's visible window: the first character shown, and the columns the window can take. The window starts as far
    /// left as it can while the text before the caret still leaves the caret inside the last column.
    private static func window(draft: TextBuffer, width: Int) -> (start: Int, room: Int) {
        let room = max(1, width - marker.count)
        let characters = Array(draft.text)
        var start = draft.cursor
        var used = 0
        while start > 0 {
            let size = ScreenText.columns(of: characters[start - 1])
            if used + size > room - 1 { break }
            used += size
            start -= 1
        }
        return (start, room)
    }
}

extension ComposerRow {
    /// Reserve context first. Counts are session totals, while the meter represents just the active window.
    static func drawUsage(_ usage: SessionUsage, limit: UInt64?, into canvas: inout ScreenCanvas,
                          row: Int, start: Int, end: Int) {
        let room = end - start
        guard room > 0 else { return }
        func compact(_ value: Int) -> String {
            guard value >= 1_000 else { return String(value) }
            let divisor = value >= 1_000_000 ? 1_000_000 : 1_000
            let tenth = value % divisor / (divisor / 10)
            return String(value / divisor) + (tenth == 0 ? "" : ".\(tenth)") + (divisor == 1_000 ? "k" : "M")
        }
        let used = "~" + compact(usage.context)
        var contexts = ["Context " + used, "Ctx " + used]
        var bar = ""
        var fill = ""
        if let limit, limit > 0 {
            let fraction = Double(max(0, usage.context)) / Double(limit)
            let percent = fraction > 0 && fraction < 0.01 ? "<1%" : "\(Int(min(999, fraction * 100)))%"
            let filled = Int((min(1, fraction) * 8).rounded())
            fill = String(repeating: "━", count: filled)
            bar = fill + String(repeating: "─", count: 8 - filled)
            let full = "Context \(used)/\(compact(Int(clamping: limit)))  \(percent)"
            contexts = [full + " " + bar, full, "Context ~" + percent, "Ctx ~" + percent]
        }
        let input = compact(usage.input), output = compact(usage.output)
        let short = "\(input) in  \(output) out"
        let tokens = "Tokens  " + short
        var counts: [String] = []
        var compactCache: String?
        if usage.cacheRead > 0 || usage.cacheWrite > 0 {
            let write = compact(usage.cacheWrite), read = compact(usage.cacheRead)
            counts.append(tokens + "   Cache  ↑\(write) write  ↓\(read) read")
            let cache = short + "   Cache ↑\(write) ↓\(read)"
            counts.append(cache)
            compactCache = cache
        }
        if usage.input > 0 || usage.output > 0 {
            counts += [tokens, short]
        }
        // Drop the decorative meter before losing the cache breakdown at intermediate widths.
        if let compactCache, !bar.isEmpty,
           compactCache.count + 3 + contexts[0].count > room,
           compactCache.count + 3 + contexts[1].count <= room {
            contexts.removeFirst()
        }
        // Fit whole labels. Prefer both metrics, then fall back to just the context.
        let paired = contexts.first { context in
            guard let shortest = counts.last else { return false }
            return shortest.count + 3 + context.count <= room
        }
        guard let context = paired ?? contexts.first(where: { $0.count <= room }) else { return }
        let x = end - context.count
        if let count = counts.first(where: { $0.count + 3 <= x - start }) {
            canvas.write(count, row: row, column: x - 3 - count.count, style: .muted)
        }
        canvas.write(context, row: row, column: x, style: .muted)
        if !bar.isEmpty, context.hasSuffix(bar) {
            canvas.write(bar, row: row, column: end - bar.count, style: ScreenLine.Style(.border))
            canvas.write(fill, row: row, column: end - bar.count, style: ScreenLine.Style(.accentHot))
        }
    }
}
