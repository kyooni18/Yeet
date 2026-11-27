#include "CYeetTUI.h"

#include <pdcurses.h>

int yeet_tui_start(void) {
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

void yeet_tui_put(int row, int col, const char *text) {
    mvaddstr(row, col, text);
}

void yeet_tui_refresh(void) {
    wrefresh(stdscr);
}

int yeet_tui_read_key(void) {
    return getch();
}

int yeet_tui_key_resize(void) {
    return KEY_RESIZE;
}
