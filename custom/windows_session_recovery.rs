use std::{
    future::Future,
    time::{Duration, Instant},
};

#[derive(Default)]
pub(super) struct PortForwardProbe {
    retry_after: Option<(u32, Instant)>,
}

impl PortForwardProbe {
    #[cfg(windows)]
    pub(super) async fn has_active(&mut self, serving: u32) -> bool {
        if self.is_deferred(serving, Instant::now()) {
            return true;
        }
        let active = crate::ipc::get_port_forward_session_count(1000)
            .await
            .unwrap_or(0)
            != 0;
        self.record(serving, Instant::now(), active);
        active
    }

    fn is_deferred(&self, serving: u32, now: Instant) -> bool {
        self.retry_after
            .is_some_and(|(session, deadline)| session == serving && now < deadline)
    }

    fn record(&mut self, serving: u32, now: Instant, active: bool) {
        self.retry_after = active.then(|| (serving, now + Duration::from_secs(2)));
    }
}

pub(super) async fn automatic_server_target(
    serving: u32,
    detected: u32,
    pinned: bool,
    has_port_forward: impl Future<Output = bool>,
) -> Option<u32> {
    if detected == u32::MAX || serving == detected || pinned {
        return None;
    }
    (!has_port_forward.await).then_some(detected)
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::tokio;
    use std::future::ready;

    #[test]
    fn rechecks_active_tunnels_after_two_seconds_or_when_the_serving_session_changes() {
        let mut probe = PortForwardProbe::default();
        let start = Instant::now();
        assert!(!probe.is_deferred(4, start));

        probe.record(4, start, true);
        assert!(probe.is_deferred(4, start + Duration::from_secs(1)));
        assert!(!probe.is_deferred(7, start + Duration::from_secs(1)));
        let retry = start + Duration::from_secs(2);
        assert!(!probe.is_deferred(4, retry));

        probe.record(4, retry, false);
        assert!(!probe.is_deferred(4, retry));
    }

    #[tokio::test]
    async fn retries_the_same_session_change_after_the_tunnel_ends() {
        assert_eq!(automatic_server_target(4, 7, false, ready(true)).await, None);
        assert_eq!(automatic_server_target(4, 7, false, ready(false)).await, Some(7));
    }

    #[tokio::test]
    async fn keeps_the_session_during_a_console_gap_or_explicit_selection() {
        for (detected, pinned) in [(u32::MAX, false), (7, true)] {
            assert_eq!(
                automatic_server_target(4, detected, pinned, ready(false)).await,
                None
            );
        }
    }
}
