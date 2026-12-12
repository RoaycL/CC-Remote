use super::profile::{account_stamp, cached_name};
use crate::{
    client::Data,
    flutter::{sessions, FlutterSession},
    flutter_ffi::SessionID,
    ui_session_interface::{InvokeUiSession, Session},
};
use base::config::keys::{
    OPTION_ACCESS_TOKEN, OPTION_HIDE_TCP_TUNNELING_MENU, OPTION_MD_NATIVE_CORE, OPTION_USER_INFO,
};
use hbb_common::{
    config::{self, LocalConfig, PeerConfig},
    log,
    rendezvous_proto::ConnType,
    tokio::sync::mpsc,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    net::{Ipv4Addr, TcpListener},
    sync::{Mutex, MutexGuard},
};

const NAMES: &str = "mydesk-port-forward-names";
const LOOPBACK: &str = "127.0.0.1";
static EDIT: Mutex<()> = Mutex::new(());

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Command {
    peer_id: String,
    scope: String,
    #[serde(flatten)]
    edit: Edit,
}

impl Command {
    pub(super) fn peer_id(&self) -> &str {
        &self.peer_id
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SessionCommand {
    session_id: String,
    #[serde(flatten)]
    edit: Edit,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Edit {
    Create {
        #[serde(default)]
        platform: String,
        local_port: u16,
        #[serde(default)]
        remote_host: String,
        remote_port: u16,
        name: String,
    },
    Delete {
        local_port: u16,
        remote_host: String,
        remote_port: u16,
    },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Rule<'a> {
    peer_id: &'a str,
    local_port: i32,
    remote_host: &'a str,
    remote_port: i32,
    name: &'a str,
}

pub(super) fn available() -> bool {
    !config::is_incoming_only()
        && crate::common::get_builtin_option(OPTION_HIDE_TCP_TUNNELING_MENU) != "Y"
}

pub(crate) fn lock_session_edits() -> MutexGuard<'static, ()> {
    EDIT.lock().unwrap()
}

fn valid_peer(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

fn rule_names(config: &PeerConfig) -> BTreeMap<String, String> {
    config
        .options
        .get(NAMES)
        .and_then(|raw| serde_json::from_str(raw).ok())
        .unwrap_or_default()
}

pub(super) fn list(peers: &[String]) -> Value {
    if peers.is_empty() {
        return json!([]);
    }
    let _edit = lock_session_edits();
    let mut rules = Vec::new();
    let own_id = config::Config::get_id();
    for id in peers.iter().filter(|id| valid_peer(id) && **id != own_id) {
        if !PeerConfig::exists(id) {
            continue;
        }
        let config = PeerConfig::load(id);
        let names = rule_names(&config);
        for (local, host, remote) in &config.port_forwards {
            if !(1..=65535).contains(local) || !(1..=65535).contains(remote) {
                continue;
            }
            rules.push(json!(Rule {
                peer_id: id,
                local_port: *local,
                remote_host: host,
                remote_port: *remote,
                name: names.get(&local.to_string()).map_or("", String::as_str),
            }));
        }
    }
    json!(rules)
}

pub(super) fn execute(mut command: Command) -> Value {
    if !available() {
        return json!({"error": "unavailable"});
    }
    let id = &command.peer_id;
    if !valid_peer(id) || id == &config::Config::get_id() {
        return json!({"error": "invalid"});
    }
    if let Edit::Create {
        platform,
        remote_host,
        ..
    } = &mut command.edit
    {
        if platform.trim().is_empty() || platform.trim().len() > 64 {
            return json!({"error": "invalid"});
        }
        *remote_host = LOOPBACK.to_owned();
    }
    let _edit = lock_session_edits();
    let session = sessions::get_session_by_peer_id(id.clone(), ConnType::PORT_FORWARD);
    reply(edit(
        id,
        session.as_ref(),
        command.edit,
        Some(&command.scope),
    ))
}

pub(crate) fn session_command(raw: &str) -> String {
    let result = (|| {
        if !available() {
            return Err("unavailable");
        }
        let command: SessionCommand = serde_json::from_str(raw).map_err(|_| "invalid")?;
        let session_id = SessionID::parse_str(&command.session_id).map_err(|_| "invalid")?;
        let _edit = lock_session_edits();
        let session = sessions::get_session_by_session_id(&session_id).ok_or("stale")?;
        let id = {
            let login = session.lc.read().unwrap();
            if login.conn_type != ConnType::PORT_FORWARD || !session.args.is_empty() {
                return Err("invalid");
            }
            login.get_id().to_owned()
        };
        edit(&id, Some(&session), command.edit, None)
    })();
    reply(result).to_string()
}

fn reply(result: Result<(), &'static str>) -> Value {
    match result {
        Ok(()) => json!({"ok": true}),
        Err(code) => json!({"error": code}),
    }
}

pub(crate) fn check_local_port(config: &PeerConfig, local: i32) -> Result<(), &'static str> {
    let port = u16::try_from(local).map_err(|_| "invalid")?;
    if port == 0 {
        return Err("invalid");
    }
    let used = |config: &PeerConfig| config.port_forwards.iter().any(|rule| rule.0 == local);
    if used(config)
        || PeerConfig::get_vec_id_modified_time_path(&None)
            .into_iter()
            .any(|(_, _, path)| used(&config::load_path(path)))
    {
        return Err("duplicate");
    }
    // Check the address the TCP session actually binds.
    TcpListener::bind((Ipv4Addr::LOCALHOST, port))
        .map(|_| ())
        .map_err(|_| "bind")
}

fn edit(
    id: &str,
    session: Option<&FlutterSession>,
    edit: Edit,
    scope: Option<&str>,
) -> Result<(), &'static str> {
    let _login = session.map(|session| session.lc.write().unwrap());
    let mut config = if PeerConfig::exists(id) {
        PeerConfig::load(id)
    } else {
        PeerConfig::default()
    };
    let mut names = rule_names(&config);
    let event = match edit {
        Edit::Create {
            platform,
            local_port,
            remote_host,
            remote_port,
            name,
        } => {
            let name = name.trim();
            if remote_port == 0 || remote_host.trim().is_empty() || name.chars().count() > 64 {
                return Err("invalid");
            }
            let local = i32::from(local_port);
            check_local_port(&config, local)?;
            let rule = (local, remote_host, i32::from(remote_port));
            config.port_forwards.push(rule.clone());
            if scope.is_some() && config.info.platform.is_empty() {
                // The recent-peers loader removes records without a platform.
                config.info.platform = platform.trim().to_owned();
            }
            let key = local.to_string();
            if name.is_empty() {
                names.remove(&key);
            } else {
                names.insert(key, name.to_owned());
            }
            Data::AddPortForward(rule)
        }
        Edit::Delete {
            local_port,
            remote_host,
            remote_port,
        } => {
            if local_port == 0 {
                return Err("invalid");
            }
            let local = i32::from(local_port);
            remove_rule(&mut config, local, &remote_host, i32::from(remote_port))?;
            if !config.port_forwards.iter().any(|rule| rule.0 == local) {
                names.remove(&local.to_string());
            }
            Data::RemovePortForward(local)
        }
    };
    if names.is_empty() {
        config.options.remove(NAMES);
    } else {
        config.options.insert(
            NAMES.to_owned(),
            serde_json::to_string(&names).map_err(|_| "save")?,
        );
    }
    if let Some(scope) = scope {
        store_for_account(scope, id, &config)?;
    } else {
        config.store(id);
    }
    if !PeerConfig::exists(id) {
        return Err("save");
    }
    let stored = PeerConfig::load(id);
    if stored.port_forwards != config.port_forwards
        || stored.options.get(NAMES) != config.options.get(NAMES)
        || stored.info.platform != config.info.platform
    {
        return Err("save");
    }
    if let Some(session) = session {
        if let Some(sender) = session.sender.read().unwrap().as_ref() {
            if sender.send(event).is_err() {
                log::debug!("Port forwarding session closed during a saved rule edit");
            }
        }
    }
    Ok(())
}

fn remove_rule(
    config: &mut PeerConfig,
    local: i32,
    host: &str,
    remote: i32,
) -> Result<(), &'static str> {
    let index = config
        .port_forwards
        .iter()
        .position(|rule| rule.0 == local && rule.1 == host && rule.2 == remote)
        .ok_or("stale")?;
    config.port_forwards.remove(index);
    Ok(())
}

fn store_for_account(scope: &str, id: &str, config: &PeerConfig) -> Result<(), &'static str> {
    if config::is_disable_account() {
        return Err("stale");
    }
    crate::ui_interface::with_profile_api(|api| {
        LocalConfig::with_option_values(
            [OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN, OPTION_USER_INFO],
            |[enabled, token, cache]| {
                if enabled != "Y"
                    || token.is_empty()
                    || scope != account_stamp(&api, &token, &cached_name(&cache))
                {
                    return Err("stale");
                }
                config.store(id);
                Ok(())
            },
        )
    })
}

pub(crate) fn restore<T: InvokeUiSession>(
    handler: &Session<T>,
    sender: &mpsc::UnboundedSender<Data>,
) -> bool {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" || !available() {
        return false;
    }
    let _edit = lock_session_edits();
    for rule in handler.load_config().port_forwards {
        if sender.send(Data::AddPortForward(rule)).is_err() {
            break;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_target_cannot_delete_a_replacement() {
        let mut config = PeerConfig::default();
        config.port_forwards.push((8080, "localhost".into(), 80));
        assert_eq!(remove_rule(&mut config, 8080, LOOPBACK, 80), Err("stale"));
        assert_eq!(
            remove_rule(&mut config, 8080, "localhost", 81),
            Err("stale")
        );
        assert_eq!(remove_rule(&mut config, 8080, "localhost", 80), Ok(()));
    }
}
