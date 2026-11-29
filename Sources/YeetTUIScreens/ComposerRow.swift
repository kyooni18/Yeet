import Foundation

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
        into canvas: inout ScreenCanvas, row: Int, origin: Int = 0, width: Int, anchor: Int, draft: ComposerDraft,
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
    static func field(draft: ComposerDraft, columns: Int) -> (text: String, caret: Int) {
        let view = window(draft: draft, width: columns)
        let before = draft.text.dropFirst(view.start).prefix(draft.cursor - view.start)
        let visible = ScreenText.head(draft.text.dropFirst(view.start), columns: view.room)
        return (String(visible), ScreenText.columns(of: before))
    }

    /// Applies a key that edits the draft. Returns the trimmed prompt when Enter sends a non-empty draft, and nil otherwise.
    static func edit(_ key: ScreenKey, draft: inout ComposerDraft) -> String? {
        switch key {
        case .character(let character):
            draft.insert(character)
        case .backspace:
            draft.deleteBackward()
        case .left:
            draft.moveLeft()
        case .right:
            draft.moveRight()
        case .home:
            draft.moveToStart()
        case .end:
            draft.moveToEnd()
        case .enter:
            let prompt = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return prompt.isEmpty ? nil : prompt
        // The arrows up and down and the tab keep the draft as it is.
        default:
            break
        }
        return nil
    }

    /// The draft's visible window: the first character shown, and the columns the window can take. The window starts as far
    /// left as it can while the text before the caret still leaves the caret inside the last column.
    private static func window(draft: ComposerDraft, width: Int) -> (start: Int, room: Int) {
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
