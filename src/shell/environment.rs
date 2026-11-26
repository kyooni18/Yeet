//! Process environment for model-run commands: no pagers, prompts or
//! animations, and the user's login `PATH` when Yeet itself was started
//! without one (for example from Finder or the Dock).

/// Variables that keep tools from paging, prompting, or drawing progress
/// animations when nobody is at the terminal. PTY jobs are interactive, so
/// they keep their terminal type and may still prompt.
pub(crate) fn non_interactive_environment(pty: bool) -> Vec<(&'static str, &'static str)> {
    let mut variables = vec![
        ("PAGER", "cat"),
        ("GIT_PAGER", "cat"),
        ("GH_PAGER", "cat"),
        ("MANPAGER", "cat"),
        ("NO_COLOR", "1"),
        ("PIP_PROGRESS_BAR", "off"),
        ("TQDM_DISABLE", "1"),
        ("YEET_AGENT", "1"),
    ];
    if !pty {
        variables.extend([
            ("TERM", "dumb"),
            ("GIT_TERMINAL_PROMPT", "0"),
            // Keeps the prepared message instead of waiting on an editor.
            ("GIT_EDITOR", "true"),
        ]);
    }
    variables
}

/// The `PATH` for an unsandboxed command: the user's login-shell entries
/// first, then any entries of Yeet's own `PATH` they lack. `None` keeps the
/// inherited `PATH` unchanged.
pub(crate) fn command_path() -> Option<String> {
    let login = login_shell_path()?;
    let current = std::env::var("PATH").unwrap_or_default();
    Some(merge_paths(login, &current))
}

fn merge_paths(login: &str, current: &str) -> String {
    let mut entries: Vec<&str> = Vec::new();
    for entry in login.split(':').chain(current.split(':')) {
        if !entry.is_empty() && !entries.contains(&entry) {
            entries.push(entry);
        }
    }
    entries.join(":")
}

/// The login shell's `PATH`, captured once per process. Set
/// `YEET_SHELL_LOGIN_PATH=0` to skip the capture.
fn login_shell_path() -> Option<&'static str> {
    static PATH: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    PATH.get_or_init(capture_login_path).as_deref()
}

#[cfg(any(test, not(unix)))]
fn capture_login_path() -> Option<String> {
    // Tests stay independent of the developer's shell startup files.
    None
}

#[cfg(all(unix, not(test)))]
fn capture_login_path() -> Option<String> {
    use std::{
        io::Read,
        process::{Command, Stdio},
        time::Duration,
    };
    const MARKER: &str = "__YEET_LOGIN_PATH__";
    const DEADLINE: Duration = Duration::from_secs(5);
    if std::env::var("YEET_SHELL_LOGIN_PATH").is_ok_and(|value| value == "0") {
        return None;
    }
    let shell = user_shell()?;
    let name = std::path::Path::new(&shell)
        .file_name()?
        .to_str()?
        .to_owned();
    if !matches!(name.as_str(), "zsh" | "bash" | "sh" | "ksh" | "dash") {
        return None;
    }
    // Interactive login, so both profile files and rc files (where nvm,
    // pyenv and similar tools usually live) contribute. Startup noise is
    // ignored by reading only between the markers.
    let mut command = Command::new(&shell);
    command
        .args(["-l", "-i", "-c"])
        .arg(format!("printf '\\n{MARKER}%s{MARKER}\\n' \"$PATH\""))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    crate::platform::configure_process_group(&mut command);
    let mut child = command.spawn().ok()?;
    let mut stdout = child.stdout.take()?;
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stdout.read_to_string(&mut text);
        let _ = sender.send(text);
    });
    let output = receiver.recv_timeout(DEADLINE).ok();
    if output.is_none() || child.try_wait().ok().flatten().is_none() {
        // A startup file that never returns (or a daemon holding stdout)
        // must not stall the first command.
        unsafe { libc::killpg(child.id() as libc::pid_t, libc::SIGKILL) };
    }
    let _ = child.wait();
    let output = output?;
    let path = output.split(MARKER).nth(1)?.trim();
    (!path.is_empty() && !path.contains('\0')).then(|| path.to_owned())
}

#[cfg(all(unix, not(test)))]
fn user_shell() -> Option<String> {
    if let Some(shell) = std::env::var("SHELL")
        .ok()
        .filter(|value| !value.is_empty())
    {
        return Some(shell);
    }
    // Apps started by launchd do not always inherit SHELL.
    let entry = unsafe { libc::getpwuid(libc::getuid()) };
    if entry.is_null() {
        return None;
    }
    let shell = unsafe { std::ffi::CStr::from_ptr((*entry).pw_shell) };
    shell
        .to_str()
        .ok()
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn login_entries_come_first_without_duplicates() {
        assert_eq!(
            merge_paths("/opt/homebrew/bin:/usr/bin", "/usr/bin:/bin::/usr/bin"),
            "/opt/homebrew/bin:/usr/bin:/bin"
        );
    }
}
