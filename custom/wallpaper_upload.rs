use super::{blocking, wait_for_lock, AgentConfig, HostConfig};
#[cfg(all(feature = "flutter", any(target_os = "macos", target_os = "windows")))]
use base::config::keys::OPTION_MD_NATIVE_CORE;
use chrono::{DateTime, NaiveDateTime, Utc};
use hbb_common::{
    log,
    tokio::time::{self, MissedTickBehavior},
};
use reqwest::{
    header::{CONTENT_TYPE, RETRY_AFTER},
    Client, StatusCode,
};
use sha2::{Digest, Sha256};
use std::time::{Duration, Instant};

const SHARE_OPTION: &str = "mydesk-share-wallpaper";
const INTERVAL: Duration = Duration::from_secs(120);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_RETRY_AFTER: Duration = Duration::from_secs(3600);

enum Synced {
    Uploaded { sharing: String, hash: [u8; 32] },
    Deleted,
}

fn needs_upload(last: Option<&Synced>, sharing: &str, hash: &[u8; 32]) -> bool {
    !matches!(last, Some(Synced::Uploaded { sharing: previous, hash: previous_hash })
        if previous == sharing && previous_hash == hash)
}

fn retry_after(value: Option<&str>, now: DateTime<Utc>) -> Duration {
    value
        .map(str::trim)
        .and_then(|value| {
            if let Ok(seconds) = value.parse::<u64>() {
                return Some(Duration::from_secs(seconds));
            }
            let date = NaiveDateTime::parse_from_str(value, "%a, %d %b %Y %H:%M:%S GMT").ok()?;
            Some(
                date.and_utc()
                    .signed_duration_since(now)
                    .to_std()
                    .unwrap_or_default(),
            )
        })
        .unwrap_or(INTERVAL)
        .min(MAX_RETRY_AFTER)
}

#[derive(Default)]
struct Uploader {
    synced: Option<Synced>,
    retry_at: Option<Instant>,
}

impl Uploader {
    async fn step(&mut self, client: &Client, config: &AgentConfig) {
        if self.retry_at.is_some_and(|at| Instant::now() < at) {
            return;
        }
        let Some(preferences) = config.current_preferences().await else {
            return;
        };
        let sharing = preferences.option(SHARE_OPTION);
        let url = config.url(&["devices", &config.device_id, "wallpaper"]);
        let (request, synced) = if sharing == "N" {
            if matches!(self.synced, Some(Synced::Deleted)) {
                return;
            }
            (client.delete(url), Synced::Deleted)
        } else {
            let Ok(raw) = blocking(crate::md_wallpaper::local_thumbnail).await else {
                return;
            };
            if raw.is_empty() {
                return;
            }
            let Ok(jpeg) = crate::decode64(raw) else {
                log::trace!("Could not decode the MyDesk wallpaper thumbnail");
                return;
            };
            let hash = Sha256::digest(&jpeg).into();
            if !needs_upload(self.synced.as_ref(), &sharing, &hash) {
                return;
            }
            if !config
                .current_preferences()
                .await
                .is_some_and(|current| current.option(SHARE_OPTION) == sharing)
            {
                return;
            }
            (
                client
                    .put(url)
                    .header(CONTENT_TYPE, "image/jpeg")
                    .body(jpeg),
                Synced::Uploaded { sharing, hash },
            )
        };
        #[cfg(all(feature = "flutter", any(target_os = "macos", target_os = "windows")))]
        let _write_lock = if preferences.option(OPTION_MD_NATIVE_CORE) == "Y" {
            let sharing = match &synced {
                Synced::Uploaded { sharing, .. } => sharing.as_str(),
                Synced::Deleted => "N",
            };
            let Ok(Ok(Some(lock))) =
                blocking(|| super::try_lock(super::WALLPAPER_WRITE_LOCK)).await
            else {
                return;
            };
            if !config
                .current_preferences()
                .await
                .is_some_and(|current| current.option(SHARE_OPTION) == sharing)
            {
                return;
            }
            Some(lock)
        } else {
            None
        };
        match request.bearer_auth(&config.token).send().await {
            Ok(response) => match response.status() {
                StatusCode::NO_CONTENT => self.synced = Some(synced),
                StatusCode::TOO_MANY_REQUESTS => {
                    let value = response
                        .headers()
                        .get(RETRY_AFTER)
                        .and_then(|value| value.to_str().ok());
                    self.retry_at = Some(Instant::now() + retry_after(value, Utc::now()));
                }
                status => log::trace!("MyDesk wallpaper request returned HTTP {status}"),
            },
            Err(_) => log::trace!("MyDesk wallpaper request failed"),
        }
    }
}

pub(super) async fn run() {
    #[cfg(windows)]
    match crate::platform::is_process_running_as_system(std::process::id()) {
        Ok(false) => {}
        Ok(true) => return,
        Err(_) => {
            log::warn!("Could not verify the MyDesk wallpaper process user");
            return;
        }
    }
    let Some(_lock) = wait_for_lock("mydesk-wallpaper-upload.lock").await else {
        return;
    };
    let make_client = || {
        Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(REQUEST_TIMEOUT)
    };
    let (Ok(tls), Ok(loopback)) = (make_client().build(), make_client().no_proxy().build()) else {
        log::warn!("Could not initialize the MyDesk wallpaper HTTP client");
        return;
    };
    let mut host = HostConfig::default();
    let mut uploader = Uploader::default();
    let mut previous_config: Option<AgentConfig> = None;
    let mut changes = crate::md_wallpaper::changes::subscribe();
    let mut interval = time::interval(Duration::from_secs(60));
    interval.set_missed_tick_behavior(MissedTickBehavior::Delay);
    loop {
        hbb_common::tokio::select! {
            _ = interval.tick() => {}
            result = changes.changed() => if result.is_err() { return; },
        }
        if crate::md_presence::quitting() {
            return;
        }
        let Some(config) = host.load().await else {
            continue;
        };
        if !previous_config.as_ref().is_some_and(|previous| {
            previous.server == config.server
                && previous.token == config.token
                && previous.device_id == config.device_id
        }) {
            uploader = Uploader::default();
        }
        let client = if config.server.scheme() == "http" {
            &loopback
        } else {
            &tls
        };
        uploader.step(client, &config).await;
        previous_config = Some(config);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_only_the_acknowledged_hash_for_the_current_enable() {
        let hash = Sha256::digest(b"wallpaper").into();
        let last = Synced::Uploaded {
            sharing: "Y:1".into(),
            hash,
        };
        assert!(!needs_upload(Some(&last), "Y:1", &hash));
        assert!(needs_upload(
            Some(&last),
            "Y:1",
            &Sha256::digest(b"new wallpaper").into()
        ));
        assert!(needs_upload(Some(&last), "Y:2", &hash));
        assert!(needs_upload(Some(&Synced::Deleted), "Y:1", &hash));
        assert!(needs_upload(None, "Y:1", &hash));
    }

    #[test]
    fn parses_and_caps_retry_after() {
        let now = DateTime::from_timestamp(0, 0).unwrap();
        assert_eq!(retry_after(Some(" 37 "), now), Duration::from_secs(37));
        assert_eq!(retry_after(Some("7200"), now), MAX_RETRY_AFTER);
        assert_eq!(
            retry_after(Some("Thu, 01 Jan 1970 00:05:00 GMT"), now),
            Duration::from_secs(300)
        );
        assert_eq!(retry_after(Some("invalid"), now), INTERVAL);
        assert_eq!(retry_after(None, now), INTERVAL);
    }
}
