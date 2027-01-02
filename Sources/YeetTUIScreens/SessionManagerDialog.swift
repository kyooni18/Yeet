import Foundation
import YeetCore

/// The session manager that `e` opens over the Sessions picker (Rust `SessionManager` and `draw_session_management`). It
/// offers rename, move and delete for one session. The dialog reads the keys and says what to do; the caller makes the
/// change, then closes the dialog.
public struct SessionManagerDialog: Equatable, Sendable {
    /// The screen the manager is on: the three actions, or one of the three forms that ask for a value.
    public enum Stage: Equatable, Sendable {
        case actions
        case rename
        case move
        case delete
    }

    /// What the caller does after the dialog has taken a key.
    public enum Outcome: Equatable, Sendable {
        case keep
        case close
        case rename(id: String, title: String)
        case move(id: String, path: String)
        case delete(id: String)
    }

    /// The session the manager acts on, and its display title.
    public let id: String
    public let title: String
    /// The known workspace paths that Tab cycles through on the move form.
    public let workspaces: [String]
    public private(set) var stage = Stage.actions
    /// The highlighted action on the first screen: 0 rename, 1 move, 2 delete.
    public private(set) var selected = 0
    /// The value a form is typing: the name, the workspace path, or the word that confirms a delete.
    public private(set) var text = ""
    /// The message for the last key that could not be used, shown under the form until the next key.
    public private(set) var error: String?

    public init(id: String, title: String, workspaces: [String]) {
        self.id = id
        self.title = title
        self.workspaces = workspaces
    }

    /// Reads one key. `currentSessionID` is the session open in the session tab: it can be renamed but not moved or
    /// deleted from here.
    public mutating func handle(_ key: ScreenKey, currentSessionID: String?) -> Outcome {
        error = nil
        if stage == .actions {
            return handleAction(key, currentSessionID: currentSessionID)
        }
        switch key {
        case .escape:
            stage = .actions
            text = ""
        case .enter:
            return submit()
        case .tab where stage == .move:
            guard !workspaces.isEmpty else { break }
            let next = workspaces.firstIndex(of: text).map { ($0 + 1) % workspaces.count } ?? 0
            text = workspaces[next]
        case .backspace:
            if !text.isEmpty { text.removeLast() }
        case .clearLine:
            text = ""
        case .character(let character):
            if character.unicodeScalars.first?.properties.generalCategory != .control {
                text.append(character)
            }
        default:
            break
        }
        return .keep
    }

    /// The first screen: `j`/`k` and the arrows move the highlight, `r`, `m` and `d` choose an action, and `q` or Esc
    /// closes the manager.
    private mutating func handleAction(_ key: ScreenKey, currentSessionID: String?) -> Outcome {
        // The actions stage has no text field: a jamo reads as the letter on its key. In a form stage the same
        // jamo is typed instead (see `handle`).
        switch KeyboardLayout.command(key) {
        case .escape, .character("q"):
            return .close
        case .up, .character("k"), .wheelUp:
            selected = max(selected - 1, 0)
        case .down, .character("j"), .wheelDown:
            selected = min(selected + 1, 2)
        case .character("r"):
            selected = 0
            return choose(currentSessionID: currentSessionID)
        case .character("m"):
            selected = 1
            return choose(currentSessionID: currentSessionID)
        case .character("d"):
            selected = 2
            return choose(currentSessionID: currentSessionID)
        case .enter:
            return choose(currentSessionID: currentSessionID)
        default:
            break
        }
        return .keep
    }

    /// Opens the form of the highlighted action. Moving or deleting the open session is refused, as Rust refuses it.
    private mutating func choose(currentSessionID: String?) -> Outcome {
        if selected != 0, currentSessionID == id {
            error = "Switch to a new session before moving or deleting this session."
            return .keep
        }
        stage = [Stage.rename, .move, .delete][selected]
        text = stage == .rename ? title : ""
        return .keep
    }

    /// Submits the form when its value is usable. A delete needs the word `delete`; the other forms need a value.
    private mutating func submit() -> Outcome {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch stage {
        case .rename where !value.isEmpty:
            return .rename(id: id, title: value)
        case .move where !value.isEmpty:
            return .move(id: id, path: value)
        case .delete where value == "delete":
            return .delete(id: id)
        default:
            error = stage == .delete ? "Type delete to confirm, or Esc to cancel." : "Enter a non-empty value."
            return .keep
        }
    }

    /// The screen row of each action on the first screen, with the box it is drawn in.
    private func actionRows(width: Int, height: Int) -> (box: SessionsDialog.Box, rows: [(row: Int, index: Int)])? {
        guard stage == .actions else { return nil }
        let all = lines
        let widthBox = SessionsDialog.Box.modal(width: width, height: height, percentX: 88, percentY: 72)
        let measureWidth = max(widthBox.width - 4, 1)
        let physical = all.reduce(0) { $0 + Self.wrap($1.0, width: measureWidth).count }
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 88, percentY: 72, rows: physical + 2)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let contentWidth = box.width - 4
        let bottom = box.y + box.height - 1
        var row = box.y + 1
        var result: [(row: Int, index: Int)] = []
        for (lineIndex, (line, _)) in all.enumerated() {
            for _ in Self.wrap(line, width: contentWidth) where row < bottom {
                if (2...4).contains(lineIndex) { result.append((row: row, index: lineIndex - 2)) }
                row += 1
            }
        }
        return (box, result)
    }

    /// The screen cells of the action row under the pointer, on the first screen only.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        guard let layout = actionRows(width: width, height: height) else { return nil }
        let contentX = layout.box.x + 2
        let contentWidth = layout.box.width - 4
        guard column >= contentX, column < contentX + contentWidth,
              let action = layout.rows.first(where: { $0.row == row }) else { return nil }
        return (action.index, contentX..<(contentX + contentWidth))
    }

    /// A click on an action selects it, for the caller to continue as Enter does.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.index
        return true
    }

    /// The cells of the action row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    /// Paints the manager over `canvas`. Its rectangle is cleared first, as the Rust backdrop clears it, and the picker shows
    /// only outside it.
    public func draw(into canvas: inout ScreenCanvas) {
        // The box is as tall as the current stage's wrapped rows need within the 72 percent cap, as the pickers are:
        // the actions, the three forms and an error line each take a different number of rows, and counting physical
        // (wrapped) rows keeps a long Korean title or typed value inside the frame at 60 columns. The hint is the
        // last content line, so it sits directly above the bottom border instead of floating mid-box.
        let rows = lines
        let widthBox = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 88, percentY: 72)
        let measureWidth = max(widthBox.width - 4, 1)
        let physical = rows.reduce(0) { $0 + Self.wrap($1.0, width: measureWidth).count }
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 88, percentY: 72, rows: physical + 2)
        guard box.width >= 6, box.height >= 6 else { return }
        for row in box.y..<(box.y + box.height) {
            canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface)
        }
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: heading, hint: "")

        // The text sits inside the border and one column of padding on each side. Lines past the bottom are cut.
        let contentX = box.x + 2
        let contentWidth = box.width - 4
        let bottom = box.y + box.height - 1
        var row = box.y + 1
        for (line, style) in rows {
            for piece in Self.wrap(line, width: contentWidth) where row < bottom {
                canvas.write(piece, row: row, column: contentX, style: style, maxWidth: contentWidth)
                row += 1
            }
        }
    }

    private var heading: String {
        switch stage {
        case .actions: return " Manage session "
        case .rename: return " Rename session "
        case .move: return " Move session to workspace "
        case .delete: return " Delete session? "
        }
    }

    /// The rows the manager draws, in order, each with its style.
    private var lines: [(String, ScreenLine.Style)] {
        var rows: [(String, ScreenLine.Style)] = [(title, .bold), ("", .plain)]
        if stage == .actions {
            let labels = ["Rename (r)", "Move workspace (m)", "Delete… (d)"]
            for (index, label) in labels.enumerated() {
                rows.append((
                    "\(index == selected ? "›" : " ") \(label)", index == selected ? .bold : .plain))
            }
            rows.append(("", .plain))
            rows.append(("j/k select · Enter continue · q/Esc back", .plain))
        } else {
            switch stage {
            case .rename: rows.append(("Name (Ctrl+U clears):", .plain))
            case .move: rows.append(("Workspace directory (Tab cycles known workspaces):", .plain))
            default: rows.append(("Type delete to confirm removal:", .plain))
            }
            rows.append(("> \(text)▏", .bold))
            rows.append(("", .plain))
            switch stage {
            case .delete:
                rows.append(("A recovery archive is saved in the config exports directory.", .plain))
            case .move:
                rows.append(("History is kept; working directory and context roots reset.", .plain))
            default:
                break
            }
            rows.append(("Enter submit · Esc cancel", .plain))
        }
        if let error {
            rows.append((error, .plain))
        }
        return rows
    }

    /// `line` broken into rows no wider than `width`, at a space where one falls in reach, as the Rust paragraph wraps.
    static func wrap(_ line: String, width: Int) -> [String] {
        guard width >= 2, ScreenText.columns(of: line) > width else { return [line] }
        var rows: [String] = []
        var rest = Substring(line)
        while ScreenText.columns(of: String(rest)) > width {
            var cut = rest.startIndex
            var columns = 0
            while cut < rest.endIndex {
                let next = ScreenText.columns(of: String(rest[cut]))
                guard columns + next <= width else { break }
                columns += next
                cut = rest.index(after: cut)
            }
            if let space = rest[..<cut].lastIndex(of: " "), space > rest.startIndex {
                rows.append(String(rest[..<space]))
                rest = rest[rest.index(after: space)...]
            } else {
                rows.append(String(rest[..<cut]))
                rest = rest[cut...]
            }
        }
        rows.append(String(rest))
        return rows
    }
}
