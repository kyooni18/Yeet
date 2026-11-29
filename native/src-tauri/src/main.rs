//! Yeet native app. The Mün UI is bundled and runs in the system WebView; the Yeet semantic
//! gateway runs in this process and is reached over Tauri IPC. There is no Remote server: no
//! port, no HTTP, no login. State is the shared Yeet directory (sessions, settings, daemon
//! sockets), the same one the TUI uses, plus `native.json` for window geometry.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod config;
mod gateway;

use tauri::{Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent};

use config::{config_directory, NativeConfig};

pub struct Shared {
    pub directory: std::path::PathBuf,
}

/// Yeet starts helper processes by re-running its own executable. Here that executable is this
/// app, so these entry points mirror `src/main.rs` of the Yeet binary and must run before any UI.
fn save_window_state(window: &WebviewWindow, shared: &Shared) {
    let Ok(mut config) = NativeConfig::load(&shared.directory) else { return };
    let scale = window.scale_factor().unwrap_or(1.0);
    config.window.maximized = window.is_maximized().unwrap_or(false);
    if !config.window.maximized && !window.is_minimized().unwrap_or(false) {
        if let Ok(size) = window.inner_size() {
            config.window.width = f64::from(size.width) / scale;
            config.window.height = f64::from(size.height) / scale;
        }
        if let Ok(position) = window.outer_position() {
            config.window.x = Some(f64::from(position.x) / scale);
            config.window.y = Some(f64::from(position.y) / scale);
        }
    }
    let _ = config.save(&shared.directory);
}

/// A saved position is only reused while some monitor still shows it.
fn position_visible(app: &tauri::AppHandle, x: f64, y: f64) -> bool {
    app.available_monitors().unwrap_or_default().iter().any(|monitor| {
        let scale = monitor.scale_factor();
        let (origin, size) = (monitor.position(), monitor.size());
        let (px, py) = (x * scale, y * scale);
        px >= f64::from(origin.x) - 8.0
            && py >= f64::from(origin.y)
            && px < f64::from(origin.x) + f64::from(size.width) - 64.0
            && py < f64::from(origin.y) + f64::from(size.height) - 64.0
    })
}

/// The window only ever shows the bundled UI.
fn is_bundled(url: &tauri::Url, dev: &Option<tauri::Url>) -> bool {
    (url.scheme() == "tauri" && url.host_str() == Some("localhost"))
        || (matches!(url.scheme(), "http" | "https") && url.host_str() == Some("tauri.localhost"))
        || dev.as_ref().is_some_and(|dev| url.origin() == dev.origin())
}

/// Points the Yeet core at the runtime shipped inside the app (a Tauri resource), unless the
/// user already chose one with `YEET_RUNTIME_DIR`. An installed `yeet` runtime is the fallback.
/// Set before any thread starts; the background daemon inherits it.
fn configure_runtime(app: &tauri::App) {
    if std::env::var_os("YEET_RUNTIME_DIR").is_some_and(|value| !value.is_empty()) {
        return;
    }
    let bundled = app.path().resource_dir().ok().map(|dir| dir.join("runtime"));
    let prefix = std::env::var_os("YEET_PREFIX")
        .map(std::path::PathBuf::from)
        .or_else(|| dirs::home_dir().map(|home| home.join(".local")))
        .map(|prefix| prefix.join("share/yeet/runtime"));
    if let Some(path) = bundled.into_iter().chain(prefix).find(|path| path.join("dist/bridge.js").is_file()) {
        // SAFETY: runs in setup, before the gateway or any helper thread exists.
        unsafe { std::env::set_var("YEET_RUNTIME_DIR", path) };
    }
}

fn main() {
    let directory = config_directory();
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .manage(Shared { directory })
        .manage(gateway::Gateway::default())
        .invoke_handler(tauri::generate_handler![
            gateway::gateway_info,
            gateway::gateway_open,
            gateway::gateway_send,
            gateway::gateway_close,
            gateway::gateway_store_attachment,
            gateway::gateway_remove_attachment,
        ])
        .setup(|app| {
            configure_runtime(app);
            let handle = app.handle().clone();
            let shared = app.state::<Shared>();
            let saved = NativeConfig::load(&shared.directory).map(|config| config.window).unwrap_or_default();
            let dev = if cfg!(debug_assertions) { app.config().build.dev_url.clone() } else { None };

            let mut builder = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                .title("Yeet")
                .inner_size(saved.width.max(640.0), saved.height.max(420.0))
                .min_inner_size(480.0, 360.0)
                .devtools(cfg!(debug_assertions))
                .on_navigation(move |url| is_bundled(url, &dev))
                .on_new_window(|url, _| {
                    // Links that want a new window belong to the system browser.
                    if matches!(url.scheme(), "http" | "https" | "mailto") {
                        let _ = tauri_plugin_opener::open_url(url.as_str(), None::<&str>);
                    }
                    tauri::webview::NewWindowResponse::Deny
                })
                .on_download(|_, _| false);
            if let (Some(x), Some(y)) = (saved.x, saved.y) {
                if position_visible(&handle, x, y) {
                    builder = builder.position(x, y);
                }
            }
            let window = builder.build()?;
            if saved.maximized {
                let _ = window.maximize();
            }
            let tracked = window.clone();
            window.on_window_event(move |event| {
                if matches!(event, WindowEvent::CloseRequested { .. }) {
                    save_window_state(&tracked, &handle.state::<Shared>());
                }
            });
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("Yeet native app failed");
}
