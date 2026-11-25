# Yeet native app

Yeet as an app on macOS, Windows and Linux. **It is not a Remote client.** Nothing listens on a
port, there is no HTTP, WebSocket, login or cookie. The pieces:

```
web/src/                the Mün UI (shared with the Remote WebUI, one source of truth)
native/src/             the native build's entry and the two modules that replace HTTP
  transport.ts            WebSocket-shaped connection over Tauri IPC (Channel + invoke)
  attachments.ts          composer uploads as IPC calls
native/src-tauri/       Tauri 2 host (Rust): embeds the Yeet crate, owns the window
  src/gateway.rs          IPC commands over yeet::remote::embedded::EmbeddedGateway
src/remote/embedded.rs  (Yeet crate) the semantic gateway without a server
```

The UI speaks the same semantic protocol as Remote (`docs/REMOTE_PROTOCOL.md`), but the gateway
runs inside the app process and replies are delivered over IPC. The `hello`/`welcome`/snapshot
handshake, resume, attachments and every UI action therefore behave as on Remote, and the Rust
core stays the only owner of agent, tool and session logic.

## One `.yeet` folder

The app uses Yeet's own state directory (`YEET_CONFIG_DIR`, else `~/.yeet`; on a clean Linux/Windows
install `$XDG_CONFIG_HOME/yeet` / `%APPDATA%\Yeet`): `settings.json`, `config.json`, credentials,
sessions, memory, MCP and skills are the ones the TUI reads. Both front ends attach to the same
per-workspace background daemon, so a session started in the TUI is live in the app and vice versa.
The only file the app adds is `native.json`:

```json
{ "version": 1, "workspace": "~/Code/project", "window": { "width": 1280, "height": 840, "maximized": false } }
```

`workspace` is the project a first launch opens (default: home directory, like Remote). Unknown keys
are preserved. After that the app restores the last workspace and session.

The app re-runs its own executable for Yeet's helper processes (`__background-daemon`, sandbox
helpers); `src-tauri/src/main.rs` mirrors the Yeet binary's entry points for that.

## Build

Requires Rust, Node 20+ (also needed by the Yeet runtime), a built Mün checkout linked into `web/`
(`npm --prefix web run link:mun`), and `npm --prefix RuntimeSource run build`. Linux also needs
`libwebkit2gtk-4.1-dev libgtk-3-dev librsvg2-dev libayatana-appindicator3-dev`; Windows needs WebView2.

```sh
npm install
npm run dev        # vite + the app window
npm run build      # bundles: .app/.dmg, .msi/.exe, .deb/.AppImage under src-tauri/target/release/bundle
npm run typecheck
```

The runtime is bundled as a resource and selected through `YEET_RUNTIME_DIR` (an existing value wins;
an installed `~/.local/share/yeet/runtime` is the fallback). CI: `.github/workflows/native.yml`.
