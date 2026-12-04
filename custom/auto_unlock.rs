use base::message_proto::ScreenLockState;
use hbb_common::tokio::time::{Duration, Instant};

pub(crate) const OPTION: &str = "mydesk-auto-unlock";
pub(crate) const EVENT: &str = "mydesk_auto_unlock";
pub(crate) const SAVED: &str = "mydesk-has-saved-os-password";
pub(crate) const PASSWORD: &str = "os-password";
const TIMEOUT: Duration = Duration::from_secs(7);

pub(crate) fn peer_config_id(id: &str) -> String {
    let mut parts = id.split('@');
    let id = crate::ui_interface::handle_relay_id(parts.next().unwrap_or_default());
    if let Some(server) = parts.next() {
        let server = server.split('?').next().unwrap_or_default();
        format!("{id}@{server}")
    } else {
        id.to_owned()
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum State {
    #[default]
    Unknown,
    Unlocked,
    Locked,
    Unlocking,
    Failed,
}

impl State {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Unknown => "unknown",
            Self::Unlocked => "unlocked",
            Self::Locked => "locked",
            Self::Unlocking => "unlocking",
            Self::Failed => "failed",
        }
    }
}

#[derive(Default)]
pub(crate) struct Session {
    screen: ScreenLockState,
    initial_seen: bool,
    deadline: Option<Instant>,
    failed: bool,
    pub(crate) published: State,
}

impl Session {
    pub(crate) fn observe(&mut self, screen: ScreenLockState) -> bool {
        self.screen = screen;
        if screen == ScreenLockState::Unlocked {
            self.deadline = None;
            self.failed = false;
        }
        if screen == ScreenLockState::Unknown {
            return false;
        }
        let first = !std::mem::replace(&mut self.initial_seen, true);
        first && screen == ScreenLockState::Locked
    }

    pub(crate) fn can_start(&self) -> bool {
        self.screen == ScreenLockState::Locked && self.deadline.is_none()
    }

    pub(crate) fn start(&mut self, now: Instant) {
        self.failed = false;
        self.deadline = Some(now + TIMEOUT);
    }

    pub(crate) fn expire(&mut self, now: Instant) {
        if self.deadline.is_some_and(|deadline| now >= deadline) {
            self.fail();
        }
    }

    pub(crate) fn fail(&mut self) {
        self.deadline = None;
        self.failed = true;
    }

    pub(crate) fn disconnect(&mut self) {
        self.screen = ScreenLockState::Unknown;
        self.deadline = None;
        self.failed = false;
    }

    pub(crate) fn state(&self, can_control: bool) -> State {
        if !can_control {
            return State::Unknown;
        }
        if self.deadline.is_some() {
            return State::Unlocking;
        }
        if self.failed {
            return State::Failed;
        }
        match self.screen {
            ScreenLockState::Unknown => State::Unknown,
            ScreenLockState::Unlocked => State::Unlocked,
            ScreenLockState::Locked => State::Locked,
        }
    }
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
pub(crate) async fn submit_password(password: String) -> bool {
    use std::sync::Mutex;
    static INPUT: Mutex<()> = Mutex::new(());
    // Windows attaches this thread to the secure desktop for the attempt.
    let (send, result) = hbb_common::tokio::sync::oneshot::channel();
    if let Err(error) = std::thread::Builder::new().spawn(move || {
        let submitted = INPUT
            .try_lock()
            .ok()
            .and_then(|_input| crate::platform::type_lock_screen_password(&password));
        let _ = send.send(submitted.is_some());
    }) {
        hbb_common::log::trace!("Could not start the OS login worker: {error}");
        return false;
    }
    result.await.unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failure_is_visible_and_reconnect_does_not_retry() {
        let now = Instant::now();
        let mut session = Session::default();
        assert!(!session.observe(ScreenLockState::Unknown));
        assert!(!session.can_start());
        assert!(session.observe(ScreenLockState::Locked));
        assert_eq!(session.state(true), State::Locked);
        assert_eq!(session.state(false), State::Unknown);

        session.start(now);
        assert!(!session.can_start());
        session.expire(now + Duration::from_secs(6));
        assert_eq!(session.state(true), State::Unlocking);
        assert!(!session.observe(ScreenLockState::Unknown));
        session.expire(now + TIMEOUT);
        assert_eq!(session.state(true), State::Failed);
        assert!(!session.can_start());
        assert!(!session.observe(ScreenLockState::Locked));
        assert_eq!(session.state(true), State::Failed);

        session.disconnect();
        assert_eq!(session.state(true), State::Unknown);
        assert!(!session.observe(ScreenLockState::Locked));
        assert!(session.can_start());
    }

    #[test]
    fn later_lock_requires_a_manual_attempt_and_unlock_finishes_it() {
        let now = Instant::now();
        let mut session = Session::default();
        assert!(!session.observe(ScreenLockState::Unlocked));
        assert!(!session.observe(ScreenLockState::Locked));
        assert!(session.can_start());

        session.start(now);
        assert_eq!(session.state(true), State::Unlocking);
        assert!(!session.observe(ScreenLockState::Unlocked));
        session.expire(now + TIMEOUT);
        assert_eq!(session.state(true), State::Unlocked);
        assert!(!session.can_start());
    }
}
