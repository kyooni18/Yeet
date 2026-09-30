//! Spatial focus shared by every workbench view.
//!
//! Each frame, the renderer registers where the focusable zones of the visible
//! view ended up on screen. Arrow keys (and `hjkl` outside text entry) first
//! move inside the focused zone; a key the zone does not consume moves focus to
//! the nearest zone in that direction. Navigation therefore follows the actual
//! layout at every terminal size instead of per-view hard-coded jumps.
//!
//! Tab / Shift+Tab always switch the element of the view's left rail
//! (sessions, changed files), whichever zone is focused.
use super::{App, Mode};
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::layout::Rect;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Up,
    Down,
    Left,
    Right,
}

impl Direction {
    /// Arrows always; `hjkl` only where the key cannot be typed text.
    pub fn from_key(event: &KeyEvent, vim: bool) -> Option<Self> {
        if !event.modifiers.is_empty() {
            return None;
        }
        Some(match event.code {
            KeyCode::Up => Self::Up,
            KeyCode::Down => Self::Down,
            KeyCode::Left => Self::Left,
            KeyCode::Right => Self::Right,
            KeyCode::Char('k') if vim => Self::Up,
            KeyCode::Char('j') if vim => Self::Down,
            KeyCode::Char('h') if vim => Self::Left,
            KeyCode::Char('l') if vim => Self::Right,
            _ => return None,
        })
    }

    fn opposite(self) -> Self {
        match self {
            Self::Up => Self::Down,
            Self::Down => Self::Up,
            Self::Left => Self::Right,
            Self::Right => Self::Left,
        }
    }
}

/// Focusable regions a view can expose. Views register only the zones they
/// actually drew, so hidden rails or inspectors are skipped automatically.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Zone {
    /// Left rail: sessions or changed files.
    Rail,
    /// Primary content: transcript, activity list, patch.
    Main,
    /// Right-hand detail pane with its action button.
    Inspector,
    /// Prompt composer.
    Composer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FocusView {
    Session,
    Home,
    Diff,
}

#[derive(Debug, Clone, Default)]
pub struct FocusMap {
    view: Option<FocusView>,
    zones: Vec<(Zone, Rect)>,
    /// Last move, so pressing the opposite direction returns to where focus
    /// came from even when another zone is geometrically as close.
    last_move: Option<(Zone, Direction, Zone)>,
}

impl FocusMap {
    /// Starts a new frame; the move memory survives frames.
    pub fn begin(&mut self, view: Option<FocusView>) {
        self.view = view;
        self.zones.clear();
    }

    pub fn view(&self) -> Option<FocusView> {
        self.view
    }

    pub fn register(&mut self, zone: Zone, rect: Rect) {
        if rect.width == 0 || rect.height == 0 {
            return;
        }
        self.zones.retain(|(existing, _)| *existing != zone);
        self.zones.push((zone, rect));
    }

    pub fn contains(&self, zone: Zone) -> bool {
        self.rect(zone).is_some()
    }

    fn rect(&self, zone: Zone) -> Option<Rect> {
        self.zones
            .iter()
            .find(|(existing, _)| *existing == zone)
            .map(|(_, rect)| *rect)
    }

    /// Nearest registered zone that lies entirely in `direction` from `from`.
    pub fn neighbor(&self, from: Zone, direction: Direction) -> Option<Zone> {
        let origin = self.rect(from)?;
        if let Some((previous, moved, entered)) = self.last_move
            && entered == from
            && moved == direction.opposite()
            && self
                .rect(previous)
                .is_some_and(|rect| beyond(origin, rect, direction))
        {
            return Some(previous);
        }
        self.zones
            .iter()
            .filter(|(zone, rect)| *zone != from && beyond(origin, *rect, direction))
            .min_by_key(|(_, rect)| score(origin, *rect, direction))
            .map(|(zone, _)| *zone)
    }

    pub fn remember(&mut self, from: Zone, direction: Direction, to: Zone) {
        self.last_move = Some((from, direction, to));
    }

    /// Focus moved by other means (click, Enter, `i`); stop reversing.
    pub fn forget(&mut self) {
        self.last_move = None;
    }
}

fn beyond(origin: Rect, rect: Rect, direction: Direction) -> bool {
    match direction {
        Direction::Left => rect.right() <= origin.left(),
        Direction::Right => rect.left() >= origin.right(),
        Direction::Up => rect.bottom() <= origin.top(),
        Direction::Down => rect.top() >= origin.bottom(),
    }
}

/// Gap along the travel axis plus how far the candidate sits off the origin's
/// center on the cross axis (zero when the center lies within it).
fn score(origin: Rect, rect: Rect, direction: Direction) -> u32 {
    let gap = match direction {
        Direction::Left => origin.left() - rect.right(),
        Direction::Right => rect.left() - origin.right(),
        Direction::Up => origin.top() - rect.bottom(),
        Direction::Down => rect.top() - origin.bottom(),
    };
    let (center, start, end) = match direction {
        Direction::Left | Direction::Right => (
            origin.y as u32 * 2 + origin.height as u32,
            rect.top() as u32 * 2,
            rect.bottom() as u32 * 2,
        ),
        Direction::Up | Direction::Down => (
            origin.x as u32 * 2 + origin.width as u32,
            rect.left() as u32 * 2,
            rect.right() as u32 * 2,
        ),
    };
    let cross = if center < start {
        start - center
    } else {
        center.saturating_sub(end)
    };
    gap as u32 * 2 + cross
}

impl App {
    /// Zone that currently owns keyboard focus in `view`.
    pub(crate) fn focused_zone(&self, view: FocusView) -> Zone {
        match view {
            FocusView::Session if self.sidebar_focus => Zone::Rail,
            FocusView::Session if self.input_focused => Zone::Composer,
            FocusView::Session => Zone::Main,
            FocusView::Home if self.input_focused => Zone::Composer,
            // A zone the current layout hides falls back to the main list.
            FocusView::Home if self.focus_map.contains(self.home_focus) => self.home_focus,
            FocusView::Home => Zone::Main,
            FocusView::Diff if self.focus_map.contains(self.diff_focus) => self.diff_focus,
            FocusView::Diff => Zone::Main,
        }
    }

    pub(crate) fn focus_zone(&mut self, view: FocusView, zone: Zone) {
        self.focus_map.forget();
        match (view, zone) {
            (FocusView::Session, Zone::Rail) => {
                self.sidebar_focus = true;
                self.input_focused = false;
                self.sidebar_cursor = self.current_sidebar_index();
            }
            (FocusView::Session | FocusView::Home, Zone::Composer) => {
                self.sidebar_focus = false;
                self.input_focused = true;
            }
            (FocusView::Session, _) => {
                self.sidebar_focus = false;
                self.input_focused = false;
            }
            (FocusView::Home, zone) => {
                self.input_focused = false;
                self.home_focus = zone;
                let targets = self.home_zone_targets(zone);
                if !targets.is_empty()
                    && !self
                        .home
                        .selected
                        .as_ref()
                        .is_some_and(|selected| targets.contains(selected))
                {
                    self.home.selected = targets.first().cloned();
                }
            }
            (FocusView::Diff, zone) => self.diff_focus = zone,
        }
    }

    /// The view the focus map describes, if it is the one receiving keys.
    fn active_focus_view(&self) -> Option<FocusView> {
        let view = self.focus_map.view()?;
        let live = match (view, self.mode) {
            (FocusView::Diff, Mode::Diff) => true,
            (FocusView::Home, Mode::Chat) => self.home_visible(),
            (FocusView::Session, Mode::Chat) => !self.home_visible(),
            _ => false,
        };
        live.then_some(view)
    }

    /// Tab cycling and cross-zone arrow moves. Keys a zone consumes itself are
    /// left for the view's own handler.
    pub(crate) fn handle_focus_key(&mut self, event: &KeyEvent) -> bool {
        let Some(view) = self.active_focus_view() else {
            return false;
        };
        let zone = self.focused_zone(view);
        if matches!(event.code, KeyCode::Tab | KeyCode::BackTab)
            && (event.modifiers - KeyModifiers::SHIFT).is_empty()
        {
            // A draft owns Tab for command completion.
            if zone == Zone::Composer && !self.input.is_empty() {
                return false;
            }
            let backwards =
                event.code == KeyCode::BackTab || event.modifiers.contains(KeyModifiers::SHIFT);
            return self.cycle_rail(view, backwards);
        }
        let Some(direction) = Direction::from_key(event, zone != Zone::Composer) else {
            return false;
        };
        if self.zone_consumes(view, zone, direction) {
            return false;
        }
        let Some(next) = self.focus_map.neighbor(zone, direction) else {
            return false;
        };
        self.focus_zone(view, next);
        self.focus_map.remember(zone, direction, next);
        true
    }

    /// Whether `direction` moves within `zone` rather than out of it.
    fn zone_consumes(&self, view: FocusView, zone: Zone, direction: Direction) -> bool {
        let vertical = matches!(direction, Direction::Up | Direction::Down);
        match (view, zone) {
            (_, Zone::Composer) => !self.input.is_empty(),
            (_, Zone::Inspector) => false,
            (FocusView::Session, Zone::Rail) | (FocusView::Diff, _) => vertical,
            (FocusView::Session, Zone::Main) => match direction {
                Direction::Up => true,
                Direction::Down => !self.transcript_at_end(),
                _ => false,
            },
            (FocusView::Home, zone) => match direction {
                Direction::Up => true,
                Direction::Down => {
                    let targets = self.home_zone_targets(zone);
                    targets.last() != self.home.selected.as_ref() && !targets.is_empty()
                }
                _ => false,
            },
        }
    }

    fn transcript_at_end(&self) -> bool {
        match self.selected_work {
            Some(index) => index + 1 >= self.work_rows.len(),
            None => {
                self.work_rows.is_empty() && (self.follow_tail || self.scroll_y >= self.max_scroll)
            }
        }
    }

    fn cycle_rail(&mut self, view: FocusView, backwards: bool) -> bool {
        match view {
            FocusView::Session => self.cycle_session(backwards),
            FocusView::Home => {
                let sessions = self.home_zone_targets(Zone::Rail);
                if sessions.is_empty() {
                    return false;
                }
                self.home
                    .select_within(&sessions, if backwards { -1 } else { 1 }, true);
                if !self.input_focused {
                    self.home_focus = if self.focus_map.contains(Zone::Rail) {
                        Zone::Rail
                    } else {
                        Zone::Main
                    };
                }
                true
            }
            FocusView::Diff => {
                let Some(diff) = self.diff_tabs.get_mut(self.active_diff) else {
                    return false;
                };
                let count = diff.paths.len();
                if count > 1 {
                    let next = if backwards {
                        (diff.selected + count - 1) % count
                    } else {
                        (diff.selected + 1) % count
                    };
                    diff.move_file(next as isize - diff.selected as isize);
                }
                true
            }
        }
    }

    /// Items a Home zone navigates. Sessions live in the rail when it is
    /// shown; the compact layout folds them into the activity list.
    pub(crate) fn home_zone_targets(&self, zone: Zone) -> Vec<crate::workbench::ResourceTarget> {
        let content = &self.home.content;
        let rail = self.focus_map.contains(Zone::Rail);
        let items: Vec<_> = match zone {
            Zone::Rail => content.sessions.iter().collect(),
            Zone::Main if rail => content
                .recent_views
                .iter()
                .chain(&content.tasks)
                .chain(&content.diffs)
                .collect(),
            Zone::Main => content.items().collect(),
            Zone::Inspector | Zone::Composer => Vec::new(),
        };
        let mut targets = Vec::new();
        for item in items {
            if !targets.contains(&item.target) {
                targets.push(item.target.clone());
            }
        }
        targets
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn neighbors_follow_layout_and_reverse_the_last_move() {
        // Home-like layout: tall rail, activity and inspector over a composer.
        let mut map = FocusMap::default();
        map.begin(Some(FocusView::Home));
        map.register(Zone::Rail, Rect::new(0, 1, 23, 40));
        map.register(Zone::Main, Rect::new(26, 1, 54, 36));
        map.register(Zone::Inspector, Rect::new(83, 1, 61, 36));
        map.register(Zone::Composer, Rect::new(23, 37, 121, 4));

        // The composer shares the rail's edge but sits far off its center.
        assert_eq!(map.neighbor(Zone::Rail, Direction::Right), Some(Zone::Main));
        assert_eq!(
            map.neighbor(Zone::Main, Direction::Right),
            Some(Zone::Inspector)
        );
        assert_eq!(
            map.neighbor(Zone::Inspector, Direction::Left),
            Some(Zone::Main)
        );
        assert_eq!(
            map.neighbor(Zone::Composer, Direction::Left),
            Some(Zone::Rail)
        );
        assert_eq!(
            map.neighbor(Zone::Main, Direction::Down),
            Some(Zone::Composer)
        );
        assert_eq!(map.neighbor(Zone::Main, Direction::Up), None);

        // Reversing a move returns to its origin even on a geometric tie.
        map.remember(Zone::Main, Direction::Down, Zone::Composer);
        assert_eq!(
            map.neighbor(Zone::Composer, Direction::Up),
            Some(Zone::Main)
        );
        map.remember(Zone::Inspector, Direction::Down, Zone::Composer);
        assert_eq!(
            map.neighbor(Zone::Composer, Direction::Up),
            Some(Zone::Inspector)
        );
        map.forget();

        map.begin(Some(FocusView::Home));
        map.register(Zone::Main, Rect::new(0, 1, 80, 36));
        assert!(!map.contains(Zone::Rail));
        assert_eq!(map.neighbor(Zone::Main, Direction::Left), None);
    }
}
