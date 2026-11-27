import CYeetTUI
import Foundation
import YeetCore
import YeetTUIScreens

// The Home screen is the workspace overview. In its rail, `i` or Tab writes a prompt, Enter or Right opens the highlighted
// session, and `q` quits. In the composer, keys type, and Esc returns to the rail. An opened session is a read-only
// transcript: the arrows and PageUp/PageDown scroll, and Esc returns to Home. Ctrl-C quits from anywhere, and a resize
// redraws. The sessions are listed before the terminal starts, so a failure shows in the rail.
let workspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
let store = SessionStore(configDirectory: ConfigStore().directory)
var sessions: [SessionSummary] = []
var loadError: String?
do {
    sessions = try await store.list(workspace: workspace)
} catch {
    loadError = String(describing: error)
}

let started = yeet_tui_start()
guard started == 0 else {
    print(started == 2 ? "yeet-tui: run it in a terminal" : "yeet-tui: the terminal could not be started")
    exit(1)
}

/// The key for a curses key code, or nil for a key the screens do not read.
func homeKey(_ code: Int32) -> HomeKey? {
    switch code {
    case yeet_tui_named_key(YEET_TUI_KEY_UP): return .up
    case yeet_tui_named_key(YEET_TUI_KEY_DOWN): return .down
    case yeet_tui_named_key(YEET_TUI_KEY_LEFT): return .left
    case yeet_tui_named_key(YEET_TUI_KEY_RIGHT): return .right
    case yeet_tui_named_key(YEET_TUI_KEY_PAGE_UP): return .pageUp
    case yeet_tui_named_key(YEET_TUI_KEY_PAGE_DOWN): return .pageDown
    case yeet_tui_named_key(YEET_TUI_KEY_HOME): return .home
    case yeet_tui_named_key(YEET_TUI_KEY_END): return .end
    case yeet_tui_named_key(YEET_TUI_KEY_BACKSPACE), 8, 127: return .backspace
    case 9: return .tab
    case 10, 13: return .enter
    case 27: return .escape
    case 32...126: return .character(Character(Unicode.Scalar(UInt8(code))))
    default: return nil
    }
}

/// The transcript of a session opened from Home. A session that cannot be read shows its load error in place of the
/// transcript.
func openSession(_ summary: SessionSummary, store: SessionStore) async -> SessionScreen {
    do {
        let stored = try await store.load(summary.id)
        return SessionScreen(
            title: stored.title, model: stored.model,
            entries: TranscriptEntry.entries(from: stored.conversation))
    } catch {
        return SessionScreen(
            title: summary.title, model: summary.model, entries: [], loadError: String(describing: error))
    }
}

/// Draws the open transcript when there is one, and the Home overview otherwise.
func draw(home: HomeScreen, session: SessionScreen?) {
    let rows = Int(yeet_tui_rows())
    let cols = Int(yeet_tui_cols())
    yeet_tui_clear()
    yeet_tui_box()
    var caret: Caret?
    // The body sits between the border and the footer, with one blank row above the footer.
    if rows >= 6 && cols >= 24 {
        let width = cols - 4
        let height = rows - 4
        let body: [ScreenLine]
        let footer: String
        if let session {
            body = session.lines(width: width, height: height)
            footer = session.footer
        } else {
            body = home.lines(width: width, height: height)
            footer = home.footer
            caret = home.caret(width: width, height: height)
        }
        for (index, line) in body.enumerated() {
            let style: Int32
            switch line.style {
            case .plain: style = YEET_TUI_STYLE_PLAIN
            case .bold: style = YEET_TUI_STYLE_BOLD
            case .selected: style = YEET_TUI_STYLE_REVERSE
            }
            yeet_tui_put(Int32(index + 1), 2, line.text, style)
        }
        yeet_tui_put(Int32(rows - 2), 2, footer, YEET_TUI_STYLE_PLAIN)
    }
    // The body starts one row down and two columns in, inside the border.
    if let caret {
        yeet_tui_show_cursor(Int32(caret.row + 1), Int32(caret.column + 2))
    } else {
        yeet_tui_hide_cursor()
    }
    yeet_tui_refresh()
}

var home = HomeScreen(workspace: workspace, sessions: sessions, loadError: loadError)
var session: SessionScreen?
draw(home: home, session: session)
loop: while true {
    let code = yeet_tui_read_key()
    switch code {
    case -1: // The terminal closed or failed to read. Stop, or the loop would spin on the error.
        break loop
    case 3: // Ctrl-C
        break loop
    case yeet_tui_named_key(YEET_TUI_KEY_RESIZE):
        draw(home: home, session: session)
    default:
        guard let key = homeKey(code) else { continue }
        if var current = session {
            let action = current.handle(key)
            session = action == .back ? nil : current
            if action == .quit {
                break loop
            }
        } else {
            if home.handle(key) {
                break loop
            }
            if let request = home.takeOpenRequest() {
                session = await openSession(request, store: store)
            }
        }
        draw(home: home, session: session)
    }
}
yeet_tui_stop()
