use super::{wait_for_lock, AgentConfig, HostConfig};
use crate::{
    ipc::{self, Data},
    server::mydesk_incoming::{Session, Snapshot},
};
use hbb_common::{
    log,
    tokio::time::{self, MissedTickBehavior},
};
use reqwest::{Client, RequestBuilder, StatusCode};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use hbb_common::tokio::sync::Notify;
use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        OnceLock,
    },
    time::{Duration, Instant},
};

const INTERVAL: Duration = Duration::from_secs(2);
const HEARTBEAT: Duration = Duration::from_secs(30);
// Cross-border paths to the API often take 1-2 s; a shorter timeout dropped
// most reports, so 被控中 appeared late or not at all.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(6);

/// Set from the power poll: the server wakes that held poll for 断开远控, so
/// sessions are only reported on change (plus a heartbeat), not every 2 s.
static PUSH: AtomicBool = AtomicBool::new(false);
/// A 断开远控 is waiting on the server: exchange now.
static FORCE: AtomicBool = AtomicBool::new(false);

fn wake() -> &'static Notify {
    static WAKE: OnceLock<Notify> = OnceLock::new();
    WAKE.get_or_init(Notify::new)
}

pub(super) fn server_push(push: bool, pending: bool) {
    PUSH.store(push, Ordering::Release);
    if pending {
        FORCE.store(true, Ordering::Release);
        wake().notify_one();
    }
}

/// The last report the server holds, so a quitting host can withdraw it
/// instead of leaving 被控中 visible until the server's report expires.
static REPORTED: std::sync::Mutex<Option<(AgentConfig, String)>> = std::sync::Mutex::new(None);

/// Withdraw this host's sessions before the process exits.
pub(super) async fn clear_on_quit() {
    let Some((config, instance)) = REPORTED.lock().unwrap().take() else {
        return;
    };
    let mut builder = Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_millis(1900));
    if config.server.scheme() == "http" {
        builder = builder.no_proxy();
    }
    let Ok(client) = builder.build() else {
        return;
    };
    if let Err(err) = exchange(&client, &config, json!({ "instance": instance, "sessions": [] }))
        .send()
        .await
    {
        log::debug!("Could not withdraw MyDesk remote sessions on quit: {err}");
    }
}

#[derive(Deserialize)]
struct Reply {
    device_id: String,
    instance: String,
    disconnect: Vec<Disconnect>,
}

#[derive(Deserialize)]
struct Disconnect {
    id: String,
    expires_in_ms: u64,
}

fn session_row(instance: &str, session: &Session) -> Value {
    json!({
        "id": format!("{instance}:{}", session.id),
        "controller_id": session.peer_id.chars().take(128).collect::<String>(),
        "controller_name": session.name.chars().take(128).collect::<String>(),
        "platform": session.platform,
        "type": match session.connection_type.as_str() {
            "file_transfer" => "file",
            "view_camera" => "view",
            "port_forward" => "port-forward",
            kind => kind,
        },
        "started_at": session.started_at,
        "same_account": session.same_account,
    })
}

fn exchange(client: &Client, config: &AgentConfig, data: Value) -> RequestBuilder {
    client
        .post(config.url(&["devices", &config.device_id, "sessions"]))
        .bearer_auth(&config.token)
        .json(&data)
}

async fn account_snapshot(
    local: &mut ipc::ConnectionTmpl<parity_tokio_ipc::ConnectionClient>,
    device: &str,
    token: [u8; 32],
) -> hbb_common::ResultType<Option<Snapshot>> {
    local
        .send(&Data::MyDeskAccountSessionsRequest(
            device.to_owned(),
            token,
        ))
        .await?;
    Ok(match local.next_timeout(500).await? {
        Some(Data::MyDeskIncomingSessions(snapshot)) => Some(snapshot),
        _ => None,
    })
}

struct Reporter {
    config: AgentConfig,
    reported_instance: Option<String>,
    last_snapshot: Option<Snapshot>,
    last_report: Instant,
    retry_at: Instant,
}

impl Reporter {
    fn new(config: AgentConfig) -> Self {
        Self {
            config,
            reported_instance: None,
            last_snapshot: None,
            last_report: Instant::now(),
            retry_at: Instant::now(),
        }
    }

    fn matches(&self, config: &AgentConfig) -> bool {
        self.config.server == config.server
            && self.config.device_id == config.device_id
            && self.config.token == config.token
    }

    async fn clear(self, client: &Client) {
        *REPORTED.lock().unwrap() = None;
        if let Some(instance) = self.reported_instance {
            if let Err(err) = exchange(
                client,
                &self.config,
                json!({
                    "instance": instance, "sessions": [],
                }),
            )
            .send()
            .await
            {
                log::trace!("Could not clear MyDesk remote sessions: {err}");
            }
        }
    }

    async fn step(&mut self, client: &Client) -> hbb_common::ResultType<bool> {
        if Instant::now() < self.retry_at {
            return Ok(false);
        }
        let mut local = ipc::connect(500, "").await?;
        let token = Sha256::digest(self.config.token.as_bytes()).into();
        let Some(snapshot) = account_snapshot(&mut local, &self.config.device_id, token).await?
        else {
            return Ok(false);
        };
        let instance = if snapshot.sessions.is_empty() {
            let Some(previous) = self.reported_instance.clone() else {
                return Ok(false);
            };
            previous
        } else {
            snapshot.instance.clone()
        };
        let changed = self.last_snapshot.as_ref() != Some(&snapshot);
        let report = changed || self.last_report.elapsed() >= HEARTBEAT;
        let push = PUSH.load(Ordering::Acquire);
        let forced = FORCE.swap(false, Ordering::AcqRel);
        if push && !report && !forced {
            // Nothing new to say; a 断开远控 wakes us through the power poll.
            return Ok(false);
        }
        let mut data = json!({ "instance": instance });
        if report {
            if !snapshot.sessions.is_empty() {
                // The server may have received the report even when its response is lost.
                self.reported_instance = Some(instance.clone());
            }
            data["sessions"] = Value::Array(
                snapshot
                    .sessions
                    .iter()
                    .map(|session| session_row(&instance, session))
                    .collect(),
            );
        }
        let sent_at = Instant::now();
        let mut request = exchange(client, &self.config, data);
        if !push {
            request = request.query(&[("wait", "1")]);
        }
        let response = request.send().await?;
        match response.status() {
            StatusCode::CONFLICT => {
                self.last_snapshot = None;
                return Ok(false);
            }
            StatusCode::TOO_MANY_REQUESTS | StatusCode::NOT_FOUND | StatusCode::UNAUTHORIZED => {
                let secs = response
                    .headers()
                    .get(reqwest::header::RETRY_AFTER)
                    .and_then(|header| header.to_str().ok())
                    .and_then(|value| value.parse::<u64>().ok())
                    .unwrap_or(30)
                    .clamp(2, 90);
                self.retry_at = Instant::now() + Duration::from_secs(secs);
                return Ok(false);
            }
            _ => {}
        }
        let response = response.error_for_status()?;
        let can_watch = response
            .headers()
            .get("x-cc-sessions-watch")
            .is_some_and(|value| value == "1");
        let reply: Reply = response.json().await?;
        if reply.device_id != self.config.device_id || reply.instance != instance {
            return Ok(false);
        }
        if !reply.disconnect.is_empty() && self.config.current_preferences().await.is_some() {
            let ids: Vec<_> = snapshot
                .sessions
                .iter()
                .filter_map(|session| {
                    let id = format!("{}:{}", snapshot.instance, session.id);
                    reply
                        .disconnect
                        .iter()
                        .any(|command| {
                            command.id == id
                                && sent_at.elapsed() < Duration::from_millis(command.expires_in_ms)
                        })
                        .then_some(session.id)
                })
                .collect();
            if !ids.is_empty() {
                local
                    .send(&Data::MyDeskAccountSessionsDisconnect(
                        self.config.device_id.clone(),
                        snapshot.instance.clone(),
                        ids.clone(),
                    ))
                    .await?;
                if let Some(updated) =
                    wait_for_removal(&mut local, &self.config.device_id, token, &snapshot, &ids)
                        .await?
                {
                    let sessions: Vec<_> = updated
                        .sessions
                        .iter()
                        .map(|session| session_row(&updated.instance, session))
                        .collect();
                    let active = !sessions.is_empty();
                    let report = json!({"instance": instance, "sessions": sessions});
                    if self.config.current_preferences().await.is_some() {
                        exchange(client, &self.config, report)
                            .send()
                            .await?
                            .error_for_status()?;
                        self.last_report = Instant::now();
                        self.reported_instance = active.then_some(instance);
                        self.last_snapshot = active.then_some(updated);
                        return Ok(active && can_watch);
                    }
                }
            }
        }
        if report {
            self.last_report = sent_at;
            self.reported_instance = (!snapshot.sessions.is_empty()).then_some(instance);
            self.last_snapshot = (!snapshot.sessions.is_empty()).then_some(snapshot);
        }
        Ok(false)
    }
}

/// Confirm the addressed sessions actually disappeared from the host.
async fn wait_for_removal(
    local: &mut ipc::ConnectionTmpl<parity_tokio_ipc::ConnectionClient>,
    device: &str,
    token: [u8; 32],
    previous: &Snapshot,
    ids: &[i32],
) -> hbb_common::ResultType<Option<Snapshot>> {
    let result = time::timeout(Duration::from_secs(1), async {
        loop {
            let Some(snapshot) = account_snapshot(local, device, token).await? else {
                return Ok(None);
            };
            if snapshot.instance != previous.instance {
                return Ok(None);
            }
            if snapshot
                .sessions
                .iter()
                .all(|session| !ids.contains(&session.id))
            {
                return Ok(Some(snapshot));
            }
            time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    result.unwrap_or(Ok(None))
}

pub(super) async fn run() {
    let Some(_lock) = wait_for_lock("mydesk-remote-sessions.lock").await else {
        return;
    };
    let make_client = || {
        Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(REQUEST_TIMEOUT)
    };
    let (Ok(tls), Ok(loopback)) = (make_client().build(), make_client().no_proxy().build()) else {
        log::warn!("Could not initialize the MyDesk remote sessions HTTP client");
        return;
    };
    let client = |config: &AgentConfig| {
        if config.server.scheme() == "http" {
            &loopback
        } else {
            &tls
        }
    };
    let mut config = HostConfig::default();
    let mut reporter: Option<Reporter> = None;
    let mut interval = time::interval(INTERVAL);
    interval.set_missed_tick_behavior(MissedTickBehavior::Delay);
    loop {
        hbb_common::tokio::select! {
            _ = interval.tick() => {}
            _ = wake().notified() => {}
        }
        // A quitting host withdraws its report (clear_on_quit); never re-add it.
        if crate::md_presence::quitting() {
            return;
        }
        let next_config = config.load().await;
        if let Some(previous) = reporter.take() {
            if next_config
                .as_ref()
                .is_some_and(|next| previous.matches(next))
            {
                reporter = Some(previous);
            } else {
                let connection = client(&previous.config);
                previous.clear(connection).await;
            }
        }
        if let Some(next) = next_config {
            let reporter = reporter.get_or_insert_with(|| Reporter::new(next));
            let result = reporter.step(client(&reporter.config)).await;
            *REPORTED.lock().unwrap() = reporter
                .reported_instance
                .clone()
                .map(|instance| (reporter.config.clone(), instance));
            match result {
                Ok(true) => interval.reset_immediately(),
                Ok(false) => {}
                Err(err) => log::trace!("MyDesk remote sessions exchange failed: {err}"),
            }
        }
    }
}
