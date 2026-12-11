use core_graphics::event::{CGEvent, CGEventType, EventField};
use hbb_common::{
    libc,
    serde_json::{json, Value},
};
use objc::runtime::{Class, Object};
use std::{
    cell::Cell,
    env,
    ffi::{CStr, CString},
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    mem::MaybeUninit,
    os::{
        raw::c_char,
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        },
    },
    path::{Path, PathBuf},
    sync::{mpsc, Arc, Mutex, OnceLock},
    thread,
    time::{Duration, Instant, SystemTime},
};

const CAPTURE_DURATION: Duration = Duration::from_secs(5 * 60);
const TRIAL_DURATION: Duration = Duration::from_secs(8);
const ARM_POLL: Duration = Duration::from_millis(50);
const MAX_EDGES: u8 = 16;

// CC MouseEvent mask: left button (1 << 3) plus down (1) or up (2).
const LEFT_DOWN: i32 = 9;
const LEFT_UP: i32 = 10;

static CAPTURE: OnceLock<Option<Capture>> = OnceLock::new();

thread_local! {
    static INJECTION: Cell<Option<Injection>> = const { Cell::new(None) };
}

struct Capture {
    started: Instant,
    trial: Arc<Mutex<Option<Trial>>>,
    output: mpsc::SyncSender<Value>,
    focus_bundle: Option<String>,
}

struct Trial {
    number: u8,
    connection: i32,
    started: Instant,
    expires: Instant,
    edges: u8,
    down_event_number: Option<i64>,
}

/// Local correlation for one decoded left-button packet in an armed trial.
#[derive(Clone, Copy)]
pub struct Packet {
    trial: u8,
    seq: u8,
    mask: i32,
}

#[derive(Clone, Copy)]
struct Injection {
    mask: i32,
    expires: Instant,
    post: Option<(Instant, MouseSample)>,
}

#[derive(Clone, Copy)]
pub(super) struct MouseSample {
    click_count: i64,
    source_state: i64,
    event_number: i64,
}

impl Capture {
    fn open(dir: PathBuf, select_connection: fn() -> Option<i32>) -> io::Result<Self> {
        if !dir.is_absolute() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let metadata = fs::symlink_metadata(&dir)?;
        if !metadata.is_dir()
            || metadata.uid() != unsafe { libc::geteuid() }
            || metadata.permissions().mode() & 0o077 != 0
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let c_path = CString::new(dir.as_os_str().as_bytes())?;
        let mut stats = MaybeUninit::<libc::statfs>::uninit();
        if unsafe { libc::statfs(c_path.as_ptr(), stats.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        if unsafe { stats.assume_init() }.f_flags & libc::MNT_LOCAL as u32 == 0 {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(dir.join("mouse.jsonl"))?;
        let started = Instant::now();
        let trial = Arc::new(Mutex::new(None));
        // Each of the five trial labels can emit at most 16 * 3 rows and one limit.
        let (output, rows) = mpsc::sync_channel(256);
        let writer_trial = Arc::clone(&trial);
        thread::Builder::new()
            .name("duet-mac-capture".to_owned())
            .spawn(move || {
                let result =
                    write_capture(&dir, file, started, &writer_trial, rows, select_connection);
                *writer_trial.lock().unwrap() = None;
                if result.is_err() {
                    log::warn!("Duet mouse capture stopped after a write error");
                }
            })?;
        Ok(Self {
            started,
            trial,
            output,
            focus_bundle: env::var("CC_DUET_MAC_FOCUS_BUNDLE")
                .ok()
                .filter(|bundle| !bundle.is_empty()),
        })
    }

    fn emit(&self, row: Value) {
        if self.output.try_send(row).is_err() {
            hbb_common::throttled_log!(
                Duration::from_secs(5),
                warn,
                "Duet mouse capture could not queue a row"
            );
        }
    }

    fn edge(&self, trial: &Trial, packet: Packet, at: Instant, phase: &str) -> Value {
        let mut row = row(self.started, trial, at, phase);
        row["seq"] = json!(packet.seq);
        row["mask"] = json!(packet.mask);
        let kind = if packet.mask == LEFT_DOWN {
            "down"
        } else {
            "up"
        };
        row["kind"] = json!(kind);
        row
    }
}

impl Trial {
    fn includes(&self, packet: Packet, at: Instant) -> bool {
        self.number == packet.trial && at < self.expires
    }

    fn record_cg(&mut self, mask: i32, sample: MouseSample) -> Value {
        let matches_down = if mask == LEFT_DOWN {
            self.down_event_number = Some(sample.event_number);
            None
        } else {
            self.down_event_number
                .take()
                .map(|number| number == sample.event_number)
        };
        json!({
            "clickCount": sample.click_count,
            "sourceState": sample.source_state,
            "event_number_zero": sample.event_number == 0,
            "matches_down": matches_down,
        })
    }
}

fn row(started: Instant, trial: &Trial, at: Instant, phase: &str) -> Value {
    json!({
        "trial": format!("A{}", trial.number),
        "phase": phase,
        "t_us": at.saturating_duration_since(started).as_micros() as u64,
        "trial_us": at.saturating_duration_since(trial.started).as_micros() as u64,
    })
}

fn read_arm(path: &Path) -> Option<(u8, Instant)> {
    let arm = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let metadata = arm.metadata().ok()?;
    if !metadata.is_file() || metadata.len() != 3 {
        return None;
    }
    let mut bytes = Vec::with_capacity(4);
    arm.take(4).read_to_end(&mut bytes).ok()?;
    let [b'A', number @ b'1'..=b'5', b'\n'] = bytes.as_slice() else {
        return None;
    };
    let at = Instant::now();
    let age = SystemTime::now()
        .duration_since(metadata.modified().ok()?)
        .ok()?;
    let expires = at.checked_add(TRIAL_DURATION.checked_sub(age)?)?;
    Some((*number - b'0', expires))
}

fn write_capture(
    dir: &Path,
    mut file: File,
    started: Instant,
    trial: &Mutex<Option<Trial>>,
    rows: mpsc::Receiver<Value>,
    select_connection: fn() -> Option<i32>,
) -> io::Result<()> {
    let arm_path = dir.join("arm");
    let mut used_trials = 0u8;
    let capture_expires = started + CAPTURE_DURATION;
    while Instant::now() < capture_expires {
        let arm = read_arm(&arm_path);
        let mut arm_row = None;
        {
            let mut active = trial.lock().unwrap();
            let at = Instant::now();
            if !matches!((&*active, arm), (Some(current), Some((number, _)))
                if current.number == number && at < current.expires)
            {
                *active = None;
                if let Some((number, expires)) = arm {
                    let trial_bit = 1 << (number - 1);
                    if at < expires && used_trials & trial_bit == 0 {
                        used_trials |= trial_bit;
                        if let Some(connection) = select_connection() {
                            let expires = expires.min(capture_expires);
                            let next = Trial {
                                number,
                                connection,
                                started: at,
                                expires,
                                edges: 0,
                                down_event_number: None,
                            };
                            let mut opened = row(started, &next, at, "arm");
                            opened["ttl_us"] = json!(expires.duration_since(at).as_micros() as u64);
                            arm_row = Some(opened);
                            *active = Some(next);
                        }
                    }
                }
            }
        }
        if let Some(opened) = arm_row {
            writeln!(file, "{}", opened)?;
        }
        match rows.recv_timeout(ARM_POLL) {
            Ok(edge) => writeln!(file, "{}", edge)?,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
    Ok(())
}

/// Starts the opt-in writer when a permitted desktop session authorizes.
pub fn start(select_connection: fn() -> Option<i32>) {
    CAPTURE.get_or_init(|| {
        let dir = env::var_os("CC_DUET_MAC_CAPTURE_DIR")?;
        match Capture::open(dir.into(), select_connection) {
            Ok(capture) => Some(capture),
            Err(_) => {
                log::warn!("Duet mouse capture could not open a new log in its private directory");
                None
            }
        }
    });
}

/// Observes an authorized mouse packet entering the input queue.
pub fn recv(connection: i32, mask: i32) -> Option<Packet> {
    CAPTURE.get()?.as_ref()?.recv(connection, mask)
}

impl Capture {
    fn recv(&self, connection: i32, mask: i32) -> Option<Packet> {
        if !matches!(mask, LEFT_DOWN | LEFT_UP) {
            return None;
        }
        let mut active = self.trial.lock().unwrap();
        let trial = active
            .as_mut()
            .filter(|trial| trial.connection == connection)?;
        let at = Instant::now();
        if at >= trial.expires || trial.edges > MAX_EDGES {
            return None;
        }
        trial.edges += 1;
        if trial.edges > MAX_EDGES {
            let mut limit = row(self.started, trial, at, "limit");
            limit["max_edges"] = json!(MAX_EDGES);
            self.emit(limit);
            return None;
        }
        let packet = Packet {
            trial: trial.number,
            seq: trial.edges,
            mask,
        };
        self.emit(self.edge(trial, packet, at, "recv"));
        Some(packet)
    }
}

/// Observes execution on the macOS main queue and runs the original handler once.
pub fn exec(packet: Packet, run: impl FnOnce()) {
    let Some(capture) = CAPTURE.get().and_then(Option::as_ref) else {
        return run();
    };
    let at = Instant::now();
    let execution = {
        let active = capture.trial.lock().unwrap();
        active
            .as_ref()
            .filter(|trial| trial.includes(packet, at))
            .map(|trial| (capture.edge(trial, packet, at, "exec"), trial.expires))
    };
    let Some((execution, expires)) = execution else {
        return run();
    };
    capture.emit(execution);

    let posted = INJECTION.with(|slot| {
        let previous = slot.replace(Some(Injection {
            mask: packet.mask,
            expires,
            post: None,
        }));
        run();
        slot.replace(previous).and_then(|observed| observed.post)
    });
    let at = posted.map_or_else(Instant::now, |(at, _)| at);
    let frontmost = (Instant::now() < expires)
        .then(|| capture.focus_bundle.as_deref().and_then(duet_frontmost))
        .flatten();
    let mut active = capture.trial.lock().unwrap();
    if let Some(trial) = active.as_mut().filter(|trial| trial.includes(packet, at)) {
        let mut injection = capture.edge(trial, packet, at, "injection");
        injection["duet_frontmost"] = json!(frontmost);
        injection["post_called"] = json!(posted.is_some());
        injection["cg"] = posted.map_or(Value::Null, |(_, sample)| {
            trial.record_cg(packet.mask, sample)
        });
        capture.emit(injection);
    }
}

fn duet_frontmost(target: &str) -> Option<bool> {
    let class = Class::get("NSWorkspace")?;
    objc::rc::autoreleasepool(|| unsafe {
        let workspace: *mut Object = msg_send![class, sharedWorkspace];
        let frontmost: *mut Object = msg_send![workspace.as_ref()?, frontmostApplication];
        let bundle: *mut Object = msg_send![frontmost.as_ref()?, bundleIdentifier];
        let text: *const c_char = msg_send![bundle.as_ref()?, UTF8String];
        (!text.is_null()).then(|| CStr::from_ptr(text).to_bytes() == target.as_bytes())
    })
}

pub(super) fn sample(event: &CGEvent, event_type: CGEventType) -> Option<MouseSample> {
    let mask = match event_type {
        CGEventType::LeftMouseDown => LEFT_DOWN,
        CGEventType::LeftMouseUp => LEFT_UP,
        _ => return None,
    };
    let injection = INJECTION.with(Cell::get)?;
    if injection.mask != mask || Instant::now() >= injection.expires {
        return None;
    }
    Some(MouseSample {
        click_count: event.get_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE),
        source_state: event.get_integer_value_field(EventField::EVENT_SOURCE_STATE_ID),
        event_number: event.get_integer_value_field(EventField::MOUSE_EVENT_NUMBER),
    })
}

pub(super) fn post_called(sample: Option<MouseSample>) {
    if let Some(sample) = sample {
        let at = Instant::now();
        INJECTION.with(|slot| {
            if let Some(mut injection) = slot.get() {
                injection.post = Some((at, sample));
                slot.set(Some(injection));
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::DirBuilderExt;

    #[test]
    fn gates_mouse_capture_to_an_explicit_trial_and_connection() {
        if env::var_os("CC_DUET_MAC_CAPTURE_DIR").is_none() {
            start(|| Some(42));
        }
        assert!(recv(42, LEFT_DOWN).is_none());

        let unique = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = env::temp_dir().join(format!("cc-duet-gate-{}-{unique}", std::process::id()));
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let logfile = dir.join("mouse.jsonl");
        let arm = dir.join("arm");
        let capture = Capture::open(dir.clone(), || Some(42)).unwrap();
        assert!(capture.recv(42, LEFT_DOWN).is_none());
        assert_eq!(fs::metadata(&logfile).unwrap().len(), 0);

        fs::write(&arm, b"A1\n").unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        while !fs::read_to_string(&logfile)
            .unwrap()
            .contains("\"phase\":\"arm\"")
        {
            assert!(Instant::now() < deadline);
            thread::sleep(ARM_POLL);
        }

        assert!(capture.recv(11, LEFT_DOWN).is_none());
        assert!(capture.recv(42, 0).is_none());
        for _ in 0..MAX_EDGES {
            assert!(capture.recv(42, LEFT_DOWN).is_some());
        }
        assert!(capture.recv(42, LEFT_UP).is_none());

        let deadline = Instant::now() + Duration::from_secs(3);
        let contents = loop {
            let contents = fs::read_to_string(&logfile).unwrap();
            if contents.contains("\"phase\":\"limit\"") && contents.ends_with('\n') {
                break contents;
            }
            assert!(Instant::now() < deadline);
            thread::sleep(ARM_POLL);
        };
        let events: Vec<Value> = contents
            .lines()
            .map(|line| hbb_common::serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(events.len(), usize::from(MAX_EDGES) + 2);
        let allowed = [
            "trial",
            "phase",
            "t_us",
            "trial_us",
            "ttl_us",
            "max_edges",
            "seq",
            "mask",
            "kind",
        ];
        assert!(events.iter().all(|event| event["trial"] == "A1"
            && event
                .as_object()
                .unwrap()
                .keys()
                .all(|field| allowed.contains(&field.as_str()))));
        assert_eq!(events[1]["phase"], "recv");
        assert_eq!(events[1]["mask"], LEFT_DOWN);
        drop(capture);
        fs::remove_dir_all(dir).unwrap();
    }
}
