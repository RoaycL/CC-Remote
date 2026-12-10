use super::device_http::{self, Response, Scope};
use hbb_common::tokio::{self, sync::Notify, time};
use reqwest::{
    header::{ETAG, IF_NONE_MATCH, RETRY_AFTER},
    redirect::Policy,
    Client,
};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    sync::OnceLock,
    time::{Duration, Instant},
};

const EVENT: &str = "md-native-account-events";
const TOPICS: &[&str] = &[
    "ab",
    "names",
    "info",
    "wallpaper",
    "config",
    "wake",
    "devices",
    "vault",
];
const MIN_BACKOFF: Duration = Duration::from_secs(3);
const MAX_BACKOFF: Duration = Duration::from_secs(60);
const WATCH_FLOOR: Duration = Duration::from_millis(250);
const NO_ETAG_INTERVAL: Duration = Duration::from_secs(5);
static SUBSCRIBED: Notify = Notify::const_new();
static BUMP_CLIENT: OnceLock<Option<Client>> = OnceLock::new();

struct Feed {
    etag: Option<String>,
    baseline: Option<(Option<String>, BTreeMap<String, i64>)>,
    healthy: bool,
    backoff: Duration,
}

impl Default for Feed {
    fn default() -> Self {
        Self {
            etag: None,
            baseline: None,
            healthy: false,
            backoff: MIN_BACKOFF,
        }
    }
}

impl Feed {
    fn receive(&mut self, response: Option<Response>) -> (Duration, Vec<String>) {
        if let Some(response) = response {
            match response.status {
                200 => {
                    if let Some(topics) = response.json().and_then(|body| self.apply(body)) {
                        self.etag = response.header(ETAG).map(str::to_owned);
                        self.healthy = true;
                        self.backoff = MIN_BACKOFF;
                        return (Duration::ZERO, topics);
                    }
                }
                304 => {
                    self.healthy = true;
                    self.backoff = MIN_BACKOFF;
                    return (Duration::ZERO, Vec::new());
                }
                401 | 403 | 404 => {
                    self.etag = None;
                    self.baseline = None;
                    self.healthy = false;
                    return (Duration::from_secs(600), Vec::new());
                }
                429 => {
                    self.healthy = false;
                    let seconds = response
                        .header(RETRY_AFTER)
                        .and_then(|value| value.trim().parse::<i64>().ok())
                        .unwrap_or(30)
                        .clamp(3, 600);
                    return (Duration::from_secs(seconds as u64), Vec::new());
                }
                _ => {}
            }
        }
        self.healthy = false;
        let retry = self.backoff;
        self.backoff = (self.backoff * 2).min(MAX_BACKOFF);
        (retry, Vec::new())
    }

    fn apply(&mut self, body: Value) -> Option<Vec<String>> {
        let body = body.as_object()?;
        let epoch = match body.get("epoch") {
            None | Some(Value::Null) => None,
            Some(value) => Some(value.as_str()?.to_owned()),
        };
        let Some(raw) = body.get("v").and_then(Value::as_object) else {
            return Some(Vec::new());
        };
        let versions: BTreeMap<_, _> = raw
            .iter()
            .filter_map(|(topic, value)| {
                let version = value
                    .as_i64()
                    .or_else(|| value.as_f64().map(|n| n as i64))?;
                Some((topic.clone(), version))
            })
            .collect();
        let topics = self.baseline.as_ref().map_or_else(Vec::new, |previous| {
            versions
                .iter()
                .filter(|(topic, version)| {
                    TOPICS.contains(&topic.as_str())
                        && (previous.0 != epoch || previous.1.get(*topic) != Some(*version))
                })
                .map(|(topic, _)| topic.clone())
                .collect()
        });
        self.baseline = Some((epoch, versions));
        Some(topics)
    }

    fn poll_delay(&self, elapsed: Duration) -> Duration {
        let interval = if self.etag.is_some() {
            WATCH_FLOOR
        } else {
            NO_ETAG_INTERVAL
        };
        interval.saturating_sub(elapsed)
    }
}

pub(crate) fn subscribe() {
    SUBSCRIBED.notify_one();
}

pub(super) async fn run() {
    SUBSCRIBED.notified().await;
    let Ok(client) = device_http::client(redirects(false)).build() else {
        return;
    };
    loop {
        let scope = Scope::read();
        let stamp = scope.as_ref().map_or_else(String::new, Scope::stamp);
        publish(&stamp, false, Vec::new());
        if let Some(scope) = scope.as_ref().filter(|scope| !scope.name.is_empty()) {
            tokio::select! {
                biased;
                _ = Scope::changed(Some(scope)) => {}
                _ = poll(&client, scope, &stamp) => {}
            }
        } else {
            Scope::changed(scope.as_ref()).await;
        }
    }
}

async fn poll(client: &Client, scope: &Scope, stamp: &str) {
    let Some(url) = scope.url(&["events"]) else {
        Scope::changed(Some(scope)).await;
        return;
    };
    let mut feed = Feed::default();
    loop {
        let started = Instant::now();
        let request = client.get(url.clone());
        let request = if let Some(etag) = &feed.etag {
            request.query(&[("wait", "1")]).header(IF_NONE_MATCH, etag)
        } else {
            request
        };
        let response =
            device_http::exchange(scope, request, Duration::from_secs(35), 64 * 1024).await;
        if !scope.current() {
            return;
        }
        let was_healthy = feed.healthy;
        let (delay, topics) = feed.receive(response);
        if feed.healthy != was_healthy || !topics.is_empty() {
            publish(stamp, feed.healthy, topics);
        }
        if delay.is_zero() {
            time::sleep(feed.poll_delay(started.elapsed())).await;
        } else {
            tokio::select! {
                _ = time::sleep(delay) => {}
                _ = SUBSCRIBED.notified() => {}
            }
        }
    }
}

fn publish(stamp: &str, healthy: bool, topics: Vec<String>) {
    let event = json!({"name": EVENT, "scope": stamp, "healthy": healthy, "topics": topics});
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, event.to_string());
}

fn redirects(bump: bool) -> Policy {
    Policy::custom(move |attempt| {
        let next = attempt.url();
        if attempt.previous().len() <= 5
            && (!bump || attempt.previous().len() > 1 || attempt.status().as_u16() == 303)
            && next.username().is_empty()
            && next.password().is_none()
            && attempt
                .previous()
                .first()
                .is_some_and(|origin| origin.origin() == next.origin())
        {
            attempt.follow()
        } else {
            attempt.stop()
        }
    })
}

pub(crate) fn bump(raw: &str) {
    if raw.len() > 128 {
        return;
    }
    let Ok((stamp, topic)) = serde_json::from_str::<(String, String)>(raw) else {
        return;
    };
    if !TOPICS.contains(&topic.as_str()) {
        return;
    }
    let Some(runtime) = device_http::runtime() else {
        return;
    };
    runtime.spawn(async move {
        let Some(scope) =
            Scope::read().filter(|scope| !scope.name.is_empty() && scope.stamp() == stamp)
        else {
            return;
        };
        let client = BUMP_CLIENT.get_or_init(|| device_http::client(redirects(true)).build().ok());
        if let (Some(client), Some(url)) = (client, scope.url(&["events"])) {
            let request = client.post(url).json(&json!({"topic": topic}));
            let _ =
                device_http::exchange(&scope, request, Duration::from_secs(10), 64 * 1024).await;
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use reqwest::header::{HeaderMap, HeaderValue};

    #[test]
    fn fast_feed_replies_are_paced_without_delaying_a_completed_long_poll() {
        let mut feed = Feed::default();
        assert_eq!(
            feed.poll_delay(Duration::from_millis(50)),
            Duration::from_millis(4950)
        );
        feed.etag = Some("\"fixture\"".to_owned());
        assert_eq!(
            feed.poll_delay(Duration::from_millis(50)),
            Duration::from_millis(200)
        );
        assert_eq!(feed.poll_delay(Duration::from_secs(1)), Duration::ZERO);
    }

    #[test]
    fn dart_feed_baseline_health_invalidations_and_backoff() {
        let cases: Value =
            serde_json::from_str(include_str!("account_events_fixtures.json")).unwrap();
        let mut feed = Feed::default();
        for case in cases.as_array().unwrap() {
            let response = case["status"].as_u64().map(|status| {
                let mut headers = HeaderMap::new();
                if let Some(etag) = case["etag"].as_str() {
                    headers.insert(ETAG, HeaderValue::from_str(etag).unwrap());
                }
                if let Some(retry) = case["retry"].as_str() {
                    headers.insert(RETRY_AFTER, HeaderValue::from_str(retry).unwrap());
                }
                Response {
                    status: status as u16,
                    headers,
                    body: case["body"].to_string().into_bytes(),
                }
            });
            let (delay, topics) = feed.receive(response);
            assert_eq!(
                json!([feed.healthy, feed.etag, delay.as_secs(), topics]),
                case["dart"],
                "{}",
                case["case"],
            );
        }
    }
}
