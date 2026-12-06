use std::time::{Duration, Instant};

pub(crate) const CONTROLLER_INTERVAL: Duration = Duration::from_secs(2);
#[cfg(not(target_os = "ios"))]
pub(crate) const HOST_INTERVAL: Duration = Duration::from_secs(1);

#[derive(Default)]
pub(crate) struct RefreshLimit {
    last: Option<Instant>,
}

impl RefreshLimit {
    pub(crate) fn try_acquire(&mut self, now: Instant, interval: Duration) -> bool {
        if self
            .last
            .is_some_and(|last| now.saturating_duration_since(last) < interval)
        {
            return false;
        }
        self.last = Some(now);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_request_is_immediate_and_rejections_do_not_extend_the_minimum_interval() {
        let start = Instant::now();
        let mut limit = RefreshLimit::default();
        assert!(limit.try_acquire(start, CONTROLLER_INTERVAL));
        assert!(!limit.try_acquire(start + Duration::from_millis(1999), CONTROLLER_INTERVAL));
        assert!(limit.try_acquire(start + CONTROLLER_INTERVAL, CONTROLLER_INTERVAL));
        assert!(!limit.try_acquire(start + CONTROLLER_INTERVAL, CONTROLLER_INTERVAL));
    }
}
