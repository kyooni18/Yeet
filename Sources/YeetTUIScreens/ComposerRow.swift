import Foundation

/// The composer at the foot of a body, drawn the same on Home and in a session: a notice row, then the marker and the draft,
/// scrolled so the caret stays in view. The keys that edit the draft are the same on both screens, and each screen decides
/// what Esc does.
enum ComposerRow {
    static let marker = "+  "
    static let placeholder = "Ask Yeet..."
    /// The rows the composer takes at the foot: the notice, then the composer.
    static let rows = 2

    /// The notice row, then the composer row, for a body `width` columns wide. An empty draft shows the placeholder.
    static func lines(draft: ComposerDraft, notice: String?, width: Int) -> [ScreenLine] {
        let noticeLine = ScreenLine(notice.map { ScreenText.fit($0, width) } ?? "")
        let composerLine: ScreenLine
        if draft.isEmpty {
            composerLine = ScreenLine(marker + placeholder)
        } else {
            let view = window(draft: draft, width: width)
            composerLine = ScreenLine(marker + String(draft.text.dropFirst(view.start).prefix(view.room)))
        }
        return [noticeLine, composerLine]
    }

    /// The caret's column on the composer row, after the marker and the draft's characters the window shows.
    static func caretColumn(draft: ComposerDraft, width: Int) -> Int {
        let view = window(draft: draft, width: width)
        return min(marker.count + draft.cursor - view.start, max(0, width - 1))
    }

    /// Applies a key that edits the draft. Returns the trimmed prompt when Enter sends a non-empty draft, and nil otherwise.
    static func edit(_ key: HomeKey, draft: inout ComposerDraft) -> String? {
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

    /// The draft's visible window: `room` characters from `start`. The window slides right only when the caret would
    /// otherwise fall off its last column.
    private static func window(draft: ComposerDraft, width: Int) -> (start: Int, room: Int) {
        let room = max(1, width - marker.count)
        let start = draft.cursor >= room ? draft.cursor - room + 1 : 0
        return (start, room)
    }
}
