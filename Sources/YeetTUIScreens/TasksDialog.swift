import Foundation
import YeetCore

/// The Tasks dialog that `/tasks` opens (Rust `TaskPanel` and `draw_tasks`): a list of scheduled tasks, a five-field form to
/// create or edit one, and a typed confirmation to delete one. It does not write anything: changes come back as
/// `Outcome.apply(TaskAction)` for the caller to save, then the caller reloads it.
public struct TasksDialog: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case browse
        case edit
        case delete(id: String)
    }

    public enum Outcome: Sendable {
        case keep
        case close
        case refresh
        case apply(TaskAction)
    }

    public static let labels = ["Name", "Folder", "Model (provider/model)", "Schedule", "Prompt"]

    public private(set) var tasks: [ScheduledTask]
    public private(set) var stage: Stage = .browse
    public private(set) var selected = 0
    public private(set) var fields: [String]
    public private(set) var field = 0
    public private(set) var editingID: String?
    public private(set) var confirmation = ""
    public private(set) var notice: String?
    /// The scheduler line: whether a scheduler runs, and where.
    public var host: String

    private let defaultFolder: String
    private let defaultModel: String

    public init(tasks: [ScheduledTask], folder: String, model: String, host: String) {
        self.tasks = tasks
        self.host = host
        defaultFolder = folder
        defaultModel = model
        fields = ["", folder, model, "every 3600", ""]
    }

    /// Replaces the list after a change or a refresh, keeping the selected task when it still exists. A saved form returns
    /// to the list.
    public mutating func reload(_ tasks: [ScheduledTask], notice: String? = nil, saved: Bool = false) {
        let id = self.tasks.indices.contains(selected) ? self.tasks[selected].id : nil
        self.tasks = tasks
        selected = id.flatMap { id in tasks.firstIndex { $0.id == id } } ?? min(selected, max(tasks.count - 1, 0))
        if saved { stage = .browse }
        self.notice = notice
    }

    public mutating func fail(_ message: String) {
        notice = message
    }

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        if key == .escape {
            if stage == .browse { return .close }
            stage = .browse
            notice = nil
            return .keep
        }
        switch stage {
        case .browse: return browse(key)
        case .edit: return edit(key)
        case .delete(let id):
            switch key {
            case .enter:
                if confirmation == "delete" { return .apply(.delete(id: id)) }
                notice = "Type delete to confirm"
            case .backspace: _ = confirmation.popLast()
            case .clearLine: confirmation = ""
            case .character(let c): confirmation.append(c)
            default: break
            }
            return .keep
        }
    }

    private mutating func browse(_ key: ScreenKey) -> Outcome {
        // Browsing has no text field: a jamo reads as the letter on its key. In the edit and delete stages the
        // same jamo is typed instead (see `handle`).
        switch KeyboardLayout.command(key) {
        case .character("q"): return .close
        case .down, .character("j"), .wheelDown: selected = min(selected + 1, max(tasks.count - 1, 0))
        case .up, .character("k"), .wheelUp: selected = max(selected - 1, 0)
        case .home, .character("g"): selected = 0
        case .end, .character("G"): selected = max(tasks.count - 1, 0)
        case .character("r"): return .refresh
        case .character("n"):
            editingID = nil
            fields = ["", defaultFolder, defaultModel, "every 3600", ""]
            field = 0
            stage = .edit
            notice = nil
        case .character("e"), .enter:
            guard tasks.indices.contains(selected) else { break }
            let task = tasks[selected]
            editingID = task.id
            fields = [task.draft.name, task.draft.folder, task.draft.model, task.draft.schedule.text, task.draft.prompt]
            field = 0
            stage = .edit
            notice = nil
        case .character("p"):
            guard tasks.indices.contains(selected) else { break }
            return .apply(.setEnabled(id: tasks[selected].id, enabled: !tasks[selected].enabled))
        case .character("d"):
            guard tasks.indices.contains(selected) else { break }
            stage = .delete(id: tasks[selected].id)
            confirmation = ""
            notice = nil
        default: break
        }
        return .keep
    }

    private mutating func edit(_ key: ScreenKey) -> Outcome {
        switch key {
        case .save:
            do {
                let draft = TaskDraft(name: fields[0], prompt: fields[4], folder: fields[1], model: fields[2],
                                      schedule: try TaskSchedule.parse(fields[3]))
                return .apply(.save(id: editingID, draft: draft))
            } catch {
                notice = String(describing: error)
            }
        case .tab, .down: field = (field + 1) % fields.count
        case .up: field = (field + fields.count - 1) % fields.count
        case .clearLine: fields[field] = ""
        case .enter:
            if field == 4 { fields[4].append("\n") } else { field += 1 }
        case .backspace: _ = fields[field].popLast()
        case .character(let c): fields[field].append(c)
        default: break
        }
        return .keep
    }

    /// The most wrapped rows of the Prompt the form shows below its fields while Prompt is focused: the tail, as the
    /// composer bounds its editor (`Composer.maxRows`), so a long prompt scrolls in place instead of growing the box.
    static let promptPreviewRows = 8

    /// The fewest preview rows a short window makes room for by dropping help that does not concern the Prompt.
    private static let shortPromptRows = 3

    /// The rows the browse list needs: the header (its notes may wrap), one row for each task (five with its gap) or the
    /// empty message, a blank row, and the two footer rows above the frame's blank.
    private func browseRows(noteRows: Int) -> Int? {
        guard stage == .browse else { return nil }
        return max(9 + noteRows, 7 + noteRows + 5 * tasks.count)
    }

    /// The rows the form needs: the borders, title and blank after it, the heading, one row per field and the blank
    /// after them, the footer's wrapped rows and the blank below (the notice row); a focused Prompt adds its preview
    /// rows and the blank between them and the footer.
    private static func formRows(noteRows: Int, footerRows: Int, promptRows: Int) -> Int {
        12 + noteRows + footerRows + (promptRows > 0 ? promptRows + 1 : 0)
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let widthBox = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 96, percentY: 94)
        let measureWidth = max(widthBox.width - 4, 1)
        let notes = [Self.clean(host), "Unattended permission and question requests are refused; the saved sandbox applies."]
            .flatMap { ScreenText.wrap($0, width: measureWidth) }
        // The form's key help wraps, so the fitted height counts its physical rows at this width.
        var editHelp = [
            "Schedule: every SECONDS | at RFC3339 | quota (next 5h reset, once)",
            "Tab/↑/↓ field · Ctrl+U clear · Enter next field (newline in Prompt)",
            "Ctrl+S save · Esc cancel",
        ]
        func wrappedHelp() -> [String] { editHelp.flatMap { ScreenText.wrap($0, width: measureWidth) } }
        let cap = widthBox.height
        let fullHelpRows = wrappedHelp().count
        // The notes give way when they would leave a Prompt too few rows: the fields are what the owner came to fill
        // in. Decided the same for every field, so moving between fields does not add or remove them.
        let noteRows: Int
        switch stage {
        case .browse: noteRows = notes.count
        case .edit:
            let wanted = Self.formRows(noteRows: notes.count, footerRows: fullHelpRows, promptRows: Self.shortPromptRows)
            noteRows = wanted <= cap ? notes.count : 0
        case .delete: noteRows = 11 + notes.count <= cap ? notes.count : 0
        }
        let shownNotes = Array(notes.prefix(noteRows))
        // On a window too short to show three rows of a focused Prompt, the Schedule syntax (of no use while
        // typing the Prompt) and the blank above the hints give their rows to the text.
        let promptFocused = stage == .edit && field == 4
        let shortPrompt = promptFocused
            && Self.formRows(noteRows: 0, footerRows: fullHelpRows, promptRows: Self.shortPromptRows) > cap
        if shortPrompt { editHelp.removeFirst() }
        // The hints never write over a field or the Prompt's last row: on a very short window the first lines go,
        // and "Ctrl+S save · Esc cancel" stays.
        let editFooter = Array(wrappedHelp().suffix(max(cap - 11 - noteRows - (promptFocused ? 1 : 0), 0)))
        let promptRows = promptFocused
            ? min(ScreenText.wrap(Self.composed(fields[4]) + "▏", width: measureWidth).count, Self.promptPreviewRows)
            : 0
        // The box is as tall as the stage's wrapped rows need within the 94 percent cap, as the pickers are, so the
        // footer's hints sit directly under the fields instead of above a blank run.
        let rows: Int?
        switch stage {
        case .browse: rows = browseRows(noteRows: notes.count)
        case .edit: rows = Self.formRows(noteRows: noteRows, footerRows: editFooter.count, promptRows: promptRows)
        case .delete: rows = max(12, 11 + noteRows)
        }
        var box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 96, percentY: 94, rows: rows)
        // The form's top stays where the tallest form would start, so it grows downward and no field moves while the
        // owner tabs or types.
        if stage == .edit {
            let tallest = SessionsDialog.Box.modal(
                width: canvas.width, height: canvas.height, percentX: 96, percentY: 94,
                rows: Self.formRows(noteRows: noteRows, footerRows: fullHelpRows, promptRows: Self.promptPreviewRows))
            box = SessionsDialog.Box(x: box.x, y: min(tallest.y, box.y), width: box.width, height: box.height)
        }
        guard box.width >= 20, box.height >= (stage == .browse ? 10 : 12) else { return }
        let top = box.y
        let bottom = box.y + box.height - 1
        for row in top...bottom { canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface) }
        // Each key is listed once: the footer rows below name the keys of their stage.
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: " Tasks ", hint: "")
        let x = box.x + 2
        let width = box.width - 4
        func write(_ text: String, _ row: Int, _ style: ScreenLine.Style = .plain) {
            guard row > top, row < bottom else { return }
            canvas.write(ScreenText.fit(Self.clean(text), width), row: row, column: x, style: style, maxWidth: width)
        }
        write("Scheduled agent runs · independent saved sessions", top + 1, ScreenLine.Style(.accent, bold: true))
        for (offset, note) in shownNotes.enumerated() { write(note, top + 2 + offset, .muted) }
        var row = top + 3 + shownNotes.count
        // The form's key help wraps, so it starts higher when it needs more rows.
        let footerTop = stage == .edit ? bottom - 1 - editFooter.count : bottom - 3
        switch stage {
        case .browse:
            if tasks.isEmpty { write("No scheduled tasks. Press n to create one.", row) }
            // Each task takes four lines and a gap; scroll so the selected one shows.
            let perTask = 5
            let fit = max((footerTop - row) / perTask, 1)
            let first = max(0, selected - fit + 1)
            for (index, task) in tasks.enumerated() where index >= first && row + 3 < footerTop {
                let isSelected = index == selected
                let state = task.running ? "RUNNING" : task.enabled ? "enabled" : "paused/done"
                let schedule: String
                switch task.draft.schedule {
                case .at(let at): schedule = "at " + Self.timestamp(at)
                case .interval(let seconds): schedule = "every \(seconds)s"
                case .quotaReset: schedule = "next 5h quota reset (once)"
                }
                if isSelected { canvas.fill(row: row, column: x, width: width, style: .selected) }
                write((isSelected ? "› " : "  ") + "\(task.draft.name) · \(state) · \(schedule)", row, isSelected ? .selected : .bold)
                write("    \(task.draft.folder) · \(task.draft.model)", row + 1, .muted)
                write("    Next: \(task.nextRun.map(Self.timestamp) ?? "—") · Last: \(task.lastResult ?? "not run")", row + 2, .muted)
                write("    Session: \(task.sessionID ?? "—")", row + 3, .muted)
                row += perTask
            }
            write("n new · e/Enter edit · p pause/resume · d delete", footerTop, .muted)
            write("j/k/↑/↓ select · r refresh · q/Esc close", footerTop + 1, .muted)
        case .edit:
            write(editingID == nil ? "New task" : "Edit task", row, .bold)
            row += 1
            for (index, label) in Self.labels.enumerated() {
                let isSelected = index == field
                if isSelected { canvas.fill(row: row, column: x, width: width, style: .selected) }
                // The process can report a Korean folder name in decomposed Hangul, which the terminal draws as
                // separate jamo, so the value is composed before it is measured or drawn. Display only: the saved
                // field keeps the value the owner typed.
                let preview = Self.composed(fields[index]).replacingOccurrences(of: "\n", with: " ↵ ")
                let text = isSelected && index != 4
                    ? Self.selectedField(label: label, value: preview, width: width)
                    : (isSelected ? "› " : "  ") + label + ": " + preview + (isSelected ? "▏" : "")
                write(text, row, isSelected ? .selected : .plain)
                row += 1
            }
            // The prompt can be long: the selected field shows wrapped below the form, its last rows first to fit. The
            // blanks around it give way before its text does.
            if field == 4 {
                let lines = ScreenText.wrap(Self.composed(fields[4]) + "▏", width: width)
                let available = footerTop - row
                if available >= 2 { row += 1 }
                let room = max(footerTop - row - (shortPrompt || footerTop - row < 2 ? 0 : 1), 0)
                for line in lines.suffix(room) { write(line, row); row += 1 }
            }
            for (offset, line) in editFooter.enumerated() { write(line, footerTop + offset, .muted) }
        case .delete(let id):
            write("Delete task \(tasks.first { $0.id == id }?.draft.name ?? id)?", row, .bold)
            write("Running tasks cannot be deleted. Saved sessions are kept.", row + 1)
            write("Type delete and Enter, or Esc to cancel.", row + 2)
            write("> " + confirmation + "▏", row + 4)
        }
        if let notice { write(notice, bottom - 1, .bold) }
    }

    static func timestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    /// The selected single-line field as its row shows it: the label, the value's fitting tail and the caret after
    /// the last character. A value wider than its row keeps its newest text (typing appends at the end) behind a
    /// leading ellipsis, as a long custom answer does in the question dialog, instead of losing the caret and the
    /// tail to a head cut. The full value is kept for saving.
    static func selectedField(label: String, value: String, width: Int) -> String {
        let prefix = "› " + label + ": "
        let budget = width - ScreenText.columns(of: prefix) - 1
        guard budget >= 1, ScreenText.columns(of: value) > budget else { return prefix + value + "▏" }
        var tail = ""
        var used = 0
        for character in value.reversed() {
            let cells = ScreenText.columns(of: character)
            guard used + cells <= budget - 1 else { break }
            tail = String(character) + tail
            used += cells
        }
        return prefix + "…" + tail + "▏"
    }

    /// `text` with its characters in composed (NFC) form, as `WorkbenchChrome.displayPath` shows a path.
    static func composed(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
    }

    /// Drops control characters, as the Rust dialog's `clean` does.
    static func clean(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
    }

    public static func == (lhs: TasksDialog, rhs: TasksDialog) -> Bool {
        lhs.tasks == rhs.tasks && lhs.stage == rhs.stage && lhs.selected == rhs.selected && lhs.fields == rhs.fields
            && lhs.field == rhs.field && lhs.notice == rhs.notice && lhs.confirmation == rhs.confirmation
    }
}
