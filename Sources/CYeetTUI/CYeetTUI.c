#include "CYeetTUI.h"

#include <pdcurses.h>

#ifndef _WIN32
#include <sys/ioctl.h>
#include <unistd.h>
#endif

/* PDCurses takes the screen size from the terminal on stdout, or on stderr, and waits until a size arrives. A terminal
 * with no size never sends one, so the wait would hang. Check first, so the caller gets an error instead. */
static int yeet_tui_has_terminal(void) {
#ifdef _WIN32
    return 1;
#else
    int fd = isatty(STDOUT_FILENO) ? STDOUT_FILENO : STDERR_FILENO;
    struct winsize size;
    if (!isatty(fd) || ioctl(fd, TIOCGWINSZ, &size) == -1) {
        return 0;
    }
    return size.ws_row >= 2 && size.ws_col >= 2;
#endif
}

/* 0 when the screen is up, 1 when curses cannot start, and 2 when there is no terminal to draw on. */
int yeet_tui_start(void) {
    if (!yeet_tui_has_terminal()) {
        return 2;
    }
    if (initscr() == NULL) {
        return 1;
    }
    /* Raw mode passes Ctrl-C through as a key, so the caller decides when to quit. */
    raw();
    noecho();
    keypad(stdscr, TRUE);
    curs_set(0);
    return 0;
}

void yeet_tui_stop(void) {
    curs_set(1);
    endwin();
}

int yeet_tui_rows(void) {
    return getmaxy(stdscr);
}

int yeet_tui_cols(void) {
    return getmaxx(stdscr);
}

void yeet_tui_clear(void) {
    erase();
}

void yeet_tui_box(void) {
    box(stdscr, 0, 0);
}

void yeet_tui_put(int row, int col, const char *text, int style) {
    chtype attrs = A_NORMAL;
    if (style & YEET_TUI_STYLE_REVERSE) {
        attrs |= A_REVERSE;
    }
    if (style & YEET_TUI_STYLE_BOLD) {
        attrs |= A_BOLD;
    }
    attrset(attrs);
    mvaddstr(row, col, text);
    attrset(A_NORMAL);
}

void yeet_tui_refresh(void) {
    wrefresh(stdscr);
}

void yeet_tui_show_cursor(int row, int col) {
    move(row, col);
    curs_set(1);
}

void yeet_tui_hide_cursor(void) {
    curs_set(0);
}

int yeet_tui_read_key(int timeout_ms) {
    timeout(timeout_ms);
    return getch();
}

int yeet_tui_named_key(int name) {
    switch (name) {
    case YEET_TUI_KEY_UP: return KEY_UP;
    case YEET_TUI_KEY_DOWN: return KEY_DOWN;
    case YEET_TUI_KEY_LEFT: return KEY_LEFT;
    case YEET_TUI_KEY_RIGHT: return KEY_RIGHT;
    case YEET_TUI_KEY_PAGE_UP: return KEY_PPAGE;
    case YEET_TUI_KEY_PAGE_DOWN: return KEY_NPAGE;
    case YEET_TUI_KEY_HOME: return KEY_HOME;
    case YEET_TUI_KEY_END: return KEY_END;
    case YEET_TUI_KEY_BACKSPACE: return KEY_BACKSPACE;
    case YEET_TUI_KEY_RESIZE: return KEY_RESIZE;
    default: return -2;
    }
}
