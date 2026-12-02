import CYeetTUI
import Foundation
import YeetTerminal
import YeetTUIScreens

/// What wakes the loop: a key (in the `yeet_tui_read_key` numbering the handlers read), a resize, a Ctrl+Z suspend, or a
/// wake to drain run updates and count the ages up.
enum LoopInput: Sendable {
    case key(Int32)
    /// An editing key with no legacy code: word motions, undo, a line break in the composer, or a bracketed paste whole.
    case edit(ScreenKey)
    /// A click, drag or release of a mouse button (wheel turns come as keys).
    case mouse(MouseEvent)
    case resize
    case suspend
    case wake
}

/// The terminal the TUI draws on. It is the pure-Swift VT session by default; `YEET_TUI_BACKEND=pdcurses`, and Windows until
/// it has a VT session, take the PDCurses path instead. Either way the loop reads one stream of inputs and paints canvases.
@MainActor final class TerminalBackend {
    private enum Kind {
        case vt(TerminalSession)
        case curses(colors: Bool)
    }

    let inputs: AsyncStream<LoopInput>
    private let continuation: AsyncStream<LoopInput>.Continuation
    private var kind: Kind
    private var renderer: TerminalRenderer
    private var lastFrame: TerminalFrame?
    private var lastCursor: TerminalCursor?
    private var pollers: [Task<Void, Never>] = []

    /// How often the loop wakes with nothing else to do: run updates and prompts are picked up at least this often.
    private static let wakeInterval: Duration = .milliseconds(50)

    /// Takes the terminal, or prints why it cannot and exits.
    static func start(environment: [String: String] = ProcessInfo.processInfo.environment) -> TerminalBackend {
        let (stream, continuation) = AsyncStream<LoopInput>.makeStream(bufferingPolicy: .unbounded)
        let depth = ColorDepth.detect(environment: environment)
        #if os(Windows)
        let wantsCurses = true
        #else
        let wantsCurses = environment["YEET_TUI_BACKEND"]?.lowercased() == "pdcurses"
        #endif
        if !wantsCurses {
            do {
                let session = try TerminalSession.start(environment: environment) { event in
                    for input in Self.inputs(for: event) { continuation.yield(input) }
                }
                let backend = TerminalBackend(kind: .vt(session), inputs: stream, continuation: continuation, depth: depth)
                backend.startWakes()
                return backend
            } catch TerminalSession.StartError.notATerminal {
                print("yeet-tui: run it in a terminal")
                exit(1)
            } catch {
                // A platform with no VT session falls through to curses.
            }
        }
        let started = yeet_tui_start()
        guard started == 0 else {
            print(started == 2 ? "yeet-tui: run it in a terminal" : "yeet-tui: the terminal could not be started")
            exit(1)
        }
        let colors = yeet_tui_start_colors() == 1
        if colors {
            for foreground in ScreenLine.Style.Foreground.allCases {
                for background in ScreenLine.Style.Background.allCases {
                    let fg = Palette.rgb(foreground), bg = Palette.rgb(background)
                    yeet_tui_define_pair(Self.colorPair(foreground, background), Int32(fg.red), Int32(fg.green), Int32(fg.blue),
                                         Int32(bg.red), Int32(bg.green), Int32(bg.blue))
                }
            }
            yeet_tui_set_background(Self.colorPair(.text, .background))
        }
        let backend = TerminalBackend(kind: .curses(colors: colors), inputs: stream, continuation: continuation,
                                      depth: colors ? .ansi256 : .none)
        backend.startCursesReader()
        backend.startWakes()
        return backend
    }

    private init(kind: Kind, inputs: AsyncStream<LoopInput>, continuation: AsyncStream<LoopInput>.Continuation, depth: ColorDepth) {
        self.kind = kind
        self.inputs = inputs
        self.continuation = continuation
        renderer = TerminalRenderer(colorDepth: depth)
    }

    /// Wakes the loop now, from any thread: a run update was posted.
    nonisolated func wake() {
        continuation.yield(.wake)
    }

    var size: (columns: Int, rows: Int) {
        switch kind {
        case .vt(let session): return session.size
        case .curses: return (Int(yeet_tui_cols()), Int(yeet_tui_rows()))
        }
    }

    /// Draws a canvas and places the cursor, a bar where the view takes text, or hides it.
    func paint(_ canvas: ScreenCanvas, caret: Caret?) {
        switch kind {
        case .vt(let session):
            let frame = frame(of: canvas)
            let cursor = caret.map { TerminalCursor(row: $0.row, column: $0.column, shape: .blinkingBar) }
            if frame == lastFrame && cursor == lastCursor { return }
            session.write(renderer.render(frame, cursor: cursor))
            lastFrame = frame
            lastCursor = cursor
        case .curses(let colors):
            yeet_tui_clear()
            for row in 0..<canvas.height {
                for span in canvas.spans(row: row) {
                    yeet_tui_put(Int32(row), Int32(span.column), span.text, Self.cursesStyle(span.style, colors: colors))
                }
            }
            if let caret {
                yeet_tui_show_cursor(Int32(caret.row), Int32(caret.column))
            } else {
                yeet_tui_hide_cursor()
            }
            yeet_tui_refresh()
        }
    }

    /// Puts `text` on the clipboard: OSC 52 through the terminal and the platform's own tool.
    func copy(_ text: String) {
        if case .vt(let session) = kind { session.write(Clipboard.osc52(text)) }
        Clipboard.copyWithTool(text)
    }

    /// Reports pointer movement with no button held, which a menu needs to follow the pointer.
    func setMouseMotion(_ enabled: Bool) {
        if case .vt(let session) = kind { session.setMouseMotion(enabled) }
    }

    /// Forgets what is on screen, so the next paint draws it whole.
    func invalidate() {
        renderer.invalidate()
        lastFrame = nil
        lastCursor = nil
    }

    /// Ctrl+Z: hands the terminal back to the shell until the job is continued.
    func suspend() {
        guard case .vt(let session) = kind else { return }
        session.suspend()
        invalidate()
    }

    /// Restores the terminal. Safe to call more than once.
    func stop() {
        for poller in pollers { poller.cancel() }
        pollers = []
        continuation.finish()
        switch kind {
        case .vt(let session): session.stop()
        case .curses: yeet_tui_stop()
        }
    }

    // MARK: Input

    private func startWakes() {
        let continuation = continuation
        pollers.append(Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.wakeInterval)
                continuation.yield(.wake)
            }
        })
    }

    /// PDCurses reads keys by polling: a read that waits would hold the main actor.
    private func startCursesReader() {
        let continuation = continuation
        pollers.append(Task { @MainActor in
            while !Task.isCancelled {
                let code = yeet_tui_read_key(0)
                if code == -1 {
                    try? await Task.sleep(for: .milliseconds(15))
                } else if code == yeet_tui_named_key(YEET_TUI_KEY_RESIZE) {
                    continuation.yield(.resize)
                } else {
                    continuation.yield(.key(code))
                }
            }
        })
    }

    /// The loop inputs for a terminal event. Keys become the codes the handlers read until they read key events whole.
    nonisolated static func inputs(for event: TerminalEvent) -> [LoopInput] {
        switch event {
        case .key(let key):
            if key.modifiers == .ctrl, key.code == .char("z") { return [.suspend] }
            if let edit = editKey(for: key) { return [.edit(edit)] }
            return code(for: key).map { [.key($0)] } ?? []
        case .paste(let text):
            return [.edit(.paste(text))]
        case .mouse(let mouse):
            switch mouse.button {
            case .wheelUp: return [.key(yeet_tui_named_key(YEET_TUI_KEY_WHEEL_UP))]
            case .wheelDown: return [.key(yeet_tui_named_key(YEET_TUI_KEY_WHEEL_DOWN))]
            case .wheelLeft, .wheelRight: return []
            default: return [.mouse(mouse)]
            }
        case .resize:
            return [.resize]
        case .focus, .background, .keyboardEnhancement:
            return []
        }
    }

    /// The readline and editor keys, which the legacy codes cannot carry. Ctrl+U, Ctrl+W and the plain keys keep their codes.
    nonisolated static func editKey(for key: KeyEvent) -> ScreenKey? {
        let mods = key.modifiers
        switch key.code {
        case .enter where mods.contains(.shift) || mods.contains(.alt):
            return .newline
        case .backspace where mods.contains(.alt) || mods.contains(.ctrl):
            return .deleteWordBackward
        case .delete:
            return mods.contains(.alt) || mods.contains(.ctrl) ? .deleteWordForward : .deleteForward
        case .left where mods.contains(.alt) || mods.contains(.ctrl):
            return .wordLeft
        case .right where mods.contains(.alt) || mods.contains(.ctrl):
            return .wordRight
        case .char(let character):
            let lower = Character(character.lowercased())
            if mods == .ctrl || mods == [.ctrl, .shift] {
                switch lower {
                case "j": return .newline
                case "a": return .lineStart
                case "e": return .lineEnd
                case "k": return .killToEnd
                case "r": return .historySearch
                case "_", "/", "-", "7": return .undo
                case "z" where mods.contains(.shift): return .redo
                default: return nil
                }
            }
            if mods.contains(.alt), !mods.contains(.ctrl) {
                switch lower {
                case "b": return .wordLeft
                case "f": return .wordRight
                case "d": return .deleteWordForward
                case "z": return mods.contains(.shift) || character == "Z" ? .redo : .undo
                default: return nil
                }
            }
            return nil
        default:
            return nil
        }
    }

    nonisolated static func code(for key: KeyEvent) -> Int32? {
        let mods = key.modifiers.subtracting(.shift)
        let named = { (name: Int32) in yeet_tui_named_key(name) }
        switch key.code {
        case .char(let character):
            if mods == .ctrl, let ascii = character.lowercased().unicodeScalars.first?.value, ascii >= 0x40, ascii < 0x80 {
                return Int32(ascii & 0x1F)
            }
            if mods == .alt {
                // The tab keys: Alt+] and Alt+[ cycle, Alt+Shift+] and Alt+Shift+[ move the diff tab.
                switch character {
                case "]": return key.modifiers.contains(.shift) ? 0x02D8 : 0x2265
                case "[": return key.modifiers.contains(.shift) ? 0x00AF : 0x2264
                case "}": return 0x02D8
                case "{": return 0x00AF
                default: return nil
                }
            }
            guard mods.isEmpty, let scalar = character.unicodeScalars.first else { return nil }
            return Int32(scalar.value)
        case .enter: return mods.isEmpty ? 13 : nil
        case .tab: return key.modifiers.isEmpty ? 9 : nil
        case .backspace: return 127
        case .escape: return 27
        case .up: return named(YEET_TUI_KEY_UP)
        case .down: return named(YEET_TUI_KEY_DOWN)
        case .left: return named(YEET_TUI_KEY_LEFT)
        case .right: return named(YEET_TUI_KEY_RIGHT)
        case .home: return named(YEET_TUI_KEY_HOME)
        case .end: return mods.contains(.ctrl) ? named(YEET_TUI_KEY_CTRL_END) : named(YEET_TUI_KEY_END)
        case .pageUp: return mods.contains(.ctrl) ? 0x2264 : named(YEET_TUI_KEY_PAGE_UP)
        case .pageDown: return mods.contains(.ctrl) ? 0x2265 : named(YEET_TUI_KEY_PAGE_DOWN)
        case .insert, .delete, .function: return nil
        }
    }

    // MARK: Output

    private func frame(of canvas: ScreenCanvas) -> TerminalFrame {
        var frame = TerminalFrame(columns: canvas.width, rows: canvas.height)
        let monochrome = renderer.colorDepth == .none
        for row in 0..<canvas.height {
            for column in 0..<canvas.width {
                let cell = canvas[row, column]
                var style = CellStyle(foreground: .rgb(Palette.rgb(cell.style.foreground)),
                                      background: .rgb(Palette.rgb(cell.style.background ?? .background)))
                if cell.style.isBold { style.attributes.insert(.bold) }
                if cell.style.isItalic { style.attributes.insert(.italic) }
                if cell.style.isUnderlined { style.attributes.insert(.underline) }
                if cell.style.isStruck { style.attributes.insert(.strikethrough) }
                if cell.style.isDim { style.attributes.insert(.dim) }
                style.link = cell.style.link
                if monochrome && cell.style.isHighlighted { style.attributes.insert(.reverse) }
                frame[row, column] = TerminalCell(cell.text, style)
            }
        }
        return frame
    }

    /// The colour pair of a foreground on a background, numbered from 1. Pair 0 is the terminal's own colours.
    private static func colorPair(_ foreground: ScreenLine.Style.Foreground, _ background: ScreenLine.Style.Background) -> Int32 {
        let foregrounds = ScreenLine.Style.Foreground.allCases
        let backgrounds = ScreenLine.Style.Background.allCases
        let fg = foregrounds.firstIndex(of: foreground) ?? 0
        let bg = backgrounds.firstIndex(of: background) ?? 0
        return Int32(1 + fg * backgrounds.count + bg)
    }

    /// The curses attribute for a style: its colour pair and bold bit, or reverse for a highlight without colour.
    private static func cursesStyle(_ style: ScreenLine.Style, colors: Bool) -> Int32 {
        var bits: Int32 = YEET_TUI_STYLE_PLAIN
        if style.isBold { bits |= YEET_TUI_STYLE_BOLD }
        guard colors else {
            if style.isHighlighted { bits |= YEET_TUI_STYLE_REVERSE }
            return bits
        }
        return (colorPair(style.foreground, style.background ?? .background) << YEET_TUI_STYLE_PAIR_SHIFT) | bits
    }
}

/// The Rust `yeet` dark palette, which the screens' style roles are drawn in until themes arrive.
enum Palette {
    static func rgb(_ foreground: ScreenLine.Style.Foreground) -> RGB {
        switch foreground {
        case .text: return RGB(242, 242, 242)
        case .muted: return RGB(134, 134, 134)
        case .dim: return RGB(188, 188, 188)
        case .accent: return RGB(82, 156, 255)
        case .accentHot: return RGB(122, 182, 255)
        case .border: return RGB(54, 54, 54)
        case .borderDim: return RGB(34, 34, 34)
        case .warning: return RGB(250, 196, 82)
        case .success: return RGB(108, 210, 140)
        case .error: return RGB(255, 102, 102)
        case .user: return RGB(220, 220, 220)
        case .keyword: return RGB(198, 120, 221)
        case .string: return RGB(152, 195, 121)
        case .comment: return RGB(112, 120, 128)
        case .number: return RGB(209, 154, 102)
        case .type: return RGB(229, 192, 123)
        case .function: return RGB(97, 175, 239)
        case .punctuation: return RGB(171, 178, 191)
        case .heading: return RGB(122, 182, 255)
        case .link: return RGB(86, 182, 194)
        case .diffAdd: return RGB(108, 210, 140)
        case .diffDel: return RGB(255, 120, 120)
        }
    }

    static func rgb(_ background: ScreenLine.Style.Background) -> RGB {
        switch background {
        case .background: return RGB(16, 16, 16)
        case .surface: return RGB(24, 24, 24)
        case .raised: return RGB(34, 34, 34)
        case .code: return RGB(12, 12, 12)
        case .selected: return RGB(44, 44, 44)
        case .added: return RGB(21, 31, 24)
        case .removed: return RGB(36, 21, 21)
        case .user: return RGB(30, 30, 30)
        }
    }
}
