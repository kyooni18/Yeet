use super::{App, Mode, WorkbenchTab, files::FilesState, focus::Zone};
use crate::{
    model::FrontendCommand,
    workbench::{ResourceTarget, WorkspaceContent},
};
use crossterm::event::{KeyCode, KeyEvent};
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub(crate) enum HomeAction {
    Select(ResourceTarget),
    Open(ResourceTarget),
    NewSession,
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    #[test]
    fn stable_resource_targets_open_files_and_deleted_directory_diffs() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let run = |args: &[&str]| {
            let output = Command::new("git")
                .current_dir(&root)
                .args(args)
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
        };
        run(&["init", "-q"]);
        std::fs::create_dir(root.join("nested")).unwrap();
        let path = root.join("nested/real.rs");
        std::fs::write(&path, "before\n").unwrap();
        run(&["add", "."]);
        run(&[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-qm",
            "Fixture",
        ]);
        let mut app = App::default();
        app.input = "Keep this draft".into();
        app.cursor = 3;
        app.open_resource(ResourceTarget::File(path.clone()));
        app.open_resource(ResourceTarget::File(path.clone()));
        assert_eq!(app.mode, Mode::Files);
        assert_eq!(app.files.as_ref().unwrap().tabs, vec![path.clone()]);
        assert_eq!(
            app.files.as_ref().unwrap().selected_path(),
            Some(path.clone())
        );
        app.observe_workbench_view();
        assert_eq!(
            app.recent_views.entries()[0].target,
            ResourceTarget::File(path.clone())
        );
        std::fs::remove_dir_all(root.join("nested")).unwrap();
        app.open_resource(ResourceTarget::Diff(path.clone()));
        assert_eq!(app.mode, Mode::Diff);
        let diff = &app.diff_tabs[app.active_diff];
        assert!(diff.error.is_none(), "{:?}", diff.error);
        assert_eq!(diff.selected_path(), Some(path.clone()));
        assert!(diff.lines.iter().any(|line| line == "-before"));
        app.observe_workbench_view();
        assert_eq!(
            app.recent_views.entries()[0].target,
            ResourceTarget::Diff(path)
        );
        assert_eq!(app.input, "Keep this draft");
        assert_eq!(app.cursor, 3);
    }
}

impl App {
    pub fn workspace_path(&self) -> PathBuf {
        self.state
            .known_workspaces
            .iter()
            .find(|workspace| workspace.is_current)
            .map(|workspace| PathBuf::from(&workspace.path))
            .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")))
    }

    pub(crate) fn observe_workbench_view(&mut self) {
        let resource = match self.mode {
            Mode::Chat if !self.home_visible() => {
                let target = self
                    .state
                    .current_session_id
                    .as_ref()
                    .map_or(ResourceTarget::CurrentSession, |id| {
                        ResourceTarget::Session(id.clone())
                    });
                let title = self
                    .state
                    .saved_sessions
                    .iter()
                    .find(|session| Some(&session.id) == self.state.current_session_id.as_ref())
                    .map(|session| session.display_title())
                    .unwrap_or_else(|| "Current session".into());
                Some((target, title))
            }
            Mode::Files => self.files.as_ref().map(|files| {
                if let Some(path) = files
                    .active_tab
                    .and_then(|index| files.tabs.get(index))
                    .cloned()
                {
                    let title = path
                        .strip_prefix(self.workspace_path())
                        .unwrap_or(&path)
                        .display()
                        .to_string();
                    (
                        if files.diff {
                            ResourceTarget::Diff(path)
                        } else {
                            ResourceTarget::File(path)
                        },
                        title,
                    )
                } else {
                    (ResourceTarget::Files(files.dir.clone()), "Files".into())
                }
            }),
            Mode::Diff => self.diff_tabs.get(self.active_diff).and_then(|diff| {
                diff.selected_path().map(|path| {
                    let title = path
                        .strip_prefix(&diff.root)
                        .unwrap_or(&path)
                        .display()
                        .to_string();
                    (ResourceTarget::Diff(path), title)
                })
            }),
            // Overlays retain the underlying view's visit time.
            Mode::Chat => None,
            _ => return,
        };
        if let Some((target, title)) = resource {
            if self.observed_resource.as_ref() != Some(&target) {
                self.recent_views.visit(target.clone(), title);
                self.observed_resource = Some(target);
            } else {
                self.recent_views.update_title(&target, title);
            }
        } else {
            self.observed_resource = None;
        }
    }

    pub(crate) fn refresh_home(&mut self, force: bool) {
        self.home.refresh_git(&self.workspace_path(), force);
        self.home.replace_content(WorkspaceContent::collect(
            &self.state,
            &self.recent_views,
            &self.home.git,
        ));
    }

    pub(crate) fn apply_home_action(&mut self, action: HomeAction) {
        match action {
            HomeAction::Select(target) => {
                self.home_focus = if self.home_zone_targets(Zone::Main).contains(&target) {
                    Zone::Main
                } else {
                    Zone::Rail
                };
                self.home.selected = Some(target);
                self.input_focused = false;
            }
            HomeAction::Open(target) => self.open_resource(target),
            HomeAction::NewSession => {
                self.activate_workbench_tab(WorkbenchTab::Session);
                self.input_focused = true;
                self.workbench_command = Some(FrontendCommand::NewSession);
            }
        }
    }

    /// Route stable shared resource targets through the existing workbench.
    pub fn open_resource(&mut self, target: ResourceTarget) {
        match target {
            ResourceTarget::Session(id) => {
                self.activate_workbench_tab(WorkbenchTab::Session);
                if self.state.current_session_id.as_ref() != Some(&id) {
                    self.workbench_command = Some(FrontendCommand::LoadSession { session_id: id });
                }
                self.follow_tail = true;
            }
            ResourceTarget::CurrentSession | ResourceTarget::Task(_) => {
                self.activate_workbench_tab(WorkbenchTab::Session)
            }
            ResourceTarget::Files(path) => {
                let tabs = self
                    .files
                    .as_ref()
                    .map(|files| files.tabs.clone())
                    .unwrap_or_default();
                let mut files = FilesState::open(path);
                files.tabs = tabs;
                self.files = Some(files);
                self.mode = Mode::Files;
            }
            ResourceTarget::Diff(path) => self.open_diff(Some(path)),
            ResourceTarget::File(path) => {
                if !path.exists() {
                    self.backend_message = Some(format!("File unavailable: {}", path.display()));
                    return;
                }
                if self.files.is_none() {
                    self.files = Some(FilesState::open(self.workspace_path()));
                }
                if let Some(files) = &mut self.files {
                    files.open_path(path, false);
                }
                self.mode = Mode::Files;
            }
            ResourceTarget::Status => {
                self.mode = Mode::Status;
                self.workbench_command = Some(FrontendCommand::RequestAuth);
            }
        }
        self.home_targets.clear();
        self.tab_targets.clear();
    }

    /// Shared queue for pointer actions and the existing session sidebar.
    pub fn take_workbench_command(&mut self) -> Option<FrontendCommand> {
        self.workbench_command.take().or_else(|| {
            self.take_sidebar_load_request()
                .map(|session_id| FrontendCommand::LoadSession { session_id })
        })
    }

    pub(crate) fn handle_home_key(&mut self, event: &KeyEvent) -> bool {
        if self.mode != Mode::Chat
            || !self.home_visible()
            || self.state.error_message.is_some()
            || self.state.pending_shell_permission.is_some()
            || self.state.pending_native_app_permission.is_some()
            || !event.modifiers.is_empty()
        {
            return false;
        }
        if self.input_focused {
            if event.code == KeyCode::Esc {
                self.input_focused = false;
                return true;
            }
            return false;
        }
        // Arrows that leave a zone were already taken by the focus map; the
        // rest move within the focused list.
        let zone = self.focused_zone(super::focus::FocusView::Home);
        let targets = self.home_zone_targets(zone);
        match event.code {
            KeyCode::Char('i') => self.input_focused = true,
            KeyCode::Esc => {}
            KeyCode::Down | KeyCode::Char('j') => self.home.select_within(&targets, 1, false),
            KeyCode::Up | KeyCode::Char('k') => self.home.select_within(&targets, -1, false),
            KeyCode::PageDown => self.home.select_within(&targets, 8, false),
            KeyCode::PageUp => self.home.select_within(&targets, -8, false),
            KeyCode::Home | KeyCode::Char('g') => {
                self.home.select_within(&targets, isize::MIN, false)
            }
            KeyCode::End | KeyCode::Char('G') => {
                self.home.select_within(&targets, isize::MAX, false)
            }
            KeyCode::Enter | KeyCode::Char(' ') => {
                if let Some(target) = self.home.selected.clone() {
                    self.open_resource(target);
                }
            }
            KeyCode::Char('r') => self.refresh_home(true),
            KeyCode::Char('n' | '+') => self.apply_home_action(HomeAction::NewSession),
            _ => return false,
        }
        true
    }
}
