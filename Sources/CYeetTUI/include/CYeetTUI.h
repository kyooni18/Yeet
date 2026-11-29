#ifndef CYEETTUI_H
#define CYEETTUI_H

/*
 * The C surface the Swift TUI calls. PDCurses macros (getmaxy, the ACS glyphs in box, KEY_RESIZE) and its types stay
 * out of this header, so the Swift side imports only these plain functions.
 */

/* Starts the full-screen terminal in raw mode with no echo and a hidden cursor. Returns 0 on success. */
int yeet_tui_start(void);

/* Restores the terminal. Call once after `yeet_tui_start` returned 0. */
void yeet_tui_stop(void);

/* Starts `path` as a new process with `argv` and the current environment, with `notify_fd` as its descriptor 3. Returns the
 * child's pid, or -1 on failure. The launcher uses this instead of fork, which is unsafe once the process has threads. */
int yeet_tui_spawn_child(const char *path, char *const argv[], int notify_fd);

int yeet_tui_rows(void);
int yeet_tui_cols(void);

/* Clears the back buffer. Nothing reaches the terminal until `yeet_tui_refresh`. */
void yeet_tui_clear(void);

/* Draws a border around the whole screen. */
void yeet_tui_box(void);

/* Style bits for `yeet_tui_put`. */
#define YEET_TUI_STYLE_PLAIN 0
#define YEET_TUI_STYLE_REVERSE 1
#define YEET_TUI_STYLE_BOLD 2
/* The colour pair sits above the style bits: `pair << YEET_TUI_STYLE_PAIR_SHIFT`. */
#define YEET_TUI_STYLE_PAIR_SHIFT 8

/* Turns colour on when the terminal has it. Returns 1 when colours are on, 0 when they are not. */
int yeet_tui_start_colors(void);

/* Gives colour pair `pair` (1 to 255) a foreground and a background, each as red, green and blue from 0 to 255. */
void yeet_tui_define_pair(int pair, int fg_r, int fg_g, int fg_b, int bg_r, int bg_g, int bg_b);

/* Paints the whole screen, and every clear, with colour pair `pair`. */
void yeet_tui_set_background(int pair);

/* Writes `text` at `row`, `col` of the back buffer, drawn with the style bits above. */
void yeet_tui_put(int row, int col, const char *text, int style);

void yeet_tui_refresh(void);

/* Puts the caret at `row`, `col` of the screen and shows it, or hides it. Both take effect at the next refresh. */
void yeet_tui_show_cursor(int row, int col);
void yeet_tui_hide_cursor(void);

/* Waits up to `timeout_ms` milliseconds for a key. Returns the character's Unicode code point, or for a key with no
 * character, `YEET_TUI_KEY_CODE_BASE` plus its code. Returns -1 when no key arrived in time or the read failed, so the
 * caller can redraw on its own clock. */
int yeet_tui_read_key(int timeout_ms);

/* Added to the code of a key with no character, so the result lies above every Unicode code point. */
#define YEET_TUI_KEY_CODE_BASE 0x110000

/* Keys without a printable character. `yeet_tui_named_key` returns the value `yeet_tui_read_key` gives one of them. */
#define YEET_TUI_KEY_UP 1
#define YEET_TUI_KEY_DOWN 2
#define YEET_TUI_KEY_LEFT 3
#define YEET_TUI_KEY_RIGHT 4
#define YEET_TUI_KEY_PAGE_UP 5
#define YEET_TUI_KEY_PAGE_DOWN 6
#define YEET_TUI_KEY_HOME 7
#define YEET_TUI_KEY_END 8
#define YEET_TUI_KEY_BACKSPACE 9
#define YEET_TUI_KEY_RESIZE 10
#define YEET_TUI_KEY_WHEEL_UP 11
#define YEET_TUI_KEY_WHEEL_DOWN 12
#define YEET_TUI_KEY_CTRL_END 13

int yeet_tui_named_key(int name);

#endif
