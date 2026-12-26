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
        let room = max(1, ComposerRow.layout(width: width, anchor: Self.anchor(width: width, height: height)).room)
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

    private static func anchor(width: Int, height: Int) -> Int {
        SessionScreen.contentColumn(width: width, height: height, side: 0).x + 1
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

    /// The welcome canvas for a `width` by `height` terminal: the tab row `tabs` draws, the wordmark, the composer, and the
    /// status row last.
    public func canvas(width: Int, height: Int, now: Date = Date(), tabs: [WorkbenchTab]) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)
        let column = SessionScreen.contentColumn(width: width, height: height, side: 0)
        SessionScreen.drawContentGuides(
            into: &canvas, width: width, height: height, top: 2, capacity: max(0, height - 8), side: 0)
        // The body ends one row above the composer's input row, which has one blank row under it, as the Rust session view lays out.
        drawWordmark(into: &canvas, top: 1, height: max(0, height - 5), width: width, column: column)
        let composerTop = ComposerRow.drawComposer(
            into: &canvas, bottom: height - 3, width: width, anchor: column.x + 1, composer: composer, placeholder: ComposerRow.placeholder)
        let input = ComposerRow.layout(width: width, anchor: column.x + 1)
        if let label = composer.searchLabel {
            canvas.fill(row: composerTop - 1, column: input.textColumn, width: input.room, style: .plain)
            canvas.write(label, row: composerTop - 1, column: input.textColumn, style: .muted, maxWidth: input.room)
        } else {
            composer.drawPopup(into: &canvas, above: composerTop, column: input.textColumn, width: input.room)
        }
        WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now, notice: notice)
        return canvas
    }

    /// Where the terminal caret goes: on the composer's input row, at the draft's caret.
    public func caret(width: Int, height: Int) -> Caret? {
        guard height >= 3 else { return nil }
        return ComposerRow.composerCaret(bottom: height - 3, width: width, anchor: Self.anchor(width: width, height: height),
                                  composer: composer)
    }

    /// The wordmark and its prompt, centred in the body when it is tall and wide enough, else the short brand line.
    private func drawWordmark(into canvas: inout ScreenCanvas, top: Int, height: Int, width: Int,
                              column: (x: Int, width: Int)) {
        let wordmark = [
            "█   █  █▀▀▀  █▀▀▀  ▀▀█▀▀",
            "▀█ █▀  █▄▄   █▄▄     █  ",
            "  █    █     █       █  ",
            "  ▀    ▀▀▀▀  ▀▀▀▀    ▀  ",
        ]
        let showsWordmark = width >= 30 && height >= 9
        let fullHint = "No model set · /login, then /model"
        let modelLine = model.map { "Model: \($0)" } ?? (ScreenText.columns(of: fullHint) <= column.width
            ? fullHint : "/login, then /model")
        let lines: [(String, ScreenLine.Style)] =
            (showsWordmark ? wordmark : ["YEET /"]).map { ($0, ScreenLine.Style(.accentHot, bold: true)) }
            + [("", .plain), ("What are we building?", .plain)]
            + (showsWordmark ? [("", .plain)] : [])
            + [(modelLine, .muted)]
        let first = top + max(0, height - lines.count) / 2
        for (index, (label, style)) in lines.prefix(height).enumerated() {
            let line = ScreenText.fit(label, column.width)
            let columns = ScreenText.columns(of: line)
            // Rust's centring rounds the spare columns up on the left, so a line one column short sits a column right.
            let start = column.x + max(0, (column.width - columns + 1) / 2)
            canvas.write(line, row: first + index, column: start, style: style)
        }
    }
}
