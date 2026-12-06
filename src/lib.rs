#[cfg(any(test, not(target_os = "linux")))]
mod audio_resampler;
mod keyboard;
#[path = "../custom/video_recovery.rs"]
mod md_video_recovery;
/// cbindgen:ignore
pub mod platform;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub use platform::{
    clip_cursor, get_cursor, get_cursor_data, get_cursor_pos, get_focused_display,
    set_cursor_pos, start_os_service,
};
#[cfg(not(any(target_os = "ios")))]
/// cbindgen:ignore
mod server;
#[cfg(not(any(target_os = "ios")))]
pub use self::server::*;
mod client;
mod md_same_account {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/same_account.rs"));
}
mod lan;
mod md_lan {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/lan.rs"));
}
#[cfg(not(target_os = "ios"))]
mod md_rendezvous_lan {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/rendezvous_lan.rs"));
}
#[cfg(not(any(target_os = "ios")))]
mod md_relay_handoff {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/relay_handoff.rs"));
}

mod md_account_gate {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/account_gate.rs"));
}

mod md_relay {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/relay.rs"));
}

mod rendezvous_mediator;
#[cfg(not(any(target_os = "ios")))]
pub use self::rendezvous_mediator::*;
/// cbindgen:ignore
pub mod common;
#[cfg(not(any(target_os = "ios")))]
pub mod ipc;
#[cfg(not(any(
    target_os = "android",
    target_os = "ios",
    feature = "flutter"
)))]
pub mod ui;
pub(crate) mod update_metadata;
pub(crate) mod update_hash;
#[cfg(target_os = "macos")]
mod manual_update;
#[cfg(target_os = "macos")]
#[path = "../custom/md_swift_bridge.rs"]
mod md_swift_bridge;
#[cfg(target_os = "macos")]
#[path = "../custom/md_bridge_events.rs"]
mod md_bridge_events;
#[cfg(target_os = "macos")]
#[path = "../custom/md_bridge_onlines.rs"]
mod md_bridge_onlines;
#[cfg(target_os = "macos")]
#[path = "../custom/md_bridge_account.rs"]
mod md_bridge_account;
mod version;
pub use version::*;
#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
mod bridge_generated;
#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
pub mod flutter;
#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
pub mod flutter_ffi;

#[cfg(all(feature = "flutter", any(target_os = "windows", target_os = "macos", target_os = "linux")))]
mod md_wallpaper {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/wallpaper.rs"));
}
use common::*;
mod auth_2fa;
mod trusted_devices;
mod md_auto_unlock {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/auto_unlock.rs"));
}
#[cfg(not(target_os = "ios"))]
mod clipboard;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub mod core_main;
#[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
pub mod config_migration {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/config_migration.rs"));

    pub fn migrate_current_profile() -> io::Result<()> {
        use hbb_common::config::Config;

        let (Some(old), Some(new)) = (
            Config::desktop_config_dir("MyDesk"),
            Config::desktop_config_dir("CC-Remote"),
        ) else {
            return Ok(());
        };
        // The process logger is initialized once with the process's own name later on, so
        // migration notes go to a file beside the profile instead of claiming the logger.
        let note = |line: String| {
            use std::io::Write;
            eprintln!("{line}");
            let _ = std::fs::create_dir_all(&new);
            if let Ok(mut file) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(new.join("config-migration.log"))
            {
                let _ = writeln!(file, "{line}");
            }
        };
        let result = migrate(&old, &new, "MyDesk", "CC-Remote", |warning| note(warning));
        if let Err(err) = &result {
            note(format!(
                "Could not migrate the MyDesk identity from {} to {}: {err}",
                old.display(),
                new.display()
            ));
        }
        result
    }

    pub(crate) fn migrate_for_startup() -> io::Result<()> {
        let mut args = std::env::args_os().skip(1);
        match args.next() {
            Some(command) if args.len() == 0
                && (command == "--version" || command == "--build-date") => return Ok(()),
            Some(command) if command == "--remove" && args.len() == 1 => {
                if args.next().is_some_and(|path| !path.as_encoded_bytes().starts_with(b"-")) {
                    return Ok(());
                }
            }
            _ => (),
        }
        migrate_current_profile()
    }
}

mod custom_server;
mod lang;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
mod port_forward;
mod port_forward_mux;

#[cfg(not(any(target_os = "android", target_os = "ios")))]
mod tray;

#[cfg(not(any(target_os = "android", target_os = "ios")))]
mod whiteboard;

#[cfg(not(any(target_os = "android", target_os = "ios")))]
mod updater;

#[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
mod md_wake {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/wake.rs"));
    #[cfg(any(feature = "flutter", test))]
    #[cfg_attr(not(feature = "flutter"), allow(dead_code))]
    pub(crate) mod relay_sync {
        include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/relay_sync.rs"));
    }
}

mod ui_cm_interface;
mod ui_interface;
mod ui_session_interface;

mod hbbs_http;

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
pub mod clipboard_file;

pub mod privacy_mode;

#[cfg(windows)]
pub mod virtual_display_manager;

mod kcp_stream;

#[cfg(test)]
mod md_quartz_capturer {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/quartz_capturer.rs"));
}
