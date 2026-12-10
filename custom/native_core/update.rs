use crate::updater::cc;
use base::config::keys::OPTION_MD_NATIVE_CORE;
use hbb_common::{
    config::LocalConfig,
    log,
    tokio::{self, sync::Notify, time},
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{sync::Mutex, time::Duration};

const CHECK_INTERVAL: Duration = Duration::from_secs(6 * 60 * 60);
const SESSION_INTERVAL: Duration = Duration::from_secs(3);
const CHECK_ERROR: &str = "无法检查更新，请稍后重试。";
const DOWNLOAD_ERROR: &str = "下载失败或安装包校验未通过，请重试。";
const INSTALL_ERROR: &str = "无法安装更新，请确认会话状态后重试。";
const MISSING_ERROR: &str = "安装包已丢失或校验未通过，请重新下载。";
const ACTIVE_WARNING: &str = "有远程会话正在进行，或无法确认会话状态。";

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Phase {
    #[default]
    Idle,
    Checking,
    UpToDate,
    Available,
    Downloading,
    Ready,
    Installing,
    Failed,
}

impl Phase {
    fn busy(self) -> bool {
        matches!(self, Self::Checking | Self::Downloading | Self::Installing)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Retry {
    Check,
    Download,
    Install,
}

#[derive(Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Release {
    #[serde(skip_serializing)]
    newer: bool,
    version: Option<String>,
    notes: Option<String>,
    published_at: Option<String>,
    release_page_url: Option<String>,
    total: Option<u64>,
    can_install: bool,
    silent: bool,
    #[serde(skip_serializing)]
    path: Option<String>,
}

#[derive(Default)]
struct State {
    phase: Phase,
    release: Release,
    error: Option<&'static str>,
    retry: Option<Retry>,
    silent_check: bool,
    has_package: bool,
    active_sessions: bool,
    prompted_version: Option<String>,
    ready_revision: u32,
    revision: u32,
    request: u64,
    cancel_requested: bool,
    downloaded: Option<u64>,
}

impl State {
    fn changed(&mut self) {
        self.revision += 1;
    }

    fn show(&mut self, phase: Phase, error: Option<&'static str>) {
        self.phase = phase;
        self.error = error;
        self.changed();
    }

    fn ready(&mut self, active: bool, error: Option<&'static str>) {
        self.ready_revision += 1;
        self.active_sessions = active;
        self.show(Phase::Ready, error);
    }

    fn fail(&mut self, retry: Retry, error: &'static str) {
        self.retry = Some(retry);
        self.show(Phase::Failed, Some(error));
    }

    fn claim_prompt(&mut self) -> bool {
        if self.phase != Phase::Ready || self.prompted_version == self.release.version {
            return false;
        }
        self.prompted_version.clone_from(&self.release.version);
        true
    }

    fn cancel(&mut self, signal: impl FnOnce(u64)) {
        if self.phase == Phase::Downloading && !self.cancel_requested {
            self.cancel_requested = true;
            signal(self.request);
        }
    }

    fn snapshot(&self, current_version: &str) -> Value {
        json!({
            "revision": self.revision,
            "phase": self.phase,
            "currentVersion": current_version,
            "release": self.release,
            "error": self.error,
            "manualDownload": self.phase == Phase::Failed && self.retry == Some(Retry::Install),
            "activeSessions": self.active_sessions,
            "readyRevision": self.ready_revision,
            "downloaded": self.downloaded,
        })
    }
}

struct Update(Mutex<State>);

static ACTIVATE: Notify = Notify::const_new();

hbb_common::lazy_static::lazy_static! {
    static ref UPDATE: Update = Update(Mutex::new(State::default()));
}

impl Update {
    fn check(&self, silent: bool, run: impl Fn(&str) -> Value) -> bool {
        let (previous, error) = {
            let mut state = self.0.lock().unwrap();
            if state.phase.busy() {
                if state.phase == Phase::Checking && !silent {
                    state.silent_check = false;
                }
                return false;
            }
            let previous = (state.phase, state.error);
            state.silent_check = silent;
            state.show(Phase::Checking, None);
            previous
        };
        let release = serde_json::from_value::<Release>(run("check"));
        let active = release
            .as_ref()
            .is_ok_and(|release| release.can_install && release.path.is_some() && sessions(&run));
        let mut state = self.0.lock().unwrap();
        let Ok(mut release) = release else {
            if state.silent_check {
                state.show(previous, error);
            } else {
                state.fail(Retry::Check, CHECK_ERROR);
            }
            return false;
        };
        if !release.newer {
            release.version = None;
            release.release_page_url = None;
        }
        state.has_package = release.can_install && release.path.take().is_some();
        state.downloaded = if state.has_package {
            release.total
        } else {
            None
        };
        state.release = release;
        state.retry = None;
        if state.has_package {
            state.ready(active, None);
        } else {
            state.active_sessions = false;
            let phase = if state.release.newer {
                Phase::Available
            } else {
                Phase::UpToDate
            };
            state.show(phase, None);
        }
        state.phase == Phase::Available
            && state.release.can_install
            && state.release.total.is_some()
    }

    fn download(
        &self,
        install_after: bool,
        reset_progress: impl FnOnce(),
        run: impl Fn(&str) -> Value,
    ) {
        let request = {
            let mut state = self.0.lock().unwrap();
            let eligible = state.phase == Phase::Available
                || (state.phase == Phase::Failed && state.retry == Some(Retry::Download));
            if !eligible || state.release.version.is_none() || !state.release.can_install {
                return;
            }
            state.request += 1;
            state.cancel_requested = false;
            state.downloaded = Some(0);
            reset_progress();
            state.show(Phase::Downloading, None);
            state.request
        };
        let reply = run(&format!("download:{request}"));
        let downloaded = reply["path"].is_string();
        let active = downloaded && sessions(&run);
        let mut state = self.0.lock().unwrap();
        if state.cancel_requested || reply["cancelled"] == true {
            // The verifier may have finished just before the cancellation signal.
            // Clean up its result while the operation still owns the busy state.
            drop(state);
            run(&format!("cancel:{request}"));
            let mut state = self.0.lock().unwrap();
            state.downloaded = None;
            state.retry = None;
            state.show(Phase::Available, None);
        } else if downloaded {
            state.has_package = true;
            state.downloaded = state.release.total;
            state.retry = None;
            if install_after && !active {
                state.show(Phase::Installing, None);
                drop(state);
                self.apply_install(false, run);
            } else {
                state.ready(active, None);
            }
        } else {
            state.fail(Retry::Download, DOWNLOAD_ERROR);
        }
    }

    fn install(&self, warned_revision: Option<u32>, run: impl Fn(&str) -> Value) {
        let confirmed = warned_revision.is_some();
        {
            let mut state = self.0.lock().unwrap();
            let eligible = state.phase == Phase::Ready
                || (state.phase == Phase::Failed && state.retry == Some(Retry::Install));
            if !eligible
                || !state.has_package
                || !state.release.can_install
                || confirmed
                    && (state.phase != Phase::Ready
                        || !state.active_sessions
                        || warned_revision != Some(state.ready_revision))
            {
                return;
            }
            state.show(Phase::Installing, None);
        }
        self.apply_install(confirmed, run);
    }

    fn apply_install(&self, confirmed: bool, run: impl Fn(&str) -> Value) {
        if sessions(&run) && !confirmed {
            self.0.lock().unwrap().ready(true, Some(ACTIVE_WARNING));
            return;
        }
        let reply = run(if confirmed {
            "install-confirmed"
        } else {
            "install"
        });
        let became_active = !confirmed && !reply.is_object() && sessions(&run);
        let mut state = self.0.lock().unwrap();
        if reply["missing"] == true {
            state.has_package = false;
            state.downloaded = None;
            state.fail(Retry::Download, MISSING_ERROR);
        } else if became_active {
            state.ready(true, Some(ACTIVE_WARNING));
        } else if !reply.is_object() {
            state.fail(Retry::Install, INSTALL_ERROR);
        } else {
            state.retry = None;
        }
    }

    fn poll_sessions(&self, run: impl Fn(&str) -> Value) {
        let revision = {
            let state = self.0.lock().unwrap();
            if state.phase != Phase::Ready {
                return;
            }
            state.ready_revision
        };
        let active = sessions(&run);
        let mut state = self.0.lock().unwrap();
        if state.phase == Phase::Ready
            && revision == state.ready_revision
            && state.active_sessions != active
        {
            state.active_sessions = active;
            state.ready_revision += 1;
            state.changed();
        }
    }
}

fn sessions(run: impl FnOnce(&str) -> Value) -> bool {
    run("sessions")["active"] != false
}

fn run(command: &str) -> Value {
    serde_json::from_str::<Value>(&cc::native_command(command))
        .ok()
        .filter(|reply| reply["failed"] != true)
        .unwrap_or_default()
}

pub(crate) fn start() {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        return;
    }
    tokio::spawn(async {
        ACTIVATE.notified().await;
        tokio::join!(auto_check(), watch_sessions());
    });
}

async fn auto_check() {
    let mut timer = time::interval(CHECK_INTERVAL);
    timer.set_missed_tick_behavior(time::MissedTickBehavior::Skip);
    loop {
        timer.tick().await;
        if tokio::task::spawn_blocking(|| {
            if UPDATE.check(true, run) {
                UPDATE.download(false, cc::reset_download_status, run);
            }
        })
        .await
        .is_err()
        {
            log::trace!("Native update check worker stopped");
        }
    }
}

async fn watch_sessions() {
    loop {
        time::sleep(SESSION_INTERVAL).await;
        if tokio::task::spawn_blocking(|| UPDATE.poll_sessions(run))
            .await
            .is_err()
        {
            log::trace!("Native update session worker stopped");
        }
    }
}

pub(crate) fn read(input: &str) -> String {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        return String::new();
    }
    match input {
        "activateV1" => {
            ACTIVATE.notify_one();
            "Y".to_owned()
        }
        "about" => json!({"version": cc::current_version()}).to_string(),
        "claimPrompt" => UPDATE.0.lock().unwrap().claim_prompt().to_string(),
        "cancel" => {
            UPDATE.0.lock().unwrap().cancel(cc::signal_cancel);
            String::new()
        }
        after => {
            let Ok(after) = after.parse::<u32>() else {
                return String::new();
            };
            let mut state = UPDATE.0.lock().unwrap();
            if state.phase == Phase::Downloading {
                let bytes = cc::download_status();
                if state.downloaded != Some(bytes) {
                    state.downloaded = Some(bytes);
                    state.changed();
                }
            }
            if state.revision == after {
                String::new()
            } else {
                state.snapshot(cc::current_version()).to_string()
            }
        }
    }
}

pub(crate) fn request(action: &str) {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        return;
    }
    match action {
        "check" | "checkSilent" => {
            UPDATE.check(action == "checkSilent", run);
        }
        "download" | "downloadAndInstall" => UPDATE.download(
            action == "downloadAndInstall",
            cc::reset_download_status,
            run,
        ),
        "retry" => {
            let retry = {
                let state = UPDATE.0.lock().unwrap();
                if state.phase != Phase::Failed {
                    return;
                }
                state.retry
            };
            match retry {
                Some(Retry::Check) => {
                    UPDATE.check(false, run);
                }
                Some(Retry::Download) => UPDATE.download(false, cc::reset_download_status, run),
                Some(Retry::Install) => UPDATE.install(None, run),
                None => {}
            }
        }
        "install" => UPDATE.install(None, run),
        _ => {
            if let Some(revision) = action
                .strip_prefix("installWarned:")
                .and_then(|r| r.parse().ok())
            {
                UPDATE.install(Some(revision), run);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn fixtures() -> Value {
        serde_json::from_str(include_str!("update_fixtures.json")).unwrap()
    }

    #[test]
    fn checks_match_dart_and_cached_ready_warns_before_install() {
        let cases = fixtures();
        for case in cases["checks"].as_array().unwrap() {
            let worker = Update(Mutex::new(State::default()));
            let confirmed = Cell::new(false);
            let backend = |command: &str| match command {
                "check" => case["reply"].clone(),
                "sessions" => cases["activeSessions"].clone(),
                "install-confirmed" => {
                    confirmed.set(true);
                    cases["missing"].clone()
                }
                _ => panic!("Unexpected update operation"),
            };
            worker.check(false, backend);
            let current = cases["currentVersion"].as_str().unwrap();
            let snapshot = worker.0.lock().unwrap().snapshot(current);
            assert_eq!(snapshot["phase"], case["phase"]);
            assert_eq!(snapshot["release"]["version"], case["latestVersion"]);
            assert_eq!(snapshot["currentVersion"], current);
            if case["phase"] == "ready" {
                let mut state = worker.0.lock().unwrap();
                assert!(state.active_sessions);
                assert!(state.claim_prompt());
                assert!(!state.claim_prompt());
                let old_revision = state.ready_revision;
                drop(state);
                worker.install(None, backend);
                let state = worker.0.lock().unwrap();
                assert_eq!(state.phase, Phase::Ready);
                assert_eq!(state.error, Some(ACTIVE_WARNING));
                let warned_revision = state.ready_revision;
                drop(state);
                worker.install(Some(old_revision), backend);
                assert!(!confirmed.get());
                worker.install(Some(warned_revision), backend);
                assert!(confirmed.get());
                let state = worker.0.lock().unwrap();
                assert_eq!(state.phase, Phase::Failed);
                assert_eq!(state.error, Some(MISSING_ERROR));
            }
        }
    }

    #[test]
    fn a_session_starting_during_install_requires_a_new_warning() {
        let cases = fixtures();
        let worker = Update(Mutex::new(State::default()));
        let active = Cell::new(false);
        let backend = |command: &str| match command {
            "check" => cases["checks"][3]["reply"].clone(),
            "sessions" => json!({"active": active.get()}),
            "install" => {
                active.set(true);
                Value::Null
            }
            _ => panic!("Unexpected update operation"),
        };
        worker.check(false, backend);
        worker.install(None, backend);
        let snapshot = worker.0.lock().unwrap().snapshot("current");
        assert_eq!(snapshot["phase"], "ready");
        assert_eq!(snapshot["activeSessions"], true);
        assert_eq!(snapshot["error"], ACTIVE_WARNING);
    }

    #[test]
    fn cancellation_prevents_install_even_if_the_download_just_verified() {
        let cases = fixtures();
        let worker = Update(Mutex::new(State::default()));
        worker.check(false, |_| cases["checks"][2]["reply"].clone());
        let signalled = Cell::new(0);
        let removed = Cell::new(false);
        worker.download(
            true,
            || {},
            |command| match command {
                "download:1" => {
                    worker.0.lock().unwrap().cancel(|id| signalled.set(id));
                    json!({"path": "/verified"})
                }
                "sessions" => json!({"active": false}),
                "cancel:1" => {
                    removed.set(true);
                    json!({})
                }
                _ => panic!("Unexpected update operation"),
            },
        );
        assert_eq!(signalled.get(), 1);
        assert!(removed.get());
        assert_eq!(worker.0.lock().unwrap().phase, Phase::Available);
    }
}
