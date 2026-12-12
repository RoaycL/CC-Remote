//! Shared presentation policy. No toolkit, window handles or account state.
//! IDs are persisted and menu actions can outlive a view. Never recycle either.
pub const OPTION: &str = "md-ui-style";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Style {
    pub id: &'static str,
    pub action: u16,
    pub label: &'static str,
    pub switch_label: &'static str,
}

pub const CLASSIC: Style = Style {
    id: "classic",
    action: 101,
    label: "经典版",
    switch_label: "切换到经典版",
};
pub const GALLERY: Style = Style {
    id: "gallery",
    action: 102,
    label: "画廊版",
    switch_label: "切换到画廊版",
};

pub const DESKTOP: &[Style] = &[CLASSIC, GALLERY];

/// The host advertises only layouts it can render. Never overwrite a saved
/// preference just because a feature is disabled or this host is older.
pub fn resolve<'a>(supported: &'a [Style], saved: &str) -> Option<&'a Style> {
    supported
        .iter()
        .find(|s| s.id == saved)
        .or_else(|| supported.iter().find(|s| s.id == GALLERY.id))
        .or_else(|| supported.first())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stable_menu_ids_do_not_overlap_system_commands() {
        for (i, s) in DESKTOP.iter().enumerate() {
            assert!(s.action >= 100 && !s.id.is_empty());
            assert!(DESKTOP[..i]
                .iter()
                .all(|p| p.action != s.action && p.id != s.id));
        }
    }

    #[test]
    fn old_and_future_preferences_do_not_disable_the_shell() {
        for saved in ["", "future", "dark", "system"] {
            assert_eq!(resolve(DESKTOP, saved), Some(&GALLERY));
        }
        assert_eq!(resolve(DESKTOP, "classic"), Some(&CLASSIC));
        assert_eq!(resolve(&[CLASSIC], "gallery"), Some(&CLASSIC));
        assert_eq!(resolve(&[], "classic"), None);
    }
}
