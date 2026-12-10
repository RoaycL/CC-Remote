use super::download::verify_file_sha256;
use hbb_common::{
    bail, config::Config, log,
    sysinfo::{Pid, System},
    ResultType,
};
use reqwest::{
    blocking::{Client, ClientBuilder},
    header,
    redirect::Policy,
    StatusCode,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};

const REPOSITORY: &str = "https://github.com/RoaycL/CC-Remote/releases/download/";
const LATEST: &str = "https://github.com/RoaycL/CC-Remote/releases/latest/download/latest.json";
const MANIFEST_LIMIT: u64 = 1024 * 1024;
const ASSET_LIMIT: u64 = 1024 * 1024 * 1024;

#[derive(Deserialize, Serialize)]
struct Release {
    version: String,
    notes: String,
    /// Notes of earlier builds, so a client several builds behind sees
    /// every version it skips. Absent in manifests before 1.5.5.
    #[serde(default)]
    history: Vec<HistoryEntry>,
    published_at: String,
    assets: HashMap<String, Asset>,
}

#[derive(Deserialize, Serialize)]
struct HistoryEntry {
    version: String,
    notes: String,
}

#[derive(Deserialize, Serialize, PartialEq)]
struct Asset {
    url: String,
    sha256: String,
    size: u64,
}

fn number(part: Option<&str>) -> ResultType<&str> {
    match part {
        Some(part)
            if !part.is_empty()
                && part.bytes().all(|b| b.is_ascii_digit())
                && (part.len() == 1 || !part.starts_with('0')) =>
        {
            Ok(part)
        }
        _ => bail!("Invalid release version"),
    }
}

pub(crate) fn version(value: &str) -> ResultType<(u16, u16, u16, u64)> {
    let (base, build) = value.split_once('+').unwrap_or((value, "0"));
    let mut components = base.split('.');
    let major = number(components.next())?.parse()?;
    let minor = number(components.next())?.parse()?;
    let patch = number(components.next())?.parse()?;
    if components.next().is_some() {
        bail!("Invalid release version");
    }
    Ok((major, minor, patch, number(Some(build))?.parse()?))
}

pub(crate) fn enabled() -> bool {
    true
}

pub(crate) fn refresh_legacy_check() -> ResultType<()> {
    // The legacy scheduler must not hand this release to its upstream installer.
    crate::common::SOFTWARE_UPDATE_URL.lock().unwrap().clear();
    check_release().map(|_| ())
}

#[cfg(target_os = "macos")]
pub(crate) fn cleanup_installed_download(path: &Path) {
    remove_download(path);
}

pub(crate) fn current_version() -> &'static str {
    option_env!("CC_REMOTE_VERSION").unwrap_or(crate::VERSION)
}

fn asset_filename<'a>(raw: &'a str, release: &str, extension: &str) -> ResultType<&'a str> {
    let Some((tag, filename)) = raw.strip_prefix(REPOSITORY).and_then(|p| p.split_once('/')) else {
        bail!("Invalid release asset URL");
    };
    if tag != release_tag(release)?
        || filename.is_empty()
        || !filename.ends_with(extension)
        || !filename
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(&b))
    {
        bail!("Invalid release asset URL");
    }
    Ok(filename)
}

fn release_tag(release: &str) -> ResultType<String> {
    let (major, minor, patch, build) = version(release)?;
    if build == 0 {
        bail!("Release manifest has no CI build number");
    }
    Ok(format!("v{major}.{minor}.{patch}-b{build}"))
}

fn target(os: &str, arch: &str) -> Option<(&'static str, &'static str)> {
    match (os, arch) {
        ("windows", "x86_64") => Some(("windows-x64", ".msi")),
        ("macos", "aarch64") => Some(("macos-arm64", ".dmg")),
        ("linux", "x86_64") => Some(("linux-x64", ".deb")),
        _ => None,
    }
}

impl Release {
    fn parse(bytes: &[u8]) -> ResultType<Self> {
        let release: Self = serde_json::from_slice(bytes)?;
        chrono::DateTime::parse_from_rfc3339(&release.published_at)?;
        for (os, arch) in [
            ("windows", "x86_64"),
            ("macos", "aarch64"),
            ("linux", "x86_64"),
        ] {
            release.asset(os, arch)?;
        }
        Ok(release)
    }

    fn asset(&self, os: &str, arch: &str) -> ResultType<(&Asset, &str)> {
        let Some((key, extension)) = target(os, arch) else {
            bail!("Unsupported update platform");
        };
        let Some(asset) = self.assets.get(key) else {
            bail!("Release asset is missing for {key}");
        };
        let filename = asset_filename(&asset.url, &self.version, extension)?;
        if asset.size == 0
            || asset.size > ASSET_LIMIT
            || asset.sha256.len() != 64
            || !asset.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            bail!("Invalid release asset size or digest for {key}");
        }
        Ok((asset, filename))
    }

    fn is_newer_than(&self, current: &str) -> ResultType<bool> {
        Ok(version(&self.version)? > version(current)?)
    }

    /// Release notes from the build after `current` up to this release,
    /// newest first, each under a version heading. A single skipped
    /// version keeps the plain notes.
    fn notes_since(&self, current: &str) -> String {
        let (Ok(latest), Ok(current)) = (version(&self.version), version(current)) else {
            return self.notes.clone();
        };
        let mut earlier: Vec<_> = self
            .history
            .iter()
            .filter_map(|entry| {
                let key = version(&entry.version).ok()?;
                (key > current && key < latest && !entry.notes.trim().is_empty())
                    .then(|| (key, entry))
            })
            .collect();
        if earlier.is_empty() {
            return self.notes.clone();
        }
        earlier.sort_by(|a, b| b.0.cmp(&a.0));
        earlier.dedup_by(|a, b| a.0 == b.0);
        let mut notes = format!("## V{}\n{}", self.version, self.notes.trim());
        for (_, entry) in earlier {
            notes.push_str(&format!("\n\n## V{}\n{}", entry.version, entry.notes.trim()));
        }
        notes
    }
}

fn client_builder() -> ClientBuilder {
    Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .redirect(Policy::custom(|attempt| {
            let url = attempt.url();
            let host_allowed = match url.host_str() {
                Some("github.com") => url
                    .as_str()
                    .get(..REPOSITORY.len())
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case(REPOSITORY)),
                Some("release-assets.githubusercontent.com" | "objects.githubusercontent.com") => {
                    true
                }
                _ => false,
            };
            if attempt.previous().len() < 5
                && host_allowed
                && url.scheme() == "https"
                && url.port().is_none()
                && url.username().is_empty()
                && url.password().is_none()
            {
                attempt.follow()
            } else {
                attempt.error("Update redirect is outside GitHub releases")
            }
        }))
}

fn asset_client() -> ResultType<Client> {
    // The blocking client's timeout applies independently to send() and each Read.
    Ok(client_builder()
        .timeout(Duration::from_secs(30))
        .no_gzip()
        .no_zstd()
        .build()?)
}

fn check_release() -> ResultType<Option<Release>> {
    fetch_release(client_builder())
}

fn fetch_release(builder: ClientBuilder) -> ResultType<Option<Release>> {
    let response = builder
        .build()?
        .get(LATEST)
        .timeout(Duration::from_secs(20))
        .send()?;
    if response.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    let mut bytes = Vec::new();
    response
        .error_for_status()?
        .take(MANIFEST_LIMIT + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MANIFEST_LIMIT {
        bail!("Release manifest is too large");
    }
    Ok(Some(Release::parse(&bytes)?))
}

#[cfg(any(target_os = "windows", test))]
pub(crate) mod windows_validation {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_update_validation.rs"));
}

#[cfg(any(target_os = "windows", test))]
fn write_windows_asset(reader: impl Read, asset: &Asset, path: &Path) -> ResultType<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)?;
    let copied = io::copy(&mut reader.take(asset.size + 1), &mut file)?;
    drop(file);
    if copied != asset.size || !verified(path, asset) {
        bail!("Update size or SHA256 mismatch");
    }
    Ok(())
}

#[cfg(target_os = "windows")]
pub(crate) fn download_windows_asset(
    requested: &str,
    path: &Path,
    open_cached: impl FnOnce(&str, u64) -> Option<fs::File>,
) -> ResultType<()> {
    struct TimedDownload(reqwest::blocking::Response, std::time::Instant);

    impl Read for TimedDownload {
        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
            if std::time::Instant::now() >= self.1 {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "Windows update download",
                ));
            }
            self.0.read(bytes)
        }
    }

    let release = fetch_release(client_builder().no_proxy())?
        .ok_or_else(|| hbb_common::anyhow::anyhow!("No Windows release available"))?;
    if release.version != requested || !release.is_newer_than(current_version())? {
        bail!("The requested release is no longer the latest newer build");
    }
    let (asset, filename) = release.asset("windows", "x86_64")?;
    if let Some(cached) = open_cached(filename, asset.size) {
        match write_windows_asset(cached, asset, path) {
            Ok(()) => return Ok(()),
            Err(error) => {
                log::debug!("Windows update cache could not be reused: {error:#}");
                match fs::remove_file(path) {
                    Ok(()) => {}
                    Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                    Err(err) => return Err(err.into()),
                }
            }
        }
    }
    let response = client_builder()
        .no_proxy()
        .timeout(Duration::from_secs(30))
        .no_gzip()
        .no_zstd()
        .build()?
        .get(&asset.url)
        .header(header::ACCEPT_ENCODING, "identity")
        .send()?;
    if response.status() != StatusCode::OK
        || response
            .content_length()
            .is_some_and(|len| len != asset.size)
    {
        bail!("Unexpected Windows update response");
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(600);
    write_windows_asset(TimedDownload(response, deadline), asset, path)
}

#[derive(Default)]
struct State {
    release: Option<Release>,
    cache_path: Option<PathBuf>,
    last_download: u64,
    cleaned_at_startup: bool,
}

static STATE: Mutex<State> = Mutex::new(State {
    release: None,
    cache_path: None,
    last_download: 0,
    cleaned_at_startup: false,
});
static DOWNLOADED_BYTES: AtomicU64 = AtomicU64::new(0);
static CANCELLED: AtomicU64 = AtomicU64::new(0);

struct Download<R>(R, u64);

impl<R: Read> Read for Download<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if CANCELLED.load(Ordering::Relaxed) >= self.1 {
            return Err(io::Error::new(
                io::ErrorKind::Other,
                "Update download cancelled",
            ));
        }
        let count = self.0.read(buffer)?;
        DOWNLOADED_BYTES.fetch_add(count as u64, Ordering::Relaxed);
        Ok(count)
    }
}

fn remove_download(path: &Path) {
    super::remove_update_file(path);
    if let Some(directory) = path.parent() {
        if let Err(err) = fs::remove_dir(directory) {
            log::warn!("Failed to remove update directory: {err}");
        }
    }
}

pub(crate) const CACHE_PREFIX: &str = "mydesk-update-";
const OPERATION_LOCK: &str = "mydesk-update-operation.lock";

fn cache_root() -> io::Result<PathBuf> {
    let path = Config::path("mydesk-update-cache");
    if !path.is_absolute() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "missing update cache directory",
        ));
    }
    fs::create_dir_all(&path)?;
    Ok(path)
}

fn new_cache_path(root: &Path, filename: &str) -> io::Result<PathBuf> {
    let directory = root.join(format!(
        "{CACHE_PREFIX}{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&directory)?;
    Ok(directory.join(filename))
}

fn verified(path: &Path, asset: &Asset) -> bool {
    fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file() && meta.len() == asset.size)
        && verify_file_sha256(path, &asset.sha256).is_ok()
}

fn discard_cache(path: &Path) {
    if let Err(err) = fs::remove_dir_all(path) {
        if err.kind() != io::ErrorKind::NotFound {
            log::warn!("Failed to discard update cache: {err}");
        }
    }
}

enum CacheScan {
    Legacy,
    Startup,
    Reuse,
}

fn scan_cache(
    root: &Path,
    latest: Option<(&Asset, &str)>,
    scan: CacheScan,
) -> io::Result<Option<PathBuf>> {
    let entries = fs::read_dir(root)?;
    let mut processes = System::new();
    let mut ready = None;
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name
            .to_str()
            .and_then(|name| name.strip_prefix(CACHE_PREFIX))
        else {
            continue;
        };
        let (uuid, live) =
            if let Some((pid, uuid)) = name.split_once('-').filter(|(_, uuid)| uuid.len() == 36) {
                let Ok(pid) = pid.parse::<u32>() else {
                    continue;
                };
                (uuid, processes.refresh_process(Pid::from_u32(pid)))
            } else {
                (name, false)
            };
        if (live && matches!(scan, CacheScan::Legacy))
            || uuid::Uuid::parse_str(uuid).is_err()
            || !entry.file_type()?.is_dir()
        {
            continue;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if entry.metadata()?.uid() != unsafe { hbb_common::libc::geteuid() } {
                continue;
            }
        }
        if let Some((asset, filename)) = latest.filter(|_| ready.is_none()) {
            let candidate = entry.path().join(filename);
            if verified(&candidate, asset) {
                let path = new_cache_path(root, filename)?;
                // Keep the original owner's install and cancellation paths valid.
                let recovered = if live {
                    fs::hard_link(&candidate, &path).or_else(|_| {
                        fs::copy(&candidate, &path)?;
                        if !verified(&path, asset) {
                            return Err(io::Error::new(
                                io::ErrorKind::InvalidData,
                                "cached update copy failed verification",
                            ));
                        }
                        Ok(())
                    })
                } else {
                    fs::rename(&candidate, &path)
                };
                match recovered {
                    Ok(()) => ready = Some(path),
                    Err(err) => {
                        remove_download(&path);
                        log::warn!("Failed to adopt cached update: {err}");
                    }
                }
            }
        }
        if !live && (!matches!(scan, CacheScan::Reuse) || ready.is_some()) {
            discard_cache(&entry.path());
        }
        if ready.is_some() && matches!(scan, CacheScan::Reuse) {
            break;
        }
    }
    Ok(ready)
}

fn use_cached(
    path: &mut Option<PathBuf>,
    root: &Path,
    asset: &Asset,
    filename: &str,
) -> io::Result<bool> {
    if let Some(path) = path.as_ref() {
        if verified(path, asset) {
            return Ok(true);
        }
        super::remove_update_file(path);
    }
    let Some(cached) = scan_cache(root, Some((asset, filename)), CacheScan::Reuse)? else {
        return Ok(false);
    };
    if let Some(previous) = path.replace(cached) {
        if let Some(directory) = previous.parent() {
            discard_cache(directory);
        }
    }
    Ok(true)
}

fn resume_asset(client: &Client, asset: &Asset, path: &Path, request: u64) -> ResultType<()> {
    let partial = path.with_file_name(".download");
    let mut offset = match fs::symlink_metadata(&partial) {
        Ok(meta) if meta.is_file() && meta.len() <= asset.size => meta.len(),
        Ok(_) => {
            fs::remove_file(&partial)?;
            0
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => 0,
        Err(err) => return Err(err.into()),
    };
    if offset == asset.size {
        if verified(&partial, asset) {
            fs::rename(&partial, path)?;
            return Ok(());
        }
        fs::remove_file(&partial)?;
        offset = 0;
    }

    let get = || {
        client
            .get(&asset.url)
            .header(header::ACCEPT_ENCODING, "identity")
    };
    let mut response = if offset != 0 {
        get()
            .header(header::RANGE, format!("bytes={offset}-"))
            .send()?
    } else {
        get().send()?
    };
    if offset != 0 && response.status() == StatusCode::RANGE_NOT_SATISFIABLE {
        response = get().send()?;
        offset = 0;
    }
    match response.status() {
        StatusCode::OK => offset = 0,
        StatusCode::PARTIAL_CONTENT if offset != 0 => {
            let expected = format!("bytes {}-{}/{}", offset, asset.size - 1, asset.size);
            if response
                .headers()
                .get(header::CONTENT_RANGE)
                .and_then(|value| value.to_str().ok())
                != Some(expected.as_str())
            {
                fs::remove_file(&partial)?;
                bail!("Invalid update Content-Range");
            }
        }
        code => bail!("Unexpected update download status: {code}"),
    }
    if response
        .content_length()
        .is_some_and(|len| len != asset.size - offset)
    {
        super::remove_update_file(&partial);
        bail!("Unexpected update download length");
    }

    DOWNLOADED_BYTES.store(offset, Ordering::Relaxed);
    {
        let mut file = if offset == 0 {
            super::remove_update_file(&partial);
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&partial)?
        } else {
            fs::OpenOptions::new().append(true).open(&partial)?
        };
        let remaining = asset.size - offset;
        let copied = io::copy(
            &mut Download(&mut response, request).take(remaining + 1),
            &mut file,
        )?;
        if copied < remaining {
            bail!("Incomplete update download");
        }
    }
    if !verified(&partial, asset) {
        fs::remove_file(&partial)?;
        bail!("Update size or SHA256 mismatch");
    }
    fs::rename(&partial, path)?;
    Ok(())
}

fn silent_available() -> bool {
    #[cfg(target_os = "macos")]
    return crate::platform::macos::silent_update::available();
    #[cfg(target_os = "windows")]
    return crate::platform::silent_update::available();
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    false
}

fn can_install() -> bool {
    let app = crate::get_app_name();
    if app.eq_ignore_ascii_case("RustDesk") {
        return false;
    }
    #[cfg(target_os = "windows")]
    return crate::platform::is_cur_exe_the_installed()
        && crate::platform::is_msi_installed().unwrap_or(false);
    #[cfg(target_os = "macos")]
    {
        let applications = Path::new("/Applications");
        let expected = applications.join(format!("{app}.app/Contents/MacOS/{app}"));
        return std::env::current_exe()
            .and_then(fs::canonicalize)
            .is_ok_and(|exe| exe == expected);
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    false
}

pub(crate) fn has_active_sessions() -> bool {
    #[cfg(feature = "flutter")]
    if !crate::flutter::sessions::get_sessions().is_empty() {
        return true;
    }
    if !super::has_no_active_conns() {
        return true;
    }
    #[cfg(target_os = "macos")]
    if crate::platform::is_installed_daemon(false) {
        return !super::has_no_active_conns_ipc();
    }
    if crate::common::is_server_running() {
        return false;
    }
    !matches!(
        crate::ipc::get_config("cc-update-idle"),
        Ok(Some(value)) if value == "true"
    )
}

fn install(state: &State, confirmed: bool) -> ResultType<()> {
    let Some((release, path)) = state.release.as_ref().zip(state.cache_path.as_ref()) else {
        bail!("No verified update has been downloaded");
    };
    if !can_install() || !release.is_newer_than(current_version())? {
        bail!("In-place update unavailable or release is no longer new");
    }
    if !confirmed && has_active_sessions() {
        bail!("An active session was detected or its state could not be checked");
    }
    #[cfg(target_os = "macos")]
    {
        let (asset, _) = release.asset(std::env::consts::OS, std::env::consts::ARCH)?;
        let path = path
            .to_str()
            .ok_or_else(|| hbb_common::anyhow::anyhow!("Invalid update file path"))?;
        return crate::platform::macos::install_cc_update(
            path,
            &asset.sha256,
            asset.size,
            confirmed,
        );
    }
    #[cfg(target_os = "windows")]
    {
        // Silent first; the elevated installer (UAC) only when the service cannot take it.
        if crate::platform::silent_update::try_install(&release.version, confirmed)? {
            crate::platform::quit_gui();
            return Ok(());
        }
        let (asset, _) = release.asset(std::env::consts::OS, std::env::consts::ARCH)?;
        let path = path
            .to_str()
            .ok_or_else(|| hbb_common::anyhow::anyhow!("Invalid update file path"))?;
        return crate::platform::install_cc_update(path, &asset.sha256, confirmed);
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        let _ = path;
        bail!("Manual installation is required");
    }
}

impl State {
    fn discard_cache(&mut self) {
        if let Some(path) = self.cache_path.take() {
            if let Some(dir) = path.parent() {
                discard_cache(dir);
            }
        }
    }

    fn download(&mut self, request: u64) -> ResultType<Value> {
        if CANCELLED.load(Ordering::Relaxed) >= request {
            bail!("Update download cancelled");
        }
        let Some(release) = self.release.as_ref() else {
            bail!("No release to download");
        };
        if !can_install() || !release.is_newer_than(current_version())? {
            bail!("In-place update unavailable or release is no longer new");
        }
        let (asset, filename) = release.asset(std::env::consts::OS, std::env::consts::ARCH)?;
        let root = cache_root()?;
        if !use_cached(&mut self.cache_path, &root, asset, filename)? {
            let path = match self.cache_path.as_ref() {
                Some(path) if path.parent().is_some_and(Path::is_dir) => path,
                _ => self.cache_path.insert(new_cache_path(&root, filename)?),
            };
            resume_asset(&asset_client()?, asset, path, request)?;
        }
        Ok(json!({"path": self.cache_path}))
    }
}

fn should_prefetch(can_install: bool, ready: bool) -> bool {
    can_install && !ready
}

pub(crate) fn command(command: &str) -> String {
    run_command(command, false, true)
}

#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
pub(crate) fn native_command(command: &str) -> String {
    run_command(command, false, false)
}

#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
pub(crate) fn signal_cancel(request: u64) {
    CANCELLED.fetch_max(request, Ordering::Relaxed);
}

#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
pub(crate) fn download_status() -> u64 {
    DOWNLOADED_BYTES.load(Ordering::Relaxed)
}

#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
pub(crate) fn reset_download_status() {
    DOWNLOADED_BYTES.store(0, Ordering::Relaxed);
}

#[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
pub(crate) fn background_check() {
    let _ = run_command("check", true, true);
}

fn run_command(command: &str, background: bool, log_details: bool) -> String {
    let result = (|| -> ResultType<Value> {
        let (command, request) = command.split_once(':').unwrap_or((command, "0"));
        match command {
            "status" => return Ok(json!({"downloaded": DOWNLOADED_BYTES.load(Ordering::Relaxed)})),
            "sessions" => return Ok(json!({"active": has_active_sessions()})),
            "cancel" => {
                let request = request.parse()?;
                CANCELLED.fetch_max(request, Ordering::Relaxed);
                let mut state = STATE.lock().unwrap();
                if state.last_download == request {
                    state.discard_cache();
                }
                return Ok(json!({}));
            }
            _ => {}
        }
        let Ok(mut state) = STATE.try_lock() else {
            if background {
                return Ok(Value::Null);
            }
            bail!("Another update operation is in progress");
        };
        let in_place = can_install();
        let _operation = if in_place {
            match crate::md_wake::try_lock(OPERATION_LOCK)? {
                Some(lock) => Some(lock),
                None if background => return Ok(Value::Null),
                None => bail!("Another update operation is in progress"),
            }
        } else if background {
            return Ok(Value::Null);
        } else {
            None
        };
        match command {
            "check" => {
                let root = in_place.then(cache_root).transpose()?;
                let release = check_release();
                if !state.cleaned_at_startup && (root.is_none() || release.is_ok()) {
                    let latest = release
                        .as_ref()
                        .ok()
                        .and_then(|release| release.as_ref())
                        .filter(|release| {
                            in_place
                                && release.is_newer_than(current_version()).unwrap_or(false)
                        })
                        .and_then(|release| {
                            release
                                .asset(std::env::consts::OS, std::env::consts::ARCH)
                                .ok()
                        });
                    if let Some(root) = root.as_ref() {
                        match scan_cache(root, latest, CacheScan::Startup) {
                            Ok(path) => state.cache_path = path,
                            Err(err) if log_details => {
                                log::warn!("Failed to clean shared update cache: {err}")
                            }
                            Err(_) => log::trace!("Failed to clean shared update cache"),
                        }
                    }
                    let latest = latest.filter(|_| state.cache_path.is_none());
                    match scan_cache(&std::env::temp_dir(), latest, CacheScan::Legacy) {
                        Ok(Some(path)) => state.cache_path = Some(path),
                        Ok(None) => {}
                        Err(err) if log_details => {
                            log::warn!("Failed to clean stale update files: {err}")
                        }
                        Err(_) => log::trace!("Failed to clean stale update files"),
                    }
                    state.cleaned_at_startup = true;
                }
                let release = release?;
                let newer = match release.as_ref() {
                    Some(release) => release.is_newer_than(current_version())?,
                    None => false,
                };
                let asset = release.as_ref().and_then(|release| {
                    release
                        .asset(std::env::consts::OS, std::env::consts::ARCH)
                        .ok()
                });
                let eligible = newer && asset.is_some() && in_place;
                // The administrator prompt covers an unavailable silent install.
                let can_install = eligible;
                let same_release =
                    state
                        .release
                        .as_ref()
                        .zip(release.as_ref())
                        .is_some_and(|(old, next)| {
                            old.version == next.version && old.assets == next.assets
                        });
                if !eligible || (state.release.is_some() && !same_release) {
                    state.discard_cache();
                }
                let ready = match root.as_ref().zip(asset) {
                    Some((root, (asset, filename))) if can_install => {
                        use_cached(&mut state.cache_path, root, asset, filename)?
                    }
                    _ => false,
                };
                if background {
                    state.release = release;
                    return if should_prefetch(can_install, ready) {
                        state.download(u64::MAX)
                    } else {
                        Ok(Value::Null)
                    };
                }
                let result = json!({
                    "newer": newer,
                    "path": state.cache_path.as_ref().filter(|_| ready),
                    "version": release.as_ref().map(|r| &r.version),
                    "releasePageUrl": release.as_ref().filter(|_| newer).map(|r| {
                        release_tag(&r.version).map(|tag| format!("https://github.com/RoaycL/CC-Remote/releases/tag/{tag}"))
                    }).transpose()?,
                    "notes": release.as_ref().map(|r| r.notes_since(current_version())),
                    "publishedAt": release.as_ref().map(|r| &r.published_at),
                    "total": asset.as_ref().map(|(asset, _)| asset.size),
                    "canInstall": can_install,
                    "silent": can_install && silent_available(),
                });
                state.release = release;
                Ok(result)
            }
            "download" => {
                DOWNLOADED_BYTES.store(0, Ordering::Relaxed);
                let request = request.parse()?;
                state.last_download = request;
                let result = state.download(request);
                if CANCELLED.load(Ordering::Relaxed) >= request {
                    state.discard_cache();
                    return Ok(json!({"cancelled": true}));
                }
                result
            }
            "install" | "install-confirmed" => {
                if let Some((release, path)) = state.release.as_ref().zip(state.cache_path.as_ref())
                {
                    let (asset, _) = release.asset(std::env::consts::OS, std::env::consts::ARCH)?;
                    if !verified(path, asset) {
                        super::remove_update_file(path);
                        return Ok(json!({"missing": true}));
                    }
                } else {
                    return Ok(json!({"missing": true}));
                }
                install(&state, command == "install-confirmed")?;
                state.cache_path = None;
                Ok(json!({}))
            }
            _ => bail!("Unknown update command"),
        }
    })();
    match result {
        Ok(value) => value.to_string(),
        Err(err) => {
            if log_details {
                log::warn!("CC Remote update {command}: {err:#}");
            } else {
                log::trace!("Native update command failed");
            }
            json!({"failed": true}).to_string()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn background_download_requires_an_installable_release_without_a_verified_cache() {
        assert!(should_prefetch(true, false));
        assert!(!should_prefetch(false, false));
        assert!(!should_prefetch(true, true));
    }

    fn manifest() -> Value {
        let mut assets = serde_json::Map::new();
        for (key, extension) in [
            ("windows-x64", ".msi"),
            ("macos-arm64", ".dmg"),
            ("linux-x64", ".deb"),
        ] {
            assets.insert(
                key.into(),
                json!({
                    "url": format!("{REPOSITORY}v1.5.3-b12/CC-Remote{extension}"),
                    "sha256": "ab".repeat(32),
                    "size": 123,
                }),
            );
        }
        json!({
            "version": "1.5.3+12",
            "notes": "## Updates",
            "published_at": "2026-12-03T01:02:03Z",
            "assets": assets,
        })
    }

    #[test]
    fn compares_builds_numerically_and_rejects_downgrades() {
        let release = Release::parse(&serde_json::to_vec(&manifest()).unwrap()).unwrap();
        for current in ["1.5.3", "1.5.3+2", "1.5.2+99999"] {
            assert!(release.is_newer_than(current).unwrap());
        }
        for current in ["1.5.3+12", "1.5.3+100", "1.6.0", "2.0.0"] {
            assert!(!release.is_newer_than(current).unwrap());
        }
    }

    #[test]
    fn notes_cover_every_skipped_build() {
        let mut value = manifest();
        value["version"] = json!("1.5.3+105");
        value["notes"] = json!("- five");
        value["history"] = json!([
            {"version": "1.5.3+104", "notes": "- four"},
            {"version": "1.5.3+103", "notes": "- three"},
            {"version": "1.5.3+102", "notes": "- two"},
            {"version": "1.5.3+101", "notes": "- one"},
        ]);
        for (key, extension) in [("windows-x64", ".msi"), ("macos-arm64", ".dmg"), ("linux-x64", ".deb")] {
            value["assets"][key]["url"] = json!(format!("{REPOSITORY}v1.5.3-b105/CC-Remote{extension}"));
        }
        let release = Release::parse(&serde_json::to_vec(&value).unwrap()).unwrap();
        assert_eq!(
            release.notes_since("1.5.3+101"),
            "## V1.5.3+105\n- five\n\n## V1.5.3+104\n- four\n\n## V1.5.3+103\n- three\n\n## V1.5.3+102\n- two"
        );
        assert_eq!(release.notes_since("1.5.3+104"), "- five");
        let legacy = Release::parse(&serde_json::to_vec(&manifest()).unwrap()).unwrap();
        assert_eq!(legacy.notes_since("1.5.3+1"), "## Updates");
    }

    #[test]
    fn parses_manifest_and_selects_platform_assets() {
        let release = Release::parse(&serde_json::to_vec(&manifest()).unwrap()).unwrap();
        assert_eq!(release.notes, "## Updates");
        for (os, arch, filename) in [
            ("windows", "x86_64", "CC-Remote.msi"),
            ("macos", "aarch64", "CC-Remote.dmg"),
            ("linux", "x86_64", "CC-Remote.deb"),
        ] {
            assert_eq!(release.asset(os, arch).unwrap().1, filename);
        }
        assert!(release.asset("macos", "x86_64").is_err());
    }

    #[test]
    fn rejects_noncanonical_urls_and_invalid_asset_metadata() {
        for url in [
            "https://github.com/RoaycL/Other/releases/download/v1.5.3-b12/CC-Remote.msi",
            "https://github.com:443/RoaycL/CC-Remote/releases/download/v1.5.3-b12/CC-Remote.msi",
            "https://github.com.evil.example/RoaycL/CC-Remote/releases/download/v1.5.3-b12/CC-Remote.msi",
            "https://github.com/RoaycL/CC-Remote/releases/download/v1.5.3-b12/%2e%2e/CC-Remote.msi",
            "https://github.com/RoaycL/CC-Remote/releases/download/v1.5.3-b11/CC-Remote.msi",
        ] {
            let mut manifest = manifest();
            manifest["assets"]["windows-x64"]["url"] = json!(url);
            assert!(Release::parse(&serde_json::to_vec(&manifest).unwrap()).is_err());
        }
        let mut manifest = manifest();
        manifest["assets"]["linux-x64"]["sha256"] = json!("bad");
        assert!(Release::parse(&serde_json::to_vec(&manifest).unwrap()).is_err());
    }

    #[test]
    fn maps_version_to_release_tag() {
        assert_eq!(release_tag("1.5.3+12").unwrap(), "v1.5.3-b12");
        assert!(release_tag("1.5.3").is_err());
        for tag in ["v1.5.3+12", "v1.5.3%2B12", "v1.5.3-b012"] {
            assert!(
                asset_filename(&format!("{REPOSITORY}{tag}/CC-Remote.msi"), "1.5.3+12", ".msi")
                    .is_err()
            );
        }
    }

    #[test]
    fn reuses_a_verified_installer_without_taking_it_from_its_live_owner() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir(&root).unwrap();
        let filename = "CC-Remote.dmg";
        let asset = Asset {
            url: String::new(),
            sha256: TEST_SHA.into(),
            size: 6,
        };
        let original = new_cache_path(&root, filename).unwrap();
        fs::write(&original, b"abcdef").unwrap();
        let cached = scan_cache(&root, Some((&asset, filename)), CacheScan::Reuse)
            .unwrap()
            .unwrap();
        assert_eq!(fs::read(&original).unwrap(), b"abcdef");
        remove_download(&original);
        assert_eq!(fs::read(&cached).unwrap(), b"abcdef");
        discard_cache(&root);
    }

    const TEST_SHA: &str = "bef57ec7f53a6d40beb640a780a639c83bc29ac8a9816f1fc6c5c6dcd93c4721";

    #[test]
    fn checks_system_download_length_digest_and_exclusive_destination() {
        let mut manifest = manifest();
        manifest["assets"]["windows-x64"]["size"] = json!(6);
        manifest["assets"]["windows-x64"]["sha256"] = json!(TEST_SHA);
        let release = Release::parse(&serde_json::to_vec(&manifest).unwrap()).unwrap();
        let (asset, filename) = release.asset("windows", "x86_64").unwrap();
        let path = new_cache_path(&std::env::temp_dir(), filename).unwrap();
        for bytes in [b"abcde".as_slice(), b"abcdefg", b"abcdeg"] {
            assert!(write_windows_asset(bytes, asset, &path).is_err());
            fs::remove_file(&path).unwrap();
        }
        write_windows_asset(b"abcdef".as_slice(), asset, &path).unwrap();
        assert!(write_windows_asset(b"abcdeg".as_slice(), asset, &path).is_err());
        assert_eq!(fs::read(&path).unwrap(), b"abcdef");
        remove_download(&path);
    }

    #[test]
    fn resumes_interrupted_asset_or_restarts_if_range_is_ignored() {
        use std::{
            io::{BufRead, BufReader, Write},
            net::TcpListener,
            thread,
        };
        for supports_range in [true, false] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let asset = Asset {
                url: format!("http://{}/installer", listener.local_addr().unwrap()),
                sha256: TEST_SHA.into(),
                size: 6,
            };
            let server = thread::spawn(move || {
                for resume in [false, true] {
                    let (mut stream, _) = listener.accept().unwrap();
                    let request = BufReader::new(&mut stream)
                        .lines()
                        .map(Result::unwrap)
                        .take_while(|line| !line.is_empty())
                        .collect::<Vec<_>>()
                        .join("\n")
                        .to_ascii_lowercase();
                    assert_eq!(request.contains("range: bytes=3-"), resume);
                    let response = match (resume, supports_range) {
                        (false, _) => "200 OK\r\nContent-Length: 6\r\n\r\nabc",
                        (true, true) => "206 Partial Content\r\nContent-Length: 3\r\nContent-Range: bytes 3-5/6\r\n\r\ndef",
                        (true, false) => "200 OK\r\nContent-Length: 6\r\n\r\nabcdef",
                    };
                    write!(stream, "HTTP/1.1 {response}").unwrap();
                }
            });
            let path = new_cache_path(&std::env::temp_dir(), "CC-Remote.msi").unwrap();
            let client = asset_client().unwrap();
            assert!(resume_asset(&client, &asset, &path, u64::MAX).is_err());
            assert!(!path.exists());
            resume_asset(&client, &asset, &path, u64::MAX).unwrap();
            assert!(verified(&path, &asset));
            fs::write(&path, b"abcdeg").unwrap();
            assert!(!verified(&path, &asset));
            server.join().unwrap();
            remove_download(&path);
        }
    }

    #[test]
    fn startup_keeps_only_a_verified_current_installer_and_skips_running_downloads() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir(&root).unwrap();
        let filename = "CC-Remote.dmg";
        let asset = Asset {
            url: String::new(),
            sha256: TEST_SHA.into(),
            size: 6,
        };
        for (name, bytes) in [
            (filename, b"abcdef".as_slice()),
            (filename, b"abcdeg"),
            (".download", b"abc"),
        ] {
            let stale = root.join(format!("{CACHE_PREFIX}{}", uuid::Uuid::new_v4()));
            fs::create_dir(&stale).unwrap();
            fs::write(stale.join(name), bytes).unwrap();
        }
        let live = new_cache_path(&root, filename)
            .unwrap()
            .with_file_name(".download");
        fs::write(&live, b"abc").unwrap();
        let ready = scan_cache(&root, Some((&asset, filename)), CacheScan::Legacy)
            .unwrap()
            .unwrap();
        assert_eq!(fs::read(&ready).unwrap(), b"abcdef");
        assert_eq!(fs::read(live).unwrap(), b"abc");
        assert_eq!(fs::read_dir(&root).unwrap().count(), 2);
        let mut state = State {
            cache_path: Some(ready.clone()),
            ..State::default()
        };
        state.discard_cache();
        assert!(!ready.exists());
        discard_cache(&root);
    }
}
