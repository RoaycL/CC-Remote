use super::download::write_verified_update_artifact;
use hbb_common::{bail, log, ResultType};
use reqwest::{blocking::Client, redirect::Policy};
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
    published_at: String,
    assets: HashMap<String, Asset>,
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

fn version(value: &str) -> ResultType<(u16, u16, u16, u64)> {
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
    if tag.strip_prefix('v') != Some(release)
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
        if version(&release.version)?.3 == 0 {
            bail!("Release manifest has no CI build number");
        }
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
}

fn client() -> ResultType<Client> {
    Ok(Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(20))
        .redirect(Policy::custom(|attempt| {
            let url = attempt.url();
            let host_allowed = match url.host_str() {
                Some("github.com") => url.as_str().starts_with(REPOSITORY),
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
        .build()?)
}

fn check_release() -> ResultType<Option<Release>> {
    let response = client()?.get(LATEST).send()?;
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

#[derive(Default)]
struct State {
    release: Option<Release>,
    downloaded: Option<PathBuf>,
}

static STATE: Mutex<State> = Mutex::new(State {
    release: None,
    downloaded: None,
});
static DOWNLOADED_BYTES: AtomicU64 = AtomicU64::new(0);
static CANCELLED: AtomicU64 = AtomicU64::new(0);

struct Download<R>(R, u64);

impl<R: Read> Read for Download<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if CANCELLED.load(Ordering::Relaxed) == self.1 {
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

fn download(release: &Release, request: u64) -> ResultType<PathBuf> {
    if !release.is_newer_than(current_version())? {
        bail!("Refusing to download an older or equal release");
    }
    let (asset, filename) = release.asset(std::env::consts::OS, std::env::consts::ARCH)?;
    let response = client()?.get(&asset.url).send()?.error_for_status()?;
    let directory = std::env::temp_dir().join(format!("mydesk-update-{}", uuid::Uuid::new_v4()));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&directory)?;
    let path = directory.join(filename);
    let result = write_verified_update_artifact(
        &path,
        &mut Download(response.take(asset.size + 1), request),
        asset.size,
        &asset.sha256,
    );
    if result.is_err() || CANCELLED.load(Ordering::Relaxed) == request {
        remove_download(&path);
        result?;
        bail!("Update download cancelled");
    }
    Ok(path)
}

fn can_install() -> bool {
    if crate::get_app_name() != "MyDesk" {
        return false;
    }
    #[cfg(target_os = "windows")]
    return crate::platform::is_cur_exe_the_installed()
        && crate::platform::is_msi_installed().unwrap_or(false);
    #[cfg(target_os = "macos")]
    return std::env::current_exe().is_ok_and(|path| {
        path.starts_with(
            Path::new("/Applications")
                .join(format!("{}.app", crate::get_app_name()))
                .join("Contents/MacOS"),
        )
    });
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
    let Some((release, path)) = state.release.as_ref().zip(state.downloaded.as_ref()) else {
        bail!("No verified update has been downloaded");
    };
    if !can_install() || !release.is_newer_than(current_version())? {
        bail!("In-place update unavailable or release is no longer new");
    }
    if !confirmed && has_active_sessions() {
        bail!("An active session was detected or its state could not be checked");
    }
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    {
        let (asset, _) = release.asset(std::env::consts::OS, std::env::consts::ARCH)?;
        let path = path
            .to_str()
            .ok_or_else(|| hbb_common::anyhow::anyhow!("Invalid update file path"))?;
        #[cfg(target_os = "macos")]
        return crate::platform::macos::install_cc_update(
            path,
            &asset.sha256,
            asset.size,
            confirmed,
        );
        #[cfg(target_os = "windows")]
        return crate::platform::install_cc_update(path, &asset.sha256, confirmed);
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        let _ = path;
        bail!("Manual installation is required");
    }
}

pub(crate) fn command(command: &str) -> String {
    let result = (|| -> ResultType<Value> {
        let (command, request) = command.split_once(':').unwrap_or((command, "0"));
        match command {
            "status" => return Ok(json!({"downloaded": DOWNLOADED_BYTES.load(Ordering::Relaxed)})),
            "sessions" => return Ok(json!({"active": has_active_sessions()})),
            "cancel" => {
                CANCELLED.fetch_max(request.parse()?, Ordering::Relaxed);
                return Ok(json!({}));
            }
            _ => {}
        }
        let Ok(mut state) = STATE.try_lock() else {
            bail!("Another update operation is in progress");
        };
        match command {
            "check" => {
                let release = check_release()?;
                let newer = match release.as_ref() {
                    Some(release) => release.is_newer_than(current_version())?,
                    None => false,
                };
                let asset = release.as_ref().and_then(|release| {
                    release
                        .asset(std::env::consts::OS, std::env::consts::ARCH)
                        .ok()
                });
                let keep_download =
                    newer
                        && state.release.as_ref().zip(release.as_ref()).is_some_and(
                            |(old, next)| old.version == next.version && old.assets == next.assets,
                        );
                if !keep_download {
                    if let Some(path) = state.downloaded.take() {
                        remove_download(&path);
                    }
                }
                let result = json!({
                    "newer": newer,
                    "path": state.downloaded,
                    "version": release.as_ref().map(|r| &r.version),
                    "notes": release.as_ref().map(|r| &r.notes),
                    "publishedAt": release.as_ref().map(|r| &r.published_at),
                    "total": asset.as_ref().map(|(asset, _)| asset.size),
                    "canInstall": asset.is_some() && can_install(),
                });
                state.release = release;
                Ok(result)
            }
            "download" => {
                DOWNLOADED_BYTES.store(0, Ordering::Relaxed);
                let request = request.parse()?;
                let result = match state.release.as_ref() {
                    Some(release) => download(release, request),
                    None => bail!("No release to download"),
                };
                if CANCELLED.load(Ordering::Relaxed) == request {
                    if let Ok(path) = result {
                        remove_download(&path);
                    }
                    return Ok(json!({"cancelled": true}));
                }
                let path = result?;
                if let Some(previous) = state.downloaded.replace(path.clone()) {
                    remove_download(&previous);
                }
                Ok(json!({"path": path}))
            }
            "install" | "install-confirmed" => {
                install(&state, command == "install-confirmed")?;
                state.downloaded = None;
                Ok(json!({}))
            }
            _ => bail!("Unknown update command"),
        }
    })();
    match result {
        Ok(value) => value.to_string(),
        Err(err) => {
            log::warn!("CC Remote update {command}: {err:#}");
            json!({"failed": true}).to_string()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
                    "url": format!("{REPOSITORY}v1.5.3+12/MyDesk{extension}"),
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
    fn parses_manifest_and_selects_platform_assets() {
        let release = Release::parse(&serde_json::to_vec(&manifest()).unwrap()).unwrap();
        assert_eq!(release.notes, "## Updates");
        for (os, arch, filename) in [
            ("windows", "x86_64", "MyDesk.msi"),
            ("macos", "aarch64", "MyDesk.dmg"),
            ("linux", "x86_64", "MyDesk.deb"),
        ] {
            assert_eq!(release.asset(os, arch).unwrap().1, filename);
        }
        assert!(release.asset("macos", "x86_64").is_err());
    }

    #[test]
    fn rejects_noncanonical_urls_and_invalid_asset_metadata() {
        for url in [
            "https://github.com/RoaycL/Other/releases/download/v1.5.3+12/MyDesk.msi",
            "https://github.com:443/RoaycL/CC-Remote/releases/download/v1.5.3+12/MyDesk.msi",
            "https://github.com.evil.example/RoaycL/CC-Remote/releases/download/v1.5.3+12/MyDesk.msi",
            "https://github.com/RoaycL/CC-Remote/releases/download/v1.5.3+12/%2e%2e/MyDesk.msi",
            "https://github.com/RoaycL/CC-Remote/releases/download/v1.5.3+11/MyDesk.msi",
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
    fn rejects_sha_mismatch_without_publishing_a_file() {
        let path = std::env::temp_dir().join(format!("cc-update-test-{}", uuid::Uuid::new_v4()));
        let mut bytes: &[u8] = b"test";
        assert!(write_verified_update_artifact(&path, &mut bytes, 4, &"00".repeat(32)).is_err());
        assert!(!path.exists());
    }
}
