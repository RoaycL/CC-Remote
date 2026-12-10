use crate::ui_interface;
use base::config::keys::{
    OPTION_DISABLE_UNLOCK_PIN, OPTION_HIDE_NETWORK_SETTINGS, OPTION_HIDE_PROXY_SETTINGS,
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

    fn status(&mut self, window: u64, pin: Option<PinStamp>) -> &'static str {
        if !self.matches(window) {
            return "closed";
        }
        if self.unlocked != pin {
            self.unlocked = None;
        }
        if self.touch != pin {
            self.touch = None;
        }
        if self.code != pin {
            self.code = None;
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

fn current_pin() -> String {
    if ui_interface::is_installed()
        && ui_interface::get_builtin_option(OPTION_DISABLE_UNLOCK_PIN) != "Y"
    {
        ui_interface::get_unlock_pin()
    } else {
        String::new()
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
    if !enabled() || !GRANT.lock().unwrap().matches(window) {
        return "closed";
    }
    let current = stamp(window, &current_pin());
    GRANT.lock().unwrap().status(window, current)
}

pub(super) fn authorized(window: u64) -> bool {
    matches!(status(window), "none" | "unlocked")
}

pub(super) fn authorize_code(window: u64) -> bool {
    if !enabled() {
        return false;
    }
    let pin = stamp(window, &current_pin());
    let mut grant = GRANT.lock().unwrap();
    let state = grant.status(window, pin);
    matches!(state, "none" | "unlocked") || (state == "locked" && grant.code == pin)
}

pub(super) fn pin_updated(window: u64, pin: &str) -> bool {
    let actual = current_pin();
    let confirmed = actual == pin;
    let mut grant = GRANT.lock().unwrap();
    if grant.matches(window) {
        grant.unlocked = confirmed.then(|| stamp(window, pin)).flatten();
        grant.touch = None;
        grant.code = None;
    }
    confirmed
}

fn unlock_allowed(network: bool) -> bool {
    if network {
        !config::is_disable_settings()
            && ui_interface::get_builtin_option(OPTION_HIDE_NETWORK_SETTINGS) != "Y"
            && ui_interface::get_builtin_option(OPTION_HIDE_PROXY_SETTINGS) != "Y"
    } else {
        !config::is_outgoing_only()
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

pub(crate) fn command(input: &str) -> String {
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
        } if unlock_allowed(network) => {
            let pin = current_pin();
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
            if unlock_allowed(network)
                && cfg!(target_os = "macos")
                && LocalConfig::get_option(OPTION_MD_TOUCH_ID) == "Y" =>
        {
            let pin = stamp(window, &current_pin());
            let mut grant = GRANT.lock().unwrap();
            if pin.is_none() || grant.status(window, pin) != "locked" {
                return String::new();
            }
            grant.touch = pin;
            "ok"
        }
        Command::TouchFinish {
            window,
            network,
            accepted,
        } if unlock_allowed(network)
            && cfg!(target_os = "macos")
            && LocalConfig::get_option(OPTION_MD_TOUCH_ID) == "Y" =>
        {
            let pin = stamp(window, &current_pin());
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
        let first = Some([1; 32]);
        let second = Some([2; 32]);
        assert_eq!(grant.status(window, first), "locked");
        grant.unlocked = first;
        assert_eq!(grant.status(window, first), "unlocked");
        assert_eq!(grant.status(window, second), "locked");
        assert_eq!(grant.status(window, first), "locked");
        grant.close(window);
        let reopened = grant.open();
        assert_eq!(grant.status(window, first), "closed");
        assert_eq!(grant.status(reopened, first), "locked");
        assert_eq!(grant.status(reopened, None), "none");
    }
}
