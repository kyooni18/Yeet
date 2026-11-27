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

/* Writes `text` at `row`, `col` of the back buffer, drawn with the style bits above. */
void yeet_tui_put(int row, int col, const char *text, int style);

void yeet_tui_refresh(void);

/* Blocks until a key arrives. Returns the key code, or -1 on error. */
int yeet_tui_read_key(void);

/* The key code that PDCurses reports when the terminal is resized. */
int yeet_tui_key_resize(void);

/* The key codes that PDCurses reports for the arrow keys. */
int yeet_tui_key_up(void);
int yeet_tui_key_down(void);

#endif
