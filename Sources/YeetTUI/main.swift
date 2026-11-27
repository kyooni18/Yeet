import CYeetTUI
import Foundation
import YeetCore
import YeetTUIScreens

// The Home screen: the workspace overview over the recent sessions. Up and down, or `k` and `j`, move the highlight. `q`,
// `Q`, or Ctrl-C quits. A resize redraws. The sessions are listed before the terminal starts, so a failure shows in the rail.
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

func draw(_ screen: HomeScreen) {
    let rows = Int(yeet_tui_rows())
    let cols = Int(yeet_tui_cols())
    yeet_tui_clear()
    yeet_tui_box()
    // The body sits between the border and the footer, with one blank row above the footer.
    if rows >= 6 && cols >= 24 {
        for (index, line) in screen.lines(width: cols - 4, height: rows - 4).enumerated() {
            let style: Int32
            switch line.style {
            case .plain: style = YEET_TUI_STYLE_PLAIN
            case .bold: style = YEET_TUI_STYLE_BOLD
            case .selected: style = YEET_TUI_STYLE_REVERSE
            }
            yeet_tui_put(Int32(index + 1), 2, line.text, style)
        }
        yeet_tui_put(Int32(rows - 2), 2, HomeScreen.footer, YEET_TUI_STYLE_PLAIN)
    }
    yeet_tui_refresh()
}

var screen = HomeScreen(workspace: workspace, sessions: sessions, loadError: loadError)
draw(screen)
loop: while true {
    let key = yeet_tui_read_key()
    switch key {
    case -1: // The terminal closed or failed to read. Stop, or the loop would spin on the error.
        break loop
    case 113, 81, 3: // q, Q, Ctrl-C
        break loop
    case yeet_tui_key_up(), 107: // Up, k
        screen.move(by: -1)
        draw(screen)
    case yeet_tui_key_down(), 106: // Down, j
        screen.move(by: 1)
        draw(screen)
    case yeet_tui_key_resize():
        draw(screen)
    default:
        continue
    }
}
yeet_tui_stop()
