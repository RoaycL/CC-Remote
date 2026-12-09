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
    let key = auth::Key::from_slice(&crate::md_same_account::registration_binding(&token));
    // Without the registration key only the session report can be withdrawn.
    let hosts = if key.is_some() {
        Config::get_rendezvous_servers()
    } else {
        Vec::new()
    };
    let id = Config::get_id();
    let _ = timeout(
        // Cross-border API calls take 1-2 s; 750 ms usually lost the withdraw.
        Duration::from_millis(2000),
        hbb_common::futures::future::join(
            withdraw_sessions(),
            hbb_common::futures::future::join_all(
                hosts
                    .iter()
                    .filter(|host| crate::md_account_gate::configured(host))
                    .map(|host| {
                        let id = &id;
                        let key = key.as_ref();
                        async move {
                            let Some(key) = key else { return };
                            if let Err(err) = send_offline(host, id, key).await {
                                hbb_common::log::debug!("Could not announce host offline: {err}");
                            }
                        }
                    }),
            ),
        ),
    )
    .await;
}

async fn withdraw_sessions() {
    #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
    crate::md_wake::clear_remote_sessions_on_quit().await;
}

/// Exit after a user-requested quit. Static destructors run by a normal exit
/// can block while capture and network threads still hold their locks; the
/// host must not keep serving (or reporting 被控中) once it announced offline.
pub(crate) fn exit_after_quit() -> ! {
    let _ = std::thread::Builder::new()
        .name("md-quit-watchdog".into())
        .spawn(|| {
            std::thread::sleep(Duration::from_millis(1500));
            hbb_common::log::warn!("Quit did not finish in time; terminating");
            terminate_now()
        });
    std::process::exit(0)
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

#[cfg(unix)]
fn terminate_now() -> ! {
    unsafe { hbb_common::libc::_exit(0) }
}

#[cfg(windows)]
fn terminate_now() -> ! {
    extern "system" {
        fn GetCurrentProcess() -> *mut std::ffi::c_void;
        fn TerminateProcess(process: *mut std::ffi::c_void, code: u32) -> i32;
    }
    unsafe { TerminateProcess(GetCurrentProcess(), 0) };
    loop {
        std::thread::park();
    }
}
