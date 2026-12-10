use super::device_http::{self, Response, Scope};
use hbb_common::{
    config::{Config, LocalConfig},
    tokio::{
        self,
        sync::{watch, Semaphore},
        time,
    },
};
use reqwest::header::{ETAG, IF_NONE_MATCH};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

pub(crate) const EVENT: &str = "md-native-remote-sessions";
const STATUS_EVENT: &str = "md-native-remote-sessions-watch";
const INTERVAL: Duration = Duration::from_secs(5);
const TIMEOUT: Duration = Duration::from_secs(8);
const WATCH_TIMEOUT: Duration = Duration::from_secs(15);
const DISCONNECT_TIMEOUT: Duration = Duration::from_secs(17);
const WATCH_FLOOR: Duration = Duration::from_millis(250);
const MAX_REPLY: usize = 4 * 1024 * 1024;
static WRITER: Semaphore = Semaphore::const_new(1);
static ENDED: Semaphore = Semaphore::const_new(8);
static NEEDS_READBACK: Mutex<Option<String>> = Mutex::new(None);

fn watch_state() -> &'static watch::Sender<(u64, bool)> {
    static WATCH: OnceLock<watch::Sender<(u64, bool)>> = OnceLock::new();
    WATCH.get_or_init(|| watch::channel((0, false)).0)
}

pub(crate) fn set_watch(raw: &str) {
    if LocalConfig::get_option(base::config::keys::OPTION_MD_NATIVE_CORE) != "Y" {
        return;
    }
    if let Ok(state) = serde_json::from_str::<(u64, bool)>(raw) {
        watch_state().send_replace(state);
    }
}

pub(super) async fn run() {
    let mut controls = watch_state().subscribe();
    loop {
        let (revision, watching) = *controls.borrow_and_update();
        if !watching {
            if controls.changed().await.is_err() {
                return;
            }
            continue;
        }
        let scope = Scope::read();
        let stamp = scope.as_ref().map_or_else(String::new, Scope::stamp);
        publish_index(revision, &stamp, json!({}));
        tokio::select! {
            biased;
            _ = controls.changed() => {}
            _ = Scope::changed(scope.as_ref()) => {}
            _ = poll(scope.as_ref(), revision, &stamp) => {}
        }
    }
}

async fn poll(scope: Option<&Scope>, revision: u64, stamp: &str) {
    let Some(scope) = scope else {
        std::future::pending::<()>().await;
        return;
    };
    let mut state = Index::default();
    loop {
        let started = Instant::now();
        let response = fetch_index(scope, state.etag.as_deref()).await;
        if !scope.current() || *watch_state().borrow() != (revision, true) {
            return;
        }
        let update = state.receive(response, started.elapsed());
        if let Some(rows) = update.rows {
            publish_index(revision, stamp, rows);
        }
        time::sleep(update.delay).await;
    }
}

fn publish_index(revision: u64, stamp: &str, rows: Value) {
    let event = json!({"name": STATUS_EVENT, "revision": revision, "scope": stamp, "rows": rows});
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, event.to_string());
}

async fn fetch_index(scope: &Scope, etag: Option<&str>) -> Option<Response> {
    let client = device_http::no_redirects()?;
    let mut request = client.get(scope.url(&["sessions"])?);
    let timeout = if let Some(etag) = etag {
        request = request.query(&[("wait", "1")]).header(IF_NONE_MATCH, etag);
        WATCH_TIMEOUT
    } else {
        TIMEOUT
    };
    device_http::exchange(scope, request, timeout, MAX_REPLY).await
}

#[derive(Default)]
struct Index {
    body: Option<Vec<u8>>,
    etag: Option<String>,
}

struct Update {
    rows: Option<Value>,
    delay: Duration,
}

impl Index {
    fn receive(&mut self, response: Option<Response>, elapsed: Duration) -> Update {
        let mut update = Update {
            rows: None,
            delay: INTERVAL,
        };
        let Some(response) = response else {
            return update;
        };
        match response.status {
            401 => {
                *self = Self::default();
                update.rows = Some(json!({}));
                return update;
            }
            200 => {
                if self.body.as_ref() != Some(&response.body) {
                    let Some(rows) = validated_index(&response) else {
                        return update;
                    };
                    self.body = Some(response.body.clone());
                    update.rows = Some(rows);
                }
            }
            304 => {}
            _ => return update,
        }
        self.etag = if response.header(reqwest::header::HeaderName::from_static(
            "x-cc-sessions-watch",
        )) == Some("1")
        {
            response.header(ETAG).map(str::to_owned)
        } else {
            None
        };
        if self.etag.is_some() {
            update.delay = WATCH_FLOOR.saturating_sub(elapsed);
        }
        update
    }
}

#[derive(Deserialize, Serialize)]
struct SessionRow {
    id: String,
    controller_id: String,
    controller_name: String,
    platform: String,
    #[serde(rename = "type")]
    kind: String,
    started_at: i64,
    same_account: bool,
}

fn validated_index(response: &Response) -> Option<Value> {
    let rows: BTreeMap<String, Vec<SessionRow>> = serde_json::from_slice(&response.body).ok()?;
    // Dart's DateTime accepts timestamps within 100 million days of the epoch.
    let valid = rows
        .values()
        .flatten()
        .all(|row| (-8_640_000_000_000..=8_640_000_000_000).contains(&row.started_at));
    valid.then(|| json!(rows))
}

#[derive(Deserialize)]
struct Action {
    scope: String,
    id: String,
    #[serde(rename = "sessionId")]
    session_id: Option<String>,
    #[serde(rename = "type")]
    kind: Option<String>,
}

fn action(raw: &str) -> Option<Action> {
    if raw.len() > 8192 {
        return None;
    }
    serde_json::from_str::<Action>(raw)
        .ok()
        .filter(|action| !action.id.is_empty())
}

pub(crate) fn submit(id: u64, raw: &str) {
    let Some((runtime, action)) = device_http::runtime().zip(action(raw)) else {
        device_http::publish(EVENT, id, "", None);
        return;
    };
    runtime.spawn(async move {
        let ok = time::timeout(DISCONNECT_TIMEOUT, disconnect(&action))
            .await
            .ok()
            .flatten();
        device_http::publish(EVENT, id, &action.scope, ok.map(Value::Bool));
    });
}

async fn disconnect(action: &Action) -> Option<bool> {
    let _writer = WRITER.acquire().await.ok()?;
    let scope = Scope::read().filter(|scope| scope.stamp() == action.scope)?;
    let client = device_http::no_redirects()?;
    let url = scope.url(&["devices", &action.id, "disconnect"])?;
    let read_back = NEEDS_READBACK.lock().unwrap().as_ref() == Some(&action.scope);
    if read_back {
        let response = fetch_index(&scope, None).await?;
        if response.status != 200 || validated_index(&response).is_none() {
            return None;
        }
    }
    *NEEDS_READBACK.lock().unwrap() = Some(action.scope.clone());
    let result = device_http::exchange(
        &scope,
        client
            .post(url)
            .json(&disconnect_body(action.session_id.as_deref())),
        TIMEOUT,
        MAX_REPLY,
    )
    .await;
    if result
        .as_ref()
        .is_some_and(|response| response.status < 500 && response.status != 408)
    {
        *NEEDS_READBACK.lock().unwrap() = None;
    }
    result.map(|response| response.status == 202)
}

fn disconnect_body(session_id: Option<&str>) -> Value {
    match session_id {
        Some(id) => json!({"session_ids": [id]}),
        None => json!({"all": true}),
    }
}

pub(crate) fn report_ended(raw: &str) {
    let Some((runtime, action)) = device_http::runtime().zip(action(raw)) else {
        return;
    };
    runtime.spawn(async move {
        let _ = ended(action).await;
    });
}

async fn ended(action: Action) -> Option<()> {
    let _permit = ENDED.try_acquire().ok()?;
    let scope = Scope::read().filter(|scope| scope.stamp() == action.scope)?;
    let client = device_http::no_redirects()?;
    let url = scope.url(&["devices", &action.id, "sessions", "ended"])?;
    let self_id = match crate::ipc::get_config_async("id", 1_000).await {
        Ok(Some(id)) if !id.is_empty() => id,
        _ => tokio::task::spawn_blocking(Config::get_id).await.ok()?,
    };
    let self_id = self_id.trim();
    if self_id.is_empty() {
        return None;
    }
    let mut body = json!({"controller_id": self_id});
    if let Some(kind) = action.kind {
        body["type"] = json!(kind);
    }
    device_http::exchange(&scope, client.post(url).json(&body), TIMEOUT, MAX_REPLY).await?;
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use reqwest::header::{HeaderMap, HeaderValue};

    #[test]
    fn dart_session_watch_and_disconnect_contract() {
        let fixtures: Value = serde_json::from_str(include_str!("sessions_fixtures.json")).unwrap();
        let mut state = Index::default();
        for case in fixtures["watch"].as_array().unwrap() {
            let mut headers = HeaderMap::new();
            if let Some(value) = case["etag"].as_str() {
                headers.insert(ETAG, HeaderValue::from_str(value).unwrap());
            }
            if case["watch"] == true {
                headers.insert("x-cc-sessions-watch", HeaderValue::from_static("1"));
            }
            let update = state.receive(
                Some(Response {
                    status: case["status"].as_u64().unwrap() as u16,
                    headers,
                    body: case["body"].to_string().into_bytes(),
                }),
                Duration::from_millis(case["elapsed"].as_u64().unwrap_or(0)),
            );
            assert_eq!(
                json!([update.rows, state.etag, update.delay.as_millis()]),
                case["dart"]
            );
        }
        for case in fixtures["disconnect"].as_array().unwrap() {
            assert_eq!(disconnect_body(case["id"].as_str()), case["dart"]);
        }
    }
}
