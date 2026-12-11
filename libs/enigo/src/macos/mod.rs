mod macos_impl;

/// Opt-in observation of remote left-button injection for local Duet diagnosis.
pub mod duet_capture;

pub mod keycodes;
pub use self::macos_impl::{Enigo, ENIGO_INPUT_EXTRA_VALUE};
