use super::{AuthConnType, AuthedConn, Data, AUTHED_CONNS};
use serde_derive::{Deserialize, Serialize};
use std::{
    sync::OnceLock,
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) const MAX_SESSIONS: usize = 64;

#[derive(Default)]
pub(crate) struct Metadata {
    platform: &'static str,
    started_at: u64,
    same_account_token: Option<[u8; 32]>,
}

impl Metadata {
    pub(crate) fn new(platform: &str, peer: &str, same_account_token: Option<[u8; 32]>) -> Self {
        let platform = match platform.to_ascii_lowercase().as_str() {
            "windows" => "windows",
            "mac os" | "macos" | "mac os x" | "mac" | "darwin" => "mac",
            "linux" => "linux",
            "android" => "android",
            "ios" => "ios",
            "web" => "web",
            _ if peer.starts_with("web-") => "web",
            _ => "unknown",
        };
        Self {
            platform,
            started_at: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |duration| duration.as_secs()),
            same_account_token,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Session {
    pub(crate) id: i32,
    pub(crate) peer_id: String,
    pub(crate) name: String,
    pub(crate) connection_type: String,
    #[serde(default)]
    pub(crate) platform: String,
    #[serde(default)]
    pub(crate) started_at: u64,
    #[serde(default)]
    pub(crate) same_account: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    pub(crate) instance: String,
    pub(crate) sessions: Vec<Session>,
}

fn instance() -> &'static str {
    static INSTANCE: OnceLock<String> = OnceLock::new();
    INSTANCE.get_or_init(|| uuid::Uuid::new_v4().to_string())
}

fn collect(token: Option<[u8; 32]>) -> Snapshot {
    let mut sessions: Vec<_> = AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .filter(|conn| token.is_some() || conn.conn_type == AuthConnType::Remote)
        .map(|conn| Session {
            id: conn.conn_id,
            peer_id: conn.session_key.peer_id.clone(),
            name: conn.session_key.name.clone(),
            connection_type: conn.conn_type.as_str().to_owned(),
            platform: conn.incoming.platform.to_owned(),
            started_at: conn.incoming.started_at,
            same_account: token.is_some() && conn.incoming.same_account_token == token,
        })
        .collect();
    if token.is_some() {
        sessions.sort_unstable_by_key(|session| session.id);
        sessions.truncate(MAX_SESSIONS);
    }
    Snapshot {
        instance: instance().to_owned(),
        sessions,
    }
}

pub fn snapshot() -> Snapshot {
    collect(None)
}

pub(crate) fn account_snapshot(token: [u8; 32]) -> Snapshot {
    collect(Some(token))
}

pub fn disconnect(expected_instance: &str, id: Option<i32>) {
    if expected_instance == instance() {
        disconnect_matching(&AUTHED_CONNS.lock().unwrap(), |conn| {
            conn.conn_type == AuthConnType::Remote && id.map_or(true, |id| conn.conn_id == id)
        });
    }
}

/// Requested from another device of the account (MdRemoteSessions).
pub(crate) fn disconnect_sessions(expected_instance: &str, ids: &[i32]) {
    if expected_instance == instance() && ids.len() <= MAX_SESSIONS {
        send_matching(&AUTHED_CONNS.lock().unwrap(), true, |conn| {
            ids.contains(&conn.conn_id)
        });
    }
}

fn disconnect_matching(conns: &[AuthedConn], matches: impl Fn(&AuthedConn) -> bool) {
    send_matching(conns, false, matches);
}

fn send_matching(conns: &[AuthedConn], by_account: bool, matches: impl Fn(&AuthedConn) -> bool) {
    for conn in conns.iter().filter(|conn| matches(conn)) {
        let close = if by_account {
            Data::MyDeskCloseIncomingByAccount
        } else {
            Data::MyDeskCloseIncoming
        };
        if let Err(err) = conn.sender.send(close) {
            hbb_common::log::trace!("Incoming session {} already closed: {err}", conn.conn_id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::SessionKey;
    use super::*;
    use hbb_common::tokio::sync::mpsc;

    #[test]
    fn disconnect_targets_only_the_requested_sessions() {
        let make_conn = |conn_id, conn_type| {
            let (sender, receiver) = mpsc::unbounded_channel();
            let conn = AuthedConn {
                conn_id,
                conn_type,
                session_key: SessionKey {
                    peer_id: String::new(),
                    name: String::new(),
                    session_id: 0,
                },
                sender,
                printer: false,
                incoming: Metadata::default(),
            };
            (conn, receiver)
        };
        let (first, mut first_rx) = make_conn(1, AuthConnType::Remote);
        let (second, mut second_rx) = make_conn(2, AuthConnType::Remote);
        let (file, mut file_rx) = make_conn(3, AuthConnType::FileTransfer);
        let conns = [first, second, file];

        disconnect_matching(&conns, |conn| conn.conn_id == 2);
        assert!(matches!(
            second_rx.try_recv(),
            Ok(Data::MyDeskCloseIncoming)
        ));
        assert!(first_rx.try_recv().is_err());
        assert!(file_rx.try_recv().is_err());
        disconnect_matching(&conns, |conn| conn.conn_type == AuthConnType::Remote);
        assert!(matches!(first_rx.try_recv(), Ok(Data::MyDeskCloseIncoming)));
        assert!(matches!(
            second_rx.try_recv(),
            Ok(Data::MyDeskCloseIncoming)
        ));
        assert!(file_rx.try_recv().is_err());
        disconnect_matching(&conns, |conn| conn.conn_id == 3);
        assert!(matches!(file_rx.try_recv(), Ok(Data::MyDeskCloseIncoming)));
    }
}
