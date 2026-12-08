// UU 仅控制端响应的快捷键: chords the controller keeps for itself while it
// controls a remote. Their key goes back to macOS instead of the remote, and
// the remote first gets the release of every key it holds.
//
// Stored as a JSON list of {"mods": [...], "key": "..."} in the local option
// below, in the shape of src/keyboard/shortcuts.rs bindings.

use super::shortcuts::{event_to_key_name, normalize_modifiers, Modifier};
use hbb_common::log;
use std::{collections::HashSet, sync::Mutex};

pub const OPTION: &str = "md-local-shortcuts";

#[derive(serde::Deserialize)]
struct Chord {
    mods: Vec<Modifier>,
    key: String,
}

lazy_static::lazy_static! {
    static ref CACHE: Mutex<(String, Vec<Chord>)> = Mutex::new((String::new(), Vec::new()));
    static ref PASSED: Mutex<HashSet<rdev::Key>> = Default::default();
}

fn same_mods(a: &[Modifier], b: &[Modifier]) -> bool {
    a.iter().all(|m| b.contains(m)) && b.iter().all(|m| a.contains(m))
}

fn matches(key: &str, mods: &[Modifier]) -> bool {
    let raw = hbb_common::config::LocalConfig::get_option(OPTION);
    let mut cache = CACHE.lock().unwrap();
    if cache.0 != raw {
        cache.1 = serde_json::from_str(&raw).unwrap_or_else(|err| {
            if !raw.is_empty() {
                log::warn!("Invalid {OPTION}: {err}");
            }
            Vec::new()
        });
        cache.0 = raw;
    }
    cache
        .1
        .iter()
        .any(|c| !c.mods.is_empty() && c.key == key && same_mods(&c.mods, mods))
}

/// True when the event belongs to this computer: the grab hands it back to
/// the OS and does not forward it.
pub fn passes(event: &rdev::Event) -> bool {
    match event.event_type {
        rdev::EventType::KeyPress(key) => {
            if PASSED.lock().unwrap().contains(&key) {
                return true; // auto repeat
            }
            let Some(name) = event_to_key_name(event) else {
                return false;
            };
            let (alt, ctrl, shift, command) =
                super::client::get_modifiers_state(false, false, false, false);
            let mods = normalize_modifiers(alt, ctrl, shift, command);
            if mods.is_empty() || !matches(&name, &mods) {
                return false;
            }
            PASSED.lock().unwrap().insert(key);
            // The remote must not keep ⌘ (or ⌥ / ⇧ / ⌃) down while this
            // computer handles the chord.
            super::release_remote_keys(&super::get_keyboard_mode());
            log::info!("local-only shortcut: {name}");
            true
        }
        rdev::EventType::KeyRelease(key) => PASSED.lock().unwrap().remove(&key),
        _ => false,
    }
}
