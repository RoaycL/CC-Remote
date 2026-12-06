use core_foundation::{array::CFArray, base::TCFType, string::CFString};
use dispatch::{Queue, QueueAttribute};
use fsevent_sys::{self as fs, core_foundation as cf};
use hbb_common::{config::Config, log, tokio::sync::oneshot};
use std::{
    ffi::{c_char, c_void, CStr, OsStr},
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    ptr,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        OnceLock,
    },
    thread,
    time::{Duration, Instant},
};

const PEER_QUIET_MS: u64 = 250;
static EVENTS: OnceLock<BridgeEvents> = OnceLock::new();
static EVENT_QUEUE: OnceLock<Queue> = OnceLock::new();

pub(crate) fn event_queue() -> &'static Queue {
    EVENT_QUEUE.get_or_init(|| Queue::create("mydesk.bridge.events", QueueAttribute::Serial))
}

pub(crate) fn queue_peers_online(event: serde_json::Value) -> oneshot::Receiver<()> {
    let (delivered, done) = oneshot::channel();
    event_queue().exec_async(move || {
        crate::md_swift_bridge::emit_event(&event);
        let _ = delivered.send(());
    });
    done
}

#[derive(Default)]
struct PeerDebounce(AtomicU64);

impl PeerDebounce {
    fn mark(&self, now: u64) -> bool {
        self.0.fetch_max(now + PEER_QUIET_MS, Ordering::AcqRel) == 0
    }

    fn remaining(&self, now: u64) -> Duration {
        loop {
            let deadline = self.0.load(Ordering::Acquire);
            if deadline > now {
                return Duration::from_millis(deadline - now);
            }
            // A write racing with the timer must either extend it or arm a new one.
            if self
                .0
                .compare_exchange(deadline, 0, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
            {
                return Duration::ZERO;
            }
        }
    }
}

struct BridgeEvents {
    queue: &'static Queue,
    started_at: Instant,
    peers: PeerDebounce,
}

impl BridgeEvents {
    fn now_ms(&self) -> u64 {
        self.started_at.elapsed().as_millis() as u64
    }

    fn schedule_peers(&'static self, delay: Duration) {
        self.queue.exec_after(delay, move || {
            let remaining = self.peers.remaining(self.now_ms());
            if remaining.is_zero() {
                crate::md_swift_bridge::emit_peers_changed();
            } else {
                self.schedule_peers(remaining);
            }
        });
    }
}

fn events() -> &'static BridgeEvents {
    EVENTS.get_or_init(|| BridgeEvents {
        queue: event_queue(),
        started_at: Instant::now(),
        peers: PeerDebounce::default(),
    })
}

/// Called by the main process's status loop; the file watcher itself starts
/// only once Swift registers a callback (see `watch_peer_files_once`).
pub(crate) fn start() {
    events();
}

static WATCHING: AtomicBool = AtomicBool::new(false);

/// Starts the peer config watcher for a Swift subscriber. It lives for the
/// rest of the process; if it cannot start (or stops), a later subscription
/// tries again.
pub(crate) fn watch_peer_files_once() {
    if WATCHING.swap(true, Ordering::AcqRel) {
        return;
    }
    events();
    let since = unsafe { fs::FSEventsGetCurrentEventId() };
    if let Err(error) = thread::Builder::new()
        .name("mydesk-peer-files".into())
        .spawn(move || {
            if let Err(error) = watch_peer_files(since) {
                log::warn!("Could not watch peer config files: {error}");
            }
            WATCHING.store(false, Ordering::Release);
        })
    {
        WATCHING.store(false, Ordering::Release);
        log::warn!("Could not start peer config observer: {error}");
    }
}

pub(crate) fn peers_changed() {
    if let Some(events) = EVENTS.get() {
        if events.peers.mark(events.now_ms()) {
            events.schedule_peers(Duration::from_millis(PEER_QUIET_MS));
        }
    }
}

pub(crate) fn online_changed(previous: &mut Option<i32>, status: i32) {
    let Some(previous) = previous else { return };
    if std::mem::replace(previous, status) != status {
        if let Some(events) = EVENTS.get() {
            events
                .queue
                .exec_async(move || crate::md_swift_bridge::emit_online_state(status));
        }
    }
}

struct PeerFiles {
    recent: PathBuf,
    lan: PathBuf,
}

impl PeerFiles {
    fn contains(&self, path: &Path) -> bool {
        path == self.lan
            || path == self.recent
            || (path.parent() == Some(self.recent.as_path())
                && path.extension() == Some(OsStr::new("toml")))
    }
}

fn watch_peer_files(since: fs::FSEventStreamEventId) -> Result<(), &'static str> {
    let config = Config::file();
    let dir = config
        .parent()
        .filter(|p| p.is_absolute())
        .ok_or("missing config directory")?;
    let mut lan_name = config
        .file_stem()
        .ok_or("missing config name")?
        .to_os_string();
    lan_name.push("_lan_peers.toml");

    // Watch only the config directory itself: falling back to an ancestor
    // would stream every file event of a large tree. The main process stores
    // its config before the status loop starts, so the directory exists.
    let root = dir.canonicalize().map_err(|_| "missing config directory")?;
    let dir = root.clone();
    let files = PeerFiles {
        recent: dir.join("peers"),
        lan: dir.join(lan_name),
    };
    let paths =
        CFArray::from_CFTypes(&[CFString::new(root.to_str().ok_or("invalid config path")?)]);
    let context = fs::FSEventStreamContext {
        version: 0,
        info: (&files as *const PeerFiles).cast_mut().cast(),
        retain: None,
        release: None,
        copy_description: None,
    };

    // The stream runs on this thread and is invalidated before files goes out of scope.
    unsafe {
        let stream = fs::FSEventStreamCreate(
            ptr::null_mut(),
            on_file_events,
            &context,
            paths.as_concrete_TypeRef().cast_mut().cast(),
            since,
            0.0,
            fs::kFSEventStreamCreateFlagFileEvents | fs::kFSEventStreamCreateFlagWatchRoot,
        );
        if stream.is_null() {
            return Err("could not create FSEvents stream");
        }
        fs::FSEventStreamScheduleWithRunLoop(
            stream,
            cf::CFRunLoopGetCurrent(),
            cf::kCFRunLoopDefaultMode,
        );
        let started = fs::FSEventStreamStart(stream) != 0;
        if started {
            cf::CFRunLoopRun();
            fs::FSEventStreamStop(stream);
        }
        fs::FSEventStreamInvalidate(stream);
        fs::FSEventStreamRelease(stream);
        if !started {
            return Err("could not start FSEvents stream");
        }
        Ok(())
    }
}

extern "C" fn on_file_events(
    _: fs::FSEventStreamRef,
    info: *mut c_void,
    count: usize,
    paths: *mut c_void,
    flags: *const fs::FSEventStreamEventFlags,
    _: *const fs::FSEventStreamEventId,
) {
    // Without UseCFTypes, the callback gets count C paths and flags for this call.
    unsafe {
        let files = &*info.cast::<PeerFiles>();
        let paths = paths.cast::<*const c_char>();
        for index in 0..count {
            let path = Path::new(OsStr::from_bytes(
                CStr::from_ptr(*paths.add(index)).to_bytes(),
            ));
            if *flags.add(index)
                & (fs::kFSEventStreamEventFlagMustScanSubDirs
                    | fs::kFSEventStreamEventFlagRootChanged)
                != 0
                || files.contains(path)
            {
                peers_changed();
                return;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_burst_emits_after_the_last_change_and_can_rearm() {
        let peers = PeerDebounce::default();
        assert!(peers.mark(0));
        assert!(!peers.mark(100));
        assert_eq!(peers.remaining(250), Duration::from_millis(100));
        assert_eq!(peers.remaining(350), Duration::ZERO);
        assert!(peers.mark(351));
    }

    #[test]
    fn delayed_signal_does_not_shorten_the_quiet_window() {
        let peers = PeerDebounce::default();
        assert!(peers.mark(100));
        assert!(!peers.mark(0));
        assert_eq!(peers.remaining(250), Duration::from_millis(100));
    }
}
