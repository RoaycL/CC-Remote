use std::time::Instant;

const POLL_WAIT: std::time::Duration = std::time::Duration::from_millis(1500);
const POLL_COOLDOWN: std::time::Duration = std::time::Duration::from_secs(10);

#[derive(Debug, PartialEq, Eq)]
enum Action {
    Keep,
    Create,
    Destroy,
}

fn decide(setting_up: bool, has_remote: bool, owned: bool, usable_other: bool) -> Action {
    if owned && (!has_remote || usable_other) {
        Action::Destroy
    } else if setting_up && has_remote && !owned && !usable_other {
        Action::Create
    } else {
        Action::Keep
    }
}

fn reserve_poll_attempt(now: Instant, retry_at: &mut Option<Instant>) -> Option<Instant> {
    if retry_at.is_some_and(|retry_at| now < retry_at) {
        return None;
    }

    let deadline = now + POLL_WAIT;
    // A queued creation can start as late as the deadline.
    *retry_at = Some(deadline + POLL_COOLDOWN);
    Some(deadline)
}

#[cfg(test)]
mod tests {
    use super::{decide, reserve_poll_attempt, Action, Instant};
    use std::time::Duration;

    #[test]
    fn poll_allows_ten_seconds_between_the_latest_start_and_the_next_attempt() {
        let now = Instant::now();
        let deadline = now + Duration::from_millis(1500);
        let mut retry_at = None;
        assert_eq!(reserve_poll_attempt(now, &mut retry_at), Some(deadline));
        assert_eq!(
            reserve_poll_attempt(deadline + Duration::from_millis(9999), &mut retry_at),
            None
        );

        let next = deadline + Duration::from_secs(10);
        assert_eq!(
            reserve_poll_attempt(next, &mut retry_at),
            Some(next + Duration::from_millis(1500))
        );
    }

    #[test]
    fn creates_only_during_headless_remote_setup() {
        assert_eq!(decide(true, true, false, false), Action::Create);
        assert_eq!(decide(false, true, false, false), Action::Keep);
        assert_eq!(decide(true, false, false, false), Action::Keep);
        assert_eq!(decide(true, true, false, true), Action::Keep);
    }

    #[test]
    fn shares_one_display_until_the_host_has_a_display_or_no_remotes() {
        assert_eq!(decide(true, true, true, false), Action::Keep);
        assert_eq!(decide(false, true, true, false), Action::Keep);
        assert_eq!(decide(false, false, true, false), Action::Destroy);
        assert_eq!(decide(false, true, true, true), Action::Destroy);
    }
}
