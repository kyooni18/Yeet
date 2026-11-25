# Yeet native app

The Remote WebUI as a desktop app on macOS, Windows and Linux: a Tauri 2 window around the
Yeet Remote server. There is no separate UI or protocol; the app is a Remote client whose server
runs in the same process.

```
web/                  the Mün WebUI (embedded into the Yeet crate when built with YEET_EXPERIMENTAL_WEBUI=1)
native/src-tauri/     Tauri host: starts the Remote server on loopback, shows it in a window
native/ui/            splash page (Tauri requires a frontend dir; the window loads the Remote URL)
```

On launch the app reuses a running `yeet remote` if there is one; otherwise it hosts one on
`127.0.0.1:7331` (falling back to a free loopback port). `yeet remote status|stop` see it either way.

## One `.yeet` folder

The app uses Yeet's state directory (`YEET_CONFIG_DIR`, else `~/.yeet`; on clean Linux/Windows
installs `$XDG_CONFIG_HOME/yeet` / `%APPDATA%\Yeet`): settings, credentials, sessions, memory, MCP,
skills, and Remote auth (`yeet remote auth ...`) are shared with the TUI, and both attach to the same
per-workspace daemon. The only file the app adds is `native.json`:

```json
{ "version": 1, "bind": "127.0.0.1:7331", "window": { "width": 1280, "height": 840, "maximized": false } }
```

Unknown keys are preserved. Non-loopback `bind` requires a Remote access key or passkey.

The app re-runs its own executable for Yeet helper processes (`__background-daemon`, sandbox
helpers); `src-tauri/src/main.rs` mirrors the Yeet binary's entry points. The runtime is bundled as
a resource (`YEET_RUNTIME_DIR` wins; `~/.local/share/yeet/runtime` is the fallback).

## Build

Needs Rust, Node 20+, a built Mün checkout linked into `web/` (`npm --prefix web run link:mun`) and
`npm --prefix RuntimeSource run build`. Linux also needs `libwebkit2gtk-4.1-dev libgtk-3-dev
librsvg2-dev libayatana-appindicator3-dev`; Windows needs WebView2.

```sh
npm install
npm run build   # builds web, then bundles .app/.dmg, .msi/.exe, .deb/.AppImage
npm run dev     # needs web/dist built first; YEET_EXPERIMENTAL_WEBUI=1 to embed it
```

CI: `.github/workflows/native.yml`.
