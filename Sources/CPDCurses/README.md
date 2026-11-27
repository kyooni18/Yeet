# CPDCurses

Vendored PDCursesMod (upstream commit 6a51cb8eb44263412709b038b0b60dc91c7d87eb, 2026-11-23), the C terminal library under the Swift TUI.

- `include/pdcurses.h`: public header (upstream root `curses.h`, renamed).
- `curspriv.h`, `pdcpanel.h`, `pdcterm.h`: upstream private headers from the root (`panel.h` and `term.h` renamed). The target adds this directory to the header search path.
- `pdcurses/`: portable core, 41 files.
- `vt/`: Unix backend (VT and xterm escape sequences). Selected on macOS and Linux.
- `wincon/`: Windows console backend. Selected on Windows only.
- `common/`: shared files. `vt` and `wincon` `#include` some of them directly, so they are not compiled on their own.

Build: `PDC_WIDE` and `PDC_FORCE_UTF8` on every platform, for UTF-8 text. Chtype keeps the upstream 64-bit default.

Not vendored: the other ports (ncurses, x11, sdl, gl, dos, os2, mac, plan9, fb, wingui), demos, and tests.

## Deviations from upstream

- `curses.h`, `panel.h`, and `term.h` are renamed to `pdcurses.h`, `pdcpanel.h`, and `pdcterm.h`. The Apple SDK ships all three names as system headers, and the clashing declarations broke the macOS build. Every `#include` of the renamed headers in the vendored sources is rewritten to match.
- On macOS and iOS the target builds with `-fno-modules` and `-Wno-shorten-64-to-32` (see `Package.swift`). The `CYeetTUI` shim, which includes `pdcurses.h`, also builds with `-fno-modules`. With clang modules on, the SDK's Darwin module exports the system curses prototypes, and `pdcurses/getch.c` then fails to compile. SwiftPM rejects `unsafeFlags` in dependency packages, so this package cannot be consumed by another package until those flags are removed.

## Verification

- macOS (arm64, Xcode MacOSX27.0 SDK): `swift build --target CPDCurses` builds with no warnings.
- Windows: every `pdcurses/*.c` and `wincon/*.c` passes `-fsyntax-only` under `x86_64-w64-mingw32-gcc -std=c11 -Wall -Wextra` with no errors or warnings. Linking and running on Windows are not checked.
- Linux (`vt`): not checked yet.

## Licensing

Upstream says the core is public domain, and each directory has its own "Distribution Status" in its README. `pdcurses/`, `vt/` and `wincon/` are public domain under their READMEs. The `common/` files carry no license text and that directory has no README. Check them upstream before shipping.
