mod validation {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/macos_update_validation.rs"
    ));
}

use crate::ipc::{self, Connection, Data};
use hbb_common::{
    anyhow::{ensure, Context},
    bail, libc, log, regex,
    tokio::{self, process::Command as AsyncCommand, sync::Semaphore, time::timeout},
    ResultType,
};
use serde_derive::{Deserialize, Serialize};
use std::{
    ffi::CString,
    fs::{self, DirBuilder, File, OpenOptions},
    io,
    os::unix::{
        ffi::OsStrExt,
        fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
        io::{AsFd, AsRawFd},
        net::UnixStream,
        process::CommandExt,
    },
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const IPC_MS: u64 = 1_500;
const WORKER_MS: u64 = 240_000;
const RESTART_WAIT: Duration = Duration::from_secs(30);
const RETRY_INTERVAL: Duration = Duration::from_secs(10);
pub(crate) const WORKER_ARG: &str = "--cc-silent-update-worker";

static CAPABLE: OnceLock<bool> = OnceLock::new();
static WORKER: Semaphore = Semaphore::const_new(1);
static LAST_REQUEST: Mutex<Option<Instant>> = Mutex::new(None);

#[derive(Clone, Debug, Deserialize, Serialize)]
pub enum Request {
    Probe,
    Install { path: String, require_idle: bool },
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub enum Reply {
    Ready,
    Installed,
    Rejected,
    Busy,
    Failed,
}

fn installed() -> PathBuf {
    Path::new("/Applications").join(format!("{APP_NAME}.app"))
}

fn service(app: &Path) -> PathBuf {
    app.join("Contents/MacOS/service")
}

fn console_uid() -> Option<u32> {
    fs::metadata("/dev/console").ok().map(|file| file.uid())
}

pub(crate) fn may_request(uid: Option<u32>) -> bool {
    (unsafe { libc::geteuid() == 0 })
        && uid.is_some_and(|uid| uid != 0 && Some(uid) == console_uid())
}

pub(crate) struct Stage(pub(crate) PathBuf);

impl Stage {
    pub(crate) fn new(parent: &Path) -> ResultType<Self> {
        let path = parent.join(format!(".cc-update-{}", uuid::Uuid::new_v4()));
        DirBuilder::new().mode(0o700).create(&path)?;
        Ok(Self(path))
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if let Err(err) = fs::remove_dir_all(&self.0) {
            eprintln!(
                "CC macOS update could not clean {}: {err}",
                self.0.display()
            );
        }
    }
}

fn system_command(program: &str) -> Command {
    let mut command = Command::new(program);
    command.env_clear().current_dir("/").stdin(Stdio::null());
    command
}

fn checked_output(output: Output, operation: &str) -> ResultType<Output> {
    ensure!(
        output.status.success(),
        "{operation} failed: {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(output)
}

fn codesign(args: &[&str], target: &Path) -> ResultType<String> {
    let output = checked_output(
        system_command("/usr/bin/codesign")
            .args(args)
            .arg(target)
            .output()?,
        "codesign",
    )?;
    Ok(format!(
        "{}\n{}",
        String::from_utf8(output.stdout)?,
        String::from_utf8(output.stderr)?
    ))
}

fn require_protected(path: &Path, directory: bool) -> ResultType<()> {
    let metadata = fs::symlink_metadata(path)?;
    ensure!(
        metadata.uid() == 0
            && metadata.mode() & 0o022 == 0
            && if directory {
                metadata.is_dir()
            } else {
                metadata.is_file()
            },
        "Unprotected installed update path: {}",
        path.display()
    );
    Ok(())
}

fn installed_service() -> ResultType<PathBuf> {
    let app = installed();
    for directory in [&app, &app.join("Contents"), &app.join("Contents/MacOS")] {
        require_protected(directory, true)?;
    }
    let service = service(&app);
    for file in [
        &service,
        &app.join("Contents/Info.plist"),
        &app.join("Contents/MacOS").join(APP_NAME),
    ] {
        require_protected(file, false)?;
    }
    ensure!(
        std::env::current_exe()? == service,
        "Update handler is not the installed service"
    );
    Ok(service)
}

async fn capability() -> bool {
    tokio::task::spawn_blocking(|| {
        *CAPABLE.get_or_init(|| {
            installed_service()
                .and_then(|_| codesign(&["--display", "--verbose=4"], &installed()))
                .and_then(|signature| validation::signing_team(&signature).map(|_| ()))
                .is_ok()
        })
    })
    .await
    .unwrap_or(false)
}

async fn reply(stream: &mut Connection, result: Reply) {
    let sent = hbb_common::timeout(IPC_MS, stream.send(&Data::MyDeskUpdateReply(result))).await;
    if !matches!(sent, Ok(Ok(()))) {
        log::trace!("CC macOS update could not send IPC response: {sent:?}");
    }
}

pub(crate) async fn handle(stream: &mut Connection, request: Request) {
    let Some((uid, _)) = stream.macos_peer_process() else {
        return;
    };
    if !may_request(Some(uid)) || !capability().await {
        reply(stream, Reply::Rejected).await;
        return;
    }
    let Request::Install { path, require_idle } = request else {
        let ready = ipc::connect_for_uid(IPC_MS / 2, uid, "").await.is_ok();
        reply(stream, if ready { Reply::Ready } else { Reply::Rejected }).await;
        return;
    };

    let Ok(permit) = WORKER.try_acquire() else {
        reply(stream, Reply::Busy).await;
        return;
    };
    let allowed = {
        let mut last = LAST_REQUEST.lock().unwrap();
        let allowed = last.map_or(true, |last| last.elapsed() >= RETRY_INTERVAL);
        if allowed {
            *last = Some(Instant::now());
        }
        allowed
    };
    if !allowed {
        reply(stream, Reply::Busy).await;
        return;
    }
    let child = (|| -> ResultType<tokio::process::Child> {
        validation::staged_path(&path, APP_NAME)?;
        let mut command = system_command(
            installed_service()?
                .to_str()
                .context("Invalid service path")?,
        );
        command
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .arg(WORKER_ARG)
            .arg(path)
            .arg(if require_idle { "idle" } else { "confirmed" })
            .stdin(Stdio::from(stream.macos_update_socket()?))
            .stdout(Stdio::null())
            // launchd cleans up the old job's process group during kickstart.
            .process_group(0);
        Ok(AsyncCommand::from(command).spawn()?)
    })();
    match child {
        Ok(mut child) => {
            log::info!("CC macOS update worker started for console UID {uid}");
            tokio::spawn(async move {
                let _permit = permit;
                if let Err(err) = child.wait().await {
                    log::warn!("CC macOS update worker wait failed: {err}");
                }
            });
        }
        Err(err) => {
            log::warn!("CC macOS update request rejected: {err:#}");
            reply(stream, Reply::Rejected).await;
        }
    }
}

#[tokio::main(flavor = "current_thread")]
pub(crate) async fn available() -> bool {
    if !matches!(console_uid(), Some(uid) if uid != 0 && uid == unsafe { libc::geteuid() }) {
        return false;
    }
    let Ok(mut stream) = ipc::connect_service(IPC_MS).await else {
        return false;
    };
    matches!(
        hbb_common::timeout(IPC_MS, async {
            stream
                .send(&Data::MyDeskUpdateRequest(Request::Probe))
                .await?;
            stream.next().await
        })
        .await,
        Ok(Ok(Some(Data::MyDeskUpdateReply(Reply::Ready))))
    )
}

#[tokio::main(flavor = "current_thread")]
async fn request_install(path: &Path, require_idle: bool) -> ResultType<bool> {
    let path = path
        .to_str()
        .context("Invalid update staging path")?
        .to_owned();
    let Ok(mut stream) = ipc::connect_service(IPC_MS).await else {
        return Ok(false);
    };
    hbb_common::timeout(
        IPC_MS,
        stream.send(&Data::MyDeskUpdateRequest(Request::Install {
            path,
            require_idle,
        })),
    )
    .await??;
    match stream.next_timeout(WORKER_MS).await {
        Ok(Some(Data::MyDeskUpdateReply(Reply::Installed))) => Ok(true),
        Ok(Some(Data::MyDeskUpdateReply(Reply::Rejected))) => Ok(false),
        Ok(Some(Data::MyDeskUpdateReply(Reply::Busy))) => {
            bail!("The service is busy with an update")
        }
        Ok(Some(Data::MyDeskUpdateReply(Reply::Failed))) => {
            bail!("The macOS service update failed during installation")
        }
        _ => bail!("The macOS service update outcome could not be confirmed"),
    }
}

fn stage_user_bundle(source: &Path) -> ResultType<Stage> {
    let stage = Stage::new(Path::new("/private/tmp"))?;
    checked_output(
        system_command("/usr/bin/ditto")
            .arg(source)
            .arg(stage.0.join(format!("{APP_NAME}.app")))
            .output()?,
        "update bundle staging",
    )?;
    Ok(stage)
}

fn install_user_bundle(source: &Path, require_idle: bool) -> ResultType<bool> {
    if source
        .to_str()
        .is_some_and(|path| validation::staged_path(path, APP_NAME).is_ok())
    {
        return request_install(source, require_idle);
    }
    let stage = match stage_user_bundle(source) {
        Ok(stage) => stage,
        Err(err) => {
            log::warn!("Could not stage bundle for silent macOS update: {err:#}");
            return Ok(false);
        }
    };
    request_install(&stage.0.join(format!("{APP_NAME}.app")), require_idle)
}

pub(crate) fn try_app(source: &Path) -> ResultType<bool> {
    if source == installed() || !available() {
        return Ok(false);
    }
    install_user_bundle(source, false)
}

pub(crate) fn try_dmg(dmg: &str, confirmed: bool) -> ResultType<bool> {
    if !available() {
        return Ok(false);
    }
    let started = Instant::now();
    let stage = (|| {
        let mount = super::attach_dmg(dmg)?;
        log::info!("macOS silent update: disk image attached in {:?}", started.elapsed());
        let source = Path::new(mount.mount_point()).join(format!("{APP_NAME}.app"));
        stage_user_bundle(&source)
    })();
    log::info!("macOS silent update: bundle staged in {:?}", started.elapsed());
    let stage = match stage {
        Ok(stage) => stage,
        Err(err) => {
            log::warn!("Could not stage verified disk image for silent macOS update: {err:#}");
            return Ok(false);
        }
    };
    let result = request_install(&stage.0.join(format!("{APP_NAME}.app")), !confirmed);
    log::info!(
        "macOS silent update: service install answered {:?} after {:?}",
        result.as_ref().map_err(|err| err.to_string()),
        started.elapsed()
    );
    result
}

// Start before the service swaps the bundle: restarting the agent may
// close the GUI before request_install returns. A normal error cancels us.
const OPEN_AFTER_EXIT: &str = r#"
if IFS= read -r cancel; then exit 0; fi
app=$1
exe=$2
old=$3
pid=$4
job=$5
for i in {1..100}; do
    kill -0 "$pid" 2>/dev/null || break
    sleep .1
done
kill -0 "$pid" 2>/dev/null && exit 0
# A failed update or rollback must not restart the original bundle.
changed() {
    current=$(/usr/bin/stat -f '%d:%i' "$exe") || return 1
    [ "$current" != "$old" ]
}
running() {
    /bin/ps -ww -U "$UID" -o command= | /usr/bin/awk -v exe="$exe" '
        { sub(/[[:space:]]+$/, ""); if ($0 == exe) found=1 }
        END { exit !found }'
}
# Give launchd time to retire the previous agent before testing readiness.
sleep 1
for i in {1..30}; do
    if changed && /bin/launchctl print "$job" 2>/dev/null | /usr/bin/grep -q 'state = running'; then
        break
    fi
    sleep .5
done
for attempt in 1 2 3; do
    changed || exit 0
    running && exit 0
    if [ "$attempt" = 1 ]; then
        /usr/bin/open "$app"
    else
        /usr/bin/open -n "$app"
    fi
    for i in {1..20}; do
        sleep .25
        if running; then sleep 1; running && exit 0; fi
    done
done
/usr/bin/logger -t CC-Remote 'Update finished but the main GUI did not start'
"#;

pub(crate) struct GuiRelaunch(std::process::ChildStdin);

impl Drop for GuiRelaunch {
    fn drop(&mut self) {
        use std::io::Write;
        let _ = self.0.write_all(b"cancel\n");
    }
}

pub(crate) fn arm_gui_update() -> ResultType<GuiRelaunch> {
    let app = installed();
    let exe = app.join("Contents/MacOS").join(APP_NAME);
    let old = fs::metadata(&exe)?;
    let uid = unsafe { libc::geteuid() };
    let mut child = Command::new("/bin/bash")
        .args(["-c", OPEN_AFTER_EXIT, "cc-update"])
        .arg(app)
        .arg(exe)
        .arg(format!("{}:{}", old.dev(), old.ino()))
        .arg(std::process::id().to_string())
        .arg(format!("gui/{uid}/{FULL_NAME}_server"))
        .process_group(0)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("Could not schedule the updated app to open")?;
    let pipe = child.stdin.take().context("Missing update guard pipe")?;
    std::thread::spawn(move || { let _ = child.wait(); });
    Ok(GuiRelaunch(pipe))
}

pub(crate) fn finish_gui_update(_guard: GuiRelaunch) -> ResultType<()> {
    // exit closes the pipe without running Drop, just like an early GUI exit.
    std::process::exit(0);
}

pub(crate) fn open_updated_app() {
    let output = (|| {
        checked_output(
            Command::new("/usr/bin/open")
                .arg("-n")
                .arg(installed())
                .output()?,
            "relaunching updated app",
        )
    })();
    if let Err(err) = output {
        log::warn!("CC Remote was updated but could not reopen: {err:#}");
    }
}

pub(crate) fn reopen_after_cli_update() {
    let exe = installed().join("Contents/MacOS").join(APP_NAME);
    let pattern = format!("{}( -psn_[0-9_]+)?", regex::escape(&exe.to_string_lossy()));
    let result = Command::new("/usr/bin/pkill")
        .args([
            "-fx",
            "-U",
            &unsafe { libc::geteuid() }.to_string(),
            &pattern,
        ])
        .status();
    if !matches!(result, Ok(status) if status.success() || status.code() == Some(1)) {
        log::warn!("Could not terminate the old GUI after the macOS update: {result:?}");
    }
    open_updated_app();
}

fn obtain_lock(state: &Path) -> ResultType<Option<File>> {
    if let Err(err) = DirBuilder::new().mode(0o700).create(state) {
        if err.kind() != io::ErrorKind::AlreadyExists {
            return Err(err.into());
        }
    }
    require_protected(state, true)?;
    ensure!(
        fs::symlink_metadata(state)?.mode() & 0o777 == 0o700,
        "Update state must be private"
    );
    let lock = OpenOptions::new()
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(state.join("lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return Ok(Some(lock));
    }
    let err = io::Error::last_os_error();
    if err.kind() == io::ErrorKind::WouldBlock {
        return Ok(None);
    }
    Err(err.into())
}

fn verify_candidate(
    stage: &Stage,
    source: &Path,
    uid: u32,
    daemon_pid: u32,
) -> ResultType<PathBuf> {
    let old = installed();
    let candidate = stage.0.join(format!("{APP_NAME}.app"));
    validation::copy_bundle(source, &candidate, uid)?;
    codesign(&["--verify", "--deep", "--strict"], &old)?;
    codesign(&["--verify", "--deep", "--strict"], &candidate)?;
    let old_details = codesign(&["--display", "--verbose=4"], &old)?;
    let new_details = codesign(&["--display", "--verbose=4"], &candidate)?;
    ensure!(
        validation::signing_team(&new_details)? == validation::signing_team(&old_details)?,
        "Update signing Team ID changed"
    );
    let requirement = codesign(&["--display", "-r-"], &old)?;
    let requirement = format!("-R={}", validation::designated_requirement(&requirement)?);
    codesign(&["--verify", &requirement], &candidate)?;

    // Match the existing admin update's exact leaf-certificate check and bind
    // the installed app's signing identity to the running launchd process.
    let prefix = stage.0.join("signer-");
    codesign(
        &[
            "--display",
            &format!("--extract-certificates={}", prefix.display()),
        ],
        &old,
    )?;
    let leaf = stage.0.join("signer-0");
    ensure!(
        fs::metadata(&leaf)?.len() > 0,
        "Missing installed signer certificate"
    );
    // codesign cannot test a requirement against a running process (`-R` with
    // `+pid` fails with EINVAL), so check the daemon's dynamic signature, then
    // compare its leaf certificate with the installed app's byte for byte.
    let daemon = PathBuf::from(format!("+{daemon_pid}"));
    codesign(&["--verify"], &daemon)?;
    let daemon_prefix = stage.0.join("daemon-");
    codesign(
        &[
            "--display",
            &format!("--extract-certificates={}", daemon_prefix.display()),
        ],
        &daemon,
    )?;
    let installed_leaf = fs::read(&leaf)?;
    ensure!(
        !installed_leaf.is_empty() && fs::read(stage.0.join("daemon-0"))? == installed_leaf,
        "Running service is not signed by the installed app's certificate"
    );
    let leaf = format!("-R=certificate leaf = \"{}\"", leaf.display());
    codesign(&["--verify", &leaf], &candidate)?;
    codesign(&["--verify", "--strict", &leaf], &service(&candidate))?;

    for app in [&old, &candidate] {
        ensure!(
            super::read_bundle_plist_value(app, "CFBundleIdentifier")? == BUNDLE_ID
                && super::read_bundle_plist_value(app, "CFBundleExecutable")? == APP_NAME
                && super::read_bundle_plist_value(app, "CFBundlePackageType")? == "APPL",
            "Unexpected update bundle identity"
        );
        for file in [service(app), app.join("Contents/MacOS").join(APP_NAME)] {
            let metadata = fs::symlink_metadata(file)?;
            ensure!(
                metadata.is_file() && metadata.mode() & 0o100 != 0,
                "Missing executable in update bundle"
            );
        }
    }
    let version = |app| {
        validation::bundle_version(
            &super::read_bundle_plist_value(app, "CFBundleShortVersionString")?,
            &super::read_bundle_plist_value(app, "CFBundleVersion")?,
        )
    };
    let old_version = version(&old)?.max(crate::updater::cc::version(
        crate::updater::cc::current_version(),
    )?);
    validation::require_newer(old_version, version(&candidate)?)?;
    Ok(candidate)
}

async fn launchctl(args: &[&str]) -> ResultType<Output> {
    let mut command = AsyncCommand::from(system_command("/bin/launchctl"));
    checked_output(
        timeout(
            Duration::from_secs(6),
            command.args(args).kill_on_drop(true).output(),
        )
        .await??,
        "launchctl",
    )
}

async fn job_pid(job: &str) -> ResultType<u32> {
    let output = launchctl(&["print", job]).await?;
    super::service_recovery::launchd_pid(&output.stdout).context("Launchd job has no process")
}

async fn kickstart(job: &str) -> ResultType<u32> {
    let output = launchctl(&["kickstart", "-k", "-p", job]).await?;
    Ok(std::str::from_utf8(&output.stdout)?.trim().parse()?)
}

async fn restart_jobs(agent: &str, daemon: &str, uid: u32) -> ResultType<()> {
    let agent_pid = kickstart(agent).await;
    // Try the daemon even if the agent failed, including when restoring the old bundle.
    let daemon_pid = kickstart(daemon).await;
    let _ = (agent_pid?, daemon_pid?);
    timeout(RESTART_WAIT, async {
        loop {
            // The first spawn from a swapped bundle can die on a launch
            // constraint check; KeepAlive then respawns it under a new pid,
            // so match launchd's current pid rather than kickstart's.
            let (agent_pid, daemon_pid) = tokio::join!(job_pid(agent), job_pid(daemon));
            let (agent_conn, daemon_conn) = tokio::join!(
                ipc::connect_for_uid(IPC_MS, uid, ""),
                ipc::connect_service(IPC_MS),
            );
            if let (Ok(agent_pid), Ok(daemon_pid)) = (agent_pid, daemon_pid) {
                if agent_conn.ok().and_then(|conn| conn.macos_peer_process())
                    == Some((uid, agent_pid))
                    && daemon_conn.ok().and_then(|conn| conn.macos_peer_process())
                        == Some((0, daemon_pid))
                {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
    })
    .await
    .context("Updated launchd jobs did not open their IPC sockets")
}

fn swap(left: &Path, right: &Path) -> ResultType<()> {
    let left = CString::new(left.as_os_str().as_bytes())?;
    let right = CString::new(right.as_os_str().as_bytes())?;
    if unsafe { libc::renamex_np(left.as_ptr(), right.as_ptr(), libc::RENAME_SWAP) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(())
}

async fn run(path: &str, mode: &str, uid: u32, daemon_pid: u32) -> ResultType<Reply> {
    let state = Path::new("/private/var/db").join(format!("{FULL_NAME}.update"));
    let Some(_lock) = obtain_lock(&state)? else {
        return Ok(Reply::Busy);
    };
    let stage = Stage::new(&state)?;
    let source = validation::staged_path(path, APP_NAME)?;
    let candidate = verify_candidate(&stage, &source, uid, daemon_pid)?;
    let app = installed();
    let agent = format!("gui/{uid}/{FULL_NAME}_server");
    let daemon = format!("system/{FULL_NAME}_service");
    let agent_pid = job_pid(&agent).await?;
    ensure!(
        job_pid(&daemon).await? == daemon_pid,
        "Update parent is not the running LaunchDaemon"
    );
    ensure!(
        super::get_logged_in_uids().as_slice() == [uid],
        "Silent updates require a single logged-in GUI user"
    );
    let mut agent_connection = ipc::connect_for_uid(IPC_MS, uid, "").await?;
    ensure!(
        agent_connection.macos_peer_process() == Some((uid, agent_pid)),
        "The expected LaunchAgent is not answering IPC"
    );
    if mode == "idle" {
        agent_connection
            .send(&Data::MyDeskAgentRestart(None))
            .await?;
        ensure!(
            matches!(
                agent_connection.next_timeout(IPC_MS).await?,
                Some(Data::MyDeskAgentRestart(Some(true)))
            ),
            "The LaunchAgent has active sessions or is unable to restart"
        );
    }
    ensure!(
        may_request(Some(uid)),
        "The console user changed during the update"
    );

    // A single exchange puts the verified bundle at the final path and leaves
    // the old bundle in the private directory for rollback.
    swap(&candidate, &app)?;
    let result = async {
        restart_jobs(&agent, &daemon, uid).await?;
        codesign(&["--verify", "--deep", "--strict"], &app)?;
        Ok::<_, hbb_common::anyhow::Error>(())
    }
    .await;
    if let Err(err) = result {
        eprintln!("CC macOS update failed after swap: {err:#}");
        if let Err(err) = swap(&candidate, &app) {
            eprintln!(
                "CC macOS update rollback failed: {err:#}; backup is {}",
                candidate.display()
            );
            std::mem::forget(stage);
        } else if let Err(err) = restart_jobs(&agent, &daemon, uid).await {
            eprintln!(
                "CC macOS update restored the bundle but could not restore job readiness: {err:#}"
            );
        } else {
            eprintln!("CC macOS update restored the installed bundle and both launchd jobs");
        }
        return Ok(Reply::Failed);
    }
    eprintln!("CC macOS update committed for console UID {uid}");
    Ok(Reply::Installed)
}

#[tokio::main(flavor = "current_thread")]
pub(crate) async fn worker(args: &[String]) -> ResultType<()> {
    let [path, mode] = args else {
        bail!("Invalid update worker arguments");
    };
    ensure!(
        matches!(mode.as_str(), "idle" | "confirmed"),
        "Invalid session policy"
    );
    let socket = UnixStream::from(std::io::stdin().as_fd().try_clone_to_owned()?);
    let (mut uid, mut gid) = (0, 0);
    ensure!(
        unsafe { libc::getpeereid(socket.as_raw_fd(), &mut uid, &mut gid) } == 0
            && may_request(Some(uid)),
        "The update worker requires the current console user's IPC connection"
    );
    let daemon_pid = unsafe { libc::getppid() } as u32;
    let mut stream = ipc::ConnectionTmpl::new(tokio::net::UnixStream::from_std(socket)?);
    let result = match run(path, mode, uid, daemon_pid).await {
        Ok(reply) => reply,
        Err(err) => {
            eprintln!("CC macOS update rejected for console UID {uid}: {err:#}");
            Reply::Rejected
        }
    };
    hbb_common::timeout(IPC_MS, stream.send(&Data::MyDeskUpdateReply(result))).await??;
    Ok(())
}

#[cfg(test)]
mod gui_restart_tests {
    use super::*;

    #[test]
    fn cancel_does_not_relaunch() {
        let mut child = Command::new("/bin/bash")
            .args(["-c", OPEN_AFTER_EXIT, "cc-update"])
            .stdin(Stdio::piped())
            .spawn().unwrap();
        drop(GuiRelaunch(child.stdin.take().unwrap()));
        assert!(child.wait().unwrap().success());
    }
}

/// The LaunchDaemon notices when its bundle was replaced outside the updater
/// (a manual drag from the disk image) and exits once the new service binary
/// has settled, so launchd (KeepAlive) starts the new build without a
/// password. The update lock keeps it from racing an in-place update.
pub(crate) fn watch_replaced_service() {
    const CHECK: Duration = Duration::from_secs(10);
    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    let path = service(&installed());
    let identity = |path: &Path| {
        fs::metadata(path)
            .ok()
            .filter(|meta| meta.is_file() && meta.mode() & 0o100 != 0)
            .map(|meta| (meta.dev(), meta.ino()))
    };
    let Some(started) = identity(&path) else {
        return;
    };
    if std::env::current_exe().ok().as_deref() != Some(path.as_path()) {
        return;
    }
    let _ = std::thread::Builder::new()
        .name("md-service-replaced".into())
        .spawn(move || {
            let state = Path::new("/private/var/db").join(format!("{FULL_NAME}.update"));
            let mut pending = None;
            loop {
                std::thread::sleep(CHECK);
                let current = identity(&path);
                if current.is_none() || current == Some(started) {
                    pending = None;
                    continue;
                }
                // Wait one more check so a copy in progress has finished.
                if pending != current {
                    pending = current;
                    continue;
                }
                match obtain_lock(&state) {
                    Ok(Some(_lock)) => {
                        log::info!("Service binary was replaced; exiting so launchd starts the new build");
                        std::process::exit(0);
                    }
                    Ok(None) => {}
                    Err(err) => log::warn!("Replaced service could not take the update lock: {err:#}"),
                }
            }
        });
}
