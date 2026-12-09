use super::{wait_for_lock, AgentConfig, HostConfig, WakePreferences};
use hbb_common::{
    log,
    tokio::{
        task::spawn_blocking,
        time,
    },
};
use reqwest::{Client, StatusCode};
use serde::Deserialize;
use serde_json::json;
use std::time::{Duration, Instant};

const OPTION: &str = "mydesk-allow-remote-power";
const POLL_INTERVAL: Duration = Duration::from_secs(2);
const REQUEST_TIMEOUT: Duration = Duration::from_millis(1700);
/// The server holds `?wait=1` polls for up to 25 s and answers the moment a
/// command is queued (push), so an idle host makes ~2 requests a minute and
/// a closed connection tells the server at once that the host is gone.
const HOLD_TIMEOUT: Duration = Duration::from_secs(40);
/// An answer slower than this was held: poll again straight away. Faster ones
/// come from a server without holding, which keeps the 2 s pace.
const HELD: Duration = Duration::from_secs(10);
const PLATFORM: &str = if cfg!(target_os = "macos") {
    "mac"
} else {
    std::env::consts::OS
};

#[derive(Clone, Copy, Deserialize, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Action {
    Restart,
    Shutdown,
}

#[derive(Deserialize)]
struct Command {
    id: String,
    action: Action,
    expires_in_ms: u64,
}

#[derive(Deserialize)]
struct Reply {
    device_id: String,
    instance: String,
    command: Option<Command>,
    /// The server pushes 断开远控 through this poll as well.
    #[serde(default)]
    push: bool,
    #[serde(default)]
    sessions_pending: bool,
}

fn allowed(preferences: &WakePreferences) -> bool {
    preferences.option(OPTION) != "N"
}

fn execute(
    action: Action,
    allowed: bool,
    unexpired: bool,
    executor: impl FnOnce(Action) -> std::io::Result<()>,
) -> &'static str {
    if !unexpired {
        return "expired";
    }
    if !allowed {
        return "not_allowed";
    }
    match executor(action) {
        Ok(()) => "sent",
        Err(err) => {
            log::warn!("MyDesk remote power {action:?} failed: {err}");
            "execution_failed"
        }
    }
}

#[cfg(target_os = "windows")]
fn os_power(action: Action) -> std::io::Result<()> {
    match action {
        Action::Restart => system_shutdown::reboot_with_message("", 0, false),
        Action::Shutdown => system_shutdown::shutdown_with_message("", 0, false),
    }
}

#[cfg(target_os = "macos")]
fn os_power(action: Action) -> std::io::Result<()> {
    match action {
        Action::Restart => system_shutdown::reboot(),
        Action::Shutdown => system_shutdown::shutdown(),
    }
}

#[cfg(target_os = "linux")]
fn os_power(action: Action) -> std::io::Result<()> {
    let verb = match action {
        Action::Restart => "reboot",
        Action::Shutdown => "poweroff",
    };
    let output = std::process::Command::new("systemctl")
        .args(["--no-ask-password", "--no-block", verb])
        .output()?;
    if output.status.success() {
        Ok(())
    } else {
        Err(std::io::Error::other(
            String::from_utf8_lossy(&output.stderr).into_owned(),
        ))
    }
}

async fn report_result(
    client: &Client,
    config: &AgentConfig,
    instance: &str,
    id: &str,
    status: &str,
) {
    let endpoint = config.url(&["devices", &config.device_id, "power", id, "result"]);
    for _ in 0..2 {
        match client
            .post(endpoint.clone())
            .bearer_auth(&config.token)
            .json(&json!({"instance": instance, "status": status}))
            .send()
            .await
        {
            Ok(response) if !response.status().is_server_error() => {
                if !response.status().is_success() {
                    log::trace!("MyDesk power result rejected: {}", response.status());
                }
                return;
            }
            Ok(response) => log::trace!("MyDesk power result failed: {}", response.status()),
            Err(err) => log::trace!("MyDesk power result failed: {err}"),
        }
        if config.current_preferences().await.is_none() {
            return;
        }
    }
}

async fn poll(
    client: &Client,
    config: &AgentConfig,
    instance: &str,
) -> hbb_common::ResultType<Option<Duration>> {
    let Some(preferences) = config.current_preferences().await else {
        return Ok(None);
    };
    let sent_at = Instant::now();
    let response = client
        .post(config.url(&["devices", &config.device_id, "power", "poll"]))
        .query(&[("wait", "1")])
        .timeout(HOLD_TIMEOUT)
        .bearer_auth(&config.token)
        .json(
            &json!({"instance": instance, "platform": PLATFORM, "allowed": allowed(&preferences)}),
        )
        .send()
        .await?;
    if matches!(
        response.status(),
        StatusCode::TOO_MANY_REQUESTS | StatusCode::NOT_FOUND | StatusCode::UNAUTHORIZED
    ) {
        let delay = response
            .headers()
            .get(reqwest::header::RETRY_AFTER)
            .and_then(|header| header.to_str().ok())
            .and_then(|value| value.parse::<u64>().ok())
            .unwrap_or(30)
            .clamp(2, 90);
        return Ok(Some(Duration::from_secs(delay)));
    }
    let reply: Reply = response.error_for_status()?.json().await?;
    if reply.device_id != config.device_id || reply.instance != instance {
        return Ok(None);
    }
    super::remote_sessions::server_push(reply.push, reply.sessions_pending);
    let Some(command) = reply.command else {
        return Ok(None);
    };
    #[cfg(windows)]
    let current_id = super::windows::host_config().await.map(|(_, _, id)| id);
    #[cfg(unix)]
    let current_id = Some(spawn_blocking(hbb_common::config::Config::get_id).await?);
    if current_id.as_deref() != Some(config.device_id.as_str()) {
        return Ok(None);
    }
    let Some(preferences) = config.current_preferences().await else {
        return Ok(None);
    };
    let ttl = Duration::from_millis(command.expires_in_ms.min(30_000));
    let action = command.action;
    let status = spawn_blocking(move || {
        execute(
            action,
            allowed(&preferences),
            sent_at.elapsed() < ttl,
            os_power,
        )
    })
    .await?;
    report_result(client, config, instance, &command.id, status).await;
    Ok(None)
}

pub(super) async fn run() {
    let Some(_lock) = wait_for_lock("mydesk-power.lock").await else {
        return;
    };
    let make_client = || {
        Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(REQUEST_TIMEOUT)
    };
    let (Ok(tls), Ok(loopback)) = (make_client().build(), make_client().no_proxy().build()) else {
        log::warn!("Could not initialize the MyDesk power HTTP client");
        return;
    };
    let instance = uuid::Uuid::new_v4().to_string();
    let mut host = HostConfig::default();
    let mut retry = None;
    let mut started = Instant::now() - POLL_INTERVAL;
    loop {
        // Held polls go round at once; quick answers keep the 2 s pace.
        let since = started.elapsed();
        if since < HELD {
            time::sleep(POLL_INTERVAL.saturating_sub(since)).await;
        }
        started = Instant::now();
        let Some(config) = host.load().await else {
            retry = None;
            continue;
        };
        if retry
            .as_ref()
            .is_some_and(|(previous, at): &(AgentConfig, Instant)| {
                previous.server == config.server
                    && previous.device_id == config.device_id
                    && previous.token == config.token
                    && Instant::now() < *at
            })
        {
            continue;
        }
        let client = if config.server.scheme() == "http" {
            &loopback
        } else {
            &tls
        };
        match poll(client, &config, &instance).await {
            Ok(delay) => retry = delay.map(|delay| (config, Instant::now() + delay)),
            Err(err) => log::trace!("MyDesk power poll failed: {err}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_preference_and_expiry_guard_the_executor() {
        let mut preferences = WakePreferences::default();
        assert!(allowed(&preferences));
        preferences
            .options
            .insert(OPTION.into(), hbb_common::toml::Value::String("N".into()));
        assert_eq!(
            execute(Action::Restart, allowed(&preferences), true, |_| panic!(
                "disabled"
            )),
            "not_allowed"
        );
        assert_eq!(
            execute(Action::Restart, true, false, |_| panic!("expired")),
            "expired"
        );
        for action in [Action::Restart, Action::Shutdown] {
            assert_eq!(
                execute(action, true, true, |requested| {
                    assert_eq!(requested, action);
                    Ok(())
                }),
                "sent"
            );
        }
        assert_eq!(
            execute(Action::Shutdown, true, true, |_| Err(
                std::io::Error::other("fake failure")
            )),
            "execution_failed"
        );
    }
}
