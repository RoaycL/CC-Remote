use hbb_common::{
    anyhow::{bail, Context},
    config::{Config, RENDEZVOUS_PORT},
    protobuf::Message as _,
    rendezvous_proto::{PresenceOffline, RendezvousMessage},
    socket_client::connect_tcp,
    sodiumoxide::crypto::auth,
    tokio::time::timeout,
    ResultType,
};
use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

static QUITTING: AtomicBool = AtomicBool::new(false);

pub(crate) fn quitting() -> bool {
    QUITTING.load(Ordering::Acquire)
}

pub(crate) async fn announce_quit() {
    QUITTING.store(true, Ordering::Release);
    let token = crate::md_account_gate::token();
    let Some(key) = auth::Key::from_slice(&crate::md_same_account::registration_binding(&token))
    else {
        return;
    };
    let hosts = Config::get_rendezvous_servers();
    let id = Config::get_id();
    let _ = timeout(
        Duration::from_millis(750),
        hbb_common::futures::future::join_all(
            hosts
                .iter()
                .filter(|host| crate::md_account_gate::configured(host))
                .map(|host| {
                    let id = &id;
                    let key = &key;
                    async move {
                        if let Err(err) = send_offline(host, id, key).await {
                            hbb_common::log::debug!("Could not announce host offline: {err}");
                        }
                    }
                }),
        ),
    )
    .await;
}

async fn send_offline(host: &str, id: &str, key: &auth::Key) -> ResultType<()> {
    let host = crate::check_port(host, RENDEZVOUS_PORT);
    let server_key = crate::md_account_gate::rendezvous_key(&host, String::new());
    let mut stream = connect_tcp(host, 700).await?;
    if !crate::key_exchange(&mut stream, &server_key, false).await? {
        bail!("No authenticated rendezvous connection");
    }
    let body = [
        b"cc-remote/hbbs/host-offline/v1\0".as_slice(),
        id.as_bytes(),
    ]
    .concat();
    let mut request = RendezvousMessage::new();
    request.set_presence_offline(PresenceOffline {
        id: id.to_owned(),
        proof: auth::authenticate(&body, key).0.to_vec().into(),
        ..Default::default()
    });
    stream.send(&request).await?;
    let response = stream
        .next()
        .await
        .context("No offline acknowledgement")??;
    if !RendezvousMessage::parse_from_bytes(&response)?
        .presence_offline()
        .accepted
    {
        bail!("The rendezvous server did not accept the offline notification");
    }
    Ok(())
}
