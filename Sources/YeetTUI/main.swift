import CYeetTUI
import Foundation
import YeetCore
import YeetTUIScreens

// The Home screen: the workspace overview over the recent sessions, with the composer under them. In the rail, `i` or Tab
// writes a prompt, and `q` quits. In the composer, keys type, and Esc returns to the rail. Ctrl-C quits from anywhere. A
// resize redraws. The sessions are listed before the terminal starts, so a failure shows in the rail.
let workspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
var sessions: [SessionSummary] = []
var loadError: String?
do {
    sessions = try await SessionStore(configDirectory: ConfigStore().directory).list(workspace: workspace)
} catch {
    loadError = String(describing: error)
}

let started = yeet_tui_start()
guard started == 0 else {
    print(started == 2 ? "yeet-tui: run it in a terminal" : "yeet-tui: the terminal could not be started")
    exit(1)
}

/// The Home key for a curses key code, or nil for a key the screen does not read.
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
    case 27: return .escape
    case 32...126: return .character(Character(Unicode.Scalar(UInt8(code))))
    default: return nil
    }
}

func draw(_ screen: HomeScreen) {
    let rows = Int(yeet_tui_rows())
    let cols = Int(yeet_tui_cols())
    yeet_tui_clear()
    yeet_tui_box()
    var caret: Caret?
    // The body sits between the border and the footer, with one blank row above the footer.
    if rows >= 6 && cols >= 24 {
        let width = cols - 4
        let height = rows - 4
        for (index, line) in screen.lines(width: width, height: height).enumerated() {
            let style: Int32
            switch line.style {
            case .plain: style = YEET_TUI_STYLE_PLAIN
            case .bold: style = YEET_TUI_STYLE_BOLD
            case .selected: style = YEET_TUI_STYLE_REVERSE
            }
            yeet_tui_put(Int32(index + 1), 2, line.text, style)
        }
        yeet_tui_put(Int32(rows - 2), 2, screen.footer, YEET_TUI_STYLE_PLAIN)
        caret = screen.caret(width: width, height: height)
    }
    // The body starts one row down and two columns in, inside the border.
    if let caret {
        yeet_tui_show_cursor(Int32(caret.row + 1), Int32(caret.column + 2))
    } else {
        yeet_tui_hide_cursor()
    }
    yeet_tui_refresh()
}

var screen = HomeScreen(workspace: workspace, sessions: sessions, loadError: loadError)
draw(screen)
loop: while true {
    let code = yeet_tui_read_key()
    switch code {
    case -1: // The terminal closed or failed to read. Stop, or the loop would spin on the error.
        break loop
    case 3: // Ctrl-C
        break loop
    case yeet_tui_named_key(YEET_TUI_KEY_RESIZE):
        draw(screen)
    default:
        guard let key = homeKey(code) else { continue }
        if screen.handle(key) {
            break loop
        }
        draw(screen)
    }
}
yeet_tui_stop()
