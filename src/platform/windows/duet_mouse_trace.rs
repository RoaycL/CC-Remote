use crate::{
    client::Data,
    common::input::{MOUSE_BUTTON_LEFT, MOUSE_TYPE_DOWN, MOUSE_TYPE_MOVE, MOUSE_TYPE_UP},
    flutter::{get_cur_session_id, sessions, FlutterSession},
    flutter_ffi::SessionID,
};
use base::message_proto::message;
use hbb_common::{log, rendezvous_proto::ConnType, tokio::sync::mpsc::UnboundedSender};
use serde::Serialize;
use std::{
    cell::Cell,
    fs::{self, File, OpenOptions},
    io::{self, BufWriter, Read, Seek, Write},
    os::windows::ffi::OsStrExt,
    path::{Component, Path, PathBuf, Prefix},
    sync::{Arc, Mutex, OnceLock, RwLock},
    thread,
    time::{Duration, Instant},
};

const CAPTURE_DIR: &str = "CC_DUET_WIN_CAPTURE_DIR";
const TRIALS: [&str; 5] = ["A1", "A2", "A3", "A4", "A5"];
const CAPTURE_LIFETIME: Duration = Duration::from_secs(5 * 60);
const WINDOW: Duration = Duration::from_secs(8);
const SAMPLE_LIMIT: usize = 4096;
const LEFT: i32 = MOUSE_BUTTON_LEFT << 3;
const LEFT_DOWN: i32 = LEFT | MOUSE_TYPE_DOWN;
const LEFT_UP: i32 = LEFT | MOUSE_TYPE_UP;

static CAPTURE: OnceLock<Option<Arc<Mutex<Capture>>>> = OnceLock::new();
thread_local! { static INPUT: Cell<Option<Ticket>> = const { Cell::new(None) }; }

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "snake_case")]
enum Stage {
    Arm,
    Disarm,
    Expired,
    Overflow,
    RustInput,
    RustNotQueued,
    RustNoSender,
    RustEnqueueBegin,
    RustEnqueued,
    RustQueueClosed,
    RustDequeued,
    NetSendBegin,
    NetSent,
    NetSendFailed,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Move,
    Down,
    Up,
}

#[derive(Clone, Copy, Serialize)]
pub(crate) struct Ticket {
    #[serde(skip)]
    trial: &'static str,
    seq: u64,
    kind: Kind,
    mask: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    send_seq: Option<u64>,
}

#[derive(Serialize)]
struct Row {
    trial: &'static str,
    stage: Stage,
    t_us: u64,
    trial_us: u64,
    #[serde(flatten)]
    sample: Option<Ticket>,
}

#[derive(Clone, Copy)]
struct Trial {
    label: &'static str,
    session: SessionID,
    started: Instant,
    samples: usize,
}

impl Trial {
    fn active(&self, now: Instant) -> bool {
        now.duration_since(self.started) < WINDOW && self.samples < SAMPLE_LIMIT
    }
}

struct Capture {
    origin: Instant,
    trial: Option<Trial>,
    used: Vec<&'static str>,
    rows: Vec<Row>,
    seq: u64,
    send_seq: u64,
}

impl Capture {
    fn new() -> Self {
        Self {
            origin: Instant::now(),
            trial: None,
            used: Vec::new(),
            rows: Vec::new(),
            seq: 0,
            send_seq: 0,
        }
    }

    fn row(&mut self, trial: Trial, now: Instant, stage: Stage, sample: Option<Ticket>) {
        self.rows.push(Row {
            trial: trial.label,
            stage,
            t_us: now.duration_since(self.origin).as_micros() as u64,
            trial_us: now.duration_since(trial.started).as_micros() as u64,
            sample,
        });
    }

    fn end(&mut self, now: Instant, stage: Stage) {
        if let Some(trial) = self.trial.take() {
            self.row(trial, now, stage, None);
        }
    }

    fn poll(
        &mut self,
        now: Instant,
        command: Option<&str>,
        select_session: impl FnOnce() -> Option<SessionID>,
    ) -> Option<String> {
        let mut status = None;
        if let Some(trial) = self.trial.filter(|trial| !trial.active(now)) {
            let (stage, text) = if trial.samples == SAMPLE_LIMIT {
                (Stage::Overflow, "overflow")
            } else {
                (Stage::Expired, "expired")
            };
            self.end(now, stage);
            status = Some(format!("{text} {}", trial.label));
        }

        let Some(command) = command else {
            return status;
        };
        if command == "off" {
            self.end(now, Stage::Disarm);
            return Some("off".into());
        }
        let Some(label) = TRIALS.into_iter().find(|label| *label == command) else {
            return Some("invalid label".into());
        };
        if self.used.contains(&label) {
            return Some("label already used".into());
        }
        if self.trial.is_some() {
            return Some("another trial is armed".into());
        }
        let Some(session) = select_session() else {
            return Some("focus an authorized remote desktop session".into());
        };
        let trial = Trial {
            label,
            session,
            started: now,
            samples: 0,
        };
        self.used.push(label);
        self.trial = Some(trial);
        self.row(trial, now, Stage::Arm, None);
        Some(format!("armed {label}"))
    }

    fn input(&mut self, now: Instant, session: SessionID, kind: Kind, mask: i32) -> Option<Ticket> {
        let trial = self
            .trial
            .filter(|trial| trial.session == session && trial.active(now))?;
        self.seq += 1;
        let ticket = Ticket {
            trial: trial.label,
            seq: self.seq,
            kind,
            mask,
            send_seq: None,
        };
        self.record(now, Stage::RustInput, ticket)
    }

    fn record(&mut self, now: Instant, stage: Stage, mut ticket: Ticket) -> Option<Ticket> {
        if now.duration_since(self.origin) >= CAPTURE_LIFETIME {
            return None;
        }
        let trial = self
            .trial
            .as_mut()
            .filter(|trial| trial.label == ticket.trial && trial.active(now))?;
        if matches!(stage, Stage::RustDequeued) {
            self.send_seq += 1;
            ticket.send_seq = Some(self.send_seq);
        }
        trial.samples += 1;
        let trial = *trial;
        self.row(trial, now, stage, Some(ticket));
        Some(ticket)
    }
}

pub(crate) fn may_control(session: &FlutterSession) -> bool {
    if !session
        .connection_round_state
        .lock()
        .unwrap()
        .is_connected()
        || !*session.server_keyboard_enabled.read().unwrap()
    {
        return false;
    }
    let config = session.lc.read().unwrap();
    config.conn_type == ConnType::DEFAULT_CONN && !config.view_only.v
}

pub(crate) fn selected_session() -> Option<SessionID> {
    let id = get_cur_session_id();
    let session = sessions::get_session_by_session_id(&id)?;
    may_control(&session).then_some(id)
}

pub(crate) fn start(select_session: fn() -> Option<SessionID>) {
    CAPTURE.get_or_init(|| {
        let dir = PathBuf::from(std::env::var_os(CAPTURE_DIR)?);
        match start_writer(dir, select_session) {
            Ok(capture) => Some(capture),
            Err(err) => {
                log::warn!(
                    "Could not start Windows Duet mouse capture ({:?})",
                    err.kind()
                );
                None
            }
        }
    });
}

fn start_writer(
    dir: PathBuf,
    select_session: fn() -> Option<SessionID>,
) -> io::Result<Arc<Mutex<Capture>>> {
    if !dir.is_absolute() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let dir = fs::canonicalize(dir)?;
    let user_data = std::env::var_os("LOCALAPPDATA").ok_or(io::ErrorKind::NotFound)?;
    let user_data = fs::canonicalize(user_data)?;
    if dir == user_data || !dir.starts_with(&user_data) || !is_local_drive(&dir) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dir.join("mouse.jsonl"))?;
    let mut status = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dir.join("capture-status.txt"))?;
    let capture = Arc::new(Mutex::new(Capture::new()));
    let state = Arc::clone(&capture);
    thread::Builder::new()
        .name("duet-mouse-trace".into())
        .spawn(move || {
            if let Err(err) = write_capture(&dir, &mut status, file, &state, select_session) {
                state.lock().unwrap().trial = None;
                if let Err(err) = write_status(&mut status, "write failed") {
                    log::warn!(
                        "Could not update Windows Duet capture status ({:?})",
                        err.kind()
                    );
                }
                log::warn!("Windows Duet mouse capture stopped ({:?})", err.kind());
            }
        })?;
    Ok(capture)
}

fn is_local_drive(dir: &Path) -> bool {
    use winapi::um::{fileapi::GetDriveTypeW, winbase::DRIVE_FIXED};

    let Some(Component::Prefix(prefix)) = dir.components().next() else {
        return false;
    };
    if !matches!(prefix.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_)) {
        return false;
    }
    let mut root = prefix.as_os_str().encode_wide().collect::<Vec<_>>();
    root.extend([b'\\' as u16, 0]);
    unsafe { GetDriveTypeW(root.as_ptr()) == DRIVE_FIXED }
}

fn write_status(file: &mut File, status: &str) -> io::Result<()> {
    file.rewind()?;
    file.set_len(0)?;
    file.write_all(status.as_bytes())
}

fn read_command(path: &Path) -> io::Result<Option<Vec<u8>>> {
    let file = match File::open(path) {
        Ok(file) => file,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err),
    };
    let mut command = Vec::new();
    file.take(17).read_to_end(&mut command)?;
    fs::remove_file(path)?;
    if command.len() > 16 {
        command.clear();
    }
    Ok(Some(command))
}

fn write_capture(
    dir: &Path,
    status: &mut File,
    file: File,
    state: &Mutex<Capture>,
    select_session: fn() -> Option<SessionID>,
) -> io::Result<()> {
    let command_path = dir.join("capture-command.txt");
    let mut writer = BufWriter::new(file);
    let expires = state.lock().unwrap().origin + CAPTURE_LIFETIME;
    write_status(status, "ready")?;
    loop {
        let now = Instant::now();
        let finished = now >= expires;
        let command = if finished {
            None
        } else {
            read_command(&command_path)?
        };
        let selected = command.as_ref().and_then(|_| select_session());
        let (rows, update) = {
            let mut capture = state.lock().unwrap();
            let command = command
                .as_deref()
                .map(|bytes| std::str::from_utf8(bytes).unwrap_or_default().trim());
            let update = if finished {
                capture.end(now, Stage::Expired);
                Some("stopped".into())
            } else {
                capture.poll(now, command, || selected)
            };
            (std::mem::take(&mut capture.rows), update)
        };
        if !rows.is_empty() {
            for row in rows {
                serde_json::to_writer(&mut writer, &row)?;
                writer.write_all(b"\n")?;
            }
            writer.flush()?;
        }
        if let Some(update) = update {
            write_status(status, &update)?;
        }
        if finished {
            return Ok(());
        }
        thread::sleep(Duration::from_millis(20));
    }
}

fn capture() -> Option<&'static Mutex<Capture>> {
    CAPTURE.get()?.as_deref()
}

pub(crate) struct Input(Option<Ticket>);

impl Drop for Input {
    fn drop(&mut self) {
        if let Some(ticket) = INPUT.replace(self.0) {
            ticket.record(Stage::RustNotQueued);
        }
    }
}

fn mouse_kind(mask: i32) -> Option<Kind> {
    match mask {
        MOUSE_TYPE_MOVE | LEFT => Some(Kind::Move),
        LEFT_DOWN => Some(Kind::Down),
        LEFT_UP => Some(Kind::Up),
        _ => None,
    }
}

pub(crate) fn input(
    session: SessionID,
    mask: i32,
    allowed: impl FnOnce() -> bool,
) -> Option<Input> {
    let capture = capture()?;
    let kind = mouse_kind(mask)?;
    if !allowed() {
        return None;
    }
    let mut capture = capture.lock().unwrap();
    let ticket = capture.input(Instant::now(), session, kind, mask)?;
    // The FFI call forwards to Session::send synchronously before the ticket crosses the queue.
    Some(Input(INPUT.replace(Some(ticket))))
}

pub(crate) fn enqueue(sender: &RwLock<Option<UnboundedSender<Data>>>, data: Data) -> Option<Data> {
    if capture().is_none() {
        return Some(data);
    }
    let Data::Message(msg) = data else {
        return Some(data);
    };
    let Some(message::Union::MouseEvent(event)) = msg.union.as_ref() else {
        return Some(Data::Message(msg));
    };
    let Some(mut ticket) = INPUT.take() else {
        return Some(Data::Message(msg));
    };
    let Some(kind) = mouse_kind(event.mask) else {
        return Some(Data::Message(msg));
    };
    ticket.kind = kind;
    ticket.mask = event.mask;
    let queued = {
        let sender = sender.read().unwrap();
        let Some(sender) = sender.as_ref() else {
            ticket.record(Stage::RustNoSender);
            return None;
        };
        ticket.record(Stage::RustEnqueueBegin);
        sender
            .send(Data::DuetMouse(Box::new((msg, ticket))))
            .is_ok()
    };
    ticket.record(if queued {
        Stage::RustEnqueued
    } else {
        Stage::RustQueueClosed
    });
    None
}

pub(crate) fn dequeue(data: Data) -> (Data, Option<Ticket>) {
    match data {
        Data::DuetMouse(traced) => {
            let (msg, ticket) = *traced;
            (Data::Message(msg), ticket.record(Stage::RustDequeued))
        }
        data => (data, None),
    }
}

impl Ticket {
    fn record(self, stage: Stage) -> Option<Self> {
        let mut capture = capture()?.lock().unwrap();
        capture.record(Instant::now(), stage, self)
    }

    pub(crate) fn mark_send_begin(self) {
        self.record(Stage::NetSendBegin);
    }

    pub(crate) fn mark_send_result(self, sent: bool) {
        self.record(if sent {
            Stage::NetSent
        } else {
            Stage::NetSendFailed
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mouse_input_is_ignored_without_capture_environment() {
        const CHILD: &str = "CC_DUET_WIN_DEFAULT_OFF_TEST_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let test = concat!(
                "platform::windows::duet_mouse_trace::tests::",
                "mouse_input_is_ignored_without_capture_environment"
            );
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", test])
                .env_remove(CAPTURE_DIR)
                .env(CHILD, "1")
                .output()
                .unwrap();
            let stdout = String::from_utf8_lossy(&output.stdout);
            assert!(
                output.status.success() && stdout.contains("1 passed"),
                "{stdout}"
            );
            return;
        }

        let id = SessionID::from_u128(1);
        start(|| Some(SessionID::from_u128(1)));
        assert!(input(id, LEFT_DOWN, || panic!("capture ran without opt-in")).is_none());
    }

    #[test]
    fn trial_stops_at_its_deadline_or_sample_limit() {
        let mut capture = Capture::new();
        let now = Instant::now();
        let id = SessionID::from_u128(1);
        let select = || Some(id);
        assert_eq!(
            capture.poll(now, Some("A1"), select).as_deref(),
            Some("armed A1")
        );
        let ticket = capture.input(now, id, Kind::Down, LEFT_DOWN).unwrap();
        assert!(capture
            .record(now + WINDOW, Stage::NetSent, ticket)
            .is_none());
        assert_eq!(
            capture.poll(now + WINDOW, None, select).as_deref(),
            Some("expired A1")
        );
        assert_eq!(
            capture.poll(now + WINDOW, Some("A1"), select).as_deref(),
            Some("label already used")
        );

        let now = now + WINDOW;
        assert_eq!(
            capture.poll(now, Some("A2"), select).as_deref(),
            Some("armed A2")
        );
        assert!(capture.record(now, Stage::NetSent, ticket).is_none());
        for _ in 0..SAMPLE_LIMIT {
            assert!(capture
                .input(now, id, Kind::Move, MOUSE_TYPE_MOVE)
                .is_some());
        }
        assert!(capture.input(now, id, Kind::Up, LEFT_UP).is_none());
        assert_eq!(
            capture.poll(now, None, select).as_deref(),
            Some("overflow A2")
        );
        let last = serde_json::to_value(capture.rows.last().unwrap()).unwrap();
        assert_eq!(last["trial"], "A2");
        assert_eq!(last["stage"], "overflow");
        assert_eq!(
            capture
                .rows
                .iter()
                .filter(|row| row.trial == "A2" && row.sample.is_some())
                .count(),
            SAMPLE_LIMIT
        );
    }
}
