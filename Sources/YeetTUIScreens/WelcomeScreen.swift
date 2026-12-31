import Foundation

/// The new-conversation view: the wordmark and its prompt in the body, the composer under them and the status row. It is the
/// session tab before any conversation starts, and the composer's Enter sends the first prompt of one. The view draws no
/// sidebar, so its content column spans the width less the margins.
public struct WelcomeScreen: Equatable, Sendable {
    /// The prompt editor, whose text the caller sends as a new conversation.
    public private(set) var composer = Composer()
    /// The composer's text and caret.
    public var draft: TextBuffer { composer.buffer }
    /// The prompt the user asked to send. The caller takes it with `takeSubmitRequest`, and clears the draft once the run starts.
    public private(set) var submitRequest: String?
    /// A one-line message in the status row, such as why the last send did not start. Nil shows the location and model.
    public var notice: String?
    /// The workspace the status row shows on the left.
    public let location: String
    /// The configured default for a new conversation.
    public var model: String?
    public var recent: [SidebarSession] = []
    private var selectedID: String?

    public init(location: String, notice: String? = nil, model: String? = nil) {
        self.location = location
        self.notice = notice
        self.model = model
    }

    /// Return a session ID on resume. In the draft, Enter queues a prompt for takeSubmitRequest().
    /// `width` is the terminal's width, which the composer's text wraps in.
    @discardableResult
    public mutating func handle(_ key: ScreenKey, width: Int = 80, height: Int = 24) -> String? {
        let visible = visibleRecent(width: width, height: height)
        if let index = visible.firstIndex(where: { $0.id == selectedID }) {
            switch key {
            case .enter: selectedID = nil; return visible[index].id
            case .up: selectedID = index == 0 ? nil : visible[index - 1].id; return nil
            case .down: selectedID = visible[min(index + 1, visible.count - 1)].id; return nil
            case .escape: selectedID = nil; return nil
            default: break
            }
        } else if key == .down, let first = visible.first {
            selectedID = first.id
            return nil
        }
        selectedID = nil
        let room = max(1, Layout(width, height).input.room)
        if case .submit(let prompt) = composer.handle(key, wrapWidth: room) {
            submitRequest = prompt
        }
        return nil
    }

    public mutating func setHistory(_ history: [String]) {
        composer.setHistory(history)
    }

    public mutating func remember(_ prompt: String) {
        composer.remember(prompt)
    }

    // Drawing, wrapping, pointer hits and the terminal cursor share the same centred strip.
    private struct Layout {
        let origin: Int
        let width: Int
        let bottom: Int
        var anchor: Int { origin + 5 }
        var input: (textColumn: Int, room: Int) {
            ComposerRow.layout(origin: origin, width: width, anchor: anchor)
        }

        init(_ columns: Int, _ rows: Int) {
            width = min(columns, 76)
            origin = (columns - width) / 2
            bottom = min(rows - 3, max(8, (rows - 2) / 2))
        }
    }

    /// The prompt to send, once. Nil when no send is pending.
    public mutating func takeSubmitRequest() -> String? {
        defer { submitRequest = nil }
        return submitRequest
    }

    /// Empties the composer, once the prompt it held has started a run.
    public mutating func clearDraft() {
        selectedID = nil
        composer.clear()
    }

    private func visibleRecent(width: Int, height: Int) -> ArraySlice<SidebarSession> {
        guard composer.isEmpty, composer.search == nil, width >= 36 else { return [] }
        let room = max(0, height - Layout(width, height).bottom - 7)
        return recent.prefix(min(3, room))
    }

    public func control(row: Int, column: Int, width: Int, height: Int)
        -> (action: SessionScreen.PointerTarget.Action, columns: Range<Int>)? {
        let strip = Layout(width, height)
        let end = strip.origin + strip.width
        let send = end - 6..<end - 3
        if row == strip.bottom, send.contains(column) { return (.send, send) }
        if row == height - 1, notice == nil, let label = WorkbenchChrome.statusModel(model, width: width),
           label.columns.contains(column) { return (.model, label.columns) }
        let index = row - strip.bottom - 5
        let columns = strip.origin + 1..<max(strip.origin + 1, end - 2)
        if visibleRecent(width: width, height: height).indices.contains(index), columns.contains(column) {
            return (.openSession(recent[index].id), columns)
        }
        return nil
    }

    public func canvas(width: Int, height: Int, now: Date = Date(), tabs: [WorkbenchTab]) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        if tabs.count > 1 { WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs) }
        let strip = Layout(width, height)
        let input = strip.input
        let bottom = strip.bottom
        let visible = visibleRecent(width: width, height: height)
        let editing = !visible.contains { $0.id == selectedID }
        let top = ComposerRow.drawComposer(
            into: &canvas, bottom: bottom, origin: strip.origin, width: strip.width,
            anchor: strip.anchor, composer: composer, placeholder: "What are we building?", focused: editing)
        let popup = composer.search != nil || composer.suggestions.isShowing(composer.buffer) || composer.mentions.isShowing(composer.buffer)
        if !popup { drawWordmark(into: &canvas, above: top - 2, width: width) }
        for row in [top - 1, bottom + 1] where row > 0 {
            ComposerRow.drawSurface(into: &canvas, row: row, textColumn: input.textColumn,
                                    end: strip.origin + strip.width, focused: editing)
        }
        let x = strip.origin + 1
        let end = strip.origin + strip.width - 2
        if bottom + 2 < height - 1 && !popup {
            let keys = editing ? (composer.isEmpty ? "Ctrl+P palette   / commands" : "Shift+Enter new line   Enter send")
                : "↑↓ move   Enter open   Esc back"
            let short = editing ? (composer.isEmpty ? "/ commands" : "Enter send") : "Enter open"
            let hint = keys.count <= end - x ? keys : short
            canvas.write(hint, row: bottom + 2, column: max(x, end - hint.count), style: .muted)
        }
        if model == nil {
            let hint = input.room >= 34 ? "No model set · /login, then /model" : "/login, then /model"
            canvas.write(hint, row: bottom + 1, column: input.textColumn, style: .muted, maxWidth: input.room)
        }
        if !visible.isEmpty {
            canvas.write("Recent", row: bottom + 4, column: x, style: .bold)
            let hint = editing ? "↓ resume" : ""
            canvas.write(hint, row: bottom + 4, column: end - hint.count, style: .muted)
            for (index, item) in visible.enumerated() {
                let row = bottom + 5 + index
                let active = selectedID == item.id
                let age = item.running ? "running" : RelativeAge.label(for: item.updatedAt, now: now)
                let right = end - ScreenText.columns(of: age)
                if active { canvas.fill(row: row, column: x, width: end - x, style: .selected) }
                canvas.write(active ? "›" : "·", row: row, column: x, style: ScreenLine.Style(.accentHot))
                let title = item.title.isEmpty ? "New conversation" : item.title
                canvas.write(ScreenText.fit(title, right - x - 4), row: row, column: x + 2, style: active ? .bold : .plain)
                canvas.write(age, row: row, column: right, style: item.running ? ScreenLine.Style(.accentHot) : .muted)
            }
        }
        if let label = composer.searchLabel {
            canvas.write(label, row: top - 1, column: input.textColumn, style: .muted, maxWidth: input.room)
        } else {
            composer.drawPopup(into: &canvas, above: top, column: input.textColumn, width: input.room)
        }
        WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now, notice: notice, model: model)
        return canvas
    }

    public func caret(width: Int, height: Int) -> Caret? {
        guard height >= 3, !visibleRecent(width: width, height: height).contains(where: { $0.id == selectedID }) else { return nil }
        let strip = Layout(width, height)
        return ComposerRow.composerCaret(bottom: strip.bottom, origin: strip.origin, width: strip.width,
                                         anchor: strip.anchor, composer: composer)
    }

    private func drawWordmark(into canvas: inout ScreenCanvas, above end: Int, width: Int) {
        guard end > 1 else { return }
        let letters = [
            "                         ██   ",
            " ██   ██  ▄████▄  ▄████▄ █████",
            " ██   ██  ██▄▄██  ██▄▄██ ██   ",
            " ▀▀▀▀▀██  ▀█▄▄▄   ▀█▄▄▄  ▀█▄▄ ",
            " ▄▄▄▄▄█▀                      ",
        ]
        let label = end >= 6 && width >= 34 ? letters : ["yeet"]
        let x = max(0, (width - ScreenText.columns(of: label[0])) / 2)
        for (index, line) in label.enumerated() {
            let row = end - label.count + index
            let tail = label.count > 1 && index == label.count - 1
            canvas.write(line, row: row, column: x, style: tail ? ScreenLine.Style(.accentHot) : .bold)
        }
    }
}
