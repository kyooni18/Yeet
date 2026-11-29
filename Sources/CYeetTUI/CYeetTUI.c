#include "CYeetTUI.h"

#include <locale.h>
#include <pdcurses.h>

#ifndef _WIN32
#include <sys/ioctl.h>
#include <termios.h>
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
    /* The locale lets PDCurses read and write text outside ASCII. */
    setlocale(LC_ALL, "");
    if (initscr() == NULL) {
        return 1;
    }
    /* Raw mode passes Ctrl-C through as a key, so the caller decides when to quit. */
    raw();
    PDC_set_function_key(FUNCTION_KEY_COPY, 0);
#ifndef _WIN32
    /* PDCurses' VT raw() does not clear ISIG. Leave restoration to endwin(). */
    struct termios input;
    if (tcgetattr(STDIN_FILENO, &input) == 0) {
        input.c_lflag &= ~ISIG;
        tcsetattr(STDIN_FILENO, TCSANOW, &input);
    }
#endif
    noecho();
    keypad(stdscr, TRUE);
    scrollok(stdscr, FALSE);
    /* Claim the wheel so the terminal does not scroll its own history while the TUI is active. */
    nc_mousemask(MOUSE_WHEEL_SCROLL | BUTTON4_PRESSED | BUTTON5_PRESSED, NULL);
    curs_set(0);
    return 0;
}

void yeet_tui_stop(void) {
    curs_set(1);
    endwin();
}

#ifndef _WIN32
#include <fcntl.h>
#include <spawn.h>

extern char **environ;

int yeet_tui_spawn_child(const char *path, char *const argv[], int notify_fd) {
    /* Descriptor 3 is the child's target, so a pipe that already sits there moves out of the way first. */
    int source = notify_fd;
    int moved = -1;
    if (notify_fd == 3) {
        moved = fcntl(notify_fd, F_DUPFD_CLOEXEC, 4);
        if (moved < 0) {
            return -1;
        }
        source = moved;
    }
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        if (moved >= 0) close(moved);
        return -1;
    }
    posix_spawn_file_actions_adddup2(&actions, source, 3);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, path, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (moved >= 0) close(moved);
    return rc == 0 ? (int)pid : -1;
}
#else
int yeet_tui_spawn_child(const char *path, char *const argv[], int notify_fd) {
    (void)path;
    (void)argv;
    (void)notify_fd;
    return -1;
}
#endif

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

int yeet_tui_start_colors(void) {
    if (!has_colors()) {
        return 0;
    }
    start_color();
    return 1;
}

/* Gives `pair` a foreground and a background, each as 0 to 255 per channel. Each pair owns two colour numbers, from 16
 * up, so the colours of the pairs never collide. A terminal with no extended colours keeps the pair as it was. */
void yeet_tui_define_pair(int pair, int fg_r, int fg_g, int fg_b, int bg_r, int bg_g, int bg_b) {
    int fg = 16 + 2 * pair;
    int bg = fg + 1;
    init_extended_color(fg, fg_r * 1000 / 255, fg_g * 1000 / 255, fg_b * 1000 / 255);
    init_extended_color(bg, bg_r * 1000 / 255, bg_g * 1000 / 255, bg_b * 1000 / 255);
    init_extended_pair(pair, fg, bg);
}

/* Paints the whole back buffer with `pair`, so the screen and every clear take its background. */
void yeet_tui_set_background(int pair) {
    bkgd(COLOR_PAIR(pair) | ' ');
}

void yeet_tui_put(int row, int col, const char *text, int style) {
    chtype attrs = A_NORMAL;
    if (style & YEET_TUI_STYLE_REVERSE) {
        attrs |= A_REVERSE;
    }
    if (style & YEET_TUI_STYLE_BOLD) {
        attrs |= A_BOLD;
    }
    /* The colour pair rides in the bits above the style bits. Pair 0 is the terminal's own colours. */
    attrs |= COLOR_PAIR((style >> YEET_TUI_STYLE_PAIR_SHIFT) & 0xff);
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

/* A character comes back as its code point. A key with no character comes back as its PDCurses code, shifted by
 * YEET_TUI_KEY_CODE_BASE so the two cannot be confused. */
int yeet_tui_read_key(int timeout_ms) {
    wint_t ch = 0;
    timeout(timeout_ms);
    int result = get_wch(&ch);
    if (result == ERR) {
        return -1;
    }
    if (result == KEY_CODE_YES) {
        if (ch == KEY_MOUSE) {
            MEVENT event;
            if (nc_getmouse(&event) == OK) {
                if (event.bstate & BUTTON4_PRESSED) return yeet_tui_named_key(YEET_TUI_KEY_WHEEL_UP);
                if (event.bstate & BUTTON5_PRESSED) return yeet_tui_named_key(YEET_TUI_KEY_WHEEL_DOWN);
            }
            return -1;
        }
        return YEET_TUI_KEY_CODE_BASE + (int)ch;
    }
    return (int)ch;
}

int yeet_tui_named_key(int name) {
    switch (name) {
    case YEET_TUI_KEY_UP: return YEET_TUI_KEY_CODE_BASE + KEY_UP;
    case YEET_TUI_KEY_DOWN: return YEET_TUI_KEY_CODE_BASE + KEY_DOWN;
    case YEET_TUI_KEY_LEFT: return YEET_TUI_KEY_CODE_BASE + KEY_LEFT;
    case YEET_TUI_KEY_RIGHT: return YEET_TUI_KEY_CODE_BASE + KEY_RIGHT;
    case YEET_TUI_KEY_PAGE_UP: return YEET_TUI_KEY_CODE_BASE + KEY_PPAGE;
    case YEET_TUI_KEY_PAGE_DOWN: return YEET_TUI_KEY_CODE_BASE + KEY_NPAGE;
    case YEET_TUI_KEY_HOME: return YEET_TUI_KEY_CODE_BASE + KEY_HOME;
    case YEET_TUI_KEY_END: return YEET_TUI_KEY_CODE_BASE + KEY_END;
    case YEET_TUI_KEY_BACKSPACE: return YEET_TUI_KEY_CODE_BASE + KEY_BACKSPACE;
    case YEET_TUI_KEY_RESIZE: return YEET_TUI_KEY_CODE_BASE + KEY_RESIZE;
    case YEET_TUI_KEY_WHEEL_UP: return YEET_TUI_KEY_CODE_BASE + KEY_MAX + 1;
    case YEET_TUI_KEY_WHEEL_DOWN: return YEET_TUI_KEY_CODE_BASE + KEY_MAX + 2;
    case YEET_TUI_KEY_CTRL_END: return YEET_TUI_KEY_CODE_BASE + CTL_END;
    default: return -2;
    }
}
