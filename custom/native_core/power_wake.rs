use super::device_http::{self, Scope};
use base::config::keys::OPTION_MD_WAKE_ACCOUNT;
use hbb_common::{
    config::LocalConfig,
    sha2::{Digest, Sha256},
    tokio::{self, sync::oneshot, time},
};
use reqwest::{header::RETRY_AFTER, redirect::Policy, Client, Method};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{Mutex, OnceLock},
    time::Duration,
};

pub(crate) const EVENT: &str = "md-native-power-wake";
const CONNECTION_TIMEOUT: Duration = Duration::from_secs(5);
const POWER_TIMEOUT: Duration = Duration::from_secs(4);
const POWER_READBACK: Duration = Duration::from_secs(6);
const WAKE_TIMEOUT: Duration = Duration::from_secs(35);
const MAX_INPUT: usize = 64 * 1024;
const MAX_REPLY: usize = 1024 * 1024;

type Pending = HashMap<u64, Option<oneshot::Sender<()>>>;
static PENDING: OnceLock<Mutex<Pending>> = OnceLock::new();

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum PowerAction {
    Restart,
    Shutdown,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Operation {
    Power {
        id: String,
        action: PowerAction,
    },
    NetworkIndex,
    Availability,
    NetworkReport {
        id: String,
        body: Value,
    },
    Declare {
        id: String,
        enabled: bool,
        unregister: bool,
    },
    AgentPoll {
        id: String,
    },
    AgentResult {
        job: String,
        body: Value,
    },
    SubmitWake {
        id: String,
    },
    WakeJob {
        job: String,
    },
}

#[derive(Deserialize)]
struct Request {
    scope: String,
    #[serde(rename = "timeoutMs")]
    timeout_ms: Option<u64>,
    #[serde(flatten)]
    operation: Operation,
}

pub(crate) fn submit(id: u64, raw: &str) {
    if raw.len() > MAX_INPUT {
        device_http::publish(EVENT, id, "", None);
        return;
    }
    let (Some(runtime), Ok(request)) =
        (device_http::runtime(), serde_json::from_str::<Request>(raw))
    else {
        device_http::publish(EVENT, id, "", None);
        return;
    };
    let (sender, mut canceled) = oneshot::channel();
    let pending = PENDING.get_or_init(Mutex::default);
    {
        let mut pending = pending.lock().unwrap();
        if pending.len() >= 16 || pending.contains_key(&id) {
            drop(pending);
            device_http::publish(EVENT, id, &request.scope, None);
            return;
        }
        pending.insert(id, Some(sender));
    }
    runtime.spawn(async move {
        let value = tokio::select! {
            biased;
            _ = &mut canceled => None,
            value = run(&request) => value,
        };
        pending.lock().unwrap().remove(&id);
        device_http::publish(EVENT, id, &request.scope, value);
    });
}

pub(crate) fn cancel(raw: &str) {
    if raw.len() > 1024 {
        return;
    }
    if let (Some(pending), Ok(ids)) = (PENDING.get(), serde_json::from_str::<Vec<u64>>(raw)) {
        let mut pending = pending.lock().unwrap();
        for id in ids {
            if let Some(sender) = pending.get_mut(&id).and_then(Option::take) {
                let _ = sender.send(());
            }
        }
    }
}

async fn run(request: &Request) -> Option<Value> {
    let scope = Scope::read().filter(|scope| scope.stamp() == request.scope)?;
    let client = wake_client(scope.server.scheme() == "http")?;
    tokio::select! {
        biased;
        _ = Scope::changed(Some(&scope)) => None,
        value = async {
            match &request.operation {
                Operation::Power { id, action } if !id.is_empty() => power(&scope, client, id, *action).await,
                op => {
                    let timeout = request.timeout_ms.map(Duration::from_millis).unwrap_or(WAKE_TIMEOUT);
                    wake(&scope, client, op, timeout.min(WAKE_TIMEOUT)).await
                }
            }
        } => value.filter(|_| scope.current()),
    }
}

fn wake_client(loopback: bool) -> Option<&'static Client> {
    static TLS: OnceLock<Option<Client>> = OnceLock::new();
    static LOOPBACK: OnceLock<Option<Client>> = OnceLock::new();
    let cached = if loopback { &LOOPBACK } else { &TLS };
    cached
        .get_or_init(|| {
            let builder = device_http::client(Policy::none()).connect_timeout(CONNECTION_TIMEOUT);
            (if loopback {
                builder.no_proxy()
            } else {
                builder
            })
            .build()
            .ok()
        })
        .as_ref()
}

fn power_status(body: &Value) -> &str {
    let status = &body["status"];
    let value = if status.is_null() {
        &body["error"]
    } else {
        status
    };
    match value.as_str() {
        Some("queued" | "delivered") => "queued",
        Some(
            status @ ("sent"
            | "device_offline"
            | "not_allowed"
            | "unsupported_platform"
            | "unauthorized"
            | "rate_limited"
            | "busy"
            | "expired"
            | "unconfirmed"
            | "execution_failed"
            | "invalid_request"),
        ) => status,
        _ => "network",
    }
}

async fn power(scope: &Scope, client: &Client, id: &str, action: PowerAction) -> Option<Value> {
    let url = scope.url(&["devices", id, "power"])?;
    let request = client.post(url).json(&json!({"action": action}));
    let response = device_http::exchange(scope, request, POWER_TIMEOUT, MAX_REPLY).await?;
    let body = response.json()?;
    let status = power_status(&body);
    let Some(command) = body["command_id"].as_str().filter(|_| status == "queued") else {
        return Some(json!({"status": status}));
    };
    let deadline = time::Instant::now() + POWER_READBACK;
    let queued = json!({"status": "queued", "command_id": command});
    let Some(url) = scope.url(&["devices", id, "power", command]) else {
        return Some(queued);
    };
    loop {
        time::sleep(Duration::from_millis(750)).await;
        let remaining = deadline.saturating_duration_since(time::Instant::now());
        if remaining.is_zero() {
            break;
        }
        if let Some(body) =
            device_http::exchange(scope, client.get(url.clone()), remaining, MAX_REPLY)
                .await
                .and_then(|response| response.json())
        {
            let status = power_status(&body);
            if status != "queued" && status != "network" {
                return Some(json!({"status": status, "command_id": command}));
            }
        }
    }
    Some(queued)
}

fn wake_binding_current(scope: &Scope) -> bool {
    let raw = LocalConfig::get_option(OPTION_MD_WAKE_ACCOUNT);
    let Ok((binding, account)) = serde_json::from_str::<(String, String)>(&raw) else {
        return false;
    };
    account == scope.name
        && binding
            == format!(
                "{:x}",
                Sha256::digest(format!("{}\n{}", scope.api, scope.token))
            )
}

async fn wake(scope: &Scope, client: &Client, op: &Operation, timeout: Duration) -> Option<Value> {
    let unregister = matches!(
        op,
        Operation::Declare {
            enabled: false,
            unregister: true,
            ..
        }
    );
    if !scope.current() || (!unregister && !wake_binding_current(scope)) {
        return Some(wake_status(401, None, None, None));
    }
    if matches!(
        op,
        Operation::Declare {
            unregister: false,
            ..
        } | Operation::AgentPoll { .. }
            | Operation::AgentResult { .. }
    ) && !crate::md_wake::foreground_has_lock()
    {
        return Some(wake_status(403, None, None, None));
    }
    let method = match op {
        Operation::NetworkReport { .. } | Operation::Declare { .. } => Method::PUT,
        Operation::SubmitWake { .. } | Operation::AgentResult { .. } => Method::POST,
        _ => Method::GET,
    };
    let request = match op {
        Operation::NetworkIndex => client.request(method, scope.url(&["devices", "network"])?),
        Operation::Availability => client.request(method, scope.url(&["wake", "availability"])?),
        Operation::NetworkReport { id, body }
            if !id.is_empty() && body["device_id"].as_str() == Some(id) =>
        {
            client
                .request(method, scope.url(&["devices", id, "network"])?)
                .json(body)
        }
        Operation::Declare {
            id,
            enabled,
            unregister,
        } if !id.is_empty() && !(*enabled && *unregister) => client
            .request(method, scope.url(&["wake-agent"])?)
            .json(&json!({"device_id": id, "enabled": enabled})),
        Operation::AgentPoll { id } if !id.is_empty() => client
            .request(method, scope.url(&["wake-agent", "poll"])?)
            .query(&[("device_id", id)]),
        Operation::AgentResult { job, body } if !job.is_empty() => client
            .request(method, scope.url(&["wake", job, "result"])?)
            .json(body),
        Operation::SubmitWake { id } if !id.is_empty() => client
            .request(method, scope.url(&["wake"])?)
            .query(&[("target_id", id)])
            .json(&json!({"target_id": id})),
        Operation::WakeJob { job } if !job.is_empty() => {
            client.request(method, scope.url(&["wake", job])?)
        }
        _ => return None,
    };
    let response = request
        .bearer_auth(&scope.token)
        .timeout(timeout)
        .send()
        .await
        .ok()?;
    if !unregister && !wake_binding_current(scope) {
        return Some(wake_status(401, None, None, None));
    }
    match response.status().as_u16() {
        200 => {
            let body = if unregister {
                json!({})
            } else {
                let response = device_http::read_response(response, MAX_REPLY).await?;
                if !wake_binding_current(scope) {
                    return Some(wake_status(401, None, None, None));
                }
                response.json()?
            };
            body.is_object()
                .then(|| wake_status(200, Some(body), None, None))
        }
        429 => {
            let retry_after = response.headers().get(RETRY_AFTER).cloned();
            let body = device_http::read_response(response, MAX_REPLY)
                .await
                .and_then(|response| response.json());
            if !unregister && !wake_binding_current(scope) {
                return Some(wake_status(401, None, None, None));
            }
            let (code, retry_after) =
                crate::md_wake::rate_limit(retry_after.as_ref(), body.as_ref());
            Some(wake_status(
                429,
                None,
                Some(retry_after.as_secs()),
                Some(code),
            ))
        }
        status => Some(wake_status(
            status,
            None,
            None,
            (status == 409).then_some("limit_exceeded"),
        )),
    }
}

fn wake_status(
    status: u16,
    body: Option<Value>,
    retry_after: Option<u64>,
    code: Option<&str>,
) -> Value {
    json!({"status": status, "body": body, "retryAfter": retry_after, "code": code})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dart_power_status_and_wake_retry_contracts() {
        let fixtures: Value =
            serde_json::from_str(include_str!("power_wake_fixtures.json")).unwrap();
        for case in fixtures["power"].as_array().unwrap() {
            assert_eq!(json!(power_status(&case["body"])), case["dart"]);
        }
        for case in fixtures["wake"].as_array().unwrap() {
            let status = case["status"].as_u64().unwrap() as u16;
            let (retry_after, code) = if status == 429 {
                let header = case["retryHeader"]
                    .as_str()
                    .map(|value| reqwest::header::HeaderValue::from_str(value).unwrap());
                let (code, retry) =
                    crate::md_wake::rate_limit(header.as_ref(), case.get("limitBody"));
                (Some(retry.as_secs()), Some(code))
            } else {
                (None, case["code"].as_str())
            };
            let result = wake_status(status, case.get("body").cloned(), retry_after, code);
            assert_eq!(result, case["dart"]);
        }
    }
}
