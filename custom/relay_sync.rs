use super::{account_token, try_lock, wait_for_lock, WakePreferences};
use crate::ipc::{self, ConnectionTmpl, Data};
use base::config::keys::{
    OPTION_API_SERVER, OPTION_CUSTOM_RENDEZVOUS_SERVER, OPTION_MD_RELAY_KEY, OPTION_RELAY_SERVER,
};
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::LocalConfig,
    log,
    tokio::{self, time},
    ResultType,
};
use parity_tokio_ipc::ConnectionClient;
use reqwest::{
    header::{HeaderValue, ACCEPT, ETAG, IF_NONE_MATCH},
    Client, StatusCode, Url,
};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::File,
    net::Ipv6Addr,
    sync::Mutex,
    time::Duration,
};

const UI_LOCK: &str = "mydesk-relay-ui.lock";
const SYNC_LOCK: &str = "mydesk-relay-sync.lock";
const OWNER: &str = "mydesk-relay-sync-owner";
const PENDING: &str = "mydesk-relay-sync-pending";
const CONFIG_PATH: &str = "/api/mydesk/server-config";
const IPC_TIMEOUT_MS: u64 = 1_000;

static UI_GUARD: Mutex<Option<File>> = Mutex::new(None);

/// The desktop UI owns relay edits while it runs; the background sync skips
/// any tick it cannot lock. Startup never waits: if a background tick holds
/// the lock right now, a thread keeps trying until the UI owns it.
pub(crate) fn hold_ui_lock() {
    if try_hold_ui_lock() {
        return;
    }
    std::thread::spawn(|| {
        while !try_hold_ui_lock() {
            std::thread::sleep(Duration::from_millis(500));
        }
    });
}

fn try_hold_ui_lock() -> bool {
    let mut held = UI_GUARD.lock().unwrap();
    if held.is_some() {
        return true;
    }
    match try_lock(UI_LOCK) {
        Ok(Some(guard)) => {
            #[cfg(target_os = "macos")]
            let favorites_before = LocalConfig::get_fav();
            if LocalConfig::refresh_from_file(None).is_err() {
                log::warn!("Could not refresh local settings after taking the relay lock");
            }
            #[cfg(target_os = "macos")]
            if favorites_before != LocalConfig::get_fav() {
                crate::md_bridge_events::peers_changed();
            }
            *held = Some(guard);
            true
        }
        Ok(None) => false,
        Err(err) => {
            // Unusable lock file: keep the UI working and stop retrying.
            log::warn!("Could not take the MyDesk relay settings lock: {err}");
            true
        }
    }
}

pub(super) fn start() {
    tokio::spawn(run());
}

async fn run() {
    let Some(_worker) = wait_for_lock(SYNC_LOCK).await else {
        return;
    };
    let Ok(client) = Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .timeout(Duration::from_secs(20))
        .build()
    else {
        log::warn!("Could not initialize MyDesk relay settings HTTP client");
        return;
    };
    let mut cache = None;
    let mut interval = time::interval(Duration::from_secs(180));
    interval.set_missed_tick_behavior(time::MissedTickBehavior::Delay);
    loop {
        interval.tick().await;
        if let Err(error) = tick(&client, &mut cache).await {
            log::trace!("MyDesk relay settings pull failed: {error}");
        }
    }
}

#[derive(PartialEq, Eq)]
struct Account {
    server: String,
    user: String,
    token: String,
}

impl Account {
    fn read(preferences: &WakePreferences, options: &HashMap<String, String>) -> Option<Self> {
        let (binding, user) = preferences.binding()?;
        let token = preferences.option("access_token");
        let api = crate::get_api_server(
            options.get(OPTION_API_SERVER).cloned().unwrap_or_default(),
            options
                .get(OPTION_CUSTOM_RENDEZVOUS_SERVER)
                .cloned()
                .unwrap_or_default(),
        );
        let server = trim_server(&api);
        if token.is_empty() || binding != account_token(server, &token) {
            return None;
        }
        Some(Self {
            server: server.to_owned(),
            user,
            token,
        })
    }
}

struct Snapshot {
    etag: Option<HeaderValue>,
    updated_at: Option<i64>,
}

async fn tick(client: &Client, cache: &mut Option<(Account, Snapshot)>) -> ResultType<()> {
    let Some(_ui) = tokio::task::spawn_blocking(|| try_lock(UI_LOCK)).await?? else {
        return Ok(());
    };
    let Some(preferences) = WakePreferences::load().await else {
        *cache = None;
        return Ok(());
    };
    if has_pending(&preferences) {
        return Ok(());
    }
    if preferences.option("access_token").is_empty() {
        *cache = None;
        return Ok(());
    }
    let mut connection = ipc::connect(IPC_TIMEOUT_MS, "").await?;
    let options = read_options(&mut connection).await?;
    let Some(account) = Account::read(&preferences, &options) else {
        *cache = None;
        return Ok(());
    };
    if cache.as_ref().is_some_and(|(cached, _)| *cached != account) {
        *cache = None;
    }
    let known = cache.as_ref().map(|(_, snapshot)| snapshot);
    let endpoint = endpoint(&account.server)?;
    let mut request = client
        .get(endpoint)
        .bearer_auth(&account.token)
        .header(ACCEPT, "application/json");
    if let Some(etag) = known.and_then(|snapshot| snapshot.etag.as_ref()) {
        request = request.header(IF_NONE_MATCH, etag.clone());
    }
    let response = request.send().await.map_err(reqwest::Error::without_url)?;
    let status = response.status();
    let etag = response.headers().get(ETAG).cloned();
    let body = response
        .bytes()
        .await
        .map_err(reqwest::Error::without_url)?;
    let reply = parse_reply(status, &body, known.is_some())?;
    let owner = preferences.option(OWNER);
    let updated_at = match &reply {
        Reply::Record { updated_at, .. } => Some(*updated_at),
        _ => None,
    };
    match decide(
        reply,
        known.and_then(|snapshot| snapshot.updated_at),
        !owner.is_empty(),
    )? {
        Decision::Skip => return Ok(()),
        Decision::Cache => {}
        Decision::Apply(fields) => {
            let mut options = read_options(&mut connection).await?;
            let Some(preferences) = WakePreferences::load().await else {
                return Ok(());
            };
            if has_pending(&preferences)
                || Account::read(&preferences, &options).as_ref() != Some(&account)
            {
                return Ok(());
            }
            if merge_relay_options(&mut options, fields, crate::ui_interface::is_option_fixed) {
                connection.send(&Data::Options(Some(options))).await?;
                // A timeout here could let the UI start before the host commits the write.
                if !matches!(
                    connection.next_timeout(5 * IPC_TIMEOUT_MS).await?,
                    Some(Data::Options(None))
                ) {
                    bail!("The host did not confirm the relay settings update");
                }
            }
            let scope = serde_json::to_string(&[&account.server, &account.user])?;
            if preferences.option(OWNER) != scope {
                tokio::task::spawn_blocking(move || -> ResultType<()> {
                    #[cfg(target_os = "macos")]
                    let favorites_before = LocalConfig::get_fav();
                    LocalConfig::refresh_from_file(Some((OWNER, &scope)))?;
                    #[cfg(target_os = "macos")]
                    if favorites_before != LocalConfig::get_fav() {
                        crate::md_bridge_events::peers_changed();
                    }
                    Ok(())
                })
                .await??;
            }
        }
    }
    let etag = if status == StatusCode::OK { etag } else { None };
    *cache = Some((account, Snapshot { etag, updated_at }));
    Ok(())
}

async fn read_options(
    connection: &mut ConnectionTmpl<ConnectionClient>,
) -> ResultType<HashMap<String, String>> {
    connection.send(&Data::Options(None)).await?;
    match connection.next_timeout(IPC_TIMEOUT_MS).await? {
        Some(Data::Options(Some(options))) => Ok(options),
        _ => bail!("The host did not return the relay settings options"),
    }
}

fn merge_relay_options(
    options: &mut HashMap<String, String>,
    fields: [String; 2],
    is_fixed: impl Fn(&str) -> bool,
) -> bool {
    let mut changed = false;
    for (key, value) in [OPTION_RELAY_SERVER, OPTION_MD_RELAY_KEY]
        .into_iter()
        .zip(fields)
    {
        if !is_fixed(key) && options.get(key).map_or("", String::as_str) != value {
            options.insert(key.to_owned(), value);
            changed = true;
        }
    }
    changed
}

fn has_pending(preferences: &WakePreferences) -> bool {
    preferences.options.get(PENDING).is_some_and(|value| {
        value.as_str().map_or(true, |raw| {
            !raw.is_empty()
                && serde_json::from_str::<(String, Vec<Value>)>(raw)
                    .map_or(true, |(_, fields)| !fields.is_empty())
        })
    })
}

fn trim_server(value: &str) -> &str {
    value
        .trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
        .trim_end_matches('/')
}

fn endpoint(server: &str) -> ResultType<Url> {
    let authority = server
        .split_once("://")
        .map_or("", |(_, rest)| rest.split('/').next().unwrap_or_default());
    if authority.is_empty()
        || authority.contains('@')
        || server.contains(|c: char| c.is_whitespace() || c == '\\' || c.is_control())
    {
        bail!("Invalid account server URL");
    }
    let url = Url::parse(&format!("{server}{CONFIG_PATH}"))
        .map_err(|_| anyhow!("Invalid account server URL"))?;
    if url.scheme() != "https"
        || !url.has_host()
        || url.port() == Some(0)
        || url.query().is_some()
        || url.fragment().is_some()
    {
        bail!("Invalid HTTPS account server URL");
    }
    Ok(url)
}

enum Reply {
    Unchanged,
    Missing,
    Record { updated_at: i64, fields: Value },
}

fn parse_reply(status: StatusCode, body: &[u8], known: bool) -> ResultType<Reply> {
    if status == StatusCode::NOT_MODIFIED && known {
        return Ok(Reply::Unchanged);
    }
    if status == StatusCode::NOT_FOUND
        && serde_json::from_slice::<Value>(body).is_ok_and(|value| value["error"] == "not_found")
    {
        return Ok(Reply::Missing);
    }
    if status != StatusCode::OK {
        bail!("Account configuration returned HTTP {status}");
    }
    let fields = serde_json::from_slice::<Value>(body)
        .map_err(|_| anyhow!("Invalid account configuration JSON"))?;
    let Some(updated_at) = fields.get("updated_at").and_then(Value::as_i64) else {
        bail!("Invalid account configuration revision");
    };
    Ok(Reply::Record { updated_at, fields })
}

#[derive(Deserialize)]
struct RelayFields {
    relay_server: Option<String>,
    relay_key: Option<String>,
    #[serde(rename = "id_server")]
    _id_server: Option<String>,
    #[serde(rename = "api_server")]
    _api_server: Option<String>,
    #[serde(rename = "key")]
    _key: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
enum Decision {
    Skip,
    Cache,
    Apply([String; 2]),
}

fn decide(reply: Reply, previous: Option<i64>, owned: bool) -> ResultType<Decision> {
    match reply {
        Reply::Unchanged => Ok(Decision::Skip),
        Reply::Missing if owned => Ok(Decision::Apply([String::new(), String::new()])),
        Reply::Missing => Ok(Decision::Cache),
        Reply::Record { updated_at, .. } if previous.is_some_and(|old| updated_at < old) => {
            Ok(Decision::Skip)
        }
        Reply::Record { fields, .. } => {
            let fields: RelayFields = serde_json::from_value(fields)
                .map_err(|_| anyhow!("Invalid account configuration fields"))?;
            let address = normalize_address(fields.relay_server.as_deref().unwrap_or_default())?;
            let key = fields.relay_key.unwrap_or_default();
            if key.len() > 128
                || key
                    .bytes()
                    .any(|byte| !byte.is_ascii_alphanumeric() && !b"+/=_-".contains(&byte))
            {
                bail!("Invalid relay key");
            }
            Ok(Decision::Apply([address, key]))
        }
    }
}

fn normalize_address(value: &str) -> ResultType<String> {
    let address = trim_server(value);
    if address.is_empty() {
        return Ok(String::new());
    }
    if address.parse::<Ipv6Addr>().is_ok() {
        return Ok(format!("[{address}]:21117"));
    }
    let port = if let Some(bracketed) = address.strip_prefix('[') {
        let (_, suffix) = bracketed
            .split_once(']')
            .filter(|(ip, _)| ip.parse::<Ipv6Addr>().is_ok())
            .ok_or_else(|| anyhow!("Invalid relay server"))?;
        if suffix.is_empty() {
            return Ok(format!("{address}:21117"));
        }
        Some(suffix.strip_prefix(':').unwrap_or_default())
    } else {
        let (host, port) = address
            .split_once(':')
            .map_or((address, None), |(host, port)| (host, Some(port)));
        if !host
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
            || !host
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b".-".contains(&byte))
        {
            bail!("Invalid relay server");
        }
        port
    };
    if port.is_some_and(|port| {
        !port.bytes().all(|byte| byte.is_ascii_digit())
            || !port.parse::<u16>().is_ok_and(|port| port != 0)
    }) {
        bail!("Invalid relay server port");
    }
    Ok(address.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn account_reply_uses_revisions_and_explicit_not_found() {
        let parse = |body: &[u8]| parse_reply(StatusCode::OK, body, false).unwrap();
        let saved = br#"{"relay_server":"relay.example.invalid","updated_at":4}"#;
        assert_eq!(
            decide(parse(saved), None, false).unwrap(),
            Decision::Apply(["relay.example.invalid".into(), String::new()])
        );
        assert_eq!(
            decide(parse(saved), Some(5), false).unwrap(),
            Decision::Skip
        );
        let unchanged = parse_reply(StatusCode::NOT_MODIFIED, b"", true).unwrap();
        assert_eq!(decide(unchanged, Some(4), true).unwrap(), Decision::Skip);
        assert!(parse_reply(StatusCode::NOT_MODIFIED, b"", false).is_err());
        assert!(parse_reply(StatusCode::TEMPORARY_REDIRECT, saved, false).is_err());
        assert!(parse_reply(StatusCode::NOT_FOUND, b"{}", true).is_err());
        assert!(parse_reply(StatusCode::OK, br#"{"updated_at":4.0}"#, true).is_err());

        let missing =
            || parse_reply(StatusCode::NOT_FOUND, br#"{"error":"not_found"}"#, true).unwrap();
        assert_eq!(decide(missing(), Some(4), false).unwrap(), Decision::Cache);
        assert_eq!(
            decide(missing(), Some(4), true).unwrap(),
            Decision::Apply([String::new(), String::new()])
        );
    }

    #[test]
    fn normalizes_and_validates_relay_settings() {
        for (input, expected) in [
            (" [2001:db8::11]/ ", "[2001:db8::11]:21117"),
            ("2001:db8::11", "[2001:db8::11]:21117"),
            ("[2001:db8::11]:65535", "[2001:db8::11]:65535"),
            ("relay.example", "relay.example"),
            (" relay.example:21117 ", "relay.example:21117"),
            ("", ""),
        ] {
            assert_eq!(normalize_address(input).unwrap(), expected);
        }
        for input in [
            "[nope]",
            "relay.example:0",
            "[::1]bad",
            "relay.example:65536",
            "relay name",
        ] {
            assert!(normalize_address(input).is_err(), "{input}");
        }
        for (key, valid) in [
            ("example-key".to_owned(), true),
            ("azAZ09+/=_-".to_owned(), true),
            ("A".repeat(128), true),
            ("A".repeat(129), false),
            (" key ".to_owned(), false),
        ] {
            let reply = Reply::Record {
                updated_at: 4,
                fields: serde_json::json!({"relay_key": key}),
            };
            assert_eq!(decide(reply, None, false).is_ok(), valid);
        }

        let mut options = HashMap::from([
            ("key".to_owned(), "rendezvous-key".to_owned()),
            (
                OPTION_RELAY_SERVER.to_owned(),
                "fixed-relay.example".to_owned(),
            ),
            (OPTION_MD_RELAY_KEY.to_owned(), "example-key".to_owned()),
        ]);
        assert!(merge_relay_options(
            &mut options,
            ["relay.example".into(), String::new()],
            |key| key == OPTION_RELAY_SERVER,
        ));
        assert_eq!(options[OPTION_RELAY_SERVER], "fixed-relay.example");
        assert_eq!(options[OPTION_MD_RELAY_KEY], "");
        assert_eq!(options["key"], "rendezvous-key");
    }

    #[test]
    fn requires_https_and_skips_pending_edits_from_every_scope() {
        assert_eq!(
            endpoint("https://account.example/prefix").unwrap().path(),
            "/prefix/api/mydesk/server-config"
        );
        for server in [
            "http://127.0.0.1",
            "https://@account.example",
            "https://account.example?query",
            "https://account.example:0",
        ] {
            assert!(endpoint(server).is_err());
        }
        let mut preferences = WakePreferences::default();
        assert!(!has_pending(&preferences));
        for (raw, pending) in [
            (r#"["",["relay_key"]]"#, true),
            (r#"["another-account",["relay_server"]]"#, true),
            (r#"["another-account",[]]"#, false),
            ("corrupt", true),
        ] {
            preferences
                .options
                .insert(PENDING.into(), raw.to_string().into());
            assert_eq!(has_pending(&preferences), pending);
        }
    }
}
