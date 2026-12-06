use serde::Serialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    panic::{catch_unwind, AssertUnwindSafe},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};

const PAGE_SIZE: usize = 100;
const MAX_PAGES: usize = 100;
const FETCH_TIMEOUT: Duration = Duration::from_secs(60);

static RUNNER: Mutex<Option<Runner>> = Mutex::new(None);

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct AccountState {
    pub(crate) logged_in: bool,
    pub(crate) username: String,
    pub(crate) display_name: String,
}

impl AccountState {
    fn logged_out() -> Self {
        Self {
            logged_in: false,
            username: String::new(),
            display_name: String::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct AccountDevice {
    pub(crate) id: String,
    pub(crate) alias: String,
    pub(crate) hostname: String,
    pub(crate) username: String,
    pub(crate) platform: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) online: Option<bool>,
}

struct Runner {
    tx: mpsc::SyncSender<()>,
    in_flight: Arc<AtomicBool>,
}

struct InFlightGuard<'a>(&'a AtomicBool);

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

impl Runner {
    fn spawn_with<F, E>(work: F, emit: E) -> Result<Self, String>
    where
        F: Fn() -> Result<Vec<AccountDevice>, String> + Send + 'static,
        E: Fn(Value) + Send + 'static,
    {
        let (tx, rx) = mpsc::sync_channel::<()>(1);
        let in_flight = Arc::new(AtomicBool::new(false));
        let worker_in_flight = Arc::clone(&in_flight);
        thread::Builder::new()
            .name("mydesk-account-devices".to_owned())
            .spawn(move || {
                while rx.recv().is_ok() {
                    let event = {
                        let _guard = InFlightGuard(&worker_in_flight);
                        match catch_unwind(AssertUnwindSafe(&work)) {
                            Ok(result) => account_devices_event(result),
                            Err(_) => account_devices_event(Err(
                                "Unable to load account devices".to_owned(),
                            )),
                        }
                    };
                    let _ = catch_unwind(AssertUnwindSafe(|| emit(event)));
                }
            })
            .map_err(|err| format!("failed to start account devices worker: {err}"))?;
        Ok(Self { tx, in_flight })
    }

    fn trigger(&self) -> Result<(), mpsc::TrySendError<()>> {
        if self
            .in_flight
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return Ok(());
        }
        if let Err(err) = self.tx.try_send(()) {
            if matches!(err, mpsc::TrySendError::Disconnected(_)) {
                self.in_flight.store(false, Ordering::Release);
                return Err(err);
            }
        }
        Ok(())
    }
}

pub(crate) fn account_state() -> AccountState {
    let token = crate::ui_interface::get_local_option("access_token".to_owned());
    let user_info = crate::ui_interface::get_local_option("user_info".to_owned());
    parse_account_state(&token, &user_info)
}

pub(crate) fn query_devices() -> Result<(), String> {
    let mut slot = match RUNNER.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    };
    if let Some(runner) = slot.as_ref() {
        if runner.trigger().is_ok() {
            return Ok(());
        }
        *slot = None;
    }
    let runner = Runner::spawn_with(fetch_live_devices, |event| {
        crate::md_bridge_events::event_queue()
            .exec_sync(move || crate::md_swift_bridge::emit_event(&event));
    })?;
    runner
        .trigger()
        .map_err(|_| "account devices worker is unavailable".to_owned())?;
    *slot = Some(runner);
    Ok(())
}

fn parse_account_state(token: &str, user_info_json: &str) -> AccountState {
    if token.trim().is_empty() {
        return AccountState::logged_out();
    }
    let Ok(parsed) = serde_json::from_str::<Value>(user_info_json) else {
        return AccountState::logged_out();
    };
    let Some(obj) = parsed.as_object() else {
        return AccountState::logged_out();
    };
    let username = obj
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned();
    if username.is_empty() {
        return AccountState::logged_out();
    }
    let display_name = obj
        .get("display_name")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned();
    AccountState {
        logged_in: true,
        username,
        display_name,
    }
}

fn account_devices_event(result: Result<Vec<AccountDevice>, String>) -> Value {
    match result {
        Ok(devices) => serde_json::json!({
            "type": "account_devices",
            "devices": devices,
        }),
        Err(error) => serde_json::json!({
            "type": "account_devices",
            "error": error,
        }),
    }
}

fn build_peers_page_url(api_server: &str, page: usize) -> Result<String, String> {
    let base = api_server.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err("api server is not configured".to_owned());
    }
    let mut url = url::Url::parse(&format!("{base}/api/peers"))
        .map_err(|_| "invalid api server URL".to_owned())?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("invalid api server URL".to_owned());
    }
    let page_str = page.to_string();
    let page_size_str = PAGE_SIZE.to_string();
    url.query_pairs_mut()
        .clear()
        // v2.7 reads page. RustDesk Pro uses current.
        .append_pair("page", &page_str)
        .append_pair("current", &page_str)
        .append_pair("pageSize", &page_size_str)
        .append_pair("accessible", "")
        .append_pair("status", "1");
    Ok(url.into())
}

fn map_platform(os_value: Option<&Value>) -> String {
    let field_owned: String;
    let field_str = match os_value {
        None | Some(Value::Null) => return String::new(),
        Some(Value::String(s)) => s.as_str(),
        Some(other) => {
            field_owned = other.to_string();
            field_owned.as_str()
        }
    };
    let first = field_str.split(" / ").next().unwrap_or_default();
    let mapped = match first.to_lowercase().as_str() {
        "windows" => Some("Windows"),
        "linux" => Some("Linux"),
        "macos" => Some("Mac OS"),
        "android" => Some("Android"),
        _ => {
            if field_str.to_lowercase().contains("linux") {
                Some("Linux")
            } else {
                None
            }
        }
    };
    match mapped {
        Some(platform) => platform.to_owned(),
        None => first.trim().to_owned(),
    }
}

struct HttpPageResponse {
    status_code: u16,
    body: String,
}

fn parse_http_envelope(raw_json: &str) -> Result<HttpPageResponse, String> {
    let envelope: Value =
        serde_json::from_str(raw_json).map_err(|_| "Unable to load account devices".to_owned())?;
    let status_code = envelope
        .get("status_code")
        .and_then(Value::as_u64)
        .and_then(|n| u16::try_from(n).ok())
        .ok_or_else(|| "Unable to load account devices".to_owned())?;
    let body = envelope
        .get("body")
        .and_then(Value::as_str)
        .ok_or_else(|| "Unable to load account devices".to_owned())?
        .to_owned();
    Ok(HttpPageResponse { status_code, body })
}

struct ParsedPage {
    total: i64,
    raw_count: usize,
    devices: Vec<AccountDevice>,
}

fn parse_peers_page(body_json: &str, username: &str) -> Result<ParsedPage, String> {
    let body: Value =
        serde_json::from_str(body_json).map_err(|_| "Invalid /api/peers response".to_owned())?;
    let Some(obj) = body.as_object() else {
        return Err("Invalid /api/peers response".to_owned());
    };
    let Some(total) = obj.get("total").and_then(Value::as_i64) else {
        return Err("Invalid /api/peers response".to_owned());
    };
    let Some(rows) = obj.get("data").and_then(Value::as_array) else {
        return Err("Invalid /api/peers response".to_owned());
    };

    let mut devices = Vec::new();
    for row in rows {
        let Some(row_obj) = row.as_object() else {
            continue;
        };
        // Admins and members of shared groups can also receive other users' peers.
        if row_obj.get("user_name").and_then(Value::as_str) != Some(username) {
            continue;
        }
        let id = row_obj
            .get("id")
            .and_then(Value::as_str)
            .unwrap_or_default();
        if id.is_empty() {
            continue;
        }
        let info = row_obj.get("info").and_then(Value::as_object);
        let hostname = info
            .and_then(|m| m.get("device_name"))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let device_username = info
            .and_then(|m| m.get("username"))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let platform = map_platform(info.and_then(|m| m.get("os")));
        devices.push(AccountDevice {
            id: id.to_owned(),
            alias: String::new(),
            hostname,
            username: device_username,
            platform,
            online: None,
        });
    }

    Ok(ParsedPage {
        total,
        raw_count: rows.len(),
        devices,
    })
}

fn fetch_account_devices_with<F>(
    api_server: &str,
    username: &str,
    deadline: Option<Instant>,
    mut fetch_page: F,
) -> Result<Vec<AccountDevice>, String>
where
    F: FnMut(&str) -> Result<HttpPageResponse, String>,
{
    let mut devices: Vec<AccountDevice> = Vec::new();
    let mut by_id: HashMap<String, usize> = HashMap::new();
    let mut page: usize = 1;
    let mut seen: usize = 0;

    loop {
        if let Some(limit) = deadline {
            if Instant::now() >= limit {
                return Err("account devices request timed out".to_owned());
            }
        }
        let url = build_peers_page_url(api_server, page)?;
        let resp = fetch_page(&url)?;
        if resp.status_code != 200 {
            return Err(format!(
                "Unable to load account devices (HTTP {})",
                resp.status_code
            ));
        }
        let parsed = parse_peers_page(&resp.body, username)?;
        seen = seen.saturating_add(parsed.raw_count);
        for device in parsed.devices {
            if let Some(&idx) = by_id.get(&device.id) {
                devices[idx] = device;
            } else {
                by_id.insert(device.id.clone(), devices.len());
                devices.push(device);
            }
        }
        if parsed.raw_count == 0 || (seen as i128) >= (parsed.total as i128) || page >= MAX_PAGES {
            return Ok(devices);
        }
        page += 1;
    }
}

struct SessionSnapshot {
    token: String,
    username: String,
    api_server: String,
}

fn read_session_snapshot() -> Result<SessionSnapshot, String> {
    let token = crate::ui_interface::get_local_option("access_token".to_owned());
    let user_info = crate::ui_interface::get_local_option("user_info".to_owned());
    let account = parse_account_state(&token, &user_info);
    if !account.logged_in {
        return Err("not logged in".to_owned());
    }
    let api_server = crate::ui_interface::get_api_server();
    if api_server.trim().is_empty() {
        return Err("api server is not configured".to_owned());
    }
    Ok(SessionSnapshot {
        token,
        username: account.username,
        api_server,
    })
}

fn fetch_live_devices() -> Result<Vec<AccountDevice>, String> {
    let snapshot = read_session_snapshot()?;
    let headers_json = serde_json::json!({
        "Authorization": format!("Bearer {}", snapshot.token),
    })
    .to_string();
    let deadline = Some(Instant::now() + FETCH_TIMEOUT);
    let devices = fetch_account_devices_with(
        &snapshot.api_server,
        &snapshot.username,
        deadline,
        |url| {
            let raw = crate::http_request_sync(
                url.to_owned(),
                "GET".to_owned(),
                None,
                headers_json.clone(),
            )
            .map_err(|_| "Unable to load account devices".to_owned())?;
            parse_http_envelope(&raw)
        },
    )?;

    // Drop stale results if the signed-in session changed while fetching.
    let current = read_session_snapshot().map_err(|_| "account changed".to_owned())?;
    if current.token != snapshot.token
        || current.username != snapshot.username
        || current.api_server != snapshot.api_server
    {
        return Err("account changed".to_owned());
    }
    Ok(devices)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    #[test]
    fn account_state_parses_logged_in_and_signed_out_states() {
        assert_eq!(
            parse_account_state("", r#"{"name":"alice","display_name":"Alice"}"#),
            AccountState::logged_out()
        );
        assert_eq!(
            parse_account_state("tok", ""),
            AccountState::logged_out()
        );
        assert_eq!(
            parse_account_state("tok", "not-json"),
            AccountState::logged_out()
        );
        assert_eq!(
            parse_account_state("tok", r#"{"name":"","display_name":"Alice"}"#),
            AccountState::logged_out()
        );
        assert_eq!(
            parse_account_state("tok", r#"{"name":"alice","display_name":"Alice"}"#),
            AccountState {
                logged_in: true,
                username: "alice".to_owned(),
                display_name: "Alice".to_owned(),
            }
        );
        assert_eq!(
            parse_account_state("tok", r#"{"name":"alice"}"#),
            AccountState {
                logged_in: true,
                username: "alice".to_owned(),
                display_name: String::new(),
            }
        );
    }

    #[test]
    fn url_builder_sets_expected_paging_query_and_rejects_bad_urls() {
        let url = build_peers_page_url("https://api.example.com/", 3).unwrap();
        assert_eq!(
            url,
            "https://api.example.com/api/peers?page=3&current=3&pageSize=100&accessible=&status=1"
        );
        assert!(build_peers_page_url("", 1).is_err());
        assert!(build_peers_page_url("ftp://api.example.com", 1).is_err());
        assert!(build_peers_page_url("https://user:pass@api.example.com", 1).is_err());
    }

    #[test]
    fn parses_filters_and_maps_platforms_matching_peer_payload() {
        let body = serde_json::json!({
            "total": 7,
            "data": [
                {
                    "id": "100000001",
                    "user_name": "alice",
                    "info": {
                        "device_name": "alice-mac",
                        "username": "alice_local",
                        "os": "MacOS / 14.5"
                    }
                },
                {
                    "id": "100000002",
                    "user_name": "bob",
                    "info": {
                        "device_name": "bob-win",
                        "username": "bob_local",
                        "os": "Windows / 11"
                    }
                },
                {
                    "id": "100000003",
                    "user_name": "alice",
                    "info": {
                        "device_name": "alice-linux",
                        "username": "root",
                        "os": "Ubuntu / Linux 6.8"
                    }
                },
                {
                    "id": "100000004",
                    "user_name": "alice",
                    "info": {
                        "device_name": "alice-phone",
                        "username": "mobile",
                        "os": "iOS / 17.5"
                    }
                },
                {
                    "id": "100000005",
                    "user_name": "alice",
                    "info": {
                        "device_name": "alice-win",
                        "username": "winuser",
                        "os": "Windows / 10"
                    }
                },
                {
                    "id": "",
                    "user_name": "alice",
                    "info": { "device_name": "empty-id", "os": "Android / 14" }
                },
                "not-an-object"
            ]
        })
        .to_string();

        let page = parse_peers_page(&body, "alice").unwrap();
        assert_eq!(page.total, 7);
        assert_eq!(page.raw_count, 7);
        assert_eq!(
            page.devices,
            vec![
                AccountDevice {
                    id: "100000001".to_owned(),
                    alias: String::new(),
                    hostname: "alice-mac".to_owned(),
                    username: "alice_local".to_owned(),
                    platform: "Mac OS".to_owned(),
                    online: None,
                },
                AccountDevice {
                    id: "100000003".to_owned(),
                    alias: String::new(),
                    hostname: "alice-linux".to_owned(),
                    username: "root".to_owned(),
                    platform: "Linux".to_owned(),
                    online: None,
                },
                AccountDevice {
                    id: "100000004".to_owned(),
                    alias: String::new(),
                    hostname: "alice-phone".to_owned(),
                    username: "mobile".to_owned(),
                    platform: "iOS".to_owned(),
                    online: None,
                },
                AccountDevice {
                    id: "100000005".to_owned(),
                    alias: String::new(),
                    hostname: "alice-win".to_owned(),
                    username: "winuser".to_owned(),
                    platform: "Windows".to_owned(),
                    online: None,
                },
            ]
        );
    }

    #[test]
    fn paging_stops_on_total_empty_page_and_max_pages_and_deduplicates() {
        // Multi-page: total=3 with 2 rows (1 filtered out) on page 1 and 1 overwrite on page 2.
        let mut seen_urls = Vec::new();
        let devices = fetch_account_devices_with(
            "https://api.example.com",
            "alice",
            None,
            |url| {
                seen_urls.push(url.to_owned());
                let body = match seen_urls.len() {
                    1 => serde_json::json!({
                        "total": 3,
                        "data": [
                            { "id": "111", "user_name": "alice", "info": { "device_name": "old", "os": "MacOS / 14" } },
                            { "id": "222", "user_name": "bob", "info": { "device_name": "other", "os": "Windows / 11" } }
                        ]
                    }),
                    2 => serde_json::json!({
                        "total": 3,
                        "data": [
                            { "id": "111", "user_name": "alice", "info": { "device_name": "updated", "os": "MacOS / 15" } }
                        ]
                    }),
                    _ => panic!("unexpected page request"),
                };
                Ok(HttpPageResponse {
                    status_code: 200,
                    body: body.to_string(),
                })
            },
        )
        .unwrap();
        assert_eq!(seen_urls.len(), 2);
        assert!(seen_urls[0].contains("page=1&current=1&pageSize=100"));
        assert!(seen_urls[1].contains("page=2&current=2&pageSize=100"));
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].id, "111");
        assert_eq!(devices[0].hostname, "updated");

        // Stops on empty rows even if total says more exist.
        let mut empty_calls = 0;
        let devices = fetch_account_devices_with("https://api.example.com", "alice", None, |_| {
            empty_calls += 1;
            let body = if empty_calls == 1 {
                serde_json::json!({
                    "total": 500,
                    "data": [{ "id": "111", "user_name": "alice", "info": { "os": "Android / 14" } }]
                })
            } else {
                serde_json::json!({ "total": 500, "data": [] })
            };
            Ok(HttpPageResponse {
                status_code: 200,
                body: body.to_string(),
            })
        })
        .unwrap();
        assert_eq!(empty_calls, 2);
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].platform, "Android");

        // Stops at MAX_PAGES (100) even when total exceeds seen.
        let mut page_calls = 0;
        let devices = fetch_account_devices_with("https://api.example.com", "alice", None, |_| {
            page_calls += 1;
            let body = serde_json::json!({
                "total": 999_999,
                "data": [{ "id": format!("peer-{page_calls}"), "user_name": "alice", "info": { "os": "Linux / 6" } }]
            });
            Ok(HttpPageResponse {
                status_code: 200,
                body: body.to_string(),
            })
        })
        .unwrap();
        assert_eq!(page_calls, MAX_PAGES);
        assert_eq!(devices.len(), MAX_PAGES);
    }

    #[test]
    fn rejects_non_200_invalid_schema_and_expired_deadline() {
        let err = fetch_account_devices_with("https://api.example.com", "alice", None, |_| {
            Ok(HttpPageResponse {
                status_code: 401,
                body: r#"{"error":"unauthorized"}"#.to_owned(),
            })
        })
        .unwrap_err();
        assert!(err.contains("401"));

        for bad in [
            "not json",
            r#"[]"#,
            r#"{"total":1.5,"data":[]}"#,
            r#"{"total":"1","data":[]}"#,
            r#"{"total":1,"data":{}}"#,
        ] {
            assert!(parse_peers_page(bad, "alice").is_err(), "accepted {bad}");
        }

        let expired = Some(Instant::now() - Duration::from_secs(1));
        let err = fetch_account_devices_with("https://api.example.com", "alice", expired, |_| {
            panic!("should not fetch after deadline")
        })
        .unwrap_err();
        assert!(err.contains("timed out"));
    }

    #[test]
    fn coalesces_concurrent_queries_to_one_in_flight_request() {
        let started_count = Arc::new(AtomicUsize::new(0));
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let (events_tx, events_rx) = mpsc::channel();

        let started_for_worker = Arc::clone(&started_count);
        let runner = Runner::spawn_with(
            move || {
                started_for_worker.fetch_add(1, Ordering::SeqCst);
                let _ = entered_tx.send(());
                let _ = release_rx.lock().unwrap().recv();
                Ok(vec![AccountDevice {
                    id: "111222333".to_owned(),
                    alias: String::new(),
                    hostname: "mac".to_owned(),
                    username: "alice".to_owned(),
                    platform: "Mac OS".to_owned(),
                    online: None,
                }])
            },
            move |event| {
                let _ = events_tx.send(event);
            },
        )
        .unwrap();

        runner.trigger().unwrap();
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        // Second call while first is in flight returns ok and is coalesced.
        runner.trigger().unwrap();
        runner.trigger().unwrap();

        release_tx.send(()).unwrap();
        let event = events_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(event["type"], "account_devices");
        assert_eq!(event["devices"][0]["id"], "111222333");
        assert!(event["devices"][0].get("online").is_none());
        assert_eq!(started_count.load(Ordering::SeqCst), 1);

        // No extra event should have been queued from coalesced calls.
        assert!(events_rx.recv_timeout(Duration::from_millis(50)).is_err());

        // After completion, a subsequent trigger starts a fresh request.
        runner.trigger().unwrap();
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        release_tx.send(()).unwrap();
        let event2 = events_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(event2["type"], "account_devices");
        assert_eq!(started_count.load(Ordering::SeqCst), 2);
    }
}
