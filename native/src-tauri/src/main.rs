//! Yeet native app: the Remote WebUI in a native window. The Yeet Remote server runs inside this
//! process on loopback (or an already running `yeet remote` is reused) and the window shows it,
//! so the app and a browser are the same client of the same server. State is the shared Yeet
//! directory the TUI uses, plus `native.json` for window geometry and the bind address.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod config;

use tauri::{Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent};

use config::{config_directory, NativeConfig};

pub struct Shared {
    pub directory: std::path::PathBuf,
}

/// Keeps the in-process Remote server alive for the life of the app.
#[allow(dead_code)]
struct Hosted(std::sync::Mutex<(yeet::remote::RemoteServer, yeet::remote::RemoteControl)>);

/// URL the window should show: an already running Remote is reused (the app never owns two),
/// otherwise this process hosts one. The configured port is preferred for stable WebView storage.
fn remote_url(app: &tauri::App, bind: Option<&str>) -> Result<tauri::Url, String> {
    let address = match yeet::remote::remote_status().map_err(|error| format!("{error:#}"))? {
        Some(status) => yeet::remote::remote_browser_url(&status).map_err(|error| format!("{error:#}"))?,
        None => {
            let preferred = bind.unwrap_or("127.0.0.1:7331");
            let start = |bind: &str| {
                let options = yeet::remote::RemoteOptions { bind: bind.into(), ..Default::default() };
                yeet::remote::RemoteServer::start(&options)
            };
            let server = start(preferred).or_else(|first| {
                // Port taken by something else: any free loopback port still works.
                if preferred == "127.0.0.1:0" { Err(first) } else { start("127.0.0.1:0") }
            });
            let server = server.map_err(|error| format!("{error:#}"))?;
            let control = yeet::remote::RemoteControl::start(server.address(), server.auth_handle(), false)
                .map_err(|error| format!("{error:#}"))?;
            let address = format!("http://{}", server.address());
            app.manage(Hosted(std::sync::Mutex::new((server, control))));
            address
        }
    };
    address.parse().map_err(|error| format!("{address}: {error}"))
}

/// Yeet starts helper processes by re-running its own executable. Here that executable is this
/// app, so these entry points mirror `src/main.rs` of the Yeet binary and must run before any UI.
fn run_yeet_helper() -> Option<i32> {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let fail = |error: anyhow::Error| {
        eprintln!("yeet: {error:#}");
        1
    };
    match arguments.first().map(String::as_str)? {
        "__background-daemon" => {
            let Some(workspace) = arguments.get(1).map(std::path::PathBuf::from) else {
                eprintln!("yeet: missing daemon workspace");
                return Some(1);
            };
            Some(yeet::background::run_daemon(workspace, arguments.get(2).cloned()).map_or_else(fail, |_| 0))
        }
        #[cfg(target_os = "linux")]
        "__linux-sandbox-shell" => {
            let (Some(plan), Some(command)) = (arguments.get(1), arguments.get(2)) else {
                eprintln!("yeet: missing Linux sandbox arguments");
                return Some(1);
            };
            Some(yeet::shell::run_linux_sandbox_shell_helper(std::path::Path::new(plan), command).unwrap_or_else(|error| fail(error)))
        }
        #[cfg(target_os = "windows")]
        "__windows-sandbox-shell" => {
            let (Some(command), Some(environment)) = (arguments.get(1), arguments.get(2)) else {
                eprintln!("yeet: missing Windows sandbox arguments");
                return Some(1);
            };
            Some(yeet::shell::run_windows_sandbox_shell_helper(command, environment).unwrap_or_else(|error| fail(error)))
        }
        _ => None,
    }
}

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
    if let Some(code) = run_yeet_helper() {
        std::process::exit(code);
    }
    if let Err(error) = yeet::background::cleanup_stale_artifacts() {
        eprintln!("yeet: stale background cleanup skipped: {error:#}");
    }
    let directory = config_directory();
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .manage(Shared { directory })
        .setup(|app| {
            configure_runtime(app);
            let handle = app.handle().clone();
            let shared = app.state::<Shared>();
            let saved = NativeConfig::load(&shared.directory).map(|config| config.window).unwrap_or_default();
            let config = NativeConfig::load(&shared.directory).unwrap_or_default();
            let url = remote_url(app, config.bind.as_deref())?;
            let origin = url.origin();

            let mut builder = WebviewWindowBuilder::new(app, "main", WebviewUrl::External(url))
                .title("Yeet")
                .inner_size(saved.width.max(640.0), saved.height.max(420.0))
                .min_inner_size(480.0, 360.0)
                .devtools(cfg!(debug_assertions))
                .on_navigation(move |next| next.origin() == origin)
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
