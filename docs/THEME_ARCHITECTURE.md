# Theme ownership

The Rust theme modules this file used to describe are gone; the Swift port
splits theming three ways.

**YeetCore** owns the preference and the resources. `ConfigStore` reads and
writes `theme`, `themeDark`, `themeLight` and `appearance` (`auto`, `dark`,
`light`) in `config.json` and hands them out as `ThemeSettings`.
`ThemeResources` owns the built-in catalog and its aliases (`builtinID`), and
loads theme files and directories (JSON or Lua) into named `#RRGGBB` colours.
Imported names do not choose roles there.

**YeetTUI** owns the projection to the terminal. `TUITheme` takes a handful of
base colours (background, text, accent, warning, success, error, and the
syntax and link colours) and mixes the surfaces, borders and quieter text from
them, so every theme layers the same way. A theme file's colours are laid
over the built-in of the same lightness: the last part of each colour's key is
matched to a role (`background`/`bg`, `foreground`/`fg`, `accent`/`blue`,
`red`, `green`, `keyword`, `comment`, and so on), and unmatched keys are
ignored.

`TUITheme.resolve` picks the appearance: `YEET_THEME_MODE` (`dark`, `light`)
overrides the saved one; in `auto` the background the terminal reports over
OSC 11 decides, and dark is assumed until it answers. A change in `/settings`
re-themes the running TUI without a restart.

**YeetTerminal** owns colour depth. `ColorDepth` reads `NO_COLOR`,
`COLORTERM` and `TERM`; truecolor is sent as is or downsampled to 256 or 16
colours, and `NO_COLOR` keeps the attributes (bold, dim, reverse, underline)
and drops colour.

Built-ins: `yeet`, `quiet-night`, `nord`, `catppuccin-mocha`, `rose-pine`,
`high-contrast` (dark) and `adwaita`, `solarized-light` (light). The screens
in `YeetTUIScreens` name roles only (`.accent`, `.muted`, `.selected`,
`.keyword`, ...), never colours.
