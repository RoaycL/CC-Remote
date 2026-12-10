use crate::{ipc, ui_interface};
use base::config::keys::{
    OPTION_DISABLE_UNLOCK_PIN, OPTION_HIDE_NETWORK_SETTINGS, OPTION_HIDE_SECURITY_SETTINGS,
    OPTION_MD_NATIVE_CORE, OPTION_MD_TOUCH_ID,
};
use hbb_common::{
    config::{self, LocalConfig},
    sha2::{Digest, Sha256},
    sodiumoxide::utils::memcmp,
};
use serde::Deserialize;
use std::sync::Mutex;

type PinStamp = [u8; 32];

#[derive(Default)]
struct Grant {
    window: u64,
    open: bool,
    unlocked: Option<PinStamp>,
    touch: Option<PinStamp>,
    code: Option<PinStamp>,
}

static GRANT: Mutex<Grant> = Mutex::new(Grant {
    window: 0,
    open: false,
    unlocked: None,
    touch: None,
    code: None,
});

pub(super) static WRITE: Mutex<()> = Mutex::new(());

impl Grant {
    fn open(&mut self) -> u64 {
        *self = Self {
            window: self.window.wrapping_add(1).max(1),
            open: true,
            ..Self::default()
        };
        self.window
    }

    fn close(&mut self, window: u64) {
        if self.matches(window) {
            *self = Self {
                window,
                ..Self::default()
            };
        }
    }

    fn matches(&self, window: u64) -> bool {
        self.open && self.window == window
    }

    fn status(&mut self, window: u64, current: Option<&str>) -> &'static str {
        if !self.matches(window) {
            return "closed";
        }
        let pin = current.and_then(|pin| stamp(window, pin));
        if self.unlocked != pin {
            self.unlocked = None;
        }
        if self.touch != pin {
            self.touch = None;
        }
        if self.code != pin {
            self.code = None;
        }
        if current.is_none() {
            return "unavailable";
        }
        match pin {
            None => "none",
            Some(_) if self.unlocked.is_some() => "unlocked",
            Some(_) => "locked",
        }
    }
}

fn enabled() -> bool {
    LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y"
}

fn current_pin() -> Option<String> {
    if ui_interface::is_installed()
        && ui_interface::get_builtin_option(OPTION_DISABLE_UNLOCK_PIN) != "Y"
    {
        ipc::get_config("unlock-pin").ok().flatten()
    } else {
        Some(String::new())
    }
}

fn stamp(window: u64, pin: &str) -> Option<PinStamp> {
    if pin.is_empty() {
        return None;
    }
    let mut digest = Sha256::new();
    digest.update(window.to_le_bytes());
    digest.update(pin);
    Some(digest.finalize().into())
}

pub(super) fn status(window: u64) -> &'static str {
    if !enabled() {
        return "closed";
    }
    let mut grant = GRANT.lock().unwrap();
    if !grant.matches(window) {
        return "closed";
    }
    let pin = current_pin();
    grant.status(window, pin.as_deref())
}

pub(super) fn authorized(window: u64) -> bool {
    matches!(status(window), "none" | "unlocked")
}

pub(super) fn authorize_code(window: u64) -> bool {
    if !enabled() {
        return false;
    }
    let pin = current_pin();
    let mut grant = GRANT.lock().unwrap();
    let state = grant.status(window, pin.as_deref());
    matches!(state, "none" | "unlocked")
        || (state == "locked" && grant.code == pin.and_then(|pin| stamp(window, &pin)))
}

pub(super) fn pin_updated(window: u64, pin: Option<&str>) {
    let mut grant = GRANT.lock().unwrap();
    if grant.matches(window) {
        grant.unlocked = pin.and_then(|pin| stamp(window, pin));
        grant.touch = None;
        grant.code = None;
    }
}

fn unlock_allowed(network: bool) -> bool {
    !config::is_disable_settings()
        && if network {
            ui_interface::get_builtin_option(OPTION_HIDE_NETWORK_SETTINGS) != "Y"
        } else {
            !config::is_outgoing_only()
                && ui_interface::get_builtin_option(OPTION_HIDE_SECURITY_SETTINGS) != "Y"
        }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Command {
    Open,
    Close {
        window: u64,
    },
    Status {
        window: u64,
    },
    Pin {
        window: u64,
        network: bool,
        purpose: String,
        entered: String,
    },
    TouchStart {
        window: u64,
        network: bool,
    },
    TouchFinish {
        window: u64,
        network: bool,
        accepted: bool,
    },
    ClearCode {
        window: u64,
    },
}

pub(crate) fn command(input: &str, synchronous: bool) -> String {
    let Ok(command) = serde_json::from_str::<Command>(input) else {
        return String::new();
    };
    if let Command::Close { window } = command {
        GRANT.lock().unwrap().close(window);
        return String::new();
    }
    if !enabled() {
        return String::new();
    }
    let reply = match command {
        Command::Open => return GRANT.lock().unwrap().open().to_string(),
        Command::Status { window } => status(window),
        Command::Pin {
            window,
            network,
            purpose,
            entered,
        } if !synchronous && unlock_allowed(network) => {
            let _write = WRITE.lock().unwrap();
            let Some(pin) = current_pin() else {
                return String::new();
            };
            if pin.is_empty() || !memcmp(pin.as_bytes(), entered.trim().as_bytes()) {
                return String::new();
            }
            let mut grant = GRANT.lock().unwrap();
            if !grant.matches(window) {
                return String::new();
            }
            match purpose.as_str() {
                "settings" => grant.unlocked = stamp(window, &pin),
                "code" if !network => grant.code = stamp(window, &pin),
                _ => return String::new(),
            }
            "ok"
        }
        Command::TouchStart { window, network }
            if !synchronous
                && unlock_allowed(network)
                && cfg!(target_os = "macos")
                && LocalConfig::get_option(OPTION_MD_TOUCH_ID) == "Y" =>
        {
            let _write = WRITE.lock().unwrap();
            let pin = current_pin();
            let mut grant = GRANT.lock().unwrap();
            if grant.status(window, pin.as_deref()) != "locked" {
                return String::new();
            }
            grant.touch = pin.and_then(|pin| stamp(window, &pin));
            "ok"
        }
        Command::TouchFinish {
            window,
            network,
            accepted,
        } if !synchronous
            && unlock_allowed(network)
            && cfg!(target_os = "macos")
            && LocalConfig::get_option(OPTION_MD_TOUCH_ID) == "Y" =>
        {
            let _write = WRITE.lock().unwrap();
            let pin = current_pin().and_then(|pin| stamp(window, &pin));
            let mut grant = GRANT.lock().unwrap();
            if !grant.matches(window) {
                return String::new();
            }
            let started = grant.touch.take();
            if accepted && pin.is_some() && pin == started {
                grant.unlocked = pin;
                "ok"
            } else {
                ""
            }
        }
        Command::ClearCode { window } => {
            let mut grant = GRANT.lock().unwrap();
            if grant.matches(window) {
                grant.code = None;
            }
            ""
        }
        _ => "",
    };
    reply.to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pin_grant_ends_when_settings_close_or_the_pin_changes() {
        let mut grant = Grant::default();
        let window = grant.open();
        let first = Some("fixture PIN A");
        let second = Some("fixture PIN B");
        assert_eq!(grant.status(window, first), "locked");
        grant.unlocked = first.and_then(|pin| stamp(window, pin));
        assert_eq!(grant.status(window, first), "unlocked");
        assert_eq!(grant.status(window, second), "locked");
        assert_eq!(grant.status(window, first), "locked");
        grant.close(window);
        let reopened = grant.open();
        assert_eq!(grant.status(window, first), "closed");
        assert_eq!(grant.status(reopened, first), "locked");
        assert_eq!(grant.status(reopened, Some("")), "none");
    }

    #[test]
    fn unreadable_host_pin_revokes_settings_authorization() {
        let mut grant = Grant::default();
        let window = grant.open();
        let pin = "fixture PIN";
        grant.unlocked = stamp(window, pin);
        assert_eq!(grant.status(window, Some(pin)), "unlocked");
        assert_eq!(grant.status(window, None), "unavailable");
        assert_eq!(grant.status(window, Some(pin)), "locked");
    }
}
