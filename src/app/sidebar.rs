//! Keyboard navigation inside the session sidebar.
use super::App;
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

#[derive(Debug, PartialEq, Eq)]
pub(super) enum SidebarKey {
    Ignored,
    Handled,
    NewSession,
}

impl App {
    /// Keys inside the focused sidebar. Entering and leaving it is spatial
    /// (see `focus`), and Tab / Shift+Tab cycle sessions from any zone.
    pub(super) fn handle_sidebar_key(&mut self, event: &KeyEvent) -> SidebarKey {
        if !self.sidebar_focus || !(event.modifiers - KeyModifiers::SHIFT).is_empty() {
            return SidebarKey::Ignored;
        }
        if self.sidebar_nav_ids.is_empty() {
            self.sidebar_focus = false;
            return SidebarKey::Ignored;
        }
        let last = self.sidebar_nav_ids.len() - 1;
        match event.code {
            KeyCode::Up | KeyCode::Char('k') => {
                self.sidebar_cursor = self.sidebar_cursor.saturating_sub(1);
            }
            KeyCode::Down | KeyCode::Char('j') => {
                self.sidebar_cursor = (self.sidebar_cursor + 1).min(last);
            }
            KeyCode::Home | KeyCode::Char('g') => self.sidebar_cursor = 0,
            KeyCode::End | KeyCode::Char('G') => self.sidebar_cursor = last,
            KeyCode::Enter | KeyCode::Char(' ') => {
                if let Some(Some(id)) = self.sidebar_nav_ids.get(self.sidebar_cursor)
                    && self.state.current_session_id.as_deref() != Some(id.as_str())
                {
                    self.sidebar_load_request = Some(id.clone());
                    self.follow_tail = true;
                }
                self.sidebar_focus = false;
                self.input_focused = true;
            }
            KeyCode::Char('n' | '+') => {
                self.sidebar_focus = false;
                self.input_focused = true;
                return SidebarKey::NewSession;
            }
            // Swallow everything else so typing never leaks into the draft.
            _ => {}
        }
        SidebarKey::Handled
    }

    /// Tab / Shift+Tab: load the next / previous session listed in the sidebar.
    pub(super) fn cycle_session(&mut self, backwards: bool) -> bool {
        let ids: Vec<&String> = self.sidebar_nav_ids.iter().flatten().collect();
        if ids.len() < 2 {
            return false;
        }
        let current = ids
            .iter()
            .position(|id| Some(id.as_str()) == self.state.current_session_id.as_deref());
        let next = match (current, backwards) {
            (Some(index), false) => (index + 1) % ids.len(),
            (Some(index), true) => (index + ids.len() - 1) % ids.len(),
            (None, false) => 0,
            (None, true) => ids.len() - 1,
        };
        let id = ids[next].clone();
        if self.sidebar_focus {
            self.sidebar_cursor = self
                .sidebar_nav_ids
                .iter()
                .position(|row| row.as_deref() == Some(id.as_str()))
                .unwrap_or(self.sidebar_cursor);
        }
        self.sidebar_load_request = Some(id);
        self.follow_tail = true;
        true
    }

    pub(super) fn current_sidebar_index(&self) -> usize {
        self.sidebar_nav_ids
            .iter()
            .position(|id| id.as_deref() == self.state.current_session_id.as_deref())
            .unwrap_or(0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::focus::{FocusView, Zone};
    use ratatui::layout::Rect;

    fn key(code: KeyCode) -> KeyEvent {
        KeyEvent::new(code, KeyModifiers::NONE)
    }

    #[test]
    fn arrows_move_between_sidebar_transcript_and_composer_and_tab_cycles() {
        let mut app = App::default();
        app.sidebar_nav_ids = vec![Some("a".into()), Some("b".into())];
        app.state.current_session_id = Some("a".into());
        app.focus_map.begin(Some(FocusView::Session));
        app.focus_map.register(Zone::Rail, Rect::new(0, 1, 30, 40));
        app.focus_map
            .register(Zone::Main, Rect::new(30, 1, 100, 35));
        app.focus_map
            .register(Zone::Composer, Rect::new(30, 36, 100, 5));

        // A draft keeps Left for the caret and Tab for completion.
        app.input = "/mo".into();
        assert!(!app.handle_focus_key(&key(KeyCode::Left)));
        assert!(!app.handle_focus_key(&key(KeyCode::Tab)));
        assert!(!app.sidebar_focus);

        app.input.clear();
        assert!(app.handle_focus_key(&key(KeyCode::Left)));
        assert!(app.sidebar_focus);
        assert_eq!(
            app.handle_sidebar_key(&key(KeyCode::Char('j'))),
            SidebarKey::Handled
        );
        app.handle_sidebar_key(&key(KeyCode::Enter));
        assert!(!app.sidebar_focus && app.input_focused);
        assert_eq!(app.take_sidebar_load_request().as_deref(), Some("b"));

        app.state.current_session_id = Some("b".into());
        assert!(app.handle_focus_key(&key(KeyCode::Tab)));
        assert_eq!(app.take_sidebar_load_request().as_deref(), Some("a"));
        assert!(app.handle_focus_key(&KeyEvent::new(KeyCode::BackTab, KeyModifiers::SHIFT)));
        assert_eq!(app.take_sidebar_load_request().as_deref(), Some("a"));

        // Rail -> transcript -> (at the end) composer, following the layout.
        app.focus_zone(FocusView::Session, Zone::Rail);
        assert!(app.handle_focus_key(&key(KeyCode::Char('l'))));
        assert_eq!(app.focused_zone(FocusView::Session), Zone::Main);
        assert!(app.handle_focus_key(&key(KeyCode::Down)));
        assert_eq!(app.focused_zone(FocusView::Session), Zone::Composer);
        assert!(app.handle_focus_key(&key(KeyCode::Up)));
        assert_eq!(app.focused_zone(FocusView::Session), Zone::Main);
    }
}
