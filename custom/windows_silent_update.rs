use super::{
    get_install_info, get_msi_product_code, installer_shell::get_system_executable,
    is_cur_exe_the_installed, is_local_system, is_msi_installed, REG_NAME_INSTALL_PRINTER,
};
use crate::{
    ipc::{self, Data},
    updater::cc::{
        current_version, download_windows_asset, CACHE_PREFIX,
        windows_validation::{safe_quoted_path, validate_request, MsiIdentity, Reply, Request},
    },
};
use hbb_common::{
    anyhow::{anyhow, Error},
    bail, log, tokio, ResultType,
};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::windows::{
        fs::{MetadataExt, OpenOptionsExt},
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
        process::CommandExt,
    },
    path::{Component, Path, PathBuf, Prefix},
    process::{Child, Command, Stdio},
    sync::Mutex,
    time::{Duration, Instant, SystemTime},
};
use windows::{
    core::{w, HSTRING, PCWSTR, PWSTR},
    Win32::{
        Foundation::{GetLastError, ERROR_ALREADY_EXISTS, HANDLE, HLOCAL, WAIT_OBJECT_0},
        Security::{
            Authorization::{
                ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
            },
            ImpersonateLoggedOnUser, RevertToSelf, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES,
        },
        Storage::FileSystem::{
            CreateDirectoryW, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
            FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ,
        },
        System::{
            ApplicationInstallationAndServicing::*,
            Com::CoTaskMemFree,
            Diagnostics::Debug::{ImageEnumerateCertificates, CERT_SECTION_TYPE_ANY},
            Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock},
            RemoteDesktop::{WTSGetActiveConsoleSessionId, WTSQueryUserToken},
            Threading::{
                CreateEventW, CreateProcessAsUserW, SetEvent, TerminateProcess,
                WaitForSingleObject, CREATE_BREAKAWAY_FROM_JOB, CREATE_NO_WINDOW,
                CREATE_UNICODE_ENVIRONMENT, PROCESS_INFORMATION, STARTUPINFOW,
            },
        },
        UI::Shell::{FOLDERID_RoamingAppData, SHGetKnownFolderPath, KF_FLAG_DEFAULT},
    },
};

const POWERSHELL: &str = r"WindowsPowerShell\v1.0\powershell.exe";
const LOCK_ACL: &str = "O:SYD:P(A;;GA;;;SY)(A;;GA;;;BA)";
const STAGING_ACL: &str = "O:SYD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
const PACKAGE: &str = "update.msi";
const RESULT: &str = "result.log";
const IPC_TIMEOUT: u64 = 2_000;
const PREPARE_TIMEOUT: u64 = 780_000;
const RATE_LIMIT: Duration = Duration::from_secs(60);
static LAST_REQUEST: Mutex<Option<Instant>> = Mutex::new(None);

#[tokio::main(flavor = "current_thread")]
pub(crate) async fn available() -> bool {
    probe_service().await.is_some()
}

async fn probe_service() -> Option<ipc::ConnectionTmpl<parity_tokio_ipc::ConnectionClient>> {
    // Reuse the service connection for the install request after verifying support.
    let mut stream = ipc::connect_service(IPC_TIMEOUT).await.ok()?;
    stream
        .send(&Data::CcWindowsUpdateRequest(Request::Probe))
        .await
        .ok()?;
    match stream.next_timeout(IPC_TIMEOUT).await.ok()? {
        Some(Data::CcWindowsUpdateReply(Reply::Available)) => Some(stream),
        _ => None,
    }
}

#[tokio::main(flavor = "current_thread")]
pub(crate) async fn try_install(version: &str, confirmed: bool) -> ResultType<bool> {
    let Some(mut stream) = probe_service().await else {
        return Ok(false);
    };
    stream
        .send(&Data::CcWindowsUpdateRequest(Request::Install {
            version: version.to_owned(),
            confirmed,
        }))
        .await?;
    match stream.next_timeout(PREPARE_TIMEOUT).await? {
        Some(Data::CcWindowsUpdateReply(Reply::Started)) => Ok(true),
        Some(Data::CcWindowsUpdateReply(Reply::Rejected)) => Ok(false),
        Some(Data::CcWindowsUpdateReply(Reply::Busy)) => bail!("Windows update service is busy"),
        Some(Data::CcWindowsUpdateReply(Reply::ActiveSessions)) => {
            bail!("An active session was detected or its state could not be checked");
        }
        _ => bail!("Windows update service disconnected during the request"),
    }
}

pub(super) async fn handle(mut stream: ipc::Connection, request: Request) {
    let console = unsafe { WTSGetActiveConsoleSessionId() };
    let (_, peer, session, _) = stream.service_authorization_status_for_session(Some(console));
    let Some(peer) = peer.filter(|_| console != u32::MAX && session == Some(console)) else {
        reply(&mut stream, Reply::Rejected).await;
        return;
    };
    if !cfg!(target_arch = "x86_64")
        || unsafe { is_local_system() } == 0
        || !matches!(request, Request::Probe)
    {
        reply(&mut stream, Reply::Rejected).await;
        return;
    }
    if !reply(&mut stream, Reply::Available).await {
        return;
    }
    let Ok(Some(Data::CcWindowsUpdateRequest(Request::Install { version, confirmed }))) =
        stream.next_timeout(IPC_TIMEOUT).await
    else {
        return;
    };
    if validate_request(&version, current_version()).is_err() {
        reply(&mut stream, Reply::Rejected).await;
        return;
    }

    let result = prepare_async(version, confirmed, console, peer).await;
    match result {
        Ok(mut prepared) => {
            if reply(&mut stream, Reply::Started).await {
                if let Err(err) = prepared.start() {
                    log::error!("Failed to release prepared Windows update: {err:#}");
                    prepared.release_watcher();
                }
            }
        }
        Err(PrepareError::Busy) => {
            reply(&mut stream, Reply::Busy).await;
        }
        Err(PrepareError::ActiveSessions) => {
            reply(&mut stream, Reply::ActiveSessions).await;
        }
        Err(PrepareError::Rejected(err)) => {
            hbb_common::throttled_log!(
                RATE_LIMIT,
                warn,
                "Windows service rejected update: {err:#}"
            );
            reply(&mut stream, Reply::Rejected).await;
        }
    }
}

async fn reply(stream: &mut ipc::Connection, reply: Reply) -> bool {
    matches!(
        tokio::time::timeout(
            Duration::from_millis(IPC_TIMEOUT),
            stream.send(&Data::CcWindowsUpdateReply(reply)),
        )
        .await,
        Ok(Ok(()))
    )
}

enum PrepareError {
    Busy,
    ActiveSessions,
    Rejected(Error),
}

impl From<Error> for PrepareError {
    fn from(error: Error) -> Self {
        Self::Rejected(error)
    }
}

async fn prepare_async(
    version: String,
    confirmed: bool,
    console: u32,
    peer: u32,
) -> Result<Prepared, PrepareError> {
    let lock_name = format!(r"Global\{}-Silent-Update", crate::get_app_name());
    let Some(lock) = create_event(&lock_name, LOCK_ACL)? else {
        return Err(PrepareError::Busy);
    };
    {
        let mut last = LAST_REQUEST.lock().unwrap();
        let now = Instant::now();
        // No update holds the lock, so let the client fall back to the
        // elevated installer instead of reporting a busy service.
        if last.is_some_and(|previous| now.duration_since(previous) < RATE_LIMIT) {
            return Err(PrepareError::Rejected(anyhow!(
                "Silent update was requested less than a minute ago"
            )));
        }
        *last = Some(now);
    }
    let (send, receive) = tokio::sync::oneshot::channel();
    // The SCM must be able to stop the service while its update worker is doing I/O.
    std::thread::Builder::new()
        .name("windows-silent-update".into())
        .spawn(move || {
            let result = prepare(&version, confirmed, console, peer, &lock_name, lock);
            if send.send(result).is_err() {
                log::debug!("Windows update request disconnected before handoff");
            }
        })
        .map_err(Error::from)?;
    receive.await.map_err(Error::from)?
}

fn prepare(
    version: &str,
    confirmed: bool,
    console: u32,
    peer: u32,
    lock_name: &str,
    lock: OwnedHandle,
) -> Result<Prepared, PrepareError> {
    let installed_exe = std::env::current_exe().map_err(Error::from)?;
    let installed = installed_product(&installed_exe)?;
    let system = get_system_executable("")?;
    let root = system.join(r"config\systemprofile");
    sweep_stale_stages(&root, 1, Duration::from_secs(60 * 60));
    let stage = Stage::new(&root)?;
    let package = stage.path.join(PACKAGE);
    download_windows_asset(version, &package, |filename, size| {
        open_cached_msi(console, peer, filename, size)
    })?;
    let candidate = read_identity(&package)?;
    candidate.verify_upgrade(&installed, version)?;
    let shell = system.join(POWERSHELL);
    verify_signature(&shell, &system, &stage.path, &installed_exe, &package)?;

    if console != unsafe { WTSGetActiveConsoleSessionId() } {
        return Err(anyhow!("The active console changed during update preparation").into());
    }

    let event = format!(r"Global\CC-Remote-Update-{}", uuid::Uuid::new_v4());
    let done_name = format!("{event}-done");
    let ready_name = format!("{event}-ready");
    let done = new_event(
        &done_name,
        "O:SYD:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x100000;;;IU)",
    )?;
    let ready = new_event(&ready_name, "O:SYD:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x2;;;IU)")?;
    let install_printer = printer_installed();
    // MSI stops the old service. Both helpers must outlive it.
    let worker = powershell(&shell, &system, &stage.path, SYSTEM_INSTALL)
        .creation_flags((CREATE_NO_WINDOW | CREATE_BREAKAWAY_FROM_JOB).0)
        .env("CC_UPDATE_LOCK", lock_name)
        .env("CC_UPDATE_DONE", &done_name)
        .env("CC_UPDATE_MSI", &package)
        .env("CC_UPDATE_MSIEXEC", system.join("msiexec.exe"))
        .env("CC_UPDATE_SERVICE", crate::get_app_name())
        .env("CC_UPDATE_EXE", &installed_exe)
        .env("CC_UPDATE_RESULT", stage.path.join(RESULT))
        // Per-action timestamps of the last silent update, to see what is slow.
        .env("CC_UPDATE_MSI_LOG", msi_log_path())
        .env("CC_UPDATE_PRINTER", if install_printer { "1" } else { "0" })
        .stdin(Stdio::piped())
        .spawn()
        .map_err(Error::from)?;
    let mut prepared = Prepared {
        worker,
        stage,
        lock,
        done,
        watcher: None,
    };
    wait_ready(&prepared.lock)?;
    let exe = safe_quoted_path(
        installed_exe
            .to_str()
            .ok_or_else(|| anyhow!("Invalid app path"))?,
    )?;
    prepared.watcher = Some(launch_watcher(
        &shell,
        &system,
        console,
        exe,
        peer,
        &done_name,
        &ready_name,
    )?);
    wait_ready(&ready)?;
    if console != unsafe { WTSGetActiveConsoleSessionId() } {
        return Err(anyhow!("The active console changed during update preparation").into());
    }
    if !confirmed
        && !matches!(ipc::get_config("cc-update-idle"), Ok(Some(value)) if value == "true")
    {
        return Err(PrepareError::ActiveSessions);
    }
    log::info!(
        "Prepared Windows update {version}, result log: {}",
        prepared.stage.path.join(RESULT).display()
    );
    Ok(prepared)
}

fn open_cached_msi(console: u32, peer: u32, filename: &str, size: u64) -> Option<File> {
    struct Impersonation;
    impl Drop for Impersonation {
        fn drop(&mut self) {
            if unsafe { RevertToSelf() }.is_err() {
                log::error!("Windows update could not end user impersonation");
                std::process::abort();
            }
        }
    }

    let mut token = HANDLE::default();
    unsafe { WTSQueryUserToken(console, &mut token) }.ok()?;
    let _token = unsafe { OwnedHandle::from_raw_handle(token.0) };
    // Open the console user's cache with that user's rights. Only the verified
    // copy in the private SYSTEM staging directory will be passed to MSI.
    unsafe { ImpersonateLoggedOnUser(token) }.ok()?;
    let _impersonation = Impersonation;
    let roaming = unsafe {
        SHGetKnownFolderPath(&FOLDERID_RoamingAppData, KF_FLAG_DEFAULT, Some(token))
    }
    .ok()?;
    let home = unsafe { roaming.to_string() };
    unsafe { CoTaskMemFree(Some(roaming.0.cast())) };
    let root = PathBuf::from(home.ok()?)
        .join(crate::get_app_name())
        .join("config")
        .join("mydesk-update-cache");
    let prefix = format!("{CACHE_PREFIX}{peer}-");
    for entry in fs::read_dir(root).ok()?.take(128).flatten() {
        let name = entry.file_name();
        if !entry.file_type().is_ok_and(|kind| kind.is_dir())
            || !name
                .to_str()
                .and_then(|name| name.strip_prefix(&prefix))
                .is_some_and(|id| uuid::Uuid::parse_str(id).is_ok())
        {
            continue;
        }
        let Ok(file) = OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ.0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
            .open(entry.path().join(filename))
        else {
            continue;
        };
        if file.metadata().is_ok_and(|metadata| {
            metadata.is_file()
                && metadata.len() == size
                && metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 == 0
        }) {
            return Some(file);
        }
    }
    None
}

/// Overwritten by each silent update; lives in the service's log folder.
fn msi_log_path() -> PathBuf {
    let dir = hbb_common::config::Config::log_path();
    let _ = fs::create_dir_all(&dir);
    dir.join("msi-update.log")
}

fn printer_installed() -> bool {
    use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};
    let app = crate::get_app_name();
    let key = format!(r"Software\Classes\.{}", app.to_lowercase());
    let value: Option<String> = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey(key)
        .and_then(|key| key.get_value(REG_NAME_INSTALL_PRINTER))
        .ok();
    value.as_deref() != Some("0")
        && remote_printer::is_rd_printer_installed(&app).unwrap_or_else(|err| {
            log::warn!(
                "Failed to check printer installation status: {err}; skipping printer installation"
            );
            false
        })
}

struct Prepared {
    worker: Child,
    stage: Stage,
    lock: OwnedHandle,
    done: OwnedHandle,
    watcher: Option<OwnedHandle>,
}

impl Prepared {
    fn start(&mut self) -> ResultType<()> {
        let mut input = self
            .worker
            .stdin
            .take()
            .ok_or_else(|| anyhow!("Missing update start pipe"))?;
        // Once the child can receive "install", it owns MSI cleanup even if this service stops.
        input.write_all(b"install\r\n")?;
        self.stage.handed_off = true;
        Ok(())
    }

    fn release_watcher(&mut self) {
        if let Err(err) = unsafe { SetEvent(HANDLE(self.done.as_raw_handle())) } {
            log::warn!("Failed to notify the Windows update watcher: {err}");
            return;
        }
        drop(self.watcher.take());
    }
}

impl Drop for Prepared {
    fn drop(&mut self) {
        if !self.stage.handed_off {
            stop_worker(&mut self.worker);
            if let Some(watcher) = &self.watcher {
                if let Err(err) = unsafe { TerminateProcess(HANDLE(watcher.as_raw_handle()), 1) } {
                    log::debug!("Windows update watcher cancellation: {err}");
                }
            }
        }
    }
}

fn stop_worker(child: &mut Child) {
    drop(child.stdin.take());
    if let Err(err) = child.kill() {
        log::debug!("Windows update worker cancellation: {err}");
    }
    if let Err(err) = child.wait() {
        log::warn!("Failed to wait for cancelled Windows update worker: {err}");
    }
}

struct Stage {
    path: PathBuf,
    handed_off: bool,
}

impl Stage {
    fn new(root: &Path) -> ResultType<Self> {
        let _parents = plain_directories(root)?;
        let path = root.join(format!(
            "{}-update-{}",
            crate::get_app_name(),
            uuid::Uuid::new_v4()
        ));
        with_attributes(STAGING_ACL, |attributes| {
            unsafe { CreateDirectoryW(&HSTRING::from(path.as_path()), Some(attributes)) }?;
            Ok(())
        })?;
        Ok(Self {
            path,
            handed_off: false,
        })
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if self.handed_off {
            return;
        }
        for file in [PACKAGE, RESULT] {
            if let Err(err) = fs::remove_file(self.path.join(file)) {
                if err.kind() != io::ErrorKind::NotFound {
                    log::warn!("Failed to remove staged Windows update {file}: {err}");
                }
            }
        }
        if let Err(err) = fs::remove_dir(&self.path) {
            log::warn!("Failed to remove Windows update staging directory: {err}");
        }
    }
}

fn sweep_stale_stages(root: &Path, keep_newest: usize, min_age: Duration) {
    #[cfg(windows)]
    let _parents = match plain_directories(root) {
        Ok(parents) => parents,
        Err(err) => {
            log::warn!(
                "Failed to check Windows update staging root {}: {err}",
                root.display()
            );
            return;
        }
    };
    let entries = match fs::read_dir(root) {
        Ok(entries) => entries,
        Err(err) => {
            log::warn!(
                "Failed to read Windows update staging root {}: {err}",
                root.display()
            );
            return;
        }
    };
    let now = SystemTime::now();
    let prefix = format!("{}-update-", crate::get_app_name());
    let mut stages = Vec::new();
    for entry in entries {
        let entry = match entry {
            Ok(entry) => entry,
            Err(err) => {
                hbb_common::throttled_log!(
                    RATE_LIMIT,
                    warn,
                    "Failed to read Windows update staging entry: {err}"
                );
                continue;
            }
        };
        if !entry
            .file_name()
            .to_str()
            .and_then(|name| name.strip_prefix(&prefix))
            .is_some_and(|uuid| uuid.len() == 36 && uuid::Uuid::parse_str(uuid).is_ok())
        {
            continue;
        }
        let path = entry.path();
        match stage_modified(&path) {
            Ok(Some(modified)) if now.duration_since(modified).is_ok_and(|age| age > min_age) => {
                stages.push((modified, path));
            }
            Ok(_) => {}
            Err(err) => hbb_common::throttled_log!(
                RATE_LIMIT,
                warn,
                "Failed to inspect Windows update staging directory {}: {err}",
                path.display()
            ),
        }
    }
    stages.sort_unstable_by(|a, b| b.cmp(a));
    for (modified, path) in stages.into_iter().skip(keep_newest) {
        if let Err(err) = remove_stale_stage(&path, modified) {
            hbb_common::throttled_log!(
                RATE_LIMIT,
                warn,
                "Failed to clean Windows update staging directory {}: {err}",
                path.display()
            );
        }
    }
}

fn stage_modified(path: &Path) -> io::Result<Option<SystemTime>> {
    let metadata = fs::symlink_metadata(path)?;
    if metadata.is_dir() && !is_stage_link(&metadata) {
        return metadata.modified().map(Some);
    }
    Ok(None)
}

fn is_stage_link(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0
    }
    #[cfg(not(windows))]
    {
        metadata.file_type().is_symlink()
    }
}

fn remove_stale_stage(path: &Path, modified: SystemTime) -> ResultType<()> {
    {
        // Keep the directory from being replaced while opening paths inside it.
        #[cfg(windows)]
        let _directory = plain_directories(path)?;
        if stage_modified(path)? != Some(modified) {
            return Ok(());
        }
        for name in [PACKAGE, RESULT] {
            let file = path.join(name);
            match fs::symlink_metadata(&file) {
                Ok(metadata) if metadata.is_file() && !is_stage_link(&metadata) => {
                    fs::remove_file(file)?;
                }
                Ok(_) => {}
                Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                Err(err) => return Err(err.into()),
            }
        }
    }
    fs::remove_dir(path)?;
    Ok(())
}

fn plain_directories(path: &Path) -> ResultType<Vec<File>> {
    let mut components = path.components();
    let (Some(Component::Prefix(prefix)), Some(Component::RootDir)) =
        (components.next(), components.next())
    else {
        bail!("Expected a local Windows path");
    };
    if !matches!(prefix.kind(), Prefix::Disk(_)) {
        bail!("Expected a local Windows drive");
    }
    let mut current = PathBuf::from(prefix.as_os_str());
    current.push(r"\");
    let mut handles = Vec::new();
    for component in std::iter::once(None).chain(components.map(Some)) {
        match component {
            Some(Component::Normal(name)) => current.push(name),
            Some(_) => bail!("Invalid Windows update directory"),
            None => {}
        }
        let handle = OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ.0)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0 | FILE_FLAG_OPEN_REPARSE_POINT.0)
            .open(&current)?;
        let metadata = handle.metadata()?;
        if !metadata.is_dir() || metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
            bail!(
                "Windows update directory is a reparse point: {}",
                current.display()
            );
        }
        handles.push(handle);
    }
    Ok(handles)
}

fn with_attributes<T>(
    sddl: &str,
    operation: impl FnOnce(&SECURITY_ATTRIBUTES) -> ResultType<T>,
) -> ResultType<T> {
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            &HSTRING::from(sddl),
            SDDL_REVISION_1,
            &mut descriptor,
            None,
        )?;
    }
    let _descriptor = unsafe { windows::core::Owned::new(HLOCAL(descriptor.0)) };
    operation(&SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.0,
        bInheritHandle: false.into(),
    })
}

fn create_event(name: &str, sddl: &str) -> ResultType<Option<OwnedHandle>> {
    with_attributes(sddl, |attributes| {
        let name = HSTRING::from(name);
        let raw = unsafe { CreateEventW(Some(attributes), true, false, &name) }?;
        let already_exists = unsafe { GetLastError() } == ERROR_ALREADY_EXISTS;
        let event = unsafe { OwnedHandle::from_raw_handle(raw.0) };
        Ok((!already_exists).then_some(event))
    })
}

fn new_event(name: &str, sddl: &str) -> ResultType<OwnedHandle> {
    create_event(name, sddl)?.ok_or_else(|| anyhow!("Windows update event already exists"))
}

fn wait_ready(event: &OwnedHandle) -> ResultType<()> {
    if unsafe { WaitForSingleObject(HANDLE(event.as_raw_handle()), 15_000) } != WAIT_OBJECT_0 {
        bail!("Windows update helper did not become ready");
    }
    Ok(())
}

fn installed_product(exe: &Path) -> ResultType<MsiIdentity> {
    if !is_cur_exe_the_installed() || !is_msi_installed()? {
        bail!("The running Windows service is not an installed MSI product");
    }
    let (subkey, _, _, _) = get_install_info();
    let code = get_msi_product_code(&subkey, Some(true))?
        .ok_or_else(|| anyhow!("Installed product has no MSI product code"))?;
    let mut buffer = [0u16; 1024];
    let mut size = buffer.len() as u32;
    msi_result(
        unsafe {
            MsiGetProductInfoExW(
                &HSTRING::from(&code),
                PCWSTR::null(),
                MSIINSTALLCONTEXT_MACHINE,
                w!("LocalPackage"),
                Some(PWSTR(buffer.as_mut_ptr())),
                Some(&mut size),
            )
        },
        "find the installed package",
    )?;
    let cached = PathBuf::from(String::from_utf16(&buffer[..size as usize])?);
    let windows = get_system_executable("")?;
    let cache_dir = windows
        .parent()
        .ok_or_else(|| anyhow!("Missing Windows directory"))?
        .join("Installer");
    let cached_dir = cached
        .parent()
        .and_then(Path::to_str)
        .ok_or_else(|| anyhow!("Invalid MSI cache path"))?;
    if !cached_dir.eq_ignore_ascii_case(cache_dir.to_str().unwrap_or_default()) {
        bail!("Installed MSI is outside the Windows Installer cache");
    }
    let _parents = plain_directories(&cache_dir)?;
    let meta = fs::symlink_metadata(&cached)?;
    if !meta.is_file() || meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
        bail!("Installed MSI cache entry is not a regular file");
    }
    let identity = read_identity(&cached)?;
    // The branded MSI's ProductName is the display name (custom/brand.toml).
    let app = crate::get_app_name();
    let name_ok = identity.name == app || (app == "CC-Remote" && identity.name == "CC远程");
    if !name_ok
        || identity.product_code != code.parse::<uuid::Uuid>()?
    {
        bail!("Cached MSI does not match the registered product");
    }

    // T103's MSI carries the previous exact install folder through its AppSearch.
    use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};
    let app = crate::get_app_name();
    let location: String = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey(format!(r"Software\Classes\.{}", app.to_lowercase()))?
        .get_value("INSTALLFOLDER")?;
    let expected = Path::new(&location).join(format!("{app}.exe"));
    if !expected
        .to_str()
        .zip(exe.to_str())
        .is_some_and(|(a, b)| a.eq_ignore_ascii_case(b))
    {
        bail!("Registered MSI install folder does not match the service");
    }
    Ok(identity)
}

struct MsiHandle(MSIHANDLE);

impl Drop for MsiHandle {
    fn drop(&mut self) {
        let result = unsafe { MsiCloseHandle(self.0) };
        if result != 0 {
            log::warn!("Failed to close MSI handle: {result}");
        }
    }
}

fn msi_result(code: u32, action: &str) -> ResultType<()> {
    if code != 0 {
        bail!("Windows Installer could not {action}: {code}");
    }
    Ok(())
}

fn read_identity(path: &Path) -> ResultType<MsiIdentity> {
    let mut database = MSIHANDLE::default();
    msi_result(
        unsafe { MsiOpenDatabaseW(&HSTRING::from(path), MSIDBOPEN_READONLY, &mut database) },
        "open the MSI database",
    )?;
    let database = MsiHandle(database);
    MsiIdentity::parse(
        msi_property(
            &database,
            w!("SELECT `Value` FROM `Property` WHERE `Property` = 'ProductName'"),
        )?,
        &msi_property(
            &database,
            w!("SELECT `Value` FROM `Property` WHERE `Property` = 'UpgradeCode'"),
        )?,
        &msi_property(
            &database,
            w!("SELECT `Value` FROM `Property` WHERE `Property` = 'ProductCode'"),
        )?,
        &msi_property(
            &database,
            w!("SELECT `Value` FROM `Property` WHERE `Property` = 'ProductVersion'"),
        )?,
    )
}

fn msi_property(database: &MsiHandle, query: PCWSTR) -> ResultType<String> {
    let mut view = MSIHANDLE::default();
    msi_result(
        unsafe { MsiDatabaseOpenViewW(database.0, query, &mut view) },
        "open an MSI property view",
    )?;
    let view = MsiHandle(view);
    msi_result(
        unsafe { MsiViewExecute(view.0, MSIHANDLE::default()) },
        "query an MSI property",
    )?;
    let mut record = MSIHANDLE::default();
    msi_result(
        unsafe { MsiViewFetch(view.0, &mut record) },
        "read an MSI property",
    )?;
    let record = MsiHandle(record);
    let mut buffer = [0u16; 512];
    let mut size = buffer.len() as u32;
    msi_result(
        unsafe {
            MsiRecordGetStringW(
                record.0,
                1,
                Some(PWSTR(buffer.as_mut_ptr())),
                Some(&mut size),
            )
        },
        "read the MSI property value",
    )?;
    Ok(String::from_utf16(&buffer[..size as usize])?)
}

fn powershell(shell: &Path, system: &Path, stage: &Path, script: &str) -> Command {
    let mut command = Command::new(shell);
    command
        .args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-EncodedCommand",
        ])
        .arg(super::verified_update::cc::encoded(script))
        .env("PATH", system)
        .env("PSModulePath", shell.with_file_name("Modules"))
        .env("TEMP", stage)
        .env("TMP", stage)
        .current_dir(system)
        .creation_flags(CREATE_NO_WINDOW.0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    command
}

fn verify_signature(
    shell: &Path,
    system: &Path,
    stage: &Path,
    exe: &Path,
    msi: &Path,
) -> ResultType<()> {
    let image = OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ.0)
        .open(exe)?;
    let mut certificates = 0;
    // A malformed embedded signature can be reported as NotSigned by WinVerifyTrust.
    unsafe {
        ImageEnumerateCertificates(
            HANDLE(image.as_raw_handle()),
            CERT_SECTION_TYPE_ANY as u16,
            &mut certificates,
            None,
        )
    }?;
    let mut verifier = powershell(shell, system, stage, VERIFY_SIGNATURE)
        .env("CC_UPDATE_EXE", exe)
        .env("CC_UPDATE_MSI", msi)
        .env("CC_UPDATE_EXE_CERTIFICATES", certificates.to_string())
        .spawn()?;
    if unsafe { WaitForSingleObject(HANDLE(verifier.as_raw_handle()), 45_000) } != WAIT_OBJECT_0 {
        stop_worker(&mut verifier);
        bail!("Windows Authenticode verification did not finish");
    }
    let status = verifier.wait()?;
    if !status.success() {
        bail!("Windows update failed Authenticode verification: {status}");
    }
    Ok(())
}

fn launch_watcher(
    shell: &Path,
    system: &Path,
    console: u32,
    exe: &str,
    pid: u32,
    done: &str,
    ready: &str,
) -> ResultType<OwnedHandle> {
    use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};

    // Base64 keeps path characters (including Unicode PowerShell quotes) out of script syntax.
    let exe = STANDARD.encode(exe);
    let script = format!(
        "$exe = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{exe}'))\n\
        $oldPid = {pid}\n$doneName = '{done}'\n$readyName = '{ready}'\n{WATCH_INSTALL}"
    );
    let shell_string = safe_quoted_path(
        shell
            .to_str()
            .ok_or_else(|| anyhow!("Invalid PowerShell path"))?,
    )?;
    let args = format!(
        "\"{shell_string}\" -NoLogo -NoProfile -NonInteractive -EncodedCommand {}",
        super::verified_update::cc::encoded(&script),
    );
    let mut args = super::wide_string(&args);
    let mut token = HANDLE::default();
    unsafe { WTSQueryUserToken(console, &mut token) }?;
    let _token = unsafe { OwnedHandle::from_raw_handle(token.0) };
    let mut env = std::ptr::null_mut();
    unsafe { CreateEnvironmentBlock(&mut env, Some(token), false) }?;
    let mut desktop = super::wide_string(r"winsta0\default");
    let startup = STARTUPINFOW {
        cb: std::mem::size_of::<STARTUPINFOW>() as u32,
        lpDesktop: PWSTR(desktop.as_mut_ptr()),
        ..Default::default()
    };
    let mut process = PROCESS_INFORMATION::default();
    let result = unsafe {
        CreateProcessAsUserW(
            Some(token),
            &HSTRING::from(shell),
            Some(PWSTR(args.as_mut_ptr())),
            None,
            None,
            false,
            CREATE_NO_WINDOW | CREATE_BREAKAWAY_FROM_JOB | CREATE_UNICODE_ENVIRONMENT,
            Some(env),
            &HSTRING::from(system),
            &startup,
            &mut process,
        )
    };
    if let Err(err) = unsafe { DestroyEnvironmentBlock(env) } {
        log::warn!("Failed to release Windows console environment: {err}");
    }
    result?;
    let _thread = unsafe { OwnedHandle::from_raw_handle(process.hThread.0) };
    Ok(unsafe { OwnedHandle::from_raw_handle(process.hProcess.0) })
}

const VERIFY_SIGNATURE: &str = r#"
$ErrorActionPreference = 'Stop'
$exe = Get-AuthenticodeSignature -LiteralPath $env:CC_UPDATE_EXE
if ($exe.Status -eq 'NotSigned' -and !$exe.SignerCertificate -and
    $env:CC_UPDATE_EXE_CERTIFICATES -eq '0') { exit 0 }
if ($exe.Status -ne 'Valid' -or !$exe.SignerCertificate) { exit 1 }
$msi = Get-AuthenticodeSignature -LiteralPath $env:CC_UPDATE_MSI
if ($msi.Status -ne 'Valid' -or !$msi.SignerCertificate) { exit 1 }
if ([Convert]::ToBase64String($exe.SignerCertificate.RawData) -cne
    [Convert]::ToBase64String($msi.SignerCertificate.RawData)) { exit 1 }
exit 0
"#;

const SYSTEM_INSTALL: &str = r#"
$ErrorActionPreference = 'Stop'
$lock = [Threading.EventWaitHandle]::OpenExisting($env:CC_UPDATE_LOCK)
$done = [Threading.EventWaitHandle]::OpenExisting($env:CC_UPDATE_DONE)

function Restore-Service {
    $name = $env:CC_UPDATE_SERVICE
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        try {
            $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
            if (!$svc) {
                $binary = '"' + $env:CC_UPDATE_EXE + '" --service'
                $svc = New-Service -Name $name -BinaryPathName $binary -DisplayName "$name Service" -StartupType Automatic
            }
            if ($svc.Status -eq 'Stopped') { Start-Service -InputObject $svc }
            if ($svc.Status -eq 'Running') { return }
        } catch {
            $failure = $_
        } finally {
            if ($svc) { $svc.Dispose() }
        }
        Start-Sleep -Seconds 1
    }
    throw "Could not restore $name after MSI failure: $failure"
}

try {
    [void]$lock.Set()
    if ([Console]::ReadLine() -cne 'install') { exit 1 }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $env:CC_UPDATE_MSIEXEC
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Arguments = '/i "' + $env:CC_UPDATE_MSI + '" /qn LAUNCH_TRAY_APP=N CC_KEEP_SERVICE=1 REBOOT=ReallySuppress /norestart'
    if ($env:CC_UPDATE_PRINTER -eq '0') { $start.Arguments += ' INSTALLPRINTER=0' }
    if ($env:CC_UPDATE_MSI_LOG) { $start.Arguments += ' /l* "' + $env:CC_UPDATE_MSI_LOG + '"' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $msi = [Diagnostics.Process]::Start($start)
    $msi.WaitForExit()
    $code = $msi.ExitCode
    [IO.File]::WriteAllText($env:CC_UPDATE_RESULT, "msiexec exit code: $code, $($clock.ElapsedMilliseconds) ms")
    if ($code -notin 0, 1641, 3010) {
        # The old MSI's stop/delete action can leave the service missing after rollback.
        if ([IO.File]::Exists($env:CC_UPDATE_EXE)) { Restore-Service }
    }
} catch {
    [IO.File]::AppendAllText($env:CC_UPDATE_RESULT, [Environment]::NewLine + $_.ToString())
} finally {
    try { [IO.File]::Delete($env:CC_UPDATE_MSI) }
    finally { [void]$done.Set() }
}
"#;

const WATCH_INSTALL: &str = r#"
$ErrorActionPreference = 'Stop'
$done = [Threading.EventWaitHandle]::OpenExisting($doneName, 'Synchronize')
$ready = [Threading.EventWaitHandle]::OpenExisting($readyName, 'Modify')
$old = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
if ($old) { $null = $old.Handle }
[void]$ready.Set()
if (!$done.WaitOne(1200000)) { exit 1 }
if ($old -and !$old.WaitForExit(15000)) { exit 1 }
$directory = [IO.Path]::GetDirectoryName($exe)
Start-Process -FilePath $exe -WorkingDirectory $directory
Start-Process -FilePath $exe -WorkingDirectory $directory -ArgumentList '--tray'
"#;

#[cfg(test)]
mod stage_sweep_tests {
    use super::*;

    fn temp_root() -> PathBuf {
        let root = std::env::temp_dir().join(format!("cc-update-sweep-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&root).unwrap();
        root
    }

    fn stage_name() -> String {
        format!("{}-update-{}", crate::get_app_name(), uuid::Uuid::new_v4())
    }

    fn stage(root: &Path, age: Duration) -> PathBuf {
        let path = root.join(stage_name());
        fs::create_dir(&path).unwrap();
        fs::write(path.join(PACKAGE), b"msi").unwrap();
        fs::write(path.join(RESULT), b"result").unwrap();
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(windows)]
        options
            .access_mode(windows::Win32::Storage::FileSystem::FILE_WRITE_ATTRIBUTES.0)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0);
        options
            .open(&path)
            .unwrap()
            .set_times(fs::FileTimes::new().set_modified(SystemTime::now() - age))
            .unwrap();
        path
    }

    #[test]
    fn keeps_the_newest_stale_stage_and_young_stages() {
        let root = temp_root();
        let hour = Duration::from_secs(60 * 60);
        let newest_stale = stage(&root, hour * 2);
        let oldest = stage(&root, hour * 3);
        let young = stage(&root, Duration::ZERO);

        sweep_stale_stages(&root, 1, hour);

        assert!(!oldest.exists());
        for kept in [newest_stale, young] {
            assert!(kept.join(PACKAGE).is_file());
            assert!(kept.join(RESULT).is_file());
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn leaves_unrelated_entries_and_unexpected_contents() {
        let root = temp_root();
        let non_uuid = root.join(format!(
            "{}-update-zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz",
            crate::get_app_name()
        ));
        let suffixed = root.join(format!("{}-extra", stage_name()));
        let other_app = root.join(format!("other-app-update-{}", uuid::Uuid::new_v4()));
        for path in [&non_uuid, &suffixed, &other_app] {
            fs::create_dir(path).unwrap();
        }
        let file = root.join(stage_name());
        fs::write(&file, b"other file").unwrap();
        let clean = stage(&root, Duration::from_secs(10));
        let mixed = stage(&root, Duration::from_secs(10));
        let extra = mixed.join("unexpected");
        fs::write(&extra, b"keep").unwrap();

        sweep_stale_stages(&root, 0, Duration::ZERO);

        assert!(!clean.exists());
        assert!(non_uuid.is_dir());
        assert!(suffixed.is_dir());
        assert!(other_app.is_dir());
        assert!(file.is_file());
        assert_eq!(fs::read(extra).unwrap(), b"keep");
        assert!(!mixed.join(PACKAGE).exists());
        assert!(!mixed.join(RESULT).exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn skips_symlinked_stages_and_files() {
        use std::os::unix::fs::symlink;

        let root = temp_root();
        let target = root.join("unrelated");
        fs::create_dir(&target).unwrap();
        fs::write(target.join(PACKAGE), b"keep").unwrap();
        let linked_stage = root.join(stage_name());
        symlink(&target, &linked_stage).unwrap();
        let stage = stage(&root, Duration::from_secs(10));
        let linked_file = stage.join(PACKAGE);
        fs::remove_file(&linked_file).unwrap();
        symlink(target.join(PACKAGE), &linked_file).unwrap();

        sweep_stale_stages(&root, 0, Duration::ZERO);

        assert_eq!(fs::read_link(linked_stage).unwrap(), target);
        assert_eq!(fs::read_link(linked_file).unwrap(), target.join(PACKAGE));
        assert_eq!(fs::read(target.join(PACKAGE)).unwrap(), b"keep");
        assert!(!stage.join(RESULT).exists());
        fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_properties_from_an_msi_database_fixture() {
        let root = std::env::temp_dir().join(format!("cc-update-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&root).unwrap();
        let path = root.join("fixture.msi");
        let mut database = MSIHANDLE::default();
        assert_eq!(
            unsafe {
                MsiOpenDatabaseW(
                    &HSTRING::from(path.as_path()),
                    MSIDBOPEN_CREATE,
                    &mut database,
                )
            },
            0
        );
        let database = MsiHandle(database);
        fs::write(
            root.join("Property.idt"),
            concat!(
                "Property\tValue\r\ns72\tl0\r\nProperty\tProperty\r\n",
                "ProductName\tCC-Remote\r\n",
                "UpgradeCode\t{D1111111-2222-3333-4444-555555555555}\r\n",
                "ProductCode\t{B1111111-2222-3333-4444-555555555555}\r\n",
                "ProductVersion\t1.5.3.12\r\n",
            ),
        )
        .unwrap();
        let folder = HSTRING::from(root.as_path());
        assert_eq!(
            unsafe { MsiDatabaseImportW(database.0, &folder, w!("Property.idt")) },
            0
        );
        assert_eq!(unsafe { MsiDatabaseCommit(database.0) }, 0);
        drop(database);

        let installed = MsiIdentity::parse(
            "CC-Remote".into(),
            "{D1111111-2222-3333-4444-555555555555}",
            "{A1111111-2222-3333-4444-555555555555}",
            "1.5.3.9",
        )
        .unwrap();
        let msi = read_identity(&path).unwrap();
        assert!(msi.verify_upgrade(&installed, "1.5.3+12").is_ok());
        assert!(msi.verify_upgrade(&installed, "1.5.3+11").is_err());
        assert!(plain_directories(&path).is_err());
        fs::remove_dir_all(root).unwrap();
    }
}
