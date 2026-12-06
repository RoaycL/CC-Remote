use hbb_common::{config::LocalConfig, log, tokio};
use scrap::Display;
use std::{
    ffi::c_void,
    io,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

include!("macos_virtual_display_policy.rs");

const OPTION: &str = "md-virtual-display";
const LOGIN_WAIT: Duration = Duration::from_millis(1500);
static CLEANUP_QUEUED: AtomicBool = AtomicBool::new(false);

extern "C" {
    fn MdVirtualDisplayMayCreate() -> bool;
    fn MdVirtualDisplayCreate() -> u32;
    fn MdVirtualDisplayDestroy();
    fn MdVirtualDisplayId() -> u32;
    fn MdVirtualDisplayIsActive(id: u32) -> bool;
    fn MdVirtualDisplayOnMain(run: extern "C" fn(*mut c_void), context: *mut c_void);
}

fn on_main<F: FnOnce() + Send + 'static>(work: F) {
    extern "C" fn run<F: FnOnce()>(context: *mut c_void) {
        let work = unsafe { Box::from_raw(context.cast::<F>()) };
        work();
    }
    unsafe { MdVirtualDisplayOnMain(run::<F>, Box::into_raw(Box::new(work)).cast()) };
}

fn has_remote() -> bool {
    crate::server::AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .any(|conn| conn.conn_type == crate::server::AuthConnType::Remote)
}

fn current_id() -> u32 {
    unsafe { MdVirtualDisplayId() }
}

fn has_id(display: &Display, id: u32) -> bool {
    id != 0 && display.name().parse::<u32>().ok() == Some(id)
}

pub(crate) fn is_ours(name: &str) -> bool {
    let id = current_id();
    id != 0 && name.parse::<u32>().ok() == Some(id)
}

fn usable(display: &Display) -> bool {
    display.width() > 0
        && display.height() > 0
        && display.is_online()
        && display
            .name()
            .parse::<u32>()
            .is_ok_and(|id| unsafe { MdVirtualDisplayIsActive(id) })
}

fn usable_other(displays: &[Display], id: u32) -> bool {
    displays.iter().any(|d| !has_id(d, id) && usable(d))
}

fn enumerate(on_poll: bool) -> io::Result<Vec<Display>> {
    let id = current_id();
    let mut displays = Display::all()?;
    if id != 0 {
        let other = usable_other(&displays, id);
        if on_poll && other {
            request_cleanup();
        }
        // Capture and the advertised indices must agree even if Quartz lists a
        // zero-sized fallback before our display.
        displays.retain(|d| {
            if other {
                !has_id(d, id)
            } else {
                has_id(d, id) && usable(d)
            }
        });
    }
    Ok(displays)
}

pub(crate) fn displays() -> io::Result<Vec<Display>> {
    enumerate(false)
}

pub(crate) fn displays_on_poll() -> io::Result<Vec<Display>> {
    enumerate(true)
}

pub(crate) fn request_cleanup() {
    if current_id() == 0 || CLEANUP_QUEUED.swap(true, Ordering::Relaxed) {
        return;
    }
    on_main(|| {
        CLEANUP_QUEUED.store(false, Ordering::Relaxed);
        let id = current_id();
        if id == 0 {
            return;
        }
        let remote = has_remote();
        let other = remote
            && Display::all()
                .map_err(|err| log::trace!("Cannot check macOS display replacement: {err}"))
                .is_ok_and(|all| usable_other(&all, id));
        if decide(false, remote, true, other) == Action::Destroy {
            unsafe { MdVirtualDisplayDestroy() };
        }
    });
}

pub(crate) async fn displays_on_login() -> io::Result<Vec<Display>> {
    let initial = displays_on_poll()?;
    if initial.iter().any(usable)
        || LocalConfig::get_option_from_file(OPTION) != "Y"
        || !unsafe { MdVirtualDisplayMayCreate() }
    {
        return Ok(initial);
    }

    let deadline = tokio::time::Instant::now() + LOGIN_WAIT;
    let (tx, rx) = tokio::sync::oneshot::channel();
    on_main(move || {
        if tx.is_closed() {
            return;
        }
        let result = Display::all().map(|all| {
            let id = current_id();
            let action = decide(!tx.is_closed(), has_remote(), id != 0, usable_other(&all, id));
            match action {
                Action::Create => {
                    let id = unsafe { MdVirtualDisplayCreate() };
                    if id == 0 {
                        log::trace!("Could not initialize a macOS virtual display");
                    } else if tx.is_closed() || !has_remote() {
                        unsafe { MdVirtualDisplayDestroy() };
                        return (0, false);
                    }
                    (id, id != 0)
                }
                Action::Destroy => {
                    unsafe { MdVirtualDisplayDestroy() };
                    (0, false)
                }
                Action::Keep => (id, false),
            }
        });
        if let Err(Ok((_, true))) = tx.send(result) {
            unsafe { MdVirtualDisplayDestroy() };
        }
    });

    let (id, created) = match tokio::time::timeout_at(deadline, rx).await {
        Ok(Ok(result)) => result?,
        _ => {
            hbb_common::throttled_log!(
                Duration::from_secs(30),
                warn,
                "Timed out waiting for macOS virtual display setup"
            );
            return Ok(initial);
        }
    };
    if id == 0 {
        return displays();
    }

    let ready = tokio::time::timeout_at(deadline, async {
        loop {
            let all = displays()?;
            if all.iter().any(usable) || current_id() != id {
                return Ok(all);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    if created && !matches!(&ready, Ok(Ok(_))) {
        on_main(move || {
            if current_id() == id
                && !Display::all().is_ok_and(|all| all.iter().any(|d| has_id(d, id) && usable(d)))
            {
                unsafe { MdVirtualDisplayDestroy() };
            }
        });
    }
    match ready {
        Ok(result) => result,
        Err(_) => {
            hbb_common::throttled_log!(
                Duration::from_secs(30),
                warn,
                "macOS virtual display {} did not become usable before login",
                id
            );
            Ok(initial)
        }
    }
}
