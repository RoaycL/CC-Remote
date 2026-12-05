#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
use super::{time, tokio, wait_for_lock};
#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
use hbb_common::{
    log,
    rand::{self, Rng},
};
use std::time::Duration;

const FIRST_CHECK: Duration = Duration::from_secs(120);
const PERIOD: u64 = 6 * 60 * 60;
const JITTER: u64 = 10 * 60;

fn next_delay(sample: u64) -> Duration {
    Duration::from_secs(PERIOD - JITTER + sample)
}

#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
pub(super) async fn run() {
    let Some(_lock) = wait_for_lock("mydesk-update-check.lock").await else {
        return;
    };
    time::sleep(FIRST_CHECK).await;
    loop {
        if auto_update_allowed().await {
            if let Err(err) = tokio::task::spawn_blocking(crate::updater::cc::background_check).await
            {
                log::warn!("MyDesk background update task failed: {err}");
            }
        }
        let sample = rand::thread_rng().gen_range(0..=2 * JITTER);
        time::sleep(next_delay(sample)).await;
    }
}

// Mirrors the UI's startup + 6 h check, which does not consult
// allow-auto-update (that upstream option defaults to off).
#[cfg(all(feature = "flutter", target_os = "macos"))]
async fn auto_update_allowed() -> bool {
    super::console_user()
}

#[cfg(all(feature = "flutter", windows))]
async fn auto_update_allowed() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn starts_after_two_minutes_and_jitters_subsequent_checks() {
        assert_eq!(FIRST_CHECK, Duration::from_secs(120));
        assert_eq!(next_delay(0), Duration::from_secs(5 * 3600 + 50 * 60));
        assert_eq!(next_delay(JITTER), Duration::from_secs(6 * 3600));
        assert_eq!(
            next_delay(2 * JITTER),
            Duration::from_secs(6 * 3600 + 10 * 60)
        );
    }
}
