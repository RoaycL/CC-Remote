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
use std::time::{Duration, Instant};

const INTERVAL: Duration = Duration::from_secs(2);
const HEARTBEAT: Duration = Duration::from_secs(30);
// Cross-border paths to the API often take 1-2 s; a shorter timeout dropped
// most reports, so 被控中 appeared late or not at all.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(6);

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

    async fn step(&mut self, client: &Client) -> hbb_common::ResultType<()> {
        if Instant::now() < self.retry_at {
            return Ok(());
        }
        let mut local = ipc::connect(500, "").await?;
        let token = Sha256::digest(self.config.token.as_bytes()).into();
        local
            .send(&Data::MyDeskAccountSessionsRequest(
                self.config.device_id.clone(),
                token,
            ))
            .await?;
        let Some(Data::MyDeskIncomingSessions(snapshot)) = local.next_timeout(500).await? else {
            return Ok(());
        };
        let instance = if snapshot.sessions.is_empty() {
            let Some(previous) = self.reported_instance.clone() else {
                return Ok(());
            };
            previous
        } else {
            snapshot.instance.clone()
        };
        let changed = self.last_snapshot.as_ref() != Some(&snapshot);
        let report = changed || self.last_report.elapsed() >= HEARTBEAT;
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
        let response = exchange(client, &self.config, data).send().await?;
        match response.status() {
            StatusCode::CONFLICT => {
                self.last_snapshot = None;
                return Ok(());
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
                return Ok(());
            }
            _ => {}
        }
        let reply: Reply = response.error_for_status()?.json().await?;
        if reply.device_id != self.config.device_id || reply.instance != instance {
            return Ok(());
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
                        ids,
                    ))
                    .await?;
            }
        }
        if report {
            self.last_report = sent_at;
            self.reported_instance = (!snapshot.sessions.is_empty()).then_some(instance);
            self.last_snapshot = (!snapshot.sessions.is_empty()).then_some(snapshot);
        }
        Ok(())
    }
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
        interval.tick().await;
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
            if let Err(err) = reporter.step(client(&reporter.config)).await {
                log::trace!("MyDesk remote sessions exchange failed: {err}");
            }
        }
    }
}
