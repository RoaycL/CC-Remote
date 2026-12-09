use crate::ipc::{self, Data};
use hbb_common::{
    config::{self, Config},
    libc, log,
    tokio::{
        self,
        sync::{Semaphore, SemaphorePermit},
        time::timeout,
    },
    ResultType,
};
use std::{
    collections::BTreeMap,
    ffi::OsStr,
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex, Once, OnceLock,
    },
    time::{Duration, Instant},
};

const STOP_SERVICE: &str = "stop-service";
pub(crate) const BUILD_QUERY: &str = "mydesk-agent-build";
const CHECK_INTERVAL: Duration = Duration::from_secs(30);
const IPC_TIMEOUT_MS: u64 = 1_000;
const RESTART_LEASE: Duration = Duration::from_secs(8);

static NEEDS_RELOAD: AtomicBool = AtomicBool::new(false);
const INCOMING_PERMITS: u32 = u32::MAX;
static INCOMING: Semaphore = Semaphore::const_new(INCOMING_PERMITS as usize);
static STARTED_BUILD: OnceLock<Option<String>> = OnceLock::new();

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Incident {
    Unreachable,
    DifferentBuild,
}

#[derive(Default)]
struct Recovery {
    incident: Option<Incident>,
    last_attempt: Option<Instant>,
    restarted: bool,
}

impl Recovery {
    fn observe(&mut self, incident: Option<Incident>) -> bool {
        let changed = self.incident != incident;
        self.incident = incident;
        if incident.is_none() {
            self.restarted = false;
        }
        changed && incident.is_some()
    }

    fn action(&self, enabled: bool, idle: bool, now: Instant) -> Option<Incident> {
        if !enabled
            || self
                .last_attempt
                .is_some_and(|last| now.duration_since(last) < CHECK_INTERVAL)
        {
            return None;
        }
        match self.incident? {
            Incident::DifferentBuild if !idle || self.restarted => None,
            incident => Some(incident),
        }
    }
}

fn uid() -> u32 {
    unsafe { libc::geteuid() }
}

fn bundle() -> PathBuf {
    PathBuf::from(format!("/Applications/{}.app", crate::get_app_name()))
}

fn installed_agent() -> PathBuf {
    bundle().join("Contents/MacOS").join(crate::get_app_name())
}

fn core_library(exe: &Path) -> Option<PathBuf> {
    Some(
        exe.parent()?
            .parent()?
            .join("Frameworks/liblibrustdesk.dylib"),
    )
}

fn file_identity(path: &Path) -> Option<String> {
    let file = fs::metadata(path).ok()?;
    Some(format!(
        "{}:{}:{}:{}",
        file.dev(),
        file.ino(),
        file.mtime(),
        file.mtime_nsec()
    ))
}

fn build_identity(exe: &Path) -> Option<String> {
    let executable = file_identity(exe)?;
    let library = core_library(exe)
        .and_then(|path| file_identity(&path))
        .unwrap_or_default();
    Some(format!(
        "{}:{}:{executable}:{library}",
        crate::VERSION,
        crate::BUILD_DATE
    ))
}

pub(crate) fn started_build() -> Option<&'static str> {
    STARTED_BUILD
        .get_or_init(|| build_identity(&std::env::current_exe().ok()?))
        .as_deref()
}

fn parse_cdhash(output: &[u8]) -> Option<&str> {
    std::str::from_utf8(output).ok()?.lines().find_map(|line| {
        let hash = line.strip_prefix("CDHash=")?;
        (matches!(hash.len(), 40 | 64) && hash.bytes().all(|byte| byte.is_ascii_hexdigit()))
            .then_some(hash)
    })
}

async fn read_cdhash(target: &OsStr) -> Option<String> {
    let result = timeout(
        Duration::from_secs(2),
        tokio::process::Command::new("/usr/bin/codesign")
            .arg("-dvvv")
            .arg(target)
            .env_clear()
            .current_dir("/")
            .stdin(Stdio::null())
            .kill_on_drop(true)
            .output(),
    )
    .await;
    match result {
        Ok(Ok(output)) if output.status.success() => {
            parse_cdhash(&output.stderr).map(str::to_ascii_lowercase)
        }
        Ok(Ok(output)) => {
            log::trace!("codesign failed for {target:?}: {}", output.status);
            None
        }
        Ok(Err(err)) => {
            log::trace!("Could not run codesign for {target:?}: {err}");
            None
        }
        Err(_) => {
            log::trace!("codesign timed out for {target:?}");
            None
        }
    }
}

async fn installed_cdhash(exe: &Path) -> Option<String> {
    type CachedCdHash = ((i64, i64), String);
    static CACHE: Mutex<BTreeMap<PathBuf, CachedCdHash>> = Mutex::new(BTreeMap::new());

    let file = fs::metadata(exe).ok()?;
    // Extended attribute changes invalidate the cache but do not change the code identity.
    let ctime = (file.ctime(), file.ctime_nsec());
    if let Some((_, hash)) = CACHE
        .lock()
        .unwrap()
        .get(exe)
        .filter(|(cached_ctime, _)| *cached_ctime == ctime)
    {
        return Some(hash.clone());
    }
    let hash = read_cdhash(exe.as_os_str()).await?;
    CACHE
        .lock()
        .unwrap()
        .insert(exe.to_path_buf(), (ctime, hash.clone()));
    Some(hash)
}

async fn code_is_current(pid: u32, exe: &Path) -> Option<bool> {
    let running = read_cdhash(OsStr::new(&format!("+{pid}"))).await?;
    Some(running == installed_cdhash(exe).await?)
}

pub(crate) fn installed() -> bool {
    uid() != 0 && super::is_installed_daemon(false) && !config::is_outgoing_only()
}

fn stopped() -> bool {
    Config::get_bool_option(STOP_SERVICE)
        || config::option2bool(STOP_SERVICE, &crate::ui_interface::get_option(STOP_SERVICE))
}

pub(crate) fn start() {
    static START: Once = Once::new();
    if uid() == 0 || config::is_outgoing_only() {
        return;
    }
    started_build();
    START.call_once(|| {
        if let Err(err) = std::thread::Builder::new()
            .name("macos-service-recovery".into())
            .spawn(watch)
        {
            log::warn!("Could not start macOS service recovery: {err}");
        }
    });
}

#[tokio::main(flavor = "current_thread")]
async fn watch() {
    let mut recovery = Recovery::default();
    recover_preexisting_quit().await;
    loop {
        if installed() && !stopped() {
            check_agent(&mut recovery).await;
            NEEDS_RELOAD.store(root_needs_reload().await, Ordering::Release);
        } else {
            recovery.observe(None);
            NEEDS_RELOAD.store(false, Ordering::Release);
        }
        tokio::time::sleep(CHECK_INTERVAL).await;
    }
}

async fn check_agent(recovery: &mut Recovery) {
    let (mut peer, pid, build) = match probe_agent().await {
        Ok(probe) => probe,
        Err(err) => {
            log::trace!("macOS LaunchAgent IPC probe failed: {err}");
            observe(recovery, Some(Incident::Unreachable));
            act(recovery, None).await;
            return;
        }
    };
    let exe = installed_agent();
    // A UI still running from an old bundle must not try to switch the agent back.
    let current = build_identity(&exe);
    let mismatch = if current.is_some() && started_build() == current.as_deref() {
        match &build {
            Some(build) => Some(build.as_str()) != current.as_deref(),
            None => code_is_current(pid, &exe).await == Some(false),
        }
    } else {
        false
    };
    observe(recovery, mismatch.then_some(Incident::DifferentBuild));
    if recovery
        .action(installed() && !stopped(), true, Instant::now())
        .is_some()
    {
        let idle = timeout(
            Duration::from_millis(IPC_TIMEOUT_MS),
            agent_idle(&mut peer, build.is_none()),
        )
        .await;
        if matches!(idle, Ok(Ok(true))) {
            // The new agent holds the restart reservation until this IPC connection closes.
            act(recovery, Some(pid)).await;
        }
    }
}

async fn probe_agent() -> ResultType<(ipc::Connection, u32, Option<String>)> {
    let mut peer = ipc::connect(IPC_TIMEOUT_MS, "").await?;
    let (peer_uid, pid) = peer
        .macos_peer_process()
        .ok_or_else(|| hbb_common::anyhow::anyhow!("Missing agent credentials"))?;
    if peer_uid != uid() {
        hbb_common::bail!("Unexpected agent UID");
    }
    let query = Data::Config((BUILD_QUERY.to_owned(), None));
    match timeout(Duration::from_millis(IPC_TIMEOUT_MS), async {
        peer.send(&query).await?;
        peer.next_timeout(IPC_TIMEOUT_MS).await
    })
    .await??
    {
        Some(Data::Config((name, build))) if name == BUILD_QUERY => Ok((peer, pid, build)),
        _ => hbb_common::bail!("No build query response from agent"),
    }
}

async fn agent_idle(peer: &mut ipc::Connection, legacy: bool) -> ResultType<bool> {
    if legacy {
        // The previous updater protocol checks all live incoming connections.
        peer.send(&Data::Options(None)).await?;
        match peer.next_timeout(IPC_TIMEOUT_MS).await? {
            Some(Data::Options(Some(options)))
                if !options
                    .get(STOP_SERVICE)
                    .is_some_and(|value| config::option2bool(STOP_SERVICE, value)) => {}
            _ => return Ok(false),
        }
        peer.send(&Data::HasNoActiveConns(None)).await?;
        return Ok(matches!(
            peer.next_timeout(IPC_TIMEOUT_MS).await?,
            Some(Data::HasNoActiveConns(Some(true)))
        ));
    }
    peer.send(&Data::MyDeskAgentRestart(None)).await?;
    Ok(matches!(
        peer.next_timeout(IPC_TIMEOUT_MS).await?,
        Some(Data::MyDeskAgentRestart(Some(true)))
    ))
}

fn observe(recovery: &mut Recovery, incident: Option<Incident>) {
    if recovery.observe(incident) {
        match incident {
            Some(Incident::Unreachable) => {
                log::warn!("macOS LaunchAgent is not answering IPC; trying launchd recovery")
            }
            Some(Incident::DifferentBuild) => {
                log::info!("macOS LaunchAgent has a different build; restart deferred until idle")
            }
            None => {}
        }
    }
}

async fn act(recovery: &mut Recovery, restart_pid: Option<u32>) {
    if QUITTING.load(Ordering::Acquire) {
        return;
    }
    let Some(action) = recovery.action(
        installed() && !stopped(),
        restart_pid.is_some(),
        Instant::now(),
    ) else {
        return;
    };
    recovery.last_attempt = Some(Instant::now());
    let label = format!("{}_server", crate::get_full_name());
    let uid = uid();
    let command = async {
        for domain in ["gui", "user"] {
            let target = format!("{domain}/{uid}/{label}");
            let mut args = vec!["kickstart"];
            if let Some(pid) = restart_pid {
                let output = launchctl(&["print", &target]).await?;
                if !output.status.success() || launchd_pid(&output.stdout) != Some(pid) {
                    continue;
                }
                args.push("-k");
            }
            args.push(&target);
            let output = launchctl(&args).await?;
            if output.status.success() {
                return Ok(true);
            }
            log::trace!(
                "launchctl {} failed: {}",
                args.join(" "),
                String::from_utf8_lossy(&output.stderr).trim()
            );
        }
        if action == Incident::Unreachable && installed() && !stopped() {
            // A developer install can write the plist before the job is registered.
            let plist = format!("/Library/LaunchAgents/{label}.plist");
            for domain in ["gui", "user"] {
                if launchctl(&["bootstrap", &format!("{domain}/{uid}"), &plist])
                    .await?
                    .status
                    .success()
                {
                    return Ok(true);
                }
            }
        }
        Ok::<_, hbb_common::anyhow::Error>(false)
    };
    // A timed-out -k may already have signalled launchd. Avoid a second forced restart.
    let result = timeout(RESTART_LEASE / 2, command).await;
    if action == Incident::DifferentBuild && (matches!(result, Ok(Ok(true))) || result.is_err()) {
        recovery.restarted = true;
    }
    if let Ok(Err(err)) = result {
        log::trace!("macOS LaunchAgent recovery could not run launchctl: {err}");
    }
}

async fn launchctl(args: &[&str]) -> std::io::Result<std::process::Output> {
    tokio::process::Command::new("/bin/launchctl")
        .args(args)
        .kill_on_drop(true)
        .output()
        .await
}

pub(super) fn launchd_pid(output: &[u8]) -> Option<u32> {
    String::from_utf8_lossy(output)
        .lines()
        .find_map(|line| line.trim().strip_prefix("pid = ")?.parse().ok())
}

pub(crate) fn admit_incoming() -> ResultType<SemaphorePermit<'static>> {
    INCOMING
        .try_acquire()
        .map_err(|_| hbb_common::anyhow::anyhow!("LaunchAgent restart in progress"))
}

pub(crate) async fn reserve_restart(stream: &mut ipc::Connection) {
    let lease = INCOMING
        .try_acquire_many(INCOMING_PERMITS)
        .ok()
        .filter(|_| !stopped() && crate::is_server());
    if let Err(err) = stream
        .send(&Data::MyDeskAgentRestart(Some(lease.is_some())))
        .await
    {
        log::trace!("Could not send LaunchAgent restart reservation: {err}");
    } else if lease.is_some() {
        // The caller holds this connection until launchctl returns. Release on EOF or timeout.
        let _ = timeout(RESTART_LEASE, stream.next()).await;
    }
    drop(lease);
}

async fn root_needs_reload() -> bool {
    let exe = bundle().join("Contents/MacOS/service");
    if !exe.is_file() {
        return false;
    }
    root_is_current(&exe).await == Some(false)
}

async fn root_is_current(exe: &Path) -> Option<bool> {
    let peer = ipc::connect_root_service(IPC_TIMEOUT_MS).await.ok()?;
    let (_, pid) = peer.macos_peer_process()?;
    code_is_current(pid, exe).await
}

// The existing update transaction uses these same system/GUI domains and plist paths.
// A service-only reload preserves the loaded agent and its sessions.
#[cfg(feature = "flutter")]
const RELOAD_SCRIPT: &str = r#"
on run {daemon_label, agent_label, user_id, app_name}
    set daemon_target to quoted form of ("system/" & daemon_label)
    set daemon_plist to quoted form of ("/Library/LaunchDaemons/" & daemon_label & ".plist")
    set agent_plist to quoted form of ("/Library/LaunchAgents/" & agent_label & ".plist")
    set gui_domain to quoted form of ("gui/" & user_id)
    set user_domain to quoted form of ("user/" & user_id)
    set gui_target to quoted form of ("gui/" & user_id & "/" & agent_label)
    set user_target to quoted form of ("user/" & user_id & "/" & agent_label)
    set check_install to "test -f " & daemon_plist & " && test -f " & agent_plist & " || exit 1; "
    set unload_service to "/bin/launchctl bootout " & daemon_target & " 2>/dev/null || /bin/launchctl unload " & daemon_plist & " 2>/dev/null || true; "
    set load_service to "/bin/launchctl bootstrap system " & daemon_plist & " 2>/dev/null || /bin/launchctl load -w " & daemon_plist & "; "
    set ensure_agent to "/bin/launchctl kickstart " & gui_target & " 2>/dev/null || /bin/launchctl kickstart " & user_target & " 2>/dev/null || /bin/launchctl bootstrap " & gui_domain & " " & agent_plist & " 2>/dev/null || /bin/launchctl bootstrap " & user_domain & " " & agent_plist
    do shell script "set -e; " & check_install & unload_service & load_service & ensure_agent with prompt (app_name & " wants to reload its services") with administrator privileges
end run
"#;

#[cfg(feature = "flutter")]
#[no_mangle]
pub extern "C" fn md_service_needs_reload() -> bool {
    NEEDS_RELOAD.load(Ordering::Acquire) && installed() && !stopped()
}

#[cfg(feature = "flutter")]
#[no_mangle]
pub extern "C" fn md_reload_services() -> bool {
    reload_services()
}

#[cfg(feature = "flutter")]
#[tokio::main(flavor = "current_thread")]
async fn reload_services() -> bool {
    reload_services_async().await
}

#[cfg(feature = "flutter")]
async fn reload_services_async() -> bool {
    static RELOADING: Semaphore = Semaphore::const_new(1);
    let Ok(_reload) = RELOADING.try_acquire() else {
        return false;
    };
    if !installed() || stopped() {
        return false;
    }
    let name = crate::get_app_name();
    let full_name = crate::get_full_name();
    let output = tokio::process::Command::new("/usr/bin/osascript")
        .args([
            "-e",
            RELOAD_SCRIPT,
            &format!("{full_name}_service"),
            &format!("{full_name}_server"),
            &uid().to_string(),
            &name,
        ])
        .output()
        .await;
    match output {
        Ok(output) if output.status.success() => {}
        Ok(output) => {
            log::info!(
                "macOS service reload did not complete: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            );
            return false;
        }
        Err(err) => {
            log::warn!("Could not request macOS service reload: {err}");
            return false;
        }
    }
    let service = bundle().join("Contents/MacOS/service");
    for _ in 0..15 {
        if root_is_current(&service).await == Some(true) {
            NEEDS_RELOAD.store(false, Ordering::Release);
            if probe_agent().await.is_ok() {
                return true;
            }
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    false
}

static PROGRAMMATIC_QUIT: AtomicBool = AtomicBool::new(false);

// The old quit flow saved this mark after booting out both launchd jobs.
#[cfg(feature = "flutter")]
const PAUSED_FOR_RUN: &str = "md-paused-for-run";

#[cfg(feature = "flutter")]
fn paused_for_run() -> bool {
    config::LocalConfig::get_option(PAUSED_FOR_RUN) == "Y"
}

#[cfg(feature = "flutter")]
fn clear_legacy_pause() {
    config::LocalConfig::set_option(PAUSED_FOR_RUN.to_owned(), String::new());
}

/// Only the installed app's own GUI pauses or resumes the installed
/// services (not a copy run from a disk image).
#[cfg(feature = "flutter")]
fn is_installed_main() -> bool {
    crate::is_main() && std::env::current_exe().is_ok_and(|exe| exe == installed_agent())
}

/// quit_gui(): updates, uninstall and IPC close end the app on purpose.
pub(crate) fn mark_programmatic_quit() {
    PROGRAMMATIC_QUIT.store(true, Ordering::Release);
}

#[cfg(feature = "flutter")]
#[no_mangle]
pub extern "C" fn md_quit_is_programmatic() -> bool {
    PROGRAMMATIC_QUIT.load(Ordering::Acquire)
}

fn daemon_label() -> String {
    format!("{}_service", crate::get_full_name())
}

/// Whether launchd has the daemon loaded (no privileges needed to ask).
async fn daemon_loaded() -> bool {
    job_loaded(&format!("system/{}", daemon_label())).await
}

async fn job_loaded(target: &str) -> bool {
    matches!(launchctl(&["print", target]).await, Ok(output) if output.status.success())
}

static QUITTING: AtomicBool = AtomicBool::new(false);

/// Stop just the user-owned LaunchAgent worker. A successful exit leaves its
/// launchd job loaded and idle. The next app launch starts it via recovery.
#[cfg(feature = "flutter")]
#[no_mangle]
pub extern "C" fn md_quit_services_for_run() -> bool {
    QUITTING.store(true, Ordering::Release);
    let quit = quit_services_for_run();
    if !quit {
        QUITTING.store(false, Ordering::Release);
    }
    quit
}

#[cfg(feature = "flutter")]
#[tokio::main(flavor = "current_thread")]
async fn quit_services_for_run() -> bool {
    if !is_installed_main() || !installed() {
        if crate::common::is_server_running() {
            crate::md_presence::announce_quit().await;
        }
        return true;
    }
    if stopped() {
        return true;
    }
    match request_agent_quit().await {
        Ok(()) => true,
        Err(err) => {
            log::warn!("Could not stop the macOS remote-control worker: {err:#}");
            false
        }
    }
}

#[cfg(feature = "flutter")]
async fn request_agent_quit() -> ResultType<()> {
    let (mut peer, _, _) = probe_agent().await?;
    peer.send(&Data::MyDeskAgentQuit).await?;
    if !matches!(
        peer.next_timeout(IPC_TIMEOUT_MS).await?,
        Some(Data::MyDeskAgentQuit)
    ) {
        hbb_common::bail!("The macOS remote-control worker did not acknowledge quit");
    }
    Ok(())
}

pub(crate) async fn quit_agent(stream: &mut ipc::Connection) {
    if !crate::is_server() || uid() == 0 || !installed() {
        return;
    }
    crate::md_presence::announce_quit().await;
    crate::server::input_service::fix_key_down_timeout_at_exit();
    let _ = crate::privacy_mode::turn_off_privacy(
        0,
        Some(crate::privacy_mode::PrivacyModeState::OffByPeer),
    );
    if let Err(err) = stream.send(&Data::MyDeskAgentQuit).await {
        log::warn!("Could not acknowledge macOS worker quit: {err:#}");
    }
    crate::md_presence::exit_after_quit();
}

/// Tray 「退出」: the tray lives in this --server LaunchAgent. Close this
/// user's app windows (main app and --cm), then end the worker the way the
/// app's own Quit does. A successful exit leaves both launchd jobs installed
/// and the agent idle; the next app launch starts it again.
#[tokio::main(flavor = "current_thread")]
pub(crate) async fn tray_quit() -> ! {
    close_user_apps();
    crate::md_presence::announce_quit().await;
    crate::server::input_service::fix_key_down_timeout_at_exit();
    let _ = crate::privacy_mode::turn_off_privacy(
        0,
        Some(crate::privacy_mode::PrivacyModeState::OffByPeer),
    );
    crate::md_presence::exit_after_quit();
}

fn close_user_apps() {
    use hbb_common::sysinfo::{Signal, System};
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let own = std::process::id();
    let mut system = System::new();
    system.refresh_processes();
    let Some(user) = system
        .process((own as usize).into())
        .and_then(|me| me.user_id().cloned())
    else {
        return;
    };
    for process in system.processes().values() {
        if process.pid().as_u32() != own
            && process.exe() == exe.as_path()
            && process.user_id() == Some(&user)
            && process.kill_with(Signal::Term) != Some(true)
        {
            log::warn!("Tray quit could not close process {}", process.pid());
        }
    }
}

/// 开机自启动 (settings_model.dart): 'N' keeps the app closed at login.
const AUTO_LAUNCH: &str = "mydesk-auto-launch";

/// UU Remote at login (tested on this Mac 2026-12-09 by restarting its agent):
/// with 开机自启动 on, its agent opens `UURemote -startup-by-server` (hidden)
/// and the controlled process starts; with it off neither starts, so the Mac
/// cannot be controlled until someone opens the app. The --server agent
/// decides this once per login session; later starts in the same session
/// (the app's recovery when it is opened, restarts after a crash) just serve.
/// False: this start should end; a successful exit leaves the launchd job
/// idle until the app kickstarts it.
pub(crate) fn login_start() -> bool {
    if crate::platform::is_root() {
        return true; // the LoginWindow instance, before anyone logs in
    }
    let Ok(exe) = std::env::current_exe() else {
        return true;
    };
    if exe != installed_agent() {
        return true;
    }
    let Some(session) = login_session_mark() else {
        return true;
    };
    let marker = std::env::temp_dir().join(format!("{}-login", crate::get_full_name()));
    if std::fs::read_to_string(&marker).is_ok_and(|done| done == session) {
        return true;
    }
    let _ = std::fs::write(&marker, &session);
    if config::LocalConfig::get_option(AUTO_LAUNCH) == "N" {
        log::info!("开机自启动 is off: no remote control until the app is opened");
        return false;
    }
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_secs(5));
        if !main_app_running(&exe) {
            log::info!("Starting the main app hidden for this login");
            crate::handle_url_scheme(format!("{}md-tray/background", crate::get_uri_prefix()));
        }
    });
    true
}

/// This login: the start time of the user's loginwindow process.
fn login_session_mark() -> Option<String> {
    use hbb_common::sysinfo::System;
    let mut system = System::new();
    system.refresh_processes();
    let me = system.process((std::process::id() as usize).into())?;
    let user = me.user_id()?.clone();
    system
        .processes()
        .values()
        .filter(|p| p.name() == "loginwindow" && p.user_id() == Some(&user))
        .map(|p| p.start_time())
        .max()
        .map(|t| t.to_string())
}

/// The user's main app: the same executable with no `--` worker argument.
fn main_app_running(exe: &std::path::Path) -> bool {
    use hbb_common::sysinfo::System;
    let mut system = System::new();
    system.refresh_processes();
    let own = std::process::id();
    let Some(user) = system
        .process((own as usize).into())
        .and_then(|me| me.user_id().cloned())
    else {
        return false;
    };
    system.processes().values().any(|p| {
        p.pid().as_u32() != own
            && p.exe() == exe
            && p.user_id() == Some(&user)
            && !p.cmd().get(1).is_some_and(|arg| arg.starts_with("--"))
    })
}

/// UU Remote's 退出网易UU远程 / 退出后将无法远控此设备，是否继续退出？ before
/// ⌘Q (AppDelegate via MdQuit) and the menu bar's 退出 (tray.rs).
#[no_mangle]
pub extern "C" fn md_confirm_quit() -> bool {
    use cocoa::{appkit::NSApp, base::{id, nil, YES}, foundation::NSString};
    use objc::{class, msg_send, sel, sel_impl};
    let quit = crate::client::translate("Quit".to_owned());
    let name = crate::get_app_name();
    let title = if quit.is_ascii() { format!("{quit} {name}") } else { format!("{quit}{name}") };
    let message = crate::client::translate(
        "You won't be able to control this device remotely after quitting. Quit anyway?"
            .to_owned(),
    );
    let cancel = crate::client::translate("Cancel".to_owned());
    unsafe {
        let ns = |s: &str| NSString::alloc(nil).init_str(s);
        let alert: id = msg_send![class!(NSAlert), new];
        let _: () = msg_send![alert, setMessageText: ns(&title)];
        let _: () = msg_send![alert, setInformativeText: ns(&message)];
        let _: id = msg_send![alert, addButtonWithTitle: ns(&quit)];
        let _: id = msg_send![alert, addButtonWithTitle: ns(&cancel)];
        let _: () = msg_send![NSApp(), activateIgnoringOtherApps: YES];
        let response: isize = msg_send![alert, runModal];
        let _: () = msg_send![alert, release];
        response == 1000 // NSAlertFirstButtonReturn
    }
}

// Clients upgraded from the old Quit flow may have both jobs booted out.
async fn recover_preexisting_quit() {
    #[cfg(feature = "flutter")]
    if paused_for_run() && is_installed_main() {
        if !installed() || stopped() || daemon_loaded().await {
            clear_legacy_pause();
            return;
        }
        if reload_services_async().await {
            clear_legacy_pause();
        } else {
            log::info!("macOS services stay stopped after the last quit");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn starts_unreachable_agent_without_forcing_it_and_rate_limits_retries() {
        let now = Instant::now();
        let mut recovery = Recovery::default();
        assert!(recovery.observe(Some(Incident::Unreachable)));
        assert!(!recovery.observe(Some(Incident::Unreachable)));
        assert_eq!(recovery.action(false, true, now), None);
        assert_eq!(
            recovery.action(true, false, now),
            Some(Incident::Unreachable)
        );
        recovery.last_attempt = Some(now);
        assert_eq!(
            recovery.action(true, false, now + Duration::from_secs(1)),
            None
        );
        assert_eq!(
            recovery.action(true, false, now + CHECK_INTERVAL),
            Some(Incident::Unreachable)
        );
    }

    #[test]
    fn waits_for_sessions_and_does_not_loop_force_restarts() {
        let now = Instant::now();
        let mut recovery = Recovery::default();
        assert_eq!(recovery.action(true, true, now), None);
        recovery.observe(Some(Incident::DifferentBuild));
        assert_eq!(recovery.action(true, false, now), None);
        assert_eq!(recovery.action(false, true, now), None);
        assert_eq!(
            recovery.action(true, true, now),
            Some(Incident::DifferentBuild)
        );
        recovery.restarted = true;
        recovery.observe(Some(Incident::Unreachable));
        recovery.observe(Some(Incident::DifferentBuild));
        assert_eq!(recovery.action(true, true, now + CHECK_INTERVAL), None);
        recovery.observe(None);
        recovery.observe(Some(Incident::DifferentBuild));
        assert_eq!(
            recovery.action(true, true, now + CHECK_INTERVAL),
            Some(Incident::DifferentBuild)
        );
    }

    #[test]
    fn parses_codesign_cdhash() {
        assert_eq!(
            parse_cdhash(
                b"Executable=/tmp/service\nCandidateCDHash sha256=0123456789abcdef0123456789abcdef01234567\nCDHash=abcdef0123456789abcdef0123456789abcdef01\n"
            ),
            Some("abcdef0123456789abcdef0123456789abcdef01")
        );
        assert_eq!(
            parse_cdhash(
                b"CDHash=0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF\n"
            ),
            Some("0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF")
        );
    }

    #[test]
    fn rejects_missing_or_invalid_cdhash() {
        assert_eq!(
            parse_cdhash(b"CandidateCDHash sha256=0123456789abcdef0123456789abcdef01234567\n"),
            None
        );
        assert_eq!(parse_cdhash(b"CDHash=0123456789abcdef\n"), None);
        assert_eq!(
            parse_cdhash(b"CDHash=0123456789abcdef0123456789abcdef0123456z\n"),
            None
        );
    }
}
