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
    /// A one-line message in the status row, such as why the last send did not start. Nil shows the location and the clock.
    public var notice: String?
    /// The workspace the status row shows on the left.
    public let location: String
    /// The configured default for a new conversation.
    public var model: String?

    public init(location: String, notice: String? = nil, model: String? = nil) {
        self.location = location
        self.notice = notice
        self.model = model
    }

    /// Reads one key into the composer. Enter queues the trimmed prompt when the draft has text.
    /// `width` is the terminal's width, which the composer's text wraps in.
    public mutating func handle(_ key: ScreenKey, width: Int = 80, height: Int = 24) {
        let room = max(1, Layout(width, height).input.room)
        if case .submit(let prompt) = composer.handle(key, wrapWidth: room) {
            submitRequest = prompt
        }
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
            width = min(columns, 80)
            origin = (columns - width) / 2
            bottom = min(rows - 3, max(10, rows / 2 + 2))
        }
    }

    /// The prompt to send, once. Nil when no send is pending.
    public mutating func takeSubmitRequest() -> String? {
        defer { submitRequest = nil }
        return submitRequest
    }

    /// Empties the composer, once the prompt it held has started a run.
    public mutating func clearDraft() {
        composer.clear()
    }

    private func modelLabel(room: Int) -> String {
        let hint = room >= 34 ? "No model set · /login, then /model" : "/login, then /model"
        return ScreenText.fit(model.map { "Model: \($0)" } ?? hint, room)
    }

    public func control(row: Int, column: Int, width: Int, height: Int)
        -> (action: SessionScreen.PointerTarget.Action, columns: Range<Int>)? {
        let strip = Layout(width, height)
        let end = strip.origin + strip.width
        let send = end - 6..<end - 3
        if row == strip.bottom, send.contains(column) { return (.send, send) }
        let input = strip.input
        if row == strip.bottom + 1, model != nil {
            let columns = input.textColumn..<(input.textColumn + ScreenText.columns(of: modelLabel(room: input.room)))
            if columns.contains(column) { return (.model, columns) }
        }
        return nil
    }

    public func canvas(width: Int, height: Int, now: Date = Date(), tabs: [WorkbenchTab]) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        if tabs.count > 1 { WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs) }
        let strip = Layout(width, height)
        let input = strip.input
        let bottom = strip.bottom
        let top = ComposerRow.drawComposer(
            into: &canvas, bottom: bottom, origin: strip.origin, width: strip.width,
            anchor: strip.anchor, composer: composer, placeholder: "What are we building?")
        let hasPopup = composer.search != nil || composer.suggestions.isShowing(composer.buffer) || composer.mentions.isShowing(composer.buffer)
        if !hasPopup {
            drawWordmark(into: &canvas, above: top - 2, width: width)
        }
        for row in [top - 1, bottom + 1, bottom + 2] where row > 0 && (row <= bottom + 1 || row < height - 2) {
            ComposerRow.drawSurface(into: &canvas, row: row, textColumn: input.textColumn,
                                    end: strip.origin + strip.width, focused: true)
        }
        canvas.write(modelLabel(room: input.room), row: bottom + 1, column: input.textColumn,
                     style: model == nil ? .plain : .muted, maxWidth: input.room)
        if !hasPopup, bottom + 2 < height - 1 {
            let shortcuts = composer.isEmpty
                ? [("Ctrl+P", "palette"), ("/", "commands"), ("F1", "help")]
                : [("Shift+Enter", "new line"), ("Enter", "send")]
            let y = min(bottom + 4, height - 2)
            var x = strip.origin + strip.width - 2
            for (key, action) in shortcuts.reversed() {
                let size = key.count + 1 + action.count
                guard x - size >= strip.origin + 1 else { break }
                x -= size
                canvas.write(key, row: y, column: x, style: .bold)
                canvas.write(action, row: y, column: x + key.count + 1, style: .muted)
                x -= 3
            }
        }
        if let label = composer.searchLabel {
            canvas.write(label, row: top - 1, column: input.textColumn, style: .muted, maxWidth: input.room)
        } else {
            composer.drawPopup(into: &canvas, above: top, column: input.textColumn, width: input.room)
        }
        WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now, notice: notice)
        return canvas
    }

    public func caret(width: Int, height: Int) -> Caret? {
        guard height >= 3 else { return nil }
        let strip = Layout(width, height)
        return ComposerRow.composerCaret(bottom: strip.bottom, origin: strip.origin, width: strip.width,
                                         anchor: strip.anchor, composer: composer)
    }

    private func drawWordmark(into canvas: inout ScreenCanvas, above end: Int, width: Int) {
        guard end > 1 else { return }
        let dart = [
            "▀▀▄▄",
            " ▀█████▄▄",
            "   ▀████████▄▄",
            "  ▄███▀▀▀",
            "▄▀▀",
        ]
        let letters = [
            "██   ██  ██████  ██████  ████████",
            "▀██▄██▀  ██      ██         ██",
            "  ███    █████   █████      ██",
            "  ███    ██      ██         ██",
            "  ███    ██████  ██████     ██",
        ]
        let full = end >= 7 && width >= 38
        let mark = full && width >= 56
        let label = full ? letters : ["YEET"]
        let inset = mark ? 17 : 0
        let x = max(0, (width - inset - ScreenText.columns(of: label[0])) / 2)
        for (index, line) in label.enumerated() {
            let row = end - label.count + index
            if mark {
                canvas.write(dart[index], row: row, column: x, style: ScreenLine.Style(.accentHot))
            }
            canvas.write(line, row: row, column: x + inset, style: mark ? .bold : ScreenLine.Style(.accentHot, bold: true))
        }
    }
}
