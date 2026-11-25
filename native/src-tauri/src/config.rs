//! The native app's settings live in the same state directory as the Yeet TUI and Remote
//! server (`<config>/native.json`), so one `.yeet` folder carries both.

use std::{
    fs, io,
    path::{Path, PathBuf},
};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const FILE_NAME: &str = "native.json";

/// Mirrors `default_config_directory` in the Yeet crate (`src/platform.rs`): `YEET_CONFIG_DIR`
/// wins, an existing `~/.yeet` is kept (always on macOS), otherwise the platform's config dir.
pub fn config_directory() -> PathBuf {
    if let Some(explicit) = std::env::var_os("YEET_CONFIG_DIR").filter(|value| !value.is_empty()) {
        return PathBuf::from(explicit);
    }
    let home = dirs::home_dir();
    if let Some(legacy) = home.as_ref().map(|home| home.join(".yeet")) {
        if legacy.exists() || cfg!(target_os = "macos") {
            return legacy;
        }
    }
    #[cfg(target_os = "windows")]
    if let Some(config) = dirs::config_dir() {
        return config.join("Yeet");
    }
    #[cfg(target_os = "linux")]
    if let Some(config) = dirs::config_dir() {
        return config.join("yeet");
    }
    home.map(|home| home.join(".yeet")).unwrap_or_else(|| PathBuf::from(".yeet"))
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct WindowState {
    pub width: f64,
    pub height: f64,
    pub x: Option<f64>,
    pub y: Option<f64>,
    pub maximized: bool,
}

impl Default for WindowState {
    fn default() -> Self {
        Self { width: 1280.0, height: 840.0, x: None, y: None, maximized: false }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct NativeConfig {
    pub version: u32,
    /// Address the in-process Remote server binds (default `127.0.0.1:7331`). A fixed port keeps
    /// the WebView's stored state (workspace, layout) stable between launches. Loopback only
    /// unless a Remote access key or passkey is set.
    pub bind: Option<String>,
    pub window: WindowState,
    /// Keys this version does not know are kept when the file is rewritten.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Default for NativeConfig {
    fn default() -> Self {
        Self { version: 1, bind: None, window: WindowState::default(), extra: Map::new() }
    }
}

impl NativeConfig {
    pub fn path(directory: &Path) -> PathBuf {
        directory.join(FILE_NAME)
    }

    /// A missing file is the default configuration; an unreadable one is an error, so the
    /// caller never silently overwrites something the user wrote by hand.
    pub fn load(directory: &Path) -> Result<Self, String> {
        let path = Self::path(directory);
        match fs::read_to_string(&path) {
            Ok(text) => serde_json::from_str(&text).map_err(|error| format!("{}: {error}", path.display())),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(format!("{}: {error}", path.display())),
        }
    }

    pub fn save(&self, directory: &Path) -> Result<(), String> {
        fs::create_dir_all(directory).map_err(|error| error.to_string())?;
        let path = Self::path(directory);
        let temporary = directory.join(format!(".{FILE_NAME}.{}.tmp", std::process::id()));
        let mut text = serde_json::to_string_pretty(self).map_err(|error| error.to_string())?;
        text.push('\n');
        fs::write(&temporary, text).map_err(|error| error.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&temporary, fs::Permissions::from_mode(0o600));
        }
        fs::rename(&temporary, &path).map_err(|error| {
            let _ = fs::remove_file(&temporary);
            error.to_string()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_keys_survive_a_rewrite() {
        let directory = tempfile::tempdir().unwrap();
        fs::write(NativeConfig::path(directory.path()), r#"{"bind":"127.0.0.1:9000","future":{"a":1}}"#).unwrap();
        let mut config = NativeConfig::load(directory.path()).unwrap();
        assert_eq!(config.bind.as_deref(), Some("127.0.0.1:9000"));
        config.window.maximized = true;
        config.save(directory.path()).unwrap();
        let saved: Value = serde_json::from_str(&fs::read_to_string(NativeConfig::path(directory.path())).unwrap()).unwrap();
        assert_eq!(saved["future"]["a"], 1);
        assert_eq!(saved["window"]["maximized"], true);
    }

    #[test]
    fn a_corrupt_file_is_reported_not_replaced() {
        let directory = tempfile::tempdir().unwrap();
        fs::write(NativeConfig::path(directory.path()), "{").unwrap();
        assert!(NativeConfig::load(directory.path()).is_err());
    }
}
