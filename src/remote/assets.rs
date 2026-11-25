use std::path::{Component, Path, PathBuf};

pub(crate) const LEGACY_REMOTE_PAGE: &str = include_str!("page.html");

include!(concat!(env!("OUT_DIR"), "/remote_web_assets.rs"));

/// The WebUI installed on disk by `install.sh --web-only` (`$PREFIX/share/yeet/webui`, or
/// `YEET_WEBUI_DIR`). While it holds an `index.html` it is served instead of the embedded
/// build, read per request, so redeploying the web client needs no rebuild or restart.
pub(crate) fn installed_webui_dir() -> Option<PathBuf> {
    let dir = std::env::var_os("YEET_WEBUI_DIR")
        .map(PathBuf::from)
        .or_else(|| {
            let exe = std::env::current_exe().ok()?;
            Some(exe.parent()?.parent()?.join("share/yeet/webui"))
        })?;
    dir.join("index.html").is_file().then_some(dir)
}

/// A file inside the installed WebUI. Only plain relative paths resolve; `..`, roots and
/// prefixes never leave the directory.
pub(crate) fn installed_webui_file(dir: &Path, path: &str) -> Option<PathBuf> {
    let relative = Path::new(path);
    if path.is_empty()
        || !relative
            .components()
            .all(|component| matches!(component, Component::Normal(_)))
    {
        return None;
    }
    let file = dir.join(relative);
    file.is_file().then_some(file)
}

/// Content type of a WebUI file, matching the embedded build's table (build.rs).
pub(crate) fn webui_content_type(path: &str) -> &'static str {
    match Path::new(path).extension().and_then(|value| value.to_str()) {
        Some("html") => "text/html; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("js" | "mjs") => "text/javascript; charset=utf-8",
        Some("json" | "map") => "application/json; charset=utf-8",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("webp") => "image/webp",
        Some("ico") => "image/x-icon",
        Some("woff") => "font/woff",
        Some("woff2") => "font/woff2",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::installed_webui_file;

    #[test]
    fn installed_webui_never_serves_outside_its_directory() {
        let root = std::env::temp_dir().join(format!("yeet-webui-{}", std::process::id()));
        let dir = root.join("webui");
        std::fs::create_dir_all(dir.join("assets")).unwrap();
        std::fs::write(dir.join("index.html"), "ok").unwrap();
        std::fs::write(dir.join("assets/app.js"), "ok").unwrap();
        std::fs::write(root.join("secret.txt"), "no").unwrap();

        assert!(installed_webui_file(&dir, "assets/app.js").is_some());
        assert!(installed_webui_file(&dir, "../secret.txt").is_none());
        assert!(installed_webui_file(&dir, "assets/../../secret.txt").is_none());
        assert!(installed_webui_file(&dir, "/etc/hosts").is_none());
        assert!(installed_webui_file(&dir, "").is_none());
        std::fs::remove_dir_all(root).unwrap();
    }
}
