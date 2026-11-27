import CYeetTUI
import Foundation

// The first full-screen slice: a frame, a title, and a hint line. `q`, `Q`, or Ctrl-C quits. A resize redraws.
guard yeet_tui_start() == 0 else {
    print("yeet-tui: the terminal could not be started")
    exit(1)
}

func draw() {
    let rows = yeet_tui_rows()
    yeet_tui_clear()
    yeet_tui_box()
    yeet_tui_put(1, 2, "Yeet")
    if rows >= 4 {
        yeet_tui_put(rows - 2, 2, "q to quit")
    }
    yeet_tui_refresh()
}

draw()
loop: while true {
    let key = yeet_tui_read_key()
    switch key {
    case 113, 81, 3: // q, Q, Ctrl-C
        break loop
    case yeet_tui_key_resize():
        draw()
    default:
        continue
    }
}
yeet_tui_stop()
