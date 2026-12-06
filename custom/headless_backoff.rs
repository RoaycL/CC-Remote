use std::time::{Duration, Instant};

const INITIAL_DELAY: Duration = Duration::from_secs(5);
const MAX_DELAY: Duration = Duration::from_secs(300);

pub(crate) struct HeadlessBackoff {
    retry: Option<(Instant, Duration)>,
}

impl HeadlessBackoff {
    pub(crate) const fn new() -> Self {
        Self { retry: None }
    }

    pub(crate) fn is_ready(&self, now: Instant) -> bool {
        self.retry.map_or(true, |(deadline, _)| now >= deadline)
    }

    pub(crate) fn failed(&mut self, now: Instant) {
        let delay = self
            .retry
            .map_or(INITIAL_DELAY, |(_, delay)| (delay * 2).min(MAX_DELAY));
        self.retry = Some((now + delay, delay));
    }

    pub(crate) fn reset(&mut self) {
        self.retry = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_delays_double_and_stay_at_the_cap() {
        let mut backoff = HeadlessBackoff::new();
        let mut now = Instant::now();
        assert!(backoff.is_ready(now));

        for seconds in [5, 10, 20, 40, 80, 160, 300, 300] {
            backoff.failed(now);
            now += Duration::from_secs(seconds);
            assert!(!backoff.is_ready(now - Duration::from_millis(1)));
            assert!(backoff.is_ready(now));
        }
    }

    #[test]
    fn reset_allows_an_immediate_attempt_and_restores_the_initial_delay() {
        let mut backoff = HeadlessBackoff::new();
        let start = Instant::now();
        backoff.failed(start);
        let now = start + Duration::from_secs(5);
        backoff.failed(now);

        backoff.reset();
        assert!(backoff.is_ready(now));
        backoff.failed(now);
        assert!(!backoff.is_ready(now + Duration::from_secs(4)));
        assert!(backoff.is_ready(now + Duration::from_secs(5)));
    }
}
